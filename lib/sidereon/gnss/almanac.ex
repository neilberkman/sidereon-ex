defmodule Sidereon.GNSS.Almanac do
  @moduledoc """
  Sans-I/O SEM (`.al3`) and YUMA (`.alm`) GNSS almanac parsing, writing,
  programmatic construction, 1024-week rollover resolution, health decoding,
  and RTKLIB `alm2pos` position and clock evaluation (`sidereon::gnss_almanac`).
  """

  alias Sidereon.CoreDefaults
  alias Sidereon.Frame.ItrfPositionM
  alias Sidereon.NIF
  alias Sidereon.Validation.{Numbers, Options, Terms}

  @type format :: :sem | :yuma
  @type health_status :: :healthy | :partially_healthy | :unhealthy
  @type maybe_non_finite :: number() | :infinity | :neg_infinity | :nan
  @type instant ::
          {:julian_date, String.t() | atom(), maybe_non_finite(), maybe_non_finite()}
          | {:nanos, String.t() | atom(), integer()}
          | {:utc_civil, integer(), integer(), integer(), integer(), integer(), maybe_non_finite()}
          | DateTime.t()
          | NaiveDateTime.t()
          | {{integer(), integer(), integer()}, {integer(), integer(), integer() | float()}}

  defmodule AlmanacError do
    @moduledoc "Typed error returned by `Sidereon.GNSS.Almanac` functions."

    defexception [:kind, :detail, :message]

    @type kind ::
            :empty_input
            | :invalid_utf8
            | :malformed_line
            | :missing_field
            | :malformed_field
            | :record_count_mismatch
            | :unsupported_prn
            | :invalid_reference_time
            | :invalid_orbit
            | :kepler_did_not_converge
            | :invalid_sem_write
            | :other

    @type t :: %__MODULE__{kind: kind(), detail: map(), message: String.t()}
  end

  defmodule AlmanacParseOptions do
    @moduledoc """
    Constellation and rollover options for SEM and YUMA parsing.

    A field left at `nil` takes the default of `sidereon-core`:
    `auto_detect_qzss_prns` `true`, `rollover_modulus` `1024`.
    """

    defstruct default_system: "G",
              auto_detect_qzss_prns: nil,
              rollover_modulus: nil

    @type t :: %__MODULE__{
            default_system: String.t() | atom(),
            auto_detect_qzss_prns: boolean() | nil,
            rollover_modulus: non_neg_integer() | nil
          }
  end

  defmodule AlmanacWriteOptions do
    @moduledoc "Week-formatting options for SEM and YUMA writing."

    defstruct week_modulo_1024: true

    @type t :: %__MODULE__{week_modulo_1024: boolean()}
  end

  defmodule GpsAlmanacHealth do
    @moduledoc "Decoded IS-GPS-200 8-bit almanac health word."

    alias Sidereon.NIF

    @enforce_keys [:raw, :nav_data_health, :signal_health, :all_ok, :satellite_absent]
    defstruct [:raw, :nav_data_health, :signal_health, :all_ok, :satellite_absent]

    @type t :: %__MODULE__{
            raw: 0..255,
            nav_data_health: 0..7,
            signal_health: 0..31,
            all_ok: boolean(),
            satellite_absent: boolean()
          }

    @doc "Decode an 8-bit GPS almanac health word."
    @spec decode(0..255) :: t()
    def decode(raw) when is_integer(raw) and raw >= 0 and raw <= 255 do
      struct!(__MODULE__, NIF.gnss_almanac_decode_gps_health(raw))
    end
  end

  defmodule QzssAlmanacHealth do
    @moduledoc "Decoded IS-QZSS-PNT 5-bit almanac signal health word."

    alias Sidereon.NIF

    @enforce_keys [
      :raw,
      :l1ca_healthy,
      :l2c_healthy,
      :l5_healthy,
      :l1c_healthy,
      :l1cb_healthy,
      :any_signal_healthy
    ]
    defstruct [
      :raw,
      :l1ca_healthy,
      :l2c_healthy,
      :l5_healthy,
      :l1c_healthy,
      :l1cb_healthy,
      :any_signal_healthy
    ]

    @type t :: %__MODULE__{
            raw: 0..255,
            l1ca_healthy: boolean(),
            l2c_healthy: boolean(),
            l5_healthy: boolean(),
            l1c_healthy: boolean(),
            l1cb_healthy: boolean(),
            any_signal_healthy: boolean()
          }

    @doc "Decode a QZSS 5-bit almanac health word."
    @spec decode(0..255) :: t()
    def decode(raw) when is_integer(raw) and raw >= 0 and raw <= 255 do
      struct!(__MODULE__, NIF.gnss_almanac_decode_qzss_health(raw))
    end

    @doc "Return whether at least one QZSS PNT signal is marked healthy."
    @spec any_signal_healthy?(t()) :: boolean()
    def any_signal_healthy?(%__MODULE__{any_signal_healthy: healthy}), do: healthy
  end

  defmodule AlmanacState do
    @moduledoc "ECEF satellite position and clock bias evaluated from an almanac record."

    @enforce_keys [:position_ecef_m, :clock_bias_s, :tk_s]
    defstruct [:position_ecef_m, :clock_bias_s, :tk_s]

    @type t :: %__MODULE__{
            position_ecef_m: ItrfPositionM.t(),
            clock_bias_s: float(),
            tk_s: float()
          }
  end

  defmodule AlmanacRecord do
    @moduledoc "One satellite entry from a SEM or YUMA almanac."

    alias Sidereon.GNSS.Almanac

    @enforce_keys [
      :satellite,
      :prn,
      :health,
      :week,
      :raw_week,
      :toa_s,
      :eccentricity,
      :inclination_rad,
      :omega_dot_rad_s,
      :sqrt_a_m_sqrt,
      :omega0_rad,
      :argument_of_perigee_rad,
      :mean_anomaly_rad,
      :af0_s,
      :af1_s_s
    ]
    defstruct [
      :satellite,
      :prn,
      :svn,
      :ura,
      :health,
      :satellite_config,
      :week,
      :raw_week,
      :toa_s,
      :eccentricity,
      :inclination_rad,
      :omega_dot_rad_s,
      :sqrt_a_m_sqrt,
      :omega0_rad,
      :argument_of_perigee_rad,
      :mean_anomaly_rad,
      :af0_s,
      :af1_s_s
    ]

    @type t :: %__MODULE__{
            satellite: String.t(),
            prn: non_neg_integer(),
            svn: non_neg_integer() | nil,
            ura: non_neg_integer() | nil,
            health: 0..255,
            satellite_config: non_neg_integer() | nil,
            week: non_neg_integer(),
            raw_week: non_neg_integer(),
            toa_s: Almanac.maybe_non_finite(),
            eccentricity: Almanac.maybe_non_finite(),
            inclination_rad: Almanac.maybe_non_finite(),
            omega_dot_rad_s: Almanac.maybe_non_finite(),
            sqrt_a_m_sqrt: Almanac.maybe_non_finite(),
            omega0_rad: Almanac.maybe_non_finite(),
            argument_of_perigee_rad: Almanac.maybe_non_finite(),
            mean_anomaly_rad: Almanac.maybe_non_finite(),
            af0_s: Almanac.maybe_non_finite(),
            af1_s_s: Almanac.maybe_non_finite()
          }

    @doc "Construct a new almanac record for `satellite` at continuous `week` and `toa_s`."
    @spec new(String.t(), non_neg_integer(), Almanac.maybe_non_finite()) ::
            {:ok, t()} | {:error, Almanac.AlmanacError.t()}
    def new(satellite, week, toa_s), do: Almanac.record_new(satellite, week, toa_s)

    @doc "Set the optional SEM metadata fields (`svn`, `ura`, `satellite_config`)."
    @spec with_sem_metadata(t(), non_neg_integer(), non_neg_integer(), non_neg_integer()) :: t()
    def with_sem_metadata(%__MODULE__{} = rec, svn, ura, satellite_config)
        when is_integer(svn) and is_integer(ura) and is_integer(satellite_config) do
      %{rec | svn: svn, ura: ura, satellite_config: satellite_config}
    end

    @doc "Return whether the raw health word is zero (all signals healthy)."
    @spec all_signals_healthy?(t()) :: boolean()
    def all_signals_healthy?(%__MODULE__{health: health}), do: health == 0

    @doc "Classify satellite health according to its constellation's definition."
    @spec health_status(t()) :: {:ok, Almanac.health_status()} | {:error, Almanac.AlmanacError.t()}
    def health_status(rec), do: Almanac.health_status(rec)

    @doc "Decode the GPS 8-bit almanac health word when the record belongs to GPS."
    @spec gps_health(t()) :: Almanac.GpsAlmanacHealth.t() | nil
    def gps_health(%__MODULE__{satellite: "G" <> _, health: health}), do: Almanac.GpsAlmanacHealth.decode(health)

    def gps_health(%__MODULE__{}), do: nil

    @doc "Decode the QZSS 5-bit almanac health word when the record belongs to QZSS."
    @spec qzss_health(t()) :: Almanac.QzssAlmanacHealth.t() | nil
    def qzss_health(%__MODULE__{satellite: "J" <> _, health: health}), do: Almanac.QzssAlmanacHealth.decode(health)

    def qzss_health(%__MODULE__{}), do: nil

    @doc "Return the time of applicability as a scale-tagged instant."
    @spec toa_instant(t()) :: {:ok, Almanac.instant()} | {:error, Almanac.AlmanacError.t()}
    def toa_instant(rec), do: Almanac.toa_instant(rec)

    @doc "Evaluate ECEF satellite position and clock bias at `epoch` (RTKLIB `alm2pos`)."
    @spec satellite_state_at(t(), Almanac.instant()) ::
            {:ok, Almanac.AlmanacState.t()} | {:error, Almanac.AlmanacError.t()}
    def satellite_state_at(rec, epoch), do: Almanac.satellite_state_at(rec, epoch)

    @doc "Evaluate ECEF satellite position at `epoch`."
    @spec position_ecef_at(t(), Almanac.instant()) ::
            {:ok, ItrfPositionM.t()} | {:error, Almanac.AlmanacError.t()}
    def position_ecef_at(rec, epoch), do: Almanac.position_ecef_at(rec, epoch)
  end

  @enforce_keys [:format, :records]
  defstruct [:format, :title, :records]

  @type t :: %__MODULE__{
          format: format(),
          title: String.t() | nil,
          records: [AlmanacRecord.t()]
        }

  @allowed_parse_opt_keys [:default_system, :auto_detect_qzss_prns, :rollover_modulus]
  @allowed_write_opt_keys [:week_modulo_1024]

  @doc "IS-GPS-200 semi-circle to radian conversion factor (`pi` = 3.1415926535898)."
  @spec semicircle_to_rad() :: float()
  def semicircle_to_rad, do: elem(NIF.gnss_almanac_constants(), 0)

  @doc "Nominal inclination offset in SEM almanac files (0.3 semi-circles)."
  @spec sem_nominal_inclination_semicircles() :: float()
  def sem_nominal_inclination_semicircles, do: elem(NIF.gnss_almanac_constants(), 1)

  @doc """
  Resolve a truncated GNSS week number (`raw_week < modulus`) against a
  continuous `reference_week`.
  """
  @spec resolve_week_rollover(non_neg_integer(), non_neg_integer(), non_neg_integer()) :: non_neg_integer()
  def resolve_week_rollover(raw_week, reference_week, modulus \\ 1024) do
    with {:ok, raw} <- Numbers.integer(raw_week, :u32),
         {:ok, ref} <- Numbers.integer(reference_week, :u32),
         {:ok, mod} <- Numbers.integer(modulus, :u32) do
      NIF.gnss_almanac_resolve_week_rollover(raw, ref, mod)
    else
      _ -> raise ArgumentError, "week numbers and modulus must be non-negative integers fitting in u32"
    end
  end

  @doc "Construct a `Sidereon.GNSS.Almanac` from its format tag and records."
  @spec new(format(), [AlmanacRecord.t()]) :: t()
  def new(format, records) when format in [:sem, :yuma] and is_list(records) do
    %__MODULE__{format: format, title: nil, records: records}
  end

  @doc "Attach an optional SEM title string to an almanac."
  @spec with_title(t(), String.t()) :: t()
  def with_title(%__MODULE__{} = almanac, title) when is_binary(title) do
    %{almanac | title: title}
  end

  @doc "Construct an `AlmanacRecord` validated by the core."
  @spec record_new(String.t(), non_neg_integer(), maybe_non_finite()) ::
          {:ok, AlmanacRecord.t()} | {:error, AlmanacError.t()}
  def record_new(satellite, week, toa_s) do
    with {:ok, sat} <- Terms.binary(satellite, fn _ -> orbit_error("satellite", "must be a binary") end),
         {:ok, wk} <- Numbers.integer(week, :u32, on_error: fn _ -> orbit_error("week", "must fit in u32") end),
         {:ok, toa} <-
           Numbers.float_or_non_finite_atom(toa_s, on_error: fn _ -> orbit_error("toa_s", "must be a number") end) do
      case NIF.gnss_almanac_record_new(sat, wk, toa) do
        {:ok, raw} -> {:ok, struct!(AlmanacRecord, raw)}
        {:error, details} -> {:error, struct!(AlmanacError, details)}
      end
    end
  end

  @doc "Parse a SEM (`.al3`) almanac from text or bytes using a reference instant."
  @spec parse_sem(binary(), instant(), AlmanacParseOptions.t() | keyword()) ::
          {:ok, t()} | {:error, AlmanacError.t()}
  def parse_sem(bytes, reference, opts \\ %AlmanacParseOptions{}) do
    with {:ok, bin} <- Terms.binary(bytes, fn _ -> invalid_utf8_error() end),
         {:ok, ref_term} <- encode_instant(reference),
         {:ok, opts_term} <- encode_parse_options(opts) do
      NIF.gnss_almanac_parse_sem(bin, ref_term, opts_term)
      |> decode_almanac()
    end
  end

  @doc "Alias for `parse_sem/3` accepting raw bytes."
  @spec parse_sem_bytes(binary(), instant(), AlmanacParseOptions.t() | keyword()) ::
          {:ok, t()} | {:error, AlmanacError.t()}
  def parse_sem_bytes(bytes, reference, opts \\ %AlmanacParseOptions{}), do: parse_sem(bytes, reference, opts)

  @doc "Parse a SEM (`.al3`) almanac using an explicit continuous reference week."
  @spec parse_sem_with_reference_week(binary(), non_neg_integer(), AlmanacParseOptions.t() | keyword()) ::
          {:ok, t()} | {:error, AlmanacError.t()}
  def parse_sem_with_reference_week(bytes, reference_week, opts \\ %AlmanacParseOptions{}) do
    with {:ok, bin} <- Terms.binary(bytes, fn _ -> invalid_utf8_error() end),
         {:ok, week} <-
           Numbers.integer(reference_week, :u32, on_error: fn _ -> ref_time_error("reference_week must fit in u32") end),
         {:ok, opts_term} <- encode_parse_options(opts) do
      NIF.gnss_almanac_parse_sem_with_reference_week(bin, week, opts_term)
      |> decode_almanac()
    end
  end

  @doc "Parse a YUMA (`.alm`) almanac from text or bytes using a reference instant."
  @spec parse_yuma(binary(), instant(), AlmanacParseOptions.t() | keyword()) ::
          {:ok, t()} | {:error, AlmanacError.t()}
  def parse_yuma(bytes, reference, opts \\ %AlmanacParseOptions{}) do
    with {:ok, bin} <- Terms.binary(bytes, fn _ -> invalid_utf8_error() end),
         {:ok, ref_term} <- encode_instant(reference),
         {:ok, opts_term} <- encode_parse_options(opts) do
      NIF.gnss_almanac_parse_yuma(bin, ref_term, opts_term)
      |> decode_almanac()
    end
  end

  @doc "Alias for `parse_yuma/3` accepting raw bytes."
  @spec parse_yuma_bytes(binary(), instant(), AlmanacParseOptions.t() | keyword()) ::
          {:ok, t()} | {:error, AlmanacError.t()}
  def parse_yuma_bytes(bytes, reference, opts \\ %AlmanacParseOptions{}), do: parse_yuma(bytes, reference, opts)

  @doc "Parse a YUMA (`.alm`) almanac using an explicit continuous reference week."
  @spec parse_yuma_with_reference_week(binary(), non_neg_integer(), AlmanacParseOptions.t() | keyword()) ::
          {:ok, t()} | {:error, AlmanacError.t()}
  def parse_yuma_with_reference_week(bytes, reference_week, opts \\ %AlmanacParseOptions{}) do
    with {:ok, bin} <- Terms.binary(bytes, fn _ -> invalid_utf8_error() end),
         {:ok, week} <-
           Numbers.integer(reference_week, :u32, on_error: fn _ -> ref_time_error("reference_week must fit in u32") end),
         {:ok, opts_term} <- encode_parse_options(opts) do
      NIF.gnss_almanac_parse_yuma_with_reference_week(bin, week, opts_term)
      |> decode_almanac()
    end
  end

  @doc "Serialize an almanac in YUMA (`.alm`) format."
  @spec to_yuma(t(), AlmanacWriteOptions.t() | keyword()) ::
          {:ok, String.t()} | {:error, AlmanacError.t()}
  def to_yuma(almanac, opts \\ %AlmanacWriteOptions{}) do
    with {:ok, encoded} <- encode_almanac(almanac),
         {:ok, opts_term} <- encode_write_options(opts) do
      case NIF.gnss_almanac_to_yuma(encoded, opts_term) do
        {:ok, text} -> {:ok, text}
        {:error, details} -> {:error, struct!(AlmanacError, details)}
      end
    end
  end

  @doc "Serialize an almanac in SEM (`.al3`) format."
  @spec to_sem(t(), String.t(), AlmanacWriteOptions.t() | keyword()) ::
          {:ok, String.t()} | {:error, AlmanacError.t()}
  def to_sem(almanac, title, opts \\ %AlmanacWriteOptions{}) do
    with {:ok, encoded} <- encode_almanac(almanac),
         {:ok, title_bin} <-
           Terms.binary(title, fn _ ->
             %AlmanacError{
               kind: :invalid_sem_write,
               detail: %{reason: "title must be a binary"},
               message: "invalid SEM write: title must be a binary"
             }
           end),
         {:ok, opts_term} <- encode_write_options(opts) do
      case NIF.gnss_almanac_to_sem(encoded, title_bin, opts_term) do
        {:ok, text} -> {:ok, text}
        {:error, details} -> {:error, struct!(AlmanacError, details)}
      end
    end
  end

  @doc ~s{Look up the first almanac record matching `satellite_id` (for example `"G01"` or `"J02"`).}
  @spec record(t(), String.t()) :: AlmanacRecord.t() | nil
  def record(%__MODULE__{records: records}, satellite_id) when is_binary(satellite_id) do
    Enum.find(records, &(&1.satellite == satellite_id))
  end

  @doc "Classify satellite health according to its constellation's almanac health definition."
  @spec health_status(AlmanacRecord.t()) :: {:ok, health_status()} | {:error, AlmanacError.t()}
  def health_status(rec) do
    with {:ok, encoded} <- encode_record(rec) do
      case NIF.gnss_almanac_record_health_status(encoded) do
        {:ok, status} -> {:ok, status}
        {:error, details} -> {:error, struct!(AlmanacError, details)}
      end
    end
  end

  @doc "Return the time of applicability as a scale-tagged instant."
  @spec toa_instant(AlmanacRecord.t()) :: {:ok, instant()} | {:error, AlmanacError.t()}
  def toa_instant(rec) do
    with {:ok, encoded} <- encode_record(rec) do
      case NIF.gnss_almanac_record_toa_instant(encoded) do
        {:ok, inst} -> {:ok, inst}
        {:error, details} -> {:error, struct!(AlmanacError, details)}
      end
    end
  end

  @doc "Evaluate ECEF satellite position and clock bias at `epoch` (RTKLIB `alm2pos`)."
  @spec satellite_state_at(AlmanacRecord.t(), instant()) ::
          {:ok, AlmanacState.t()} | {:error, AlmanacError.t()}
  def satellite_state_at(rec, epoch) do
    with {:ok, encoded} <- encode_record(rec),
         {:ok, epoch_term} <- encode_instant(epoch) do
      case NIF.gnss_almanac_record_satellite_state_at(encoded, epoch_term) do
        {:ok, %{position_ecef_m: {x, y, z}, clock_bias_s: cb, tk_s: tk}} ->
          {:ok,
           %AlmanacState{
             position_ecef_m: %ItrfPositionM{x_m: x, y_m: y, z_m: z},
             clock_bias_s: cb,
             tk_s: tk
           }}

        {:error, details} ->
          {:error, struct!(AlmanacError, details)}
      end
    end
  end

  @doc "Evaluate ECEF satellite position at `epoch`."
  @spec position_ecef_at(AlmanacRecord.t(), instant()) ::
          {:ok, ItrfPositionM.t()} | {:error, AlmanacError.t()}
  def position_ecef_at(rec, epoch) do
    with {:ok, %AlmanacState{position_ecef_m: pos}} <- satellite_state_at(rec, epoch) do
      {:ok, pos}
    end
  end

  # --- encoding & decoding helpers ----------------------------------------

  defp decode_almanac({:ok, %{format: format, title: title, records: records}}) do
    {:ok,
     %__MODULE__{
       format: format,
       title: title,
       records: Enum.map(records, &struct!(AlmanacRecord, &1))
     }}
  end

  defp decode_almanac({:error, details}), do: {:error, struct!(AlmanacError, details)}

  defp encode_almanac(almanac) do
    with {:ok, %__MODULE__{format: format, title: title, records: records}} <-
           Terms.struct_of(almanac, __MODULE__, fn _ -> orbit_error("almanac", "expected Sidereon.GNSS.Almanac") end),
         {:ok, fmt} <- Terms.member(format, [:sem, :yuma], fn _ -> orbit_error("format", "must be :sem or :yuma") end),
         {:ok, title_val} <- validate_optional_binary(title, "title"),
         {:ok, list} <- Terms.list(records, fn _ -> orbit_error("records", "must be a list") end),
         {:ok, encoded_records} <- encode_records(list) do
      {:ok, %{format: fmt, title: title_val, records: encoded_records}}
    end
  end

  defp encode_records(records) do
    records
    |> Enum.reduce_while({:ok, []}, fn rec, {:ok, acc} ->
      case encode_record(rec) do
        {:ok, encoded} -> {:cont, {:ok, [encoded | acc]}}
        {:error, _} = err -> {:halt, err}
      end
    end)
    |> case do
      {:ok, list} -> {:ok, Enum.reverse(list)}
      err -> err
    end
  end

  defp encode_record(rec) do
    with {:ok, %AlmanacRecord{} = r} <-
           Terms.struct_of(rec, AlmanacRecord, fn _ -> orbit_error("record", "expected AlmanacRecord") end),
         {:ok, sat} <- Terms.binary(r.satellite, fn _ -> orbit_error("satellite", "must be a binary") end),
         {:ok, prn} <- Numbers.integer(r.prn, :u16, on_error: fn _ -> orbit_error("prn", "must fit in u16") end),
         {:ok, svn} <-
           Numbers.optional_integer(r.svn, :u16, on_error: fn _ -> orbit_error("svn", "must fit in u16") end),
         {:ok, ura} <-
           Numbers.optional_integer(r.ura, :u8, on_error: fn _ -> orbit_error("ura", "must fit in u8") end),
         {:ok, health} <-
           Numbers.integer(r.health, :u8, on_error: fn _ -> orbit_error("health", "must fit in u8") end),
         {:ok, cfg} <-
           Numbers.optional_integer(r.satellite_config, :u8,
             on_error: fn _ -> orbit_error("satellite_config", "must fit in u8") end
           ),
         {:ok, week} <- Numbers.integer(r.week, :u32, on_error: fn _ -> orbit_error("week", "must fit in u32") end),
         {:ok, raw_week} <-
           Numbers.integer(r.raw_week, :u32, on_error: fn _ -> orbit_error("raw_week", "must fit in u32") end),
         {:ok, toa_s} <- encode_orbit_num(r.toa_s, "toa_s"),
         {:ok, ecc} <- encode_orbit_num(r.eccentricity, "eccentricity"),
         {:ok, inc} <- encode_orbit_num(r.inclination_rad, "inclination_rad"),
         {:ok, odot} <- encode_orbit_num(r.omega_dot_rad_s, "omega_dot_rad_s"),
         {:ok, sqrta} <- encode_orbit_num(r.sqrt_a_m_sqrt, "sqrt_a_m_sqrt"),
         {:ok, omega0} <- encode_orbit_num(r.omega0_rad, "omega0_rad"),
         {:ok, argp} <- encode_orbit_num(r.argument_of_perigee_rad, "argument_of_perigee_rad"),
         {:ok, m0} <- encode_orbit_num(r.mean_anomaly_rad, "mean_anomaly_rad"),
         {:ok, af0} <- encode_orbit_num(r.af0_s, "af0_s"),
         {:ok, af1} <- encode_orbit_num(r.af1_s_s, "af1_s_s") do
      {:ok,
       %{
         satellite: sat,
         prn: prn,
         svn: svn,
         ura: ura,
         health: health,
         satellite_config: cfg,
         week: week,
         raw_week: raw_week,
         toa_s: toa_s,
         eccentricity: ecc,
         inclination_rad: inc,
         omega_dot_rad_s: odot,
         sqrt_a_m_sqrt: sqrta,
         omega0_rad: omega0,
         argument_of_perigee_rad: argp,
         mean_anomaly_rad: m0,
         af0_s: af0,
         af1_s_s: af1
       }}
    end
  end

  defp encode_orbit_num(value, field) do
    Numbers.float_or_non_finite_atom(value, on_error: fn _ -> orbit_error(field, "must be a number") end)
  end

  defp validate_optional_binary(nil, _field), do: {:ok, nil}
  defp validate_optional_binary(val, field), do: Terms.binary(val, fn _ -> orbit_error(field, "must be a binary") end)

  defp encode_parse_options(opts) do
    with {:ok, validated} <-
           Options.validate(opts,
             struct: AlmanacParseOptions,
             allowed: @allowed_parse_opt_keys,
             unsupported: @allowed_write_opt_keys,
             on_error: &option_error(&1, "AlmanacParseOptions")
           ) do
      s =
        case validated do
          %AlmanacParseOptions{} = struct_val -> struct_val
          kw -> struct(AlmanacParseOptions, kw)
        end
        |> CoreDefaults.fill(:almanac)

      with {:ok, sys} <-
             Terms.code_label(s.default_system, fn _ -> orbit_error("default_system", "invalid constellation") end),
           {:ok, auto} <-
             Terms.boolean(s.auto_detect_qzss_prns, fn _ ->
               orbit_error("auto_detect_qzss_prns", "must be a boolean")
             end),
           {:ok, mod} <-
             Numbers.integer(s.rollover_modulus, :u32,
               on_error: fn _ -> orbit_error("rollover_modulus", "must fit in u32") end
             ) do
        {:ok,
         %{
           default_system: sys,
           auto_detect_qzss_prns: auto,
           rollover_modulus: mod
         }}
      end
    end
  end

  defp encode_write_options(opts) do
    with {:ok, validated} <-
           Options.validate(opts,
             struct: AlmanacWriteOptions,
             allowed: @allowed_write_opt_keys,
             unsupported: @allowed_parse_opt_keys,
             on_error: &option_error(&1, "AlmanacWriteOptions")
           ) do
      s =
        case validated do
          %AlmanacWriteOptions{} = struct_val -> struct_val
          kw -> struct(AlmanacWriteOptions, kw)
        end

      with {:ok, mod} <-
             Terms.boolean(s.week_modulo_1024, fn _ -> orbit_error("week_modulo_1024", "must be a boolean") end) do
        {:ok, %{week_modulo_1024: mod}}
      end
    end
  end

  defp option_error({:unsupported, key}, name), do: orbit_error("options", "unsupported #{name} option #{inspect(key)}")

  defp option_error({:unknown, key}, name), do: orbit_error("options", "unknown #{name} option #{inspect(key)}")

  defp option_error({:wrong_struct, mod}, name),
    do: orbit_error("options", "expected #{name} or keyword list, got #{inspect(mod)}")

  defp option_error(_other, name), do: orbit_error("options", "expected #{name} or keyword list")

  defp orbit_error(field, reason) do
    %AlmanacError{
      kind: :invalid_orbit,
      detail: %{field: field, reason: reason},
      message: "invalid almanac orbit parameter #{field}: #{reason}"
    }
  end

  defp ref_time_error(reason) do
    %AlmanacError{
      kind: :invalid_reference_time,
      detail: %{reason: reason},
      message: "invalid reference time: #{reason}"
    }
  end

  defp invalid_utf8_error do
    %AlmanacError{
      kind: :invalid_utf8,
      detail: %{},
      message: "invalid UTF-8: expected binary"
    }
  end

  @doc false
  def encode_instant(instant) do
    Terms.gnss_instant(instant, fn _ -> ref_time_error("unsupported instant representation") end)
  end
end

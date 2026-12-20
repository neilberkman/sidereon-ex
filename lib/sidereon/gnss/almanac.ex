defmodule Sidereon.GNSS.Almanac do
  @moduledoc """
  Sans-I/O SEM (`.al3`) and YUMA (`.alm`) GNSS almanac parsing, writing,
  programmatic construction, 1024-week rollover resolution, health decoding,
  and RTKLIB `alm2pos` position and clock evaluation (`sidereon::gnss_almanac`).
  """

  alias Sidereon.Frame.ItrfPositionM
  alias Sidereon.NIF
  alias Sidereon.UtcDateTime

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
    @moduledoc "Constellation and rollover options for SEM and YUMA parsing."

    defstruct default_system: "G",
              auto_detect_qzss_prns: true,
              rollover_modulus: 1024

    @type t :: %__MODULE__{
            default_system: String.t() | atom(),
            auto_detect_qzss_prns: boolean(),
            rollover_modulus: non_neg_integer()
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
    def health_status(%__MODULE__{} = rec), do: Almanac.health_status(rec)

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
    def toa_instant(%__MODULE__{} = rec), do: Almanac.toa_instant(rec)

    @doc "Evaluate ECEF satellite position and clock bias at `epoch` (RTKLIB `alm2pos`)."
    @spec satellite_state_at(t(), Almanac.instant()) ::
            {:ok, Almanac.AlmanacState.t()} | {:error, Almanac.AlmanacError.t()}
    def satellite_state_at(%__MODULE__{} = rec, epoch), do: Almanac.satellite_state_at(rec, epoch)

    @doc "Evaluate ECEF satellite position at `epoch`."
    @spec position_ecef_at(t(), Almanac.instant()) ::
            {:ok, ItrfPositionM.t()} | {:error, Almanac.AlmanacError.t()}
    def position_ecef_at(%__MODULE__{} = rec, epoch), do: Almanac.position_ecef_at(rec, epoch)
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
  def resolve_week_rollover(raw_week, reference_week, modulus \\ 1024)
      when is_integer(raw_week) and raw_week >= 0 and is_integer(reference_week) and reference_week >= 0 and
             is_integer(modulus) and modulus >= 0 do
    NIF.gnss_almanac_resolve_week_rollover(raw_week, reference_week, modulus)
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
  def record_new(satellite, week, toa_s) when is_binary(satellite) and is_integer(week) and week >= 0 do
    case NIF.gnss_almanac_record_new(satellite, week, toa_s) do
      {:ok, raw} -> {:ok, struct!(AlmanacRecord, raw)}
      {:error, details} -> {:error, struct!(AlmanacError, details)}
    end
  end

  @doc "Parse a SEM (`.al3`) almanac from text or bytes using a reference instant."
  @spec parse_sem(binary(), instant(), AlmanacParseOptions.t() | keyword()) ::
          {:ok, t()} | {:error, AlmanacError.t()}
  def parse_sem(bytes, reference, opts \\ %AlmanacParseOptions{}) when is_binary(bytes) do
    with {:ok, ref_term} <- encode_instant(reference),
         {:ok, opts_term} <- encode_parse_options(opts) do
      NIF.gnss_almanac_parse_sem(bytes, ref_term, opts_term)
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
  def parse_sem_with_reference_week(bytes, reference_week, opts \\ %AlmanacParseOptions{})
      when is_binary(bytes) and is_integer(reference_week) and reference_week >= 0 do
    with {:ok, opts_term} <- encode_parse_options(opts) do
      NIF.gnss_almanac_parse_sem_with_reference_week(bytes, reference_week, opts_term)
      |> decode_almanac()
    end
  end

  @doc "Parse a YUMA (`.alm`) almanac from text or bytes using a reference instant."
  @spec parse_yuma(binary(), instant(), AlmanacParseOptions.t() | keyword()) ::
          {:ok, t()} | {:error, AlmanacError.t()}
  def parse_yuma(bytes, reference, opts \\ %AlmanacParseOptions{}) when is_binary(bytes) do
    with {:ok, ref_term} <- encode_instant(reference),
         {:ok, opts_term} <- encode_parse_options(opts) do
      NIF.gnss_almanac_parse_yuma(bytes, ref_term, opts_term)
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
  def parse_yuma_with_reference_week(bytes, reference_week, opts \\ %AlmanacParseOptions{})
      when is_binary(bytes) and is_integer(reference_week) and reference_week >= 0 do
    with {:ok, opts_term} <- encode_parse_options(opts) do
      NIF.gnss_almanac_parse_yuma_with_reference_week(bytes, reference_week, opts_term)
      |> decode_almanac()
    end
  end

  @doc "Serialize an almanac in YUMA (`.alm`) format."
  @spec to_yuma(t(), AlmanacWriteOptions.t() | keyword()) ::
          {:ok, String.t()} | {:error, AlmanacError.t()}
  def to_yuma(%__MODULE__{} = almanac, opts \\ %AlmanacWriteOptions{}) do
    with {:ok, opts_term} <- encode_write_options(opts) do
      case NIF.gnss_almanac_to_yuma(encode_almanac(almanac), opts_term) do
        {:ok, text} -> {:ok, text}
        {:error, details} -> {:error, struct!(AlmanacError, details)}
      end
    end
  end

  @doc "Serialize an almanac in SEM (`.al3`) format."
  @spec to_sem(t(), String.t(), AlmanacWriteOptions.t() | keyword()) ::
          {:ok, String.t()} | {:error, AlmanacError.t()}
  def to_sem(%__MODULE__{} = almanac, title, opts \\ %AlmanacWriteOptions{}) when is_binary(title) do
    with {:ok, opts_term} <- encode_write_options(opts) do
      case NIF.gnss_almanac_to_sem(encode_almanac(almanac), title, opts_term) do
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
  def health_status(%AlmanacRecord{} = rec) do
    case NIF.gnss_almanac_record_health_status(encode_record(rec)) do
      {:ok, status} -> {:ok, status}
      {:error, details} -> {:error, struct!(AlmanacError, details)}
    end
  end

  @doc "Return the time of applicability as a scale-tagged instant."
  @spec toa_instant(AlmanacRecord.t()) :: {:ok, instant()} | {:error, AlmanacError.t()}
  def toa_instant(%AlmanacRecord{} = rec) do
    case NIF.gnss_almanac_record_toa_instant(encode_record(rec)) do
      {:ok, inst} -> {:ok, inst}
      {:error, details} -> {:error, struct!(AlmanacError, details)}
    end
  end

  @doc "Evaluate ECEF satellite position and clock bias at `epoch` (RTKLIB `alm2pos`)."
  @spec satellite_state_at(AlmanacRecord.t(), instant()) ::
          {:ok, AlmanacState.t()} | {:error, AlmanacError.t()}
  def satellite_state_at(%AlmanacRecord{} = rec, epoch) do
    with {:ok, epoch_term} <- encode_instant(epoch) do
      case NIF.gnss_almanac_record_satellite_state_at(encode_record(rec), epoch_term) do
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
  def position_ecef_at(%AlmanacRecord{} = rec, epoch) do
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

  defp encode_almanac(%__MODULE__{format: format, title: title, records: records}) do
    %{
      format: format,
      title: title,
      records: Enum.map(records, &encode_record/1)
    }
  end

  defp encode_record(%AlmanacRecord{} = rec) do
    Map.from_struct(rec)
  end

  @max_u32 4_294_967_295

  defp encode_parse_options(%AlmanacParseOptions{} = opts) do
    if is_boolean(opts.auto_detect_qzss_prns) and is_integer(opts.rollover_modulus) and
         opts.rollover_modulus >= 0 and opts.rollover_modulus <= @max_u32 and
         (is_atom(opts.default_system) or is_binary(opts.default_system)) do
      {:ok,
       %{
         default_system: normalize_system(opts.default_system),
         auto_detect_qzss_prns: opts.auto_detect_qzss_prns,
         rollover_modulus: opts.rollover_modulus
       }}
    else
      {:error,
       %AlmanacError{
         kind: :invalid_orbit,
         detail: %{field: "options", reason: "invalid parse option value"},
         message: "invalid almanac orbit parameter options: invalid parse option value"
       }}
    end
  end

  defp encode_parse_options(opts) when is_list(opts) do
    if Keyword.keyword?(opts) do
      case Enum.find(Keyword.keys(opts), &(&1 not in @allowed_parse_opt_keys)) do
        nil ->
          encode_parse_options(struct(AlmanacParseOptions, opts))

        unknown ->
          {:error,
           %AlmanacError{
             kind: :invalid_orbit,
             detail: %{field: "options", reason: "unknown option #{inspect(unknown)}"},
             message: "invalid almanac orbit parameter options: unknown option #{inspect(unknown)}"
           }}
      end
    else
      {:error,
       %AlmanacError{
         kind: :invalid_orbit,
         detail: %{field: "options", reason: "expected AlmanacParseOptions or keyword list"},
         message: "invalid almanac orbit parameter options: expected AlmanacParseOptions or keyword list"
       }}
    end
  end

  defp encode_parse_options(_other) do
    {:error,
     %AlmanacError{
       kind: :invalid_orbit,
       detail: %{field: "options", reason: "expected AlmanacParseOptions or keyword list"},
       message: "invalid almanac orbit parameter options: expected AlmanacParseOptions or keyword list"
     }}
  end

  defp encode_write_options(%AlmanacWriteOptions{week_modulo_1024: mod}) when is_boolean(mod) do
    {:ok, %{week_modulo_1024: mod}}
  end

  defp encode_write_options(%AlmanacWriteOptions{}) do
    {:error,
     %AlmanacError{
       kind: :invalid_orbit,
       detail: %{field: "options", reason: "week_modulo_1024 must be a boolean"},
       message: "invalid almanac orbit parameter options: week_modulo_1024 must be a boolean"
     }}
  end

  defp encode_write_options(opts) when is_list(opts) do
    if Keyword.keyword?(opts) do
      case Enum.find(Keyword.keys(opts), &(&1 not in @allowed_write_opt_keys)) do
        nil ->
          encode_write_options(struct(AlmanacWriteOptions, opts))

        unknown ->
          {:error,
           %AlmanacError{
             kind: :invalid_orbit,
             detail: %{field: "options", reason: "unknown option #{inspect(unknown)}"},
             message: "invalid almanac orbit parameter options: unknown option #{inspect(unknown)}"
           }}
      end
    else
      {:error,
       %AlmanacError{
         kind: :invalid_orbit,
         detail: %{field: "options", reason: "expected AlmanacWriteOptions or keyword list"},
         message: "invalid almanac orbit parameter options: expected AlmanacWriteOptions or keyword list"
       }}
    end
  end

  defp encode_write_options(_other) do
    {:error,
     %AlmanacError{
       kind: :invalid_orbit,
       detail: %{field: "options", reason: "expected AlmanacWriteOptions or keyword list"},
       message: "invalid almanac orbit parameter options: expected AlmanacWriteOptions or keyword list"
     }}
  end

  defp normalize_system(sys) when is_atom(sys), do: Atom.to_string(sys)
  defp normalize_system(sys) when is_binary(sys), do: sys

  @doc false
  def encode_instant({:julian_date, scale, jd_whole, fraction}),
    do: {:ok, {:julian_date, normalize_scale(scale), jd_whole, fraction}}

  def encode_instant({:nanos, scale, nanos}) when is_integer(nanos), do: {:ok, {:nanos, normalize_scale(scale), nanos}}

  def encode_instant({:utc_civil, y, m, d, h, min, s})
      when is_integer(y) and is_integer(m) and is_integer(d) and is_integer(h) and is_integer(min),
      do: {:ok, {:utc_civil, y, m, d, h, min, s}}

  def encode_instant(%DateTime{} = dt) do
    {{y, m, d}, {h, min, s, us}} = UtcDateTime.to_nif_tuple(dt)
    {:ok, {:utc_civil, y, m, d, h, min, s + us / 1_000_000.0}}
  end

  def encode_instant(%NaiveDateTime{} = dt) do
    {{y, m, d}, {h, min, s, us}} = UtcDateTime.to_nif_tuple(dt)
    {:ok, {:utc_civil, y, m, d, h, min, s + us / 1_000_000.0}}
  end

  def encode_instant({{y, m, d}, {h, min, s, us}})
      when is_integer(y) and is_integer(m) and is_integer(d) and is_integer(h) and is_integer(min) and
             is_integer(s) and is_integer(us),
      do: {:ok, {:utc_civil, y, m, d, h, min, s + us / 1_000_000.0}}

  def encode_instant({{y, m, d}, {h, min, s}})
      when is_integer(y) and is_integer(m) and is_integer(d) and is_integer(h) and is_integer(min),
      do: {:ok, {:utc_civil, y, m, d, h, min, s}}

  def encode_instant(_other) do
    {:error,
     %AlmanacError{
       kind: :invalid_reference_time,
       detail: %{reason: "unsupported instant representation"},
       message: "invalid reference time: unsupported instant representation"
     }}
  end

  defp normalize_scale(scale) when is_atom(scale), do: scale |> Atom.to_string() |> String.upcase()
  defp normalize_scale(scale) when is_binary(scale), do: scale
end

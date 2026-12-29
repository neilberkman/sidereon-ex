defmodule Sidereon.GNSS.NMEA do
  @moduledoc """
  NMEA 0183 parsing, epoch accumulation, and GGA writing.
  """

  use Sidereon.Validation.OptionKeys

  alias Sidereon.GNSS.NMEA
  alias Sidereon.NIF
  alias Sidereon.NifCall
  alias Sidereon.Validation.{Numbers, Options, Terms}

  @type record_ref :: %{
          line: non_neg_integer() | nil,
          record_index: non_neg_integer() | nil,
          satellite: String.t() | nil
        }
  @typedoc "Stable string kind: missing, non_finite, not_positive, negative, out_of_range, float_parse, int_parse, invalid_civil_date, or invalid_civil_time."
  @type field_error_kind :: String.t()
  @type field_error :: %{
          kind: field_error_kind(),
          field: String.t(),
          min: number() | nil,
          max: number() | nil,
          upper_inclusive: boolean() | nil,
          value: String.t() | nil,
          year: integer() | nil,
          month: integer() | nil,
          day: integer() | nil,
          hour: integer() | nil,
          minute: integer() | nil,
          second: number() | nil
        }
  @typedoc "Stable string kind: unrepresentable_satellite, unsupported_record_type, malformed_field, out_of_range_epoch, truncated, unsupported_unit, unknown_block, or inconsistent_record."
  @type skip_reason_kind :: String.t()
  @type skip_diagnostic :: %{
          at: record_ref(),
          reason: String.t(),
          detail: String.t() | nil,
          reason_kind: skip_reason_kind(),
          record_type: String.t() | nil,
          unit: String.t() | nil,
          block: String.t() | nil,
          inconsistent_reason: String.t() | nil,
          cause: field_error() | nil
        }
  @typedoc "Stable warning string: checksum, clamped, degraded, mismatch, overlap, or missing_metadata."
  @type warning_kind :: String.t()
  @type warning_diagnostic :: %{at: record_ref(), kind: warning_kind()}
  @type diagnostics :: %{skips: [skip_diagnostic()], warnings: [warning_diagnostic()]}

  @typedoc "GNS per-constellation mode indicator."
  @type gns_mode ::
          :no_fix
          | :autonomous
          | :differential
          | :precise
          | :rtk_fixed
          | :rtk_float
          | :estimated
          | :manual
          | :simulator
          | {:other, String.t()}

  @typedoc "THS true-heading mode indicator."
  @type ths_mode ::
          :autonomous
          | :estimated
          | :manual
          | :simulator
          | :invalid
          | {:other, String.t()}

  @typedoc "Observed or requested wire checksum state."
  @type checksum_state :: {:valid, non_neg_integer()} | {:missing, non_neg_integer()}

  defmodule ParseOptions do
    @moduledoc """
    Options for `Sidereon.GNSS.NMEA.parse_message/2` and `parse_messages/2`.
    """
    defstruct allow_proprietary: true, require_checksum: false

    @type t :: %__MODULE__{
            allow_proprietary: boolean(),
            require_checksum: boolean()
          }
  end

  defmodule Gns do
    @moduledoc """
    Multi-constellation GNSS fix data (`GNS`) with variable-length mode indicator.
    """
    defstruct [
      :time,
      :latitude,
      :longitude,
      :satellites_used,
      :hdop,
      :altitude_msl_m,
      :geoid_separation_m,
      :differential_age_s,
      :differential_station_id,
      :navigational_status,
      mode_indicator: []
    ]

    @type t :: %__MODULE__{
            time: map() | nil,
            latitude: map() | nil,
            longitude: map() | nil,
            mode_indicator: [NMEA.gns_mode()],
            satellites_used: non_neg_integer() | nil,
            hdop: float() | nil,
            altitude_msl_m: float() | nil,
            geoid_separation_m: float() | nil,
            differential_age_s: float() | nil,
            differential_station_id: non_neg_integer() | nil,
            navigational_status: String.t() | nil
          }

    @doc """
    Return the NMEA 0183 v4.11 mode indicator for `system`, or `nil` when absent
    or unsupported (`:sbas`).
    """
    @spec mode_for_system(t(), atom() | String.t()) :: NMEA.gns_mode() | nil
    def mode_for_system(%__MODULE__{mode_indicator: modes}, system) do
      case system_index(system) do
        nil -> nil
        index -> Enum.at(modes, index)
      end
    end

    defp system_index(:gps), do: 0
    defp system_index("G"), do: 0
    defp system_index(:glonass), do: 1
    defp system_index("R"), do: 1
    defp system_index(:galileo), do: 2
    defp system_index("E"), do: 2
    defp system_index(:beidou), do: 3
    defp system_index("C"), do: 3
    defp system_index(:qzss), do: 4
    defp system_index("J"), do: 4
    defp system_index(:navic), do: 5
    defp system_index("I"), do: 5
    defp system_index(_), do: nil
  end

  defmodule Hdt do
    @moduledoc "True heading (`HDT`) in degrees."
    defstruct [:heading_true_deg]

    @type t :: %__MODULE__{heading_true_deg: float() | nil}
  end

  defmodule Ths do
    @moduledoc "True heading and status (`THS`)."
    defstruct [:heading_true_deg, :mode]

    @type t :: %__MODULE__{heading_true_deg: float() | nil, mode: NMEA.ths_mode() | nil}
  end

  defmodule Rot do
    @moduledoc "Rate of turn (`ROT`) in degrees per minute and validity status."
    defstruct [:rate_of_turn_deg_min, :status]

    @type t :: %__MODULE__{rate_of_turn_deg_min: float() | nil, status: String.t() | nil}
  end

  defmodule ProprietarySentence do
    @moduledoc """
    Proprietary `$P...` NMEA sentence passed through with talker, fields, and
    checksum state preserved.
    """
    @enforce_keys [:talker, :fields, :checksum]
    defstruct [:talker, :fields, :checksum, :manufacturer_id, :sentence_code]

    @type t :: %__MODULE__{
            talker: String.t(),
            fields: [String.t()],
            checksum: NMEA.checksum_state(),
            manufacturer_id: String.t() | nil,
            sentence_code: String.t()
          }

    @doc "Return the three-character manufacturer code after the leading `P`, or `nil`."
    @spec manufacturer_id(t()) :: String.t() | nil
    def manufacturer_id(%__MODULE__{talker: talker}) do
      if byte_size(talker) >= 4 and ascii?(talker), do: binary_part(talker, 1, 3)
    end

    @doc "Return the sentence suffix after the three-character manufacturer code."
    @spec sentence_code(t()) :: String.t()
    def sentence_code(%__MODULE__{talker: talker}) do
      if byte_size(talker) >= 4 and ascii?(talker),
        do: binary_part(talker, 4, byte_size(talker) - 4),
        else: ""
    end

    defp ascii?(bin), do: Enum.all?(:binary.bin_to_list(bin), &(&1 < 128))
  end

  defmodule Sentence do
    @moduledoc """
    One decoded NMEA sentence.
    """
    @enforce_keys [:talker, :kind, :body, :diagnostics]
    defstruct [:talker, :system, :kind, :body, :diagnostics]

    @type t :: %__MODULE__{
            talker: String.t(),
            system: String.t() | nil,
            kind: atom(),
            body: map(),
            diagnostics: NMEA.diagnostics()
          }
  end

  defmodule Message do
    @moduledoc """
    One decoded extended NMEA message from `parse_message/2` or `parse_messages/2`,
    including `GNS`, `HDT`, `THS`, `ROT`, proprietary `$P` passthrough sentences,
    and observed wire checksum state.
    """
    @enforce_keys [:checksum, :kind, :body, :diagnostics]
    defstruct [:talker, :system, :checksum, :kind, :body, :diagnostics]

    @type t :: %__MODULE__{
            talker: String.t() | nil,
            system: String.t() | nil,
            checksum: NMEA.checksum_state(),
            kind: atom(),
            body: map() | NMEA.Gns.t() | NMEA.Hdt.t() | NMEA.Ths.t() | NMEA.Rot.t() | NMEA.ProprietarySentence.t(),
            diagnostics: NMEA.diagnostics()
          }

    @doc """
    Convert one of the eight core sentence kinds into a `Sidereon.GNSS.NMEA.Sentence`,
    returning `nil` for `GNS`, `HDT`, `THS`, `ROT`, and proprietary messages.
    """
    @spec into_sentence(t()) :: NMEA.Sentence.t() | nil
    def into_sentence(%__MODULE__{talker: talker, system: system, kind: kind, body: body, diagnostics: diagnostics})
        when is_binary(talker) and kind in [:gga, :rmc, :gsa, :gsv, :gst, :vtg, :gll, :zda] do
      %NMEA.Sentence{
        talker: talker,
        system: system,
        kind: kind,
        body: body,
        diagnostics: diagnostics
      }
    end

    def into_sentence(%__MODULE__{}), do: nil
  end

  defmodule Snapshot do
    @moduledoc """
    One accumulated NMEA epoch snapshot.
    """
    defstruct [
      :time_of_day,
      :date,
      :gga,
      :rmc,
      :gll,
      :gst,
      :vtg,
      :zda,
      :gsa,
      :gsv,
      :sentence_count,
      :diagnostics,
      :position_geodetic,
      :pdop,
      :hdop,
      :vdop,
      :used_satellites,
      :satellites_in_view
    ]

    @type t :: %__MODULE__{}
  end

  defmodule Accumulator do
    @moduledoc """
    Resource-backed incremental NMEA accumulator.
    """
    @enforce_keys [:handle]
    defstruct [:handle]

    @type t :: %__MODULE__{handle: reference()}
  end

  @doc """
  Parse one NMEA sentence.
  """
  @spec parse_sentence(String.t()) ::
          {:ok, %{sentence: Sentence.t(), diagnostics: diagnostics()}} | {:error, term()}
  def parse_sentence(line) when is_binary(line) do
    with {:ok, result} <- NIF.nmea_parse_sentence(line) do
      {:ok, %{sentence: decode_sentence(result.sentence, result.diagnostics), diagnostics: result.diagnostics}}
    end
  rescue
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, :nmea_parse_sentence)
  end

  @doc """
  Forgiving parse of a text buffer into supported NMEA sentences.
  """
  @spec parse(String.t()) ::
          {:ok, %{sentences: [Sentence.t()], diagnostics: diagnostics()}} | {:error, term()}
  def parse(text) when is_binary(text) do
    with {:ok, result} <- NIF.nmea_parse(text) do
      {:ok, %{sentences: decode_sentences(result.sentences), diagnostics: result.diagnostics}}
    end
  rescue
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, :nmea_parse)
  end

  @doc """
  Parse a text buffer and group decoded sentences into epochs.
  """
  @spec group_epochs(String.t()) ::
          {:ok, %{sentences: [Sentence.t()], epochs: [Snapshot.t()], diagnostics: diagnostics()}}
          | {:error, term()}
  def group_epochs(text) when is_binary(text) do
    with {:ok, result} <- NIF.nmea_group_epochs(text) do
      {:ok,
       %{
         sentences: decode_sentences(result.sentences),
         epochs: Enum.map(result.epochs, &decode_snapshot/1),
         diagnostics: result.diagnostics
       }}
    end
  rescue
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, :nmea_group_epochs)
  end

  @doc """
  Create an incremental accumulator for chunked NMEA streams.

  Options:

    * `:date` - the date of the first sentence, for sentences that state a time alone
    * `:max_sentences_per_epoch` - the number of sentences after which an epoch ends. A
      number from 1 to 15 counts as 16, and 0, the default, stands for the limit of the
      engine. A negative number or another term returns
      `{:error, {:invalid_option, :max_sentences_per_epoch}}`
  """
  @spec accumulator(keyword()) :: {:ok, Accumulator.t()} | {:error, term()}
  @option_keys [:date, :max_sentences_per_epoch]
  def accumulator(opts \\ []) do
    date = accumulator_date(Keyword.get(opts, :date))
    limit = Keyword.get(opts, :max_sentences_per_epoch, 0)

    with {:ok, limit} <- Numbers.integer(limit, :u64, on_error: fn _ -> {:invalid_option, :max_sentences_per_epoch} end),
         {:ok, handle} <- NIF.nmea_accumulator_new(date, limit),
         do: {:ok, %Accumulator{handle: handle}}
  rescue
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, :nmea_accumulator_new)
  end

  @doc """
  Push bytes into an accumulator.
  """
  @spec push(Accumulator.t(), binary()) ::
          {:ok, %{sentences: [Sentence.t()], snapshots: [Snapshot.t()], diagnostics: diagnostics()}}
          | {:error, term()}
  def push(%Accumulator{handle: handle}, bytes) when is_binary(bytes) do
    case NIF.nmea_accumulator_push(handle, bytes) do
      {:ok, output} ->
        {:ok,
         %{
           sentences: decode_sentences(output.sentences),
           snapshots: Enum.map(output.snapshots, &decode_snapshot/1),
           diagnostics: output.diagnostics
         }}

      {:error, _reason} = err ->
        err
    end
  rescue
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, :nmea_accumulator_push)
  end

  @doc """
  Finish an accumulator and return the trailing epoch, if any.
  """
  @spec finish(Accumulator.t()) :: {:ok, Snapshot.t() | nil} | {:error, term()}
  def finish(%Accumulator{handle: handle}) do
    case NIF.nmea_accumulator_finish(handle) do
      {:ok, nil} -> {:ok, nil}
      {:ok, snapshot} -> {:ok, decode_snapshot(snapshot)}
      {:error, _reason} = err -> err
    end
  rescue
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, :nmea_accumulator_finish)
  end

  @doc """
  Finish buffered input and return all final sentences, snapshots, and parser
  diagnostics. Use this additive API when the final unterminated line may
  contain results that the legacy `finish/1` snapshot return cannot represent.
  """
  @spec finish_with_output(Accumulator.t()) ::
          {:ok, %{sentences: [Sentence.t()], snapshots: [Snapshot.t()], diagnostics: diagnostics()}}
          | {:error, term()}
  def finish_with_output(%Accumulator{handle: handle}) do
    case NIF.nmea_accumulator_finish_with_output(handle) do
      {:ok, output} ->
        {:ok,
         %{
           sentences: decode_sentences(output.sentences),
           snapshots: Enum.map(output.snapshots, &decode_snapshot/1),
           diagnostics: output.diagnostics
         }}

      {:error, _reason} = err ->
        err
    end
  rescue
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, :nmea_accumulator_finish_with_output)
  end

  @doc """
  Number of retained partial-line bytes in an accumulator.
  """
  @spec retained_len(Accumulator.t()) :: non_neg_integer()
  def retained_len(%Accumulator{handle: handle}) do
    NIF.nmea_accumulator_retained_len(handle)
  end

  @doc """
  Write a GGA sentence from validated GGA fields.
  """
  @spec write_gga(keyword() | map()) :: {:ok, String.t()} | {:error, term()}
  def write_gga(fields) when is_list(fields) or is_map(fields) do
    case NIF.nmea_write_gga(gga_term(fields)) do
      {:ok, sentence} -> {:ok, sentence}
      {:error, _reason} = err -> err
    end
  rescue
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, :nmea_write_gga)
  end

  @doc """
  Parse one NMEA line into an extended `Message`, decoding `GNS`, `HDT`, `THS`,
  `ROT`, the eight core sentence types, and proprietary `$P` passthrough sentences.

  ## Options

    * `:allow_proprietary` - pass through `$P...` sentences (default `true`)
    * `:require_checksum` - reject sentences missing `*HH` (default `false`)
  """
  @spec parse_message(String.t(), ParseOptions.t() | keyword()) ::
          {:ok, %{message: Message.t(), diagnostics: diagnostics()}} | {:error, term()}
  def parse_message(line, opts \\ %ParseOptions{}) do
    with {:ok, text} <- Terms.binary(line, fn _ -> "expected binary NMEA line" end),
         {:ok, {allow_proprietary, require_checksum}} <- parse_options(opts),
         {:ok, result} <- NIF.nmea_parse_message_with_options(text, allow_proprietary, require_checksum) do
      {:ok, %{message: decode_message(result.message, result.diagnostics), diagnostics: result.diagnostics}}
    end
  rescue
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, :nmea_parse_message_with_options)
  end

  @doc """
  Parse a multi-line NMEA stream into extended `Message` records and line-numbered
  diagnostics. Accepts `%ParseOptions{}` or keyword options (`:allow_proprietary`,
  `:require_checksum`).
  """
  @spec parse_messages(binary(), ParseOptions.t() | keyword()) ::
          {:ok, %{messages: [Message.t()], diagnostics: diagnostics()}} | {:error, term()}
  def parse_messages(bytes, opts \\ %ParseOptions{}) do
    with {:ok, bin} <- Terms.binary(bytes, fn _ -> "expected binary NMEA buffer" end),
         {:ok, {allow_proprietary, require_checksum}} <- parse_options(opts),
         {:ok, result} <- NIF.nmea_parse_messages_with_options(bin, allow_proprietary, require_checksum) do
      {:ok,
       %{
         messages: Enum.map(result.messages, &decode_message(&1, %{})),
         diagnostics: result.diagnostics
       }}
    end
  rescue
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, :nmea_parse_messages_with_options)
  end

  @parse_option_keys [:allow_proprietary, :require_checksum]
  @gns_writer_keys [
    :time,
    :time_seconds_of_day,
    :latitude,
    :latitude_deg,
    :longitude,
    :longitude_deg,
    :coordinate_decimals,
    :mode_indicator,
    :satellites_used,
    :hdop,
    :altitude_msl_m,
    :geoid_separation_m,
    :differential_age_s,
    :differential_station_id,
    :navigational_status
  ]
  @gns_conflicts [
    {:time, :time_seconds_of_day},
    {:latitude, :latitude_deg},
    {:longitude, :longitude_deg}
  ]
  @hdt_writer_keys [:heading_true_deg]
  @ths_writer_keys [:heading_true_deg, :mode]
  @rot_writer_keys [:rate_of_turn_deg_min, :status]
  @vtg_writer_keys [:course_true_deg, :course_magnetic_deg, :speed_kn, :speed_kmh, :faa_mode]
  @gst_writer_keys [
    :time,
    :time_seconds_of_day,
    :rms_range_residual_m,
    :semi_major_error_m,
    :semi_minor_error_m,
    :orientation_deg,
    :latitude_sigma_m,
    :longitude_sigma_m,
    :altitude_sigma_m
  ]
  @gst_conflicts [{:time, :time_seconds_of_day}]
  @proprietary_writer_keys [:talker, :fields, :checksum, :include_checksum]
  @proprietary_conflicts [{:checksum, :include_checksum}]
  @all_writer_keys Enum.uniq(
                     @parse_option_keys ++
                       @gns_writer_keys ++
                       @hdt_writer_keys ++
                       @ths_writer_keys ++
                       @rot_writer_keys ++
                       @vtg_writer_keys ++
                       @gst_writer_keys ++
                       @proprietary_writer_keys
                   )

  @doc """
  Write a checksummed multi-constellation `GNS` sentence.
  """
  @spec write_gns(keyword() | map() | Gns.t()) :: {:ok, String.t()} | {:error, term()}
  def write_gns(fields) when is_list(fields) or is_map(fields) do
    with {:ok, talker, rest} <- extract_writer_talker(fields, "GN", Gns) do
      write_gns(talker, rest)
    end
  end

  def write_gns(_other), do: {:error, "expected Gns struct, map, or keyword list"}

  @doc """
  Write a checksummed multi-constellation `GNS` sentence with an explicit two-character talker.
  """
  @spec write_gns(String.t(), keyword() | map() | Gns.t()) :: {:ok, String.t()} | {:error, term()}
  def write_gns(talker, fields) when is_binary(talker) and (is_list(fields) or is_map(fields)) do
    with :ok <- validate_writer_fields(fields, @gns_writer_keys, @gns_conflicts, Gns),
         {:ok, time_s} <- optional_nmea_num(get_field(fields, :time_seconds_of_day, nil), "time_seconds_of_day"),
         {:ok, lat_deg} <- optional_nmea_num(get_field(fields, :latitude_deg, nil), "latitude_deg"),
         {:ok, lon_deg} <- optional_nmea_num(get_field(fields, :longitude_deg, nil), "longitude_deg"),
         {:ok, coord_dec} <-
           Numbers.integer(get_field(fields, :coordinate_decimals, 4), :u8,
             on_error: fn _ -> "coordinate_decimals must fit in u8" end
           ),
         {:ok, sats} <-
           Numbers.optional_integer(get_field(fields, :satellites_used, nil), :u8,
             on_error: fn _ -> "satellites_used must fit in u8" end
           ),
         {:ok, hdop} <- optional_nmea_num(get_field(fields, :hdop, nil), "hdop"),
         {:ok, alt} <- optional_nmea_num(get_field(fields, :altitude_msl_m, nil), "altitude_msl_m"),
         {:ok, sep} <- optional_nmea_num(get_field(fields, :geoid_separation_m, nil), "geoid_separation_m"),
         {:ok, age} <- optional_nmea_num(get_field(fields, :differential_age_s, nil), "differential_age_s"),
         {:ok, stn} <-
           Numbers.optional_integer(get_field(fields, :differential_station_id, nil), :u16,
             on_error: fn _ -> "differential_station_id must fit in u16" end
           ),
         {:ok, modes} <- Terms.list(get_field(fields, :mode_indicator, []), fn _ -> "mode_indicator must be a list" end),
         {:ok, nav_status} <- optional_binary(get_field(fields, :navigational_status, nil), "navigational_status") do
      NIF.nmea_write_gns(%{
        talker: talker,
        time: get_field(fields, :time, nil),
        time_seconds_of_day: time_s,
        latitude: get_field(fields, :latitude, nil),
        latitude_deg: lat_deg,
        longitude: get_field(fields, :longitude, nil),
        longitude_deg: lon_deg,
        coordinate_decimals: coord_dec,
        mode_indicator: modes,
        satellites_used: sats,
        hdop: hdop,
        altitude_msl_m: alt,
        geoid_separation_m: sep,
        differential_age_s: age,
        differential_station_id: stn,
        navigational_status: nav_status
      })
    end
  rescue
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, :nmea_write_gns)
  end

  def write_gns(_talker, _fields), do: {:error, "expected binary talker and Gns struct, map, or keyword list"}

  @doc """
  Write a checksummed true-heading `HDT` sentence.
  """
  @spec write_hdt(keyword() | map() | Hdt.t()) :: {:ok, String.t()} | {:error, term()}
  def write_hdt(fields) when is_list(fields) or is_map(fields) do
    with {:ok, talker, rest} <- extract_writer_talker(fields, "GP", Hdt) do
      write_hdt(talker, rest)
    end
  end

  def write_hdt(_other), do: {:error, "expected Hdt struct, map, or keyword list"}

  @doc """
  Write a checksummed true-heading `HDT` sentence with an explicit talker.
  """
  @spec write_hdt(String.t(), keyword() | map() | Hdt.t()) :: {:ok, String.t()} | {:error, term()}
  def write_hdt(talker, fields) when is_binary(talker) and (is_list(fields) or is_map(fields)) do
    with :ok <- validate_writer_fields(fields, @hdt_writer_keys, [], Hdt),
         {:ok, heading} <- optional_nmea_num(get_field(fields, :heading_true_deg, nil), "heading_true_deg") do
      NIF.nmea_write_hdt(%{
        talker: talker,
        heading_true_deg: heading
      })
    end
  rescue
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, :nmea_write_hdt)
  end

  def write_hdt(_talker, _fields), do: {:error, "expected binary talker and Hdt struct, map, or keyword list"}

  @doc """
  Write a checksummed true-heading-and-status `THS` sentence.
  """
  @spec write_ths(keyword() | map() | Ths.t()) :: {:ok, String.t()} | {:error, term()}
  def write_ths(fields) when is_list(fields) or is_map(fields) do
    with {:ok, talker, rest} <- extract_writer_talker(fields, "GN", Ths) do
      write_ths(talker, rest)
    end
  end

  def write_ths(_other), do: {:error, "expected Ths struct, map, or keyword list"}

  @doc """
  Write a checksummed true-heading-and-status `THS` sentence with an explicit talker.
  """
  @spec write_ths(String.t(), keyword() | map() | Ths.t()) :: {:ok, String.t()} | {:error, term()}
  def write_ths(talker, fields) when is_binary(talker) and (is_list(fields) or is_map(fields)) do
    with :ok <- validate_writer_fields(fields, @ths_writer_keys, [], Ths),
         {:ok, heading} <- optional_nmea_num(get_field(fields, :heading_true_deg, nil), "heading_true_deg") do
      NIF.nmea_write_ths(%{
        talker: talker,
        heading_true_deg: heading,
        mode: get_field(fields, :mode, nil)
      })
    end
  rescue
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, :nmea_write_ths)
  end

  def write_ths(_talker, _fields), do: {:error, "expected binary talker and Ths struct, map, or keyword list"}

  @doc """
  Write a checksummed rate-of-turn `ROT` sentence.
  """
  @spec write_rot(keyword() | map() | Rot.t()) :: {:ok, String.t()} | {:error, term()}
  def write_rot(fields) when is_list(fields) or is_map(fields) do
    with {:ok, talker, rest} <- extract_writer_talker(fields, "GP", Rot) do
      write_rot(talker, rest)
    end
  end

  def write_rot(_other), do: {:error, "expected Rot struct, map, or keyword list"}

  @doc """
  Write a checksummed rate-of-turn `ROT` sentence with an explicit talker.
  """
  @spec write_rot(String.t(), keyword() | map() | Rot.t()) :: {:ok, String.t()} | {:error, term()}
  def write_rot(talker, fields) when is_binary(talker) and (is_list(fields) or is_map(fields)) do
    with :ok <- validate_writer_fields(fields, @rot_writer_keys, [], Rot),
         {:ok, rate} <- optional_nmea_num(get_field(fields, :rate_of_turn_deg_min, nil), "rate_of_turn_deg_min"),
         {:ok, status} <- normalize_rmc_status(get_field(fields, :status, nil)) do
      NIF.nmea_write_rot(%{
        talker: talker,
        rate_of_turn_deg_min: rate,
        status: status
      })
    end
  rescue
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, :nmea_write_rot)
  end

  def write_rot(_talker, _fields), do: {:error, "expected binary talker and Rot struct, map, or keyword list"}

  @doc """
  Write a checksummed course-and-speed `VTG` sentence.
  """
  @spec write_vtg(keyword() | map()) :: {:ok, String.t()} | {:error, term()}
  def write_vtg(fields) when is_list(fields) or is_map(fields) do
    with {:ok, talker, rest} <- extract_writer_talker(fields, "GP", nil) do
      write_vtg(talker, rest)
    end
  end

  def write_vtg(_other), do: {:error, "expected map or keyword list"}

  @doc """
  Write a checksummed course-and-speed `VTG` sentence with an explicit talker.
  """
  @spec write_vtg(String.t(), keyword() | map()) :: {:ok, String.t()} | {:error, term()}
  def write_vtg(talker, fields) when is_binary(talker) and (is_list(fields) or is_map(fields)) do
    with :ok <- validate_writer_fields(fields, @vtg_writer_keys, [], nil),
         {:ok, ct} <- optional_nmea_num(get_field(fields, :course_true_deg, nil), "course_true_deg"),
         {:ok, cm} <- optional_nmea_num(get_field(fields, :course_magnetic_deg, nil), "course_magnetic_deg"),
         {:ok, skn} <- optional_nmea_num(get_field(fields, :speed_kn, nil), "speed_kn"),
         {:ok, skmh} <- optional_nmea_num(get_field(fields, :speed_kmh, nil), "speed_kmh"),
         {:ok, faa} <- optional_binary(get_field(fields, :faa_mode, nil), "faa_mode") do
      NIF.nmea_write_vtg(%{
        talker: talker,
        course_true_deg: ct,
        course_magnetic_deg: cm,
        speed_kn: skn,
        speed_kmh: skmh,
        faa_mode: faa
      })
    end
  rescue
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, :nmea_write_vtg)
  end

  def write_vtg(_talker, _fields), do: {:error, "expected binary talker and map or keyword list"}

  @doc """
  Write a checksummed pseudorange-error-statistics `GST` sentence.
  """
  @spec write_gst(keyword() | map()) :: {:ok, String.t()} | {:error, term()}
  def write_gst(fields) when is_list(fields) or is_map(fields) do
    with {:ok, talker, rest} <- extract_writer_talker(fields, "GN", nil) do
      write_gst(talker, rest)
    end
  end

  def write_gst(_other), do: {:error, "expected map or keyword list"}

  @doc """
  Write a checksummed pseudorange-error-statistics `GST` sentence with an explicit talker.
  """
  @spec write_gst(String.t(), keyword() | map()) :: {:ok, String.t()} | {:error, term()}
  def write_gst(talker, fields) when is_binary(talker) and (is_list(fields) or is_map(fields)) do
    with :ok <- validate_writer_fields(fields, @gst_writer_keys, @gst_conflicts, nil),
         {:ok, time_s} <- optional_nmea_num(get_field(fields, :time_seconds_of_day, nil), "time_seconds_of_day"),
         {:ok, rms} <- optional_nmea_num(get_field(fields, :rms_range_residual_m, nil), "rms_range_residual_m"),
         {:ok, smaj} <- optional_nmea_num(get_field(fields, :semi_major_error_m, nil), "semi_major_error_m"),
         {:ok, smin} <- optional_nmea_num(get_field(fields, :semi_minor_error_m, nil), "semi_minor_error_m"),
         {:ok, ori} <- optional_nmea_num(get_field(fields, :orientation_deg, nil), "orientation_deg"),
         {:ok, lats} <- optional_nmea_num(get_field(fields, :latitude_sigma_m, nil), "latitude_sigma_m"),
         {:ok, lons} <- optional_nmea_num(get_field(fields, :longitude_sigma_m, nil), "longitude_sigma_m"),
         {:ok, alts} <- optional_nmea_num(get_field(fields, :altitude_sigma_m, nil), "altitude_sigma_m") do
      NIF.nmea_write_gst(%{
        talker: talker,
        time: get_field(fields, :time, nil),
        time_seconds_of_day: time_s,
        rms_range_residual_m: rms,
        semi_major_error_m: smaj,
        semi_minor_error_m: smin,
        orientation_deg: ori,
        latitude_sigma_m: lats,
        longitude_sigma_m: lons,
        altitude_sigma_m: alts
      })
    end
  rescue
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, :nmea_write_gst)
  end

  def write_gst(_talker, _fields), do: {:error, "expected binary talker and map or keyword list"}

  @doc """
  Write a proprietary `$P...` sentence, preserving or computing its checksum state.
  """
  @spec write_proprietary(ProprietarySentence.t() | keyword() | map()) ::
          {:ok, String.t()} | {:error, term()}
  def write_proprietary(%ProprietarySentence{talker: talker, fields: fields, checksum: checksum}) do
    with {:ok, talker_bin} <- Terms.binary(talker, fn _ -> "talker must be a binary" end),
         {:ok, field_list} <- validate_string_list(fields, "fields"),
         {:ok, csum} <- validate_proprietary_checksum(checksum) do
      NIF.nmea_write_proprietary(%{talker: talker_bin, fields: field_list, checksum: csum})
    end
  rescue
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, :nmea_write_proprietary)
  end

  def write_proprietary(fields) when is_list(fields) or is_map(fields) do
    with :ok <- validate_writer_fields(fields, @proprietary_writer_keys, @proprietary_conflicts, nil),
         {:ok, talker_bin} <- Terms.binary(get_field(fields, :talker, ""), fn _ -> "talker must be a binary" end),
         {:ok, field_list} <- validate_string_list(get_field(fields, :fields, []), "fields"),
         {:ok, checksum} <- resolve_proprietary_checksum(fields),
         {:ok, csum} <- validate_proprietary_checksum(checksum) do
      NIF.nmea_write_proprietary(%{
        talker: talker_bin,
        fields: field_list,
        checksum: csum
      })
    end
  rescue
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, :nmea_write_proprietary)
  end

  def write_proprietary(_other), do: {:error, "expected ProprietarySentence, map, or keyword list"}

  defp extract_writer_talker(fields, default_talker, expected_struct) do
    cond do
      expected_struct != nil and is_struct(fields, expected_struct) ->
        {:ok, default_talker, fields}

      is_struct(fields) ->
        {:error, "unexpected struct #{inspect(fields.__struct__)}"}

      is_list(fields) ->
        if Keyword.keyword?(fields) do
          {talker, rest} = Keyword.pop(fields, :talker, default_talker)
          if is_binary(talker), do: {:ok, talker, rest}, else: {:error, "talker must be a binary"}
        else
          {:error, "expected keyword list or map"}
        end

      is_map(fields) ->
        {talker, rest} = Map.pop(fields, :talker, default_talker)
        if is_binary(talker), do: {:ok, talker, rest}, else: {:error, "talker must be a binary"}
    end
  end

  defp validate_writer_fields(fields, allowed_keys, conflicts, expected_struct) do
    unsupported = @all_writer_keys -- allowed_keys

    case Options.validate(fields,
           struct: expected_struct,
           allow_map: true,
           allowed: allowed_keys,
           unsupported: unsupported,
           conflicts: conflicts,
           on_error: &writer_option_error/1
         ) do
      {:ok, _} -> :ok
      {:error, _} = err -> err
    end
  end

  defp writer_option_error({:wrong_struct, mod}), do: "unexpected struct #{inspect(mod)}"
  defp writer_option_error({:unsupported, key}), do: "unsupported NMEA field #{inspect(key)}"
  defp writer_option_error({:unknown, key}), do: "unknown NMEA field #{inspect(key)}"
  defp writer_option_error({:conflict, a, b}), do: "conflicting NMEA fields #{inspect(a)} and #{inspect(b)}"
  defp writer_option_error(_other), do: "expected keyword list or map"

  defp optional_nmea_num(nil, _field), do: {:ok, nil}

  defp optional_nmea_num(value, field) do
    Numbers.float_or_non_finite_atom(value, on_error: fn _ -> "#{field} must be a number or nil" end)
  end

  defp optional_binary(nil, _field), do: {:ok, nil}
  defp optional_binary(value, field), do: Terms.binary(value, fn _ -> "#{field} must be a binary or nil" end)

  defp validate_string_list(list, field) when is_list(list) do
    if Enum.all?(list, &is_binary/1), do: {:ok, list}, else: {:error, "#{field} must be a list of binaries"}
  end

  defp validate_string_list(_other, field), do: {:error, "#{field} must be a list of binaries"}

  defp validate_proprietary_checksum(nil), do: {:ok, nil}
  defp validate_proprietary_checksum(atom) when atom in [:valid, :missing], do: {:ok, atom}

  defp validate_proprietary_checksum({tag, byte}) when tag in [:valid, :missing] do
    with {:ok, b} <- Numbers.integer(byte, :u8, on_error: fn _ -> "checksum byte must fit in u8" end) do
      {:ok, {tag, b}}
    end
  end

  defp validate_proprietary_checksum(_other), do: {:error, "invalid checksum option"}

  defp resolve_proprietary_checksum(fields) do
    case get_field(fields, :checksum, :__unset__) do
      :__unset__ ->
        case get_field(fields, :include_checksum, true) do
          true -> {:ok, :valid}
          false -> {:ok, :missing}
          other -> {:error, "include_checksum must be a boolean, got #{inspect(other)}"}
        end

      value ->
        {:ok, value}
    end
  end

  defp parse_options(opts) do
    with {:ok, validated} <-
           Options.validate(opts,
             struct: ParseOptions,
             allowed: @parse_option_keys,
             unsupported: @all_writer_keys -- @parse_option_keys,
             on_error: &parse_option_error/1
           ) do
      s =
        case validated do
          %ParseOptions{} = struct_val -> struct_val
          kw -> struct(ParseOptions, kw)
        end

      with {:ok, ap} <- Terms.boolean(s.allow_proprietary, fn _ -> "allow_proprietary must be a boolean" end),
           {:ok, rc} <- Terms.boolean(s.require_checksum, fn _ -> "require_checksum must be a boolean" end) do
        {:ok, {ap, rc}}
      end
    end
  end

  defp parse_option_error({:unsupported, key}), do: "unsupported NMEA parse option #{inspect(key)}"
  defp parse_option_error({:unknown, key}), do: "unknown NMEA parse option #{inspect(key)}"
  defp parse_option_error({:wrong_struct, mod}), do: "expected ParseOptions or keyword list, got #{inspect(mod)}"
  defp parse_option_error(_other), do: "expected ParseOptions or keyword list"

  defp decode_message(raw, diagnostics) do
    %Message{
      talker: raw.talker,
      system: raw.system,
      checksum: raw.checksum,
      kind: message_kind_atom(raw.kind),
      body: message_body(raw),
      diagnostics: diagnostics
    }
  end

  defp message_body(%{kind: "gga", gga: body}), do: body
  defp message_body(%{kind: "rmc", rmc: body}), do: body
  defp message_body(%{kind: "gsa", gsa: body}), do: body
  defp message_body(%{kind: "gsv", gsv: body}), do: body
  defp message_body(%{kind: "gst", gst: body}), do: body
  defp message_body(%{kind: "vtg", vtg: body}), do: body
  defp message_body(%{kind: "gll", gll: body}), do: body
  defp message_body(%{kind: "zda", zda: body}), do: body
  defp message_body(%{kind: "gns", gns: body}), do: struct!(Gns, body)
  defp message_body(%{kind: "hdt", hdt: body}), do: struct!(Hdt, body)
  defp message_body(%{kind: "ths", ths: body}), do: struct!(Ths, body)
  defp message_body(%{kind: "rot", rot: body}), do: struct!(Rot, body)
  defp message_body(%{kind: "proprietary", proprietary: body}), do: struct!(ProprietarySentence, body)

  defp message_kind_atom("gns"), do: :gns
  defp message_kind_atom("hdt"), do: :hdt
  defp message_kind_atom("ths"), do: :ths
  defp message_kind_atom("rot"), do: :rot
  defp message_kind_atom("proprietary"), do: :proprietary
  defp message_kind_atom(other), do: kind_atom(other)

  defp normalize_rmc_status(nil), do: {:ok, nil}
  defp normalize_rmc_status(:valid), do: {:ok, "valid"}
  defp normalize_rmc_status(:warning), do: {:ok, "warning"}
  defp normalize_rmc_status({:other, ch}) when is_binary(ch), do: {:ok, "other:" <> ch}
  defp normalize_rmc_status(value) when is_binary(value), do: {:ok, value}
  defp normalize_rmc_status(other), do: {:error, "invalid ROT status #{inspect(other)}"}

  defp decode_sentences(sentences), do: Enum.map(sentences, &decode_sentence(&1, %{}))

  defp decode_sentence(raw, diagnostics) do
    %Sentence{
      talker: raw.talker,
      system: raw.system,
      kind: kind_atom(raw.kind),
      body: sentence_body(raw),
      diagnostics: diagnostics
    }
  end

  defp sentence_body(%{kind: "gga", gga: body}), do: body
  defp sentence_body(%{kind: "rmc", rmc: body}), do: body
  defp sentence_body(%{kind: "gsa", gsa: body}), do: body
  defp sentence_body(%{kind: "gsv", gsv: body}), do: body
  defp sentence_body(%{kind: "gst", gst: body}), do: body
  defp sentence_body(%{kind: "vtg", vtg: body}), do: body
  defp sentence_body(%{kind: "gll", gll: body}), do: body
  defp sentence_body(%{kind: "zda", zda: body}), do: body

  defp decode_snapshot(raw) do
    struct(Snapshot, %{
      time_of_day: raw.time_of_day,
      date: raw.date,
      gga: raw.gga,
      rmc: raw.rmc,
      gll: raw.gll,
      gst: raw.gst,
      vtg: raw.vtg,
      zda: raw.zda,
      gsa: raw.gsa,
      gsv: raw.gsv,
      sentence_count: raw.sentence_count,
      diagnostics: raw.diagnostics,
      position_geodetic: raw.position_geodetic,
      pdop: raw.pdop,
      hdop: raw.hdop,
      vdop: raw.vdop,
      used_satellites: raw.used_satellites,
      satellites_in_view: raw.satellites_in_view
    })
  end

  defp kind_atom("gga"), do: :gga
  defp kind_atom("rmc"), do: :rmc
  defp kind_atom("gsa"), do: :gsa
  defp kind_atom("gsv"), do: :gsv
  defp kind_atom("gst"), do: :gst
  defp kind_atom("vtg"), do: :vtg
  defp kind_atom("gll"), do: :gll
  defp kind_atom("zda"), do: :zda

  defp accumulator_date(nil), do: nil
  defp accumulator_date(%Date{} = date), do: {date.year, date.month, date.day}
  defp accumulator_date({year, month, day}), do: {year, month, day}

  defp gga_term(fields) do
    %{
      talker: get_field(fields, :talker, "GP"),
      time_seconds_of_day: get_field(fields, :time_seconds_of_day, nil),
      latitude_deg: get_field(fields, :latitude_deg, nil),
      longitude_deg: get_field(fields, :longitude_deg, nil),
      coordinate_decimals: get_field(fields, :coordinate_decimals, 4),
      quality: quality(get_field(fields, :quality, nil)),
      satellites_used: get_field(fields, :satellites_used, nil),
      hdop: get_field(fields, :hdop, nil),
      altitude_msl_m: get_field(fields, :altitude_msl_m, nil),
      geoid_separation_m: get_field(fields, :geoid_separation_m, nil),
      differential_age_s: get_field(fields, :differential_age_s, nil),
      differential_station_id: get_field(fields, :differential_station_id, nil)
    }
  end

  defp get_field(fields, key, default) when is_list(fields), do: Keyword.get(fields, key, default)
  defp get_field(fields, key, default) when is_map(fields), do: Map.get(fields, key, default)

  defp quality(nil), do: nil
  defp quality(value) when is_integer(value), do: value
  defp quality(:invalid), do: 0
  defp quality(:gps_sps), do: 1
  defp quality(:differential), do: 2
  defp quality(:pps), do: 3
  defp quality(:rtk_fixed), do: 4
  defp quality(:rtk_float), do: 5
  defp quality(:estimated), do: 6
  defp quality(:manual), do: 7
  defp quality(:simulator), do: 8
end

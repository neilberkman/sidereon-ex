defmodule Sidereon.GNSS.Bias do
  @moduledoc """
  DCB and OSB bias products backed by the core bias parsers.

  ## Read policy

  Every Bias-SINEX and CODE DCB reader takes a `:policy` option, `:strict`
  (the default) or `:lenient`. `:strict` refuses a Bias-SINEX file that departs
  from something Bias-SINEX 1.00 states explicitly, and a version other than
  `1.00`; `:lenient` reads such a file and reports each departure in
  `notices/1` as `{:departure, departure}`. For CODE DCB, `:lenient` reads a
  generated title whose time-system label names no known scale, leaving the
  set without a time scale.

  Read failures are returned as `{:error, reason}`. Core parser failures retain
  their tagged fields, for example `{:departure, {:header_layout, reason}}`,
  `{:invalid_input, field, reason}`, and `{:unsupported_version, version}`;
  filesystem failures are `{:io, message}`. See `error_reason/0` for the
  complete public term type. String writers refuse source products containing
  invalid UTF-8; byte writers retain their original bytes.

  ## Lookups

  `code_osb/5` and `code_dsb/6` give the code biases of a satellite in seconds,
  `phase_osb/5` its phase bias in cycles, `receiver_code_osb/6` and
  `receiver_code_dsb/7` the code biases of a receiver in seconds, and
  `code_bias_model_m/7` the correction of an ionosphere-free pseudorange in
  metres. Each takes the option `:time_scale`, the scale of the epoch it is given;
  without it the epoch is in the scale of the product.

  They return `{:ok, value, provenance}` for an available value, where `provenance` is `%{records: [index], overridden:
  [index]}`: the records the value comes from and the covering records a
  later start overrides, as indices into `records/1`. Every other outcome is
  an error naming why no value is given:

    * `{:error, :absent}` - no record covers the query;
    * `{:error, {:unsupported_scale, product_scale | nil, query_scale}}` - the
      query epoch is not on the product's time scale, or the product declares
      no usable one;
    * `{:error, {:ambiguous, [index]}}` - several records apply and give
      different values;
    * `{:error, {:carrier_frequency_required, index}}`,
      `{:error, :invalid_carrier_frequency}`,
      `{:error, {:carrier_frequency_unknown, observable}}` - a conversion
      between nanoseconds and cycles cannot be made;
    * `{:error, {:undefined_slope_reference, index}}` - a sloped record with
      neither a start nor an end;
    * `{:error, :invalid_epoch}` - the query epoch cannot be converted.

  ## What a product states beside its records

  `header/1` gives the header, `clock_reference/1` the observables that the satellite
  clocks refer to. `diagnostics/1` gives the rows that were not read, each with its reason,
  `skipped_lines/1` their text, `source_lines/1` every line of the text and
  `line_counts/1` the number of lines of each kind.

  A product is written back as it was read. To write a CODE DCB product as Bias-SINEX, give
  it a header with `set_sinex_header/2`; to write a Bias-SINEX product as CODE DCB, state
  its pair and month with `set_dcb_meta/2`.
  """

  use Sidereon.Validation.OptionKeys

  alias Sidereon.GNSS.Bias.Header
  alias Sidereon.GNSS.Bias.SourceLine
  alias Sidereon.GNSS.NMEA
  alias Sidereon.GNSS.Time
  alias Sidereon.NIF
  alias Sidereon.NifCall

  @dcb_meta_keys [:month, :pair, :receiver_system, :time_scale, :year]
  @load_code_dcb_keys [:policy | @dcb_meta_keys]
  @scales ~w(UTC TAI TT TDB GPST GST BDT GLONASST QZSST)

  defmodule Set do
    @moduledoc """
    Parsed DCB or OSB bias product.

    `info` holds `:records`, `:skipped_records`, `:mode` (`:absolute`,
    `:relative` or `:unspecified`), `:time_scale` (the scale abbreviation, or
    `nil` when the product declares no usable time scale) and
    `:time_system_label` (the `TIME_SYSTEM` label as written, or `nil`).
    """
    @enforce_keys [:handle]
    defstruct [:handle, :info]
    @type t :: %__MODULE__{handle: reference(), info: map() | nil}
  end

  defmodule Record do
    @moduledoc """
    One bias record decoded from a DCB or OSB product.

    `value`, `sigma`, `slope` and `slope_sigma` are seconds (per second for the
    slope) when `unit` is `:nanoseconds`, and cycles when it is `:cycles`.
    `family` is `:code` or `:phase` from the observable code, or `:mixed` for a
    DSB or ISB pairing a code with a phase observable, which code and phase
    lookups do not use. `line` is the one-based source line of the row, `nil`
    for a record not read from text.

    `slope_reference` is the epoch that `value` refers to where the record has a slope:
    `{:midpoint, start, end}` for the middle of a closed interval, `{:start, start}` or
    `{:end, end}` where the other bound is not defined, and `:undefined` without bounds.

    `valid_from` and `valid_until` are epochs as Bias-SINEX writes them,
    `"YYYY:DDD:SSSSS"`, which `Sidereon.GNSS.Bias.parse_epoch/1` reads. `epoch_text` holds
    the two epochs as the file states them.
    """
    @enforce_keys [:kind, :target, :obs1, :value, :family, :unit]
    defstruct [
      :kind,
      :target,
      :svn,
      :obs1,
      :obs2,
      :valid_from,
      :valid_until,
      :value,
      :sigma,
      :slope,
      :slope_sigma,
      :family,
      :unit,
      :line,
      :epoch_text,
      slope_reference: :undefined
    ]

    @type t :: %__MODULE__{
            kind: :osb | :dsb | :isb,
            target: String.t(),
            svn: String.t() | nil,
            obs1: String.t(),
            obs2: String.t() | nil,
            valid_from: String.t() | nil,
            valid_until: String.t() | nil,
            value: float(),
            sigma: float() | nil,
            slope: float() | nil,
            slope_sigma: float() | nil,
            family: :code | :phase | :mixed,
            unit: :nanoseconds | :cycles,
            line: pos_integer() | nil,
            epoch_text: {String.t(), String.t()} | nil,
            slope_reference:
              {:midpoint, String.t(), String.t()} | {:start, String.t()} | {:end, String.t()} | :undefined
          }
  end

  @type policy :: :strict | :lenient
  @type provenance :: %{records: [non_neg_integer()], overridden: [non_neg_integer()]}
  @type departure_error ::
          {:header_layout, String.t()}
          | {:other_version, String.t()}
          | :missing_footer
          | {:content_after_footer, pos_integer()}
          | {:unexpected_control_line, pos_integer()}
          | {:unclosed_block, String.t(), pos_integer()}
          | {:unopened_block_end, String.t(), pos_integer()}
          | {:mismatched_block_end, String.t(), String.t(), pos_integer()}
          | {:nested_block, String.t(), String.t(), pos_integer()}
          | {:missing_block, String.t()}
          | {:unknown_block, String.t(), pos_integer()}
          | {:block_start_suffix, pos_integer()}
          | {:data_outside_block, pos_integer()}
          | {:missing_declaration, String.t()}
          | {:unsupported_bias_mode, pos_integer(), String.t()}
          | {:non_standard_time_system, pos_integer(), String.t()}
          | {:header_mode_mismatch, String.t(), String.t()}
          | {:unknown_dcb_time_system, pos_integer(), String.t()}
          | {:estimate_count_mismatch, non_neg_integer(), non_neg_integer()}
          | {:other, String.t()}
  @type error_reason ::
          {:missing_field, atom()}
          | {:invalid_option, atom()}
          | {:invalid_input, String.t(), String.t()}
          | :invalid_epoch
          | {:unknown_observable, String.t()}
          | {:unsupported_version, String.t()}
          | :missing_dcb_metadata
          | :missing_clock_reference
          | {:missing_writer_metadata, String.t()}
          | :utf8
          | {:departure, departure_error()}
          | {:invalid_utf8, pos_integer()}
          | {:unsupported_time_system, String.t() | nil}
          | {:dcb_record_mismatch, non_neg_integer(), String.t()}
          | {:io, String.t()}
          | {:other, String.t()}
          | String.t()
  @type lookup_error ::
          :absent
          | {:unsupported_scale, String.t() | nil, String.t()}
          | {:ambiguous, [non_neg_integer()]}
          | {:carrier_frequency_required, non_neg_integer()}
          | :invalid_carrier_frequency
          | {:carrier_frequency_unknown, String.t()}
          | {:undefined_slope_reference, non_neg_integer()}
          | :invalid_epoch
          | {:unhandled, String.t()}
  @typedoc "The options of a lookup."
  @type lookup_option :: {:time_scale, String.t() | atom()}
  @type epoch :: NaiveDateTime.t() | tuple()
  @type lookup :: {:ok, float(), provenance()} | {:error, lookup_error() | term()}

  @spec load_bias_sinex(Path.t(), keyword()) :: {:ok, Set.t()} | {:error, error_reason()}
  @option_keys [:policy]
  def load_bias_sinex(path, opts \\ []), do: load_resource(:bias_load_sinex, [path, policy(opts)])

  @spec load_bias_sinex_lossy(Path.t(), keyword()) ::
          {:ok, Set.t(), map()} | {:error, error_reason()}
  @option_keys [:policy]
  def load_bias_sinex_lossy(path, opts \\ []), do: load_lossy(:bias_load_sinex_lossy, [path, policy(opts)])

  @spec parse_bias_sinex(binary(), keyword()) :: {:ok, Set.t()} | {:error, error_reason()}
  @option_keys [:policy]
  def parse_bias_sinex(bytes, opts \\ []), do: load_resource(:bias_parse_sinex, [bytes, policy(opts)])

  @spec parse_bias_sinex_lossy(binary(), keyword()) ::
          {:ok, Set.t(), map()} | {:error, error_reason()}
  @option_keys [:policy]
  def parse_bias_sinex_lossy(bytes, opts \\ []), do: load_lossy(:bias_parse_sinex_lossy, [bytes, policy(opts)])

  @doc """
  Read a CODE DCB file.

  Without options the observable pair and the month are read from the title of the
  file, and a file whose title does not state them gives
  `{:error, :missing_dcb_metadata}`. To state them, give all three of:

    * `:pair` - the two observables whose difference the file holds, such as
      `{"P1", "C1"}`
    * `:year`, `:month` - the month of the file

  and, if needed, `:time_scale` (default `"GPST"`) and `:receiver_system`. One of the
  three that is missing gives `{:error, {:missing_field, key}}`. No pair is assumed: the
  file itself does not tell a P1-C1 bias from another one.
  """
  @spec load_code_dcb(Path.t(), keyword()) :: {:ok, Set.t()} | {:error, error_reason()}
  @option_keys @load_code_dcb_keys
  def load_code_dcb(path, opts \\ []) do
    with {:ok, options} <- dcb_options(opts), do: load_resource(:bias_load_code_dcb, [path, options, policy(opts)])
  end

  @doc "Read a CODE DCB file and skip the rows that cannot be read. Options as in `load_code_dcb/2`."
  @spec load_code_dcb_lossy(Path.t(), keyword()) ::
          {:ok, Set.t(), map()} | {:error, error_reason()}
  @option_keys @load_code_dcb_keys
  def load_code_dcb_lossy(path, opts \\ []) do
    with {:ok, options} <- dcb_options(opts), do: load_lossy(:bias_load_code_dcb_lossy, [path, options, policy(opts)])
  end

  @doc "Read the text of a CODE DCB file. Options as in `load_code_dcb/2`."
  @spec parse_code_dcb(binary(), keyword()) :: {:ok, Set.t()} | {:error, error_reason()}
  @option_keys @load_code_dcb_keys
  def parse_code_dcb(bytes, opts \\ []) do
    with {:ok, options} <- dcb_options(opts), do: load_resource(:bias_parse_code_dcb, [bytes, options, policy(opts)])
  end

  @doc "Read the text of a CODE DCB file and skip the rows that cannot be read. Options as in `load_code_dcb/2`."
  @spec parse_code_dcb_lossy(binary(), keyword()) ::
          {:ok, Set.t(), map()} | {:error, error_reason()}
  @option_keys @load_code_dcb_keys
  def parse_code_dcb_lossy(bytes, opts \\ []) do
    with {:ok, options} <- dcb_options(opts), do: load_lossy(:bias_parse_code_dcb_lossy, [bytes, options, policy(opts)])
  end

  @doc "Write a set as Bias-SINEX text, refusing source rows that are not UTF-8."
  @spec write_bias_sinex(Set.t()) :: {:ok, String.t()} | {:error, error_reason()}
  def write_bias_sinex(%Set{handle: handle}), do: NIF.bias_write_sinex(handle)

  @doc "Write a set as Bias-SINEX bytes, preserving source bytes exactly."
  @spec write_bias_sinex_bytes(Set.t()) :: {:ok, binary()} | {:error, error_reason()}
  def write_bias_sinex_bytes(%Set{handle: handle}), do: NIF.bias_write_sinex_bytes(handle)

  @doc "Write a set as CODE DCB text, refusing source rows that are not UTF-8."
  @spec write_code_dcb(Set.t()) :: {:ok, String.t()} | {:error, error_reason()}
  def write_code_dcb(%Set{handle: handle}), do: NIF.bias_write_code_dcb(handle)

  @doc "Write a set as CODE DCB bytes, preserving source bytes exactly."
  @spec write_code_dcb_bytes(Set.t()) :: {:ok, binary()} | {:error, error_reason()}
  def write_code_dcb_bytes(%Set{handle: handle}), do: NIF.bias_write_code_dcb_bytes(handle)

  @doc """
  Summary of a parsed product; see `Sidereon.GNSS.Bias.Set`.
  """
  @spec info(Set.t()) :: map()
  def info(%Set{handle: handle}) do
    fields = NIF.bias_info(handle)

    %{
      records: fields.records,
      skipped_records: fields.skipped_records,
      mode: mode_atom(fields.mode),
      time_scale: fields.time_scale,
      time_system_label: fields.time_system_label
    }
  end

  @doc """
  Non-fatal findings about the product, in the order the reader made them.

  Each is a tagged tuple: `{:departure, departure}` for a departure a
  `:lenient` read accepted, `{:invalid_utf8, line}`,
  `{:repeated_declaration, line, keyword}`,
  `{:conflicting_declaration, line, keyword}`, `{:overlap, first, second}`
  (indices into `records/1`), `:dcb_time_system_assumed` and
  `{:dcb_time_system_alias, line, label}`. A departure is an atom or a tuple
  led by its name, such as `:missing_footer`, `{:other_version, version}`,
  `{:unknown_block, name, line}`, `{:non_standard_time_system, line, label}`
  or `{:estimate_count_mismatch, declared, solution_rows}`.
  """
  @spec notices(Set.t()) :: [atom() | tuple()]
  def notices(%Set{handle: handle}), do: NIF.bias_notices(handle)

  @spec records(Set.t()) :: [Record.t()]
  def records(%Set{handle: handle}) do
    handle
    |> NIF.bias_records()
    |> Enum.map(&record/1)
  end

  @doc """
  The header of a product; see `Sidereon.GNSS.Bias.Header`.
  """
  @spec header(Set.t()) :: Header.t()
  def header(%Set{handle: handle}), do: handle |> NIF.bias_header() |> Header.from_fields()

  @doc """
  The two observables that the satellite clocks of a product refer to, by the letter of the
  system, such as `%{"G" => {"C1W", "C2W"}}`.

  A system whose declarations disagree is not in the map, and `notices/1` names the lines.
  """
  @spec clock_reference(Set.t()) :: %{optional(String.t()) => {String.t(), String.t()}}
  def clock_reference(%Set{handle: handle}), do: handle |> NIF.bias_clock_reference() |> Map.new()

  @doc """
  The rows that were not read as records (`:skips`, each with its line, reason and detail)
  and the warnings (`:warnings`, each with its line or record and kind), such as records
  whose intervals overlap.
  """
  @spec diagnostics(Set.t()) :: NMEA.diagnostics()
  def diagnostics(%Set{handle: handle}), do: NIF.bias_diagnostics(handle)

  @doc """
  Every line of the text a product was read from, in order; see
  `Sidereon.GNSS.Bias.SourceLine`.
  """
  @spec source_lines(Set.t()) :: [SourceLine.t()]
  def source_lines(%Set{handle: handle}), do: handle |> NIF.bias_source_lines() |> Enum.map(&struct!(SourceLine, &1))

  @doc "The lines of `source_lines/1` that hold a row that was not read as a record. `diagnostics/1` gives the reasons."
  @spec skipped_lines(Set.t()) :: [SourceLine.t()]
  def skipped_lines(%Set{handle: handle}), do: handle |> NIF.bias_skipped_lines() |> Enum.map(&struct!(SourceLine, &1))

  @doc """
  The number of lines of each kind. The kinds share no line, and their sum is `:lines`.

    * `:header_footer`, `:comments`, `:blank`, `:block_delimiters`
    * `:info_rows` - the rows of `FILE/REFERENCE` and `BIAS/DESCRIPTION`
    * `:records`, `:skipped` - the rows read as records and the others
    * `:block_body` - the rows of blocks that are kept as they are
    * `:other` - lines outside every block, and the title and headings of a CODE DCB file
  """
  @spec line_counts(Set.t()) :: %{
          lines: non_neg_integer(),
          header_footer: non_neg_integer(),
          comments: non_neg_integer(),
          blank: non_neg_integer(),
          block_delimiters: non_neg_integer(),
          info_rows: non_neg_integer(),
          records: non_neg_integer(),
          skipped: non_neg_integer(),
          block_body: non_neg_integer(),
          other: non_neg_integer()
        }
  def line_counts(%Set{handle: handle}), do: NIF.bias_line_counts(handle)

  @doc """
  Read an epoch as Bias-SINEX writes it, `"YYYY:DDD:SSSSS"`: year, day of the year and second
  of the day.

  Gives a date and time of the time scale of the product, and `{:ok, nil}` for the epoch
  `"0000:000:00000"`, which means that the epoch is not defined. Second 86400 is the
  following midnight.
  """
  @spec parse_epoch(String.t()) :: {:ok, NaiveDateTime.t() | nil} | {:error, error_reason()}
  def parse_epoch(text) when is_binary(text) do
    with {:ok, epoch} <- NIF.bias_parse_epoch(text), do: {:ok, Header.civil(epoch)}
  rescue
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, :bias_parse_epoch)
  end

  @doc """
  Give a product a Bias-SINEX header, so that `write_bias_sinex/1` can write it.

    * `:file_agency` - the agency that makes the file, required
    * `:data_agency` - the agency that provides the data, required
    * `:creation_time` - required
    * `:start`, `:end` - the interval of the solution; an epoch that is not stated is written
      as `0000:000:00000`

  The epochs are `NaiveDateTime`s of whole seconds. The mode, the time system and the number
  of estimates are written from the records.

  Returns a new set and leaves the given one as it was. A product read from Bias-SINEX is
  written with its own header, so it is refused with `{:error, {:invalid_input, field, reason}}`,
  as is an agency that the columns of the header cannot hold. `write_bias_sinex/1` refuses a
  record whose station name is longer than the nine characters of its column, as the names
  with a DOMES number in CODE DCB files are. Read such a product from a text that names the
  receivers by their four characters alone.
  """
  @spec set_sinex_header(Set.t(), keyword()) :: {:ok, Set.t()} | {:error, error_reason()}
  @option_keys [:creation_time, :data_agency, :end, :file_agency, :start]
  def set_sinex_header(%Set{handle: handle}, opts) do
    with {:ok, file_agency} <- stated_option(opts, :file_agency, &is_binary/1),
         {:ok, data_agency} <- stated_option(opts, :data_agency, &is_binary/1),
         {:ok, creation_time} <- stated_option(opts, :creation_time, &whole_second?/1),
         {:ok, first} <- optional(opts, :start, &whole_second?/1),
         {:ok, last} <- optional(opts, :end, &whole_second?/1),
         :ok <- ordered(first, last) do
      [creation_time, first, last] = Enum.map([creation_time, first, last], &sinex_epoch/1)
      load_resource(:bias_set_sinex_header, [handle, file_agency, creation_time, data_agency, first, last])
    end
  end

  @doc """
  State the pair and the month of a product, so that `write_code_dcb/1` can write it.

  The options are those of `load_code_dcb/2` without `:policy`; `:pair`, `:year` and `:month`
  are required. Returns a new set and leaves the given one as it was.

  Every record has to be a code DSB between the observables of the pair that is valid for that
  month, without a slope: `{:error, {:dcb_record_mismatch, index, field}}` names the first
  that is not. A product in another time scale gives
  `{:error, {:unsupported_time_system, scale}}`. A product read from CODE DCB is written with
  its own title, so other options than those in `header/1` are refused.
  """
  @spec set_dcb_meta(Set.t(), keyword()) :: {:ok, Set.t()} | {:error, error_reason()}
  @option_keys @dcb_meta_keys
  def set_dcb_meta(%Set{handle: handle}, opts) do
    with {:ok, options} <- dcb_meta(opts), do: load_resource(:bias_set_dcb_meta, [handle, options])
  end

  @doc """
  Satellite code OSB in seconds for `obs` at `epoch`.

  Takes `:time_scale`. See the module documentation for the result.
  """
  @spec code_osb(Set.t(), String.t(), String.t(), epoch(), [lookup_option()]) :: lookup()
  @option_keys [:time_scale]
  def code_osb(%Set{handle: handle}, satellite_id, obs, epoch, opts \\ []) do
    lookup(:bias_code_osb, epoch, opts, &[handle, satellite_id, obs, &1, &2])
  end

  @doc """
  Satellite code DSB `obs1 - obs2` in seconds at `epoch`.

  Takes `:time_scale`. See the module documentation for the result.
  """
  @spec code_dsb(Set.t(), String.t(), String.t(), String.t(), epoch(), [lookup_option()]) :: lookup()
  @option_keys [:time_scale]
  def code_dsb(%Set{handle: handle}, satellite_id, obs1, obs2, epoch, opts \\ []) do
    lookup(:bias_code_dsb, epoch, opts, &[handle, satellite_id, obs1, obs2, &1, &2])
  end

  @doc """
  Satellite phase OSB in cycles for `obs`, such as `"L1C"`, at `epoch`.

  Takes `:time_scale` and:

    * `:carrier_hz` - the carrier frequency of `obs` for this satellite, for a GLONASS FDMA
      signal that of its channel. A record in nanoseconds becomes cycles with it, and without
      it gives `{:error, {:carrier_frequency_required, index}}`. A record in cycles is
      returned as it is.

  See the module documentation for the result.
  """
  @spec phase_osb(Set.t(), String.t(), String.t(), epoch(), [lookup_option() | {:carrier_hz, number()}]) :: lookup()
  @option_keys [:carrier_hz, :time_scale]
  def phase_osb(%Set{handle: handle}, satellite_id, obs, epoch, opts \\ []) do
    with {:ok, carrier_hz} <- optional(opts, :carrier_hz, &is_number/1) do
      carrier_hz = carrier_hz && carrier_hz / 1.0
      lookup(:bias_phase_osb, epoch, opts, &[handle, satellite_id, obs, &1, carrier_hz, &2])
    end
  end

  @doc """
  Code OSB of a receiver in seconds for `obs` at `epoch`.

  `signal` says whose signals the bias is for: a system, as its letter `"G"` or an atom such
  as `:gps`, or one satellite, such as `"G01"`. A bias of the receiver for a system and one
  for a satellite are different records, and neither stands in for the other.

  `station` is compared without regard to case. If no record names it, a four-character code
  and the nine-character identifiers or DOMES names with this code stand for one another. If
  several stations answer then with different values, the result is
  `{:error, {:ambiguous, indices}}`.

  Takes `:time_scale`. See the module documentation for the result.
  """
  @spec receiver_code_osb(Set.t(), String.t() | atom(), String.t(), String.t(), epoch(), [lookup_option()]) :: lookup()
  @option_keys [:time_scale]
  def receiver_code_osb(%Set{handle: handle}, signal, station, obs, epoch, opts \\ []) do
    with {:ok, signal} <- signal(signal) do
      lookup(:bias_receiver_code_osb, epoch, opts, &[handle, signal, station, obs, &1, &2])
    end
  end

  @doc """
  Code DSB `obs1 - obs2` of a receiver in seconds at `epoch`. `signal`, `station` and the
  option as in `receiver_code_osb/6`.
  """
  @spec receiver_code_dsb(Set.t(), String.t() | atom(), String.t(), String.t(), String.t(), epoch(), [lookup_option()]) ::
          lookup()
  @option_keys [:time_scale]
  def receiver_code_dsb(%Set{handle: handle}, signal, station, obs1, obs2, epoch, opts \\ []) do
    with {:ok, signal} <- signal(signal) do
      lookup(:bias_receiver_code_dsb, epoch, opts, &[handle, signal, station, obs1, obs2, &1, &2])
    end
  end

  @doc """
  The satellite code bias in metres of an ionosphere-free pseudorange, relative to the
  observables that the satellite clock refers to.

    * `used` - the two observables of the pseudorange, such as `{"C1C", "C2W"}`
    * `used_frequencies_hz` - their two carrier frequencies
    * `clock_reference` - the two observables of the clock, such as the pair of the system in
      `clock_reference/1`

  The value is the ionosphere-free combination of the biases of `used` minus that of
  `clock_reference`, from the OSBs of the satellite, or from its DSBs where the product has
  no OSB for one of them. The same pair twice gives exactly zero.

  Takes `:time_scale` and, for a GLONASS satellite, `:glonass_channel`, the number of its
  frequency channel. Without it an FDMA observable in `clock_reference` gives
  `{:error, {:carrier_frequency_unknown, observable}}`. For any other satellite the option is
  refused. See the module documentation for the result.
  """
  @spec code_bias_model_m(
          Set.t(),
          String.t(),
          {String.t(), String.t()},
          {number(), number()},
          {String.t(), String.t()},
          epoch(),
          [lookup_option() | {:glonass_channel, integer()}]
        ) :: lookup()
  @option_keys [:glonass_channel, :time_scale]
  def code_bias_model_m(
        %Set{handle: handle},
        satellite_id,
        {_, _} = used,
        {f1, f2},
        {_, _} = clock_reference,
        epoch,
        opts \\ []
      )
      when is_number(f1) and is_number(f2) do
    glonass? = match?("R" <> _, satellite_id)

    with {:ok, channel} <- optional(opts, :glonass_channel, &(glonass? and &1 in -128..127)) do
      frequencies = {f1 / 1.0, f2 / 1.0}

      lookup(
        :bias_code_bias_model,
        epoch,
        opts,
        &[handle, satellite_id, used, frequencies, clock_reference, &1, channel, &2]
      )
    end
  end

  def load_bias_sinex!(path, opts \\ []), do: bang(load_bias_sinex(path, opts))
  def parse_bias_sinex!(bytes, opts \\ []), do: bang(parse_bias_sinex(bytes, opts))
  def load_code_dcb!(path, opts \\ []), do: bang(load_code_dcb(path, opts))
  def parse_code_dcb!(bytes, opts \\ []), do: bang(parse_code_dcb(bytes, opts))

  def code_osb!(set, satellite_id, obs, epoch, opts \\ []), do: bang(code_osb(set, satellite_id, obs, epoch, opts))

  def code_dsb!(set, satellite_id, obs1, obs2, epoch, opts \\ []),
    do: bang(code_dsb(set, satellite_id, obs1, obs2, epoch, opts))

  defp lookup(fun, epoch, opts, args) do
    with {:ok, scale} <- time_scale(opts),
         {:ok, epoch_s} <- Time.epoch_to_j2000_seconds_fractional(epoch) do
      apply(NIF, fun, args.(epoch_s, scale))
    end
  rescue
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, fun)
  end

  defp signal(system) when is_atom(system) do
    with {:error, _} <- Sidereon.GNSS.System.letter(system), do: {:error, {:invalid_input, "signal", "unknown system"}}
  end

  defp signal(token), do: {:ok, token}

  defp load_resource(fun, args) do
    case apply(NIF, fun, args) do
      handle when is_reference(handle) ->
        set = %Set{handle: handle}
        {:ok, %{set | info: info(set)}}

      {:error, _} = err ->
        err

      other ->
        {:error, other}
    end
  rescue
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, fun)
    e in ArgumentError -> {:error, e.message}
  end

  defp load_lossy(fun, args) do
    case apply(NIF, fun, args) do
      {:ok, handle, skipped} ->
        set = %Set{handle: handle}
        {:ok, %{set | info: info(set)}, %{skipped_records: skipped}}

      {:error, _} = err ->
        err

      other ->
        {:error, other}
    end
  rescue
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, fun)
    e in ArgumentError -> {:error, e.message}
  end

  defp policy(opts) do
    case Keyword.get(opts, :policy, :strict) do
      :strict -> "strict"
      :lenient -> "lenient"
      other -> raise ArgumentError, "unknown bias read policy #{inspect(other)}; expected :strict or :lenient"
    end
  end

  # Without options the core reads the month and the pair from the title of the file.
  defp dcb_options(opts) do
    case Keyword.delete(opts, :policy) do
      [] -> {:ok, nil}
      stated -> dcb_meta(stated)
    end
  end

  defp dcb_meta(opts) do
    with {:ok, {obs1, obs2}} <- stated_option(opts, :pair, &match?({a, b} when is_binary(a) and is_binary(b), &1)),
         {:ok, year} <- stated_option(opts, :year, &is_integer/1),
         {:ok, month} <- stated_option(opts, :month, &(&1 in 1..12)),
         {:ok, scale} <- time_scale(opts),
         {:ok, receiver_system} <- receiver_system(opts) do
      {:ok,
       %{
         obs1: obs1,
         obs2: obs2,
         year: year,
         month: month,
         time_scale: scale || "GPST",
         receiver_system: receiver_system
       }}
    end
  end

  defp stated_option(opts, key, valid?) do
    if Keyword.has_key?(opts, key), do: optional(opts, key, valid?), else: {:error, {:missing_field, key}}
  end

  defp optional(opts, key, valid?) do
    case Keyword.fetch(opts, key) do
      {:ok, value} -> if valid?.(value), do: {:ok, value}, else: {:error, {:invalid_option, key}}
      :error -> {:ok, nil}
    end
  end

  # The scale as the NIF names it, `nil` where none is stated.
  defp time_scale(opts) do
    with {:ok, scale} <- optional(opts, :time_scale, &(scale_name(&1) in @scales)),
         do: {:ok, scale && scale_name(scale)}
  end

  defp receiver_system(opts) do
    with {:ok, system} <- optional(opts, :receiver_system, &system_letter/1), do: {:ok, system && system_letter(system)}
  end

  defp whole_second?(%NaiveDateTime{microsecond: {0, _}}), do: true
  defp whole_second?(_epoch), do: false

  defp ordered(%NaiveDateTime{} = first, %NaiveDateTime{} = last) do
    if NaiveDateTime.before?(last, first), do: {:error, {:invalid_option, :end}}, else: :ok
  end

  defp ordered(_first, _last), do: :ok

  defp sinex_epoch(nil), do: nil

  defp sinex_epoch(%NaiveDateTime{} = epoch) do
    {second, _microsecond} = epoch |> NaiveDateTime.to_time() |> Elixir.Time.to_seconds_after_midnight()
    {epoch.year, Date.day_of_year(epoch), second}
  end

  defp record(fields) do
    %Record{
      kind: kind_atom(fields.kind),
      target: fields.target,
      svn: fields.svn,
      obs1: fields.obs1,
      obs2: fields.obs2,
      valid_from: fields.valid_from,
      valid_until: fields.valid_until,
      value: fields.value,
      sigma: fields.sigma,
      slope: fields.slope,
      slope_sigma: fields.slope_sigma,
      family: family_atom(fields.family),
      unit: unit_atom(fields.unit),
      line: fields.line,
      epoch_text: fields.epoch_text,
      slope_reference: fields.slope_reference
    }
  end

  defp bang({:ok, value}), do: value
  defp bang({:ok, value, _diagnostics}), do: value
  defp bang({:error, reason}), do: raise(ArgumentError, "bias operation failed: #{inspect(reason)}")

  defp kind_atom("osb"), do: :osb
  defp kind_atom("dsb"), do: :dsb
  defp kind_atom("isb"), do: :isb

  defp family_atom("code"), do: :code
  defp family_atom("phase"), do: :phase
  defp family_atom("mixed"), do: :mixed

  defp unit_atom("ns"), do: :nanoseconds
  defp unit_atom("cyc"), do: :cycles

  defp mode_atom("absolute"), do: :absolute
  defp mode_atom("relative"), do: :relative
  defp mode_atom("unspecified"), do: :unspecified

  defp scale_name(scale) when is_atom(scale), do: scale |> Atom.to_string() |> String.upcase()
  defp scale_name(scale) when is_binary(scale), do: String.upcase(scale)
  defp scale_name(_scale), do: nil

  # The letter of a system, `nil` for anything else.
  defp system_letter(system) when is_atom(system) do
    case Sidereon.GNSS.System.letter(system) do
      {:ok, letter} -> letter
      _ -> nil
    end
  end

  defp system_letter(<<_letter>> = letter), do: letter
  defp system_letter(_system), do: nil
end

defmodule Sidereon.GNSS.Time.Iso8601 do
  @moduledoc """
  Scale-explicit ISO 8601 and RFC 3339 timestamp parsing and formatting.

  Supports proleptic Gregorian years `0000..=9999`, calendar (`YYYY-MM-DD`) and
  ordinal (`YYYY-DDD`) dates, `'T'`/`'t'` and ASCII space `' '` separators,
  arbitrary fractional-second digits preserving split-Julian-date precision,
  UTC designators (`Z`/`z`, `±hh:mm`, `±hhmm`) on `:utc` only, end-of-day
  `24:00:00`, and valid leap-second `:60` labels.
  """

  alias Sidereon.CoreDefaults
  alias Sidereon.EOP.TimeScales
  alias Sidereon.Iers2010EarthOrientationProvider.FrameTransformError
  alias Sidereon.NIF
  alias Sidereon.Validation.{Numbers, Terms}
  alias Sidereon.Validation.Options, as: ValidationOptions

  defmodule Error do
    @moduledoc """
    Structured error returned by ISO 8601 / RFC 3339 parsing and formatting.

    For parse errors, `:position` holds the zero-based byte offset in the input
    string; for formatting errors, `:position` is `nil`.
    """

    @enforce_keys [:kind, :message]
    defstruct [:kind, :position, :expected, :reason, :scale, :digits, :max, :message]

    @type kind ::
            :unexpected_end
            | :unexpected_syntax
            | :trailing_characters
            | :invalid_date
            | :invalid_time
            | :invalid_offset
            | :offset_requires_utc
            | :missing_utc_designator
            | :unformattable_instant
            | :invalid_precision
            | :invalid_input

    @type t :: %__MODULE__{
            kind: kind(),
            position: non_neg_integer() | nil,
            expected: String.t() | nil,
            reason: String.t() | nil,
            scale: String.t() | nil,
            digits: non_neg_integer() | nil,
            max: non_neg_integer() | nil,
            message: String.t()
          }

    @doc "Zero-based byte offset in the input string for parse errors, or `nil` for formatting errors."
    @spec position(t()) :: non_neg_integer() | nil
    def position(%__MODULE__{position: pos}), do: pos

    @doc false
    def from_nif_map(map) when is_map(map), do: struct!(__MODULE__, map)

    @doc false
    def invalid_input(reason) when is_binary(reason) do
      %__MODULE__{kind: :invalid_input, reason: reason, message: reason}
    end
  end

  defmodule Options do
    @moduledoc """
    Options controlling ISO 8601 / RFC 3339 parsing.
    """

    defstruct allow_24_hour: true,
              require_utc_designator: false,
              allow_space_separator: true,
              allow_ordinal_date: true,
              allow_lowercase: true

    @type t :: %__MODULE__{
            allow_24_hour: boolean(),
            require_utc_designator: boolean(),
            allow_space_separator: boolean(),
            allow_ordinal_date: boolean(),
            allow_lowercase: boolean()
          }

    @doc "Default options accepting complete ISO 8601 and RFC 3339 timestamps."
    @spec new() :: t()
    def new, do: %__MODULE__{}

    @doc "Strict RFC 3339 profile: calendar dates only, UTC designator required, `24:00:00` disallowed."
    @spec rfc3339() :: t()
    def rfc3339 do
      %__MODULE__{
        allow_24_hour: false,
        require_utc_designator: true,
        allow_space_separator: true,
        allow_ordinal_date: false,
        allow_lowercase: true
      }
    end
  end

  defmodule FormatOptions do
    @moduledoc """
    Formatting options for `Sidereon.GNSS.Time.Iso8601.format/2`.

    A field left at `nil` takes the default of `sidereon-core`: `date_format`
    `:calendar`, `separator` `:t` and `utc_suffix` `:auto`.
    """

    defstruct [:date_format, :separator, :utc_suffix, precision: :full]

    @type date_format :: :calendar | :ordinal
    @type separator :: :t | :space
    @type precision :: :full | {:fixed, non_neg_integer()}
    @type utc_suffix :: :auto | :none

    @type t :: %__MODULE__{
            date_format: date_format() | nil,
            separator: separator() | nil,
            precision: precision(),
            utc_suffix: utc_suffix() | nil
          }

    @doc "Calendar date, `'T'` separator, shortest full-precision form, `'Z'` for UTC only."
    @spec full() :: t()
    def full, do: %__MODULE__{}

    @doc "Calendar date, `'T'` separator, fixed fractional digits (`0..18`), `'Z'` for UTC only."
    @spec fixed(non_neg_integer()) :: t()
    def fixed(fractional_digits) do
      %__MODULE__{precision: {:fixed, fractional_digits}}
    end
  end

  defmodule Iso8601DateTime do
    @moduledoc """
    Validated civil date-time parsed from an ISO 8601 / RFC 3339 string.

    Any UTC offset and end-of-day `24:00:00` normalization have already been
    applied to the civil fields. `:attosecond` retains up to 18 fractional
    digits, while `:instant` holds the full-precision split Julian date.
    """

    @derive {Inspect, except: [:__time_scales__]}
    @enforce_keys [
      :scale,
      :year,
      :month,
      :day,
      :hour,
      :minute,
      :second,
      :attosecond,
      :offset_minutes,
      :was_ordinal,
      :was_end_of_day,
      :day_of_year,
      :instant
    ]
    defstruct [
      :scale,
      :year,
      :month,
      :day,
      :hour,
      :minute,
      :second,
      :attosecond,
      :offset_minutes,
      :was_ordinal,
      :was_end_of_day,
      :day_of_year,
      :instant,
      :__time_scales__
    ]

    @type t :: %__MODULE__{
            scale: String.t(),
            year: integer(),
            month: 1..12,
            day: 1..31,
            hour: 0..23,
            minute: 0..59,
            second: 0..60,
            attosecond: non_neg_integer(),
            offset_minutes: integer() | nil,
            was_ordinal: boolean(),
            was_end_of_day: boolean(),
            day_of_year: 1..366,
            instant: tuple(),
            __time_scales__: term()
          }
  end

  @parse_option_keys [
    :allow_24_hour,
    :require_utc_designator,
    :allow_space_separator,
    :allow_ordinal_date,
    :allow_lowercase
  ]

  @format_option_keys [:date_format, :separator, :precision, :utc_suffix]

  @doc "Fractional-second digits guaranteed to survive parse/format verbatim across the day (`11`)."
  @spec guaranteed_fractional_digits() :: non_neg_integer()
  def guaranteed_fractional_digits, do: elem(NIF.iso8601_constants(), 0)

  @doc "Fractional-second digits guaranteed to survive verbatim inside a `:60` leap second (`14`)."
  @spec leap_second_guaranteed_fractional_digits() :: non_neg_integer()
  def leap_second_guaranteed_fractional_digits, do: elem(NIF.iso8601_constants(), 1)

  @doc "Maximum fixed fractional-digit count accepted by `format_fixed/2` and `format/2` (`18`)."
  @spec max_fixed_fractional_digits() :: non_neg_integer()
  def max_fixed_fractional_digits, do: elem(NIF.iso8601_constants(), 2)

  @doc """
  Parse a complete ISO 8601 / RFC 3339 timestamp string in `scale` into an
  `%Iso8601DateTime{}` struct.

  `opts` may be an `%Iso8601.Options{}` struct or a keyword list with any of
  `:allow_24_hour`, `:require_utc_designator`, `:allow_space_separator`,
  `:allow_ordinal_date`, and `:allow_lowercase`.
  """
  @spec parse_datetime(String.t(), atom() | String.t(), Options.t() | keyword()) ::
          {:ok, Iso8601DateTime.t()} | {:error, Error.t()}
  def parse_datetime(text, scale, opts \\ []) do
    with {:ok, text} <- Terms.binary(text, fn _ -> Error.invalid_input("text must be a binary string") end),
         {:ok, scale_str} <- Terms.scale_label(scale, fn _ -> Error.invalid_input("scale must be a time scale") end),
         {:ok, parsed_opts} <- validate_parse_options(opts) do
      case NIF.iso8601_parse_datetime(
             text,
             scale_str,
             parsed_opts.allow_24_hour,
             parsed_opts.require_utc_designator,
             parsed_opts.allow_space_separator,
             parsed_opts.allow_ordinal_date,
             parsed_opts.allow_lowercase
           ) do
        {:ok, map} -> {:ok, decode_datetime(map)}
        {:error, err} -> {:error, Error.from_nif_map(err)}
      end
    end
  end

  @doc """
  Parse a complete ISO 8601 / RFC 3339 timestamp string directly into an
  instant (`{:julian_date, scale, jd_whole, fraction}`).

  Options match `parse_datetime/3`.
  """
  @spec parse_instant(String.t(), atom() | String.t(), Options.t() | keyword()) ::
          {:ok, tuple()} | {:error, Error.t()}
  def parse_instant(text, scale, opts \\ []) do
    with {:ok, text} <- Terms.binary(text, fn _ -> Error.invalid_input("text must be a binary string") end),
         {:ok, scale_str} <- Terms.scale_label(scale, fn _ -> Error.invalid_input("scale must be a time scale") end),
         {:ok, parsed_opts} <- validate_parse_options(opts) do
      case NIF.iso8601_parse_instant(
             text,
             scale_str,
             parsed_opts.allow_24_hour,
             parsed_opts.require_utc_designator,
             parsed_opts.allow_space_separator,
             parsed_opts.allow_ordinal_date,
             parsed_opts.allow_lowercase
           ) do
        {:ok, instant} -> {:ok, instant}
        {:error, err} -> {:error, Error.from_nif_map(err)}
      end
    end
  end

  @doc """
  Convert a parsed `%Iso8601DateTime{}` into `%Sidereon.EOP.TimeScales{}`.
  """
  @spec to_time_scales(Iso8601DateTime.t()) ::
          {:ok, TimeScales.t()} | {:error, FrameTransformError.t()}
  def to_time_scales(%Iso8601DateTime{
        scale: scale,
        year: year,
        month: month,
        day: day,
        hour: hour,
        minute: minute,
        second: second,
        attosecond: attosecond,
        instant: instant,
        __time_scales__: {scale, year, month, day, hour, minute, second, attosecond, instant, result}
      }) do
    case result do
      {:ok, ts_map} -> {:ok, struct!(TimeScales, ts_map)}
      {:error, details} -> {:error, struct!(FrameTransformError, details)}
    end
  end

  def to_time_scales(_other) do
    {:error,
     %FrameTransformError{
       kind: :invalid_input,
       detail: %{field: "datetime", reason: "expected an unmodified Iso8601DateTime"},
       message: "invalid Iso8601DateTime"
     }}
  end

  @doc """
  Format an instant as an extended ISO 8601 string with `fractional_digits`
  (`0..18`) fractional-second digits (`'Z'` appended for UTC only).
  """
  @spec format_fixed(Sidereon.Passes.instant_input(), non_neg_integer()) ::
          {:ok, String.t()} | {:error, Error.t()}
  def format_fixed(instant, fractional_digits) do
    with {:ok, instant_term} <- Terms.gnss_instant(instant, fn _ -> Error.invalid_input("invalid instant") end),
         {:ok, digits} <-
           Numbers.integer(fractional_digits, :u8,
             on_error: fn _ ->
               %Error{
                 kind: :invalid_precision,
                 digits: if(is_integer(fractional_digits), do: fractional_digits),
                 max: max_fixed_fractional_digits(),
                 message: "invalid fractional_digits: must be an integer in 0..18"
               }
             end
           ) do
      case NIF.iso8601_format_fixed(instant_term, digits) do
        {:ok, formatted} -> {:ok, formatted}
        {:error, err} -> {:error, Error.from_nif_map(err)}
      end
    end
  end

  @doc """
  Format an instant as the shortest ISO 8601 string that parses back to the
  exact same split-Julian-date bits (or exact nanosecond).
  """
  @spec format_full(Sidereon.Passes.instant_input()) :: {:ok, String.t()} | {:error, Error.t()}
  def format_full(instant) do
    with {:ok, instant_term} <- Terms.gnss_instant(instant, fn _ -> Error.invalid_input("invalid instant") end) do
      case NIF.iso8601_format_full(instant_term) do
        {:ok, formatted} -> {:ok, formatted}
        {:error, err} -> {:error, Error.from_nif_map(err)}
      end
    end
  end

  @doc """
  Format an instant as ISO 8601 / RFC 3339 with explicit formatting options.

  `opts` may be an `%Iso8601.FormatOptions{}` struct or a keyword list with any
  of `:date_format` (`:calendar` | `:ordinal`), `:separator` (`:t` | `:space`),
  `:precision` (`:full` | `{:fixed, 0..18}`), and `:utc_suffix` (`:auto` |
  `:none`).
  """
  @spec format(Sidereon.Passes.instant_input(), FormatOptions.t() | keyword()) ::
          {:ok, String.t()} | {:error, Error.t()}
  def format(instant, opts \\ []) do
    with {:ok, instant_term} <- Terms.gnss_instant(instant, fn _ -> Error.invalid_input("invalid instant") end),
         {:ok, fmt} <- validate_format_options(opts) do
      case NIF.iso8601_format_with_options(
             instant_term,
             fmt.date_format,
             fmt.separator,
             fmt.precision,
             fmt.utc_suffix
           ) do
        {:ok, formatted} -> {:ok, formatted}
        {:error, err} -> {:error, Error.from_nif_map(err)}
      end
    end
  end

  defp decode_datetime(map) do
    %Iso8601DateTime{
      scale: map.scale,
      year: map.year,
      month: map.month,
      day: map.day,
      hour: map.hour,
      minute: map.minute,
      second: map.second,
      attosecond: map.attosecond,
      offset_minutes: map.offset_minutes,
      was_ordinal: map.was_ordinal,
      was_end_of_day: map.was_end_of_day,
      day_of_year: map.day_of_year,
      instant: map.instant,
      __time_scales__:
        {map.scale, map.year, map.month, map.day, map.hour, map.minute, map.second, map.attosecond, map.instant,
         map.time_scales_result}
    }
  end

  defp validate_parse_options(opts) do
    with {:ok, validated} <-
           ValidationOptions.validate(opts,
             allowed: @parse_option_keys,
             struct: Options,
             on_error: &format_opt_error/1
           ) do
      map =
        case validated do
          %Options{} = s -> Map.from_struct(s)
          kw -> Map.merge(Map.from_struct(%Options{}), Map.new(kw))
        end

      with {:ok, allow_24_hour} <-
             Terms.boolean(map.allow_24_hour, fn _ -> Error.invalid_input("allow_24_hour must be a boolean") end),
           {:ok, require_utc_designator} <-
             Terms.boolean(map.require_utc_designator, fn _ ->
               Error.invalid_input("require_utc_designator must be a boolean")
             end),
           {:ok, allow_space_separator} <-
             Terms.boolean(map.allow_space_separator, fn _ ->
               Error.invalid_input("allow_space_separator must be a boolean")
             end),
           {:ok, allow_ordinal_date} <-
             Terms.boolean(map.allow_ordinal_date, fn _ ->
               Error.invalid_input("allow_ordinal_date must be a boolean")
             end),
           {:ok, allow_lowercase} <-
             Terms.boolean(map.allow_lowercase, fn _ -> Error.invalid_input("allow_lowercase must be a boolean") end) do
        {:ok,
         %Options{
           allow_24_hour: allow_24_hour,
           require_utc_designator: require_utc_designator,
           allow_space_separator: allow_space_separator,
           allow_ordinal_date: allow_ordinal_date,
           allow_lowercase: allow_lowercase
         }}
      end
    end
  end

  defp validate_format_options(opts) do
    with {:ok, validated} <-
           ValidationOptions.validate(opts,
             allowed: @format_option_keys,
             struct: FormatOptions,
             on_error: &format_opt_error/1
           ) do
      map =
        case validated do
          %FormatOptions{} = s -> s
          kw -> struct!(FormatOptions, kw)
        end
        |> CoreDefaults.fill(:iso8601_format)

      with {:ok, date_format} <-
             Terms.member(map.date_format, [:calendar, :ordinal], fn _ ->
               Error.invalid_input("date_format must be :calendar or :ordinal")
             end),
           {:ok, separator} <-
             Terms.member(map.separator, [:t, :space], fn _ ->
               Error.invalid_input("separator must be :t or :space")
             end),
           {:ok, precision} <- validate_precision(map.precision),
           {:ok, utc_suffix} <-
             Terms.member(map.utc_suffix, [:auto, :none], fn _ ->
               Error.invalid_input("utc_suffix must be :auto or :none")
             end) do
        {:ok,
         %FormatOptions{
           date_format: date_format,
           separator: separator,
           precision: precision,
           utc_suffix: utc_suffix
         }}
      end
    end
  end

  defp validate_precision(:full), do: {:ok, :full}

  defp validate_precision({:fixed, digits}) do
    with {:ok, d} <-
           Numbers.integer(digits, :u8,
             on_error: fn _ ->
               %Error{
                 kind: :invalid_precision,
                 digits: if(is_integer(digits), do: digits),
                 max: max_fixed_fractional_digits(),
                 message: "invalid precision: fixed digits must be an integer in 0..18"
               }
             end
           ) do
      {:ok, {:fixed, d}}
    end
  end

  defp validate_precision(_other), do: {:error, Error.invalid_input("precision must be :full or {:fixed, digits}")}

  defp format_opt_error(:not_keyword), do: Error.invalid_input("opts must be a keyword list or option struct")
  defp format_opt_error({:wrong_struct, mod}), do: Error.invalid_input("unexpected option struct #{inspect(mod)}")
  defp format_opt_error({:unsupported, key}), do: Error.invalid_input("unsupported option #{inspect(key)}")
  defp format_opt_error({:unknown, key}), do: Error.invalid_input("unknown option #{inspect(key)}")

  defp format_opt_error({:conflict, a, b}),
    do: Error.invalid_input("conflicting options #{inspect(a)} and #{inspect(b)}")

  defp format_opt_error({:contradicts_data, key, reason}), do: Error.invalid_input("option #{inspect(key)}: #{reason}")
end

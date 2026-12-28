defmodule Sidereon.GNSS.Time.Instant do
  @moduledoc """
  An instant in a stated time scale, and its conversions.

  An instant is one of

    * `{:julian_date, scale, jd_whole, fraction}`, a Julian date in two parts, or
    * `{:nanos, scale, nanoseconds}`, whole nanoseconds since the J2000 epoch.

  Every function that takes an instant also takes `{:utc_civil, year, month, day, hour,
  minute, second}`, a `DateTime`, a `NaiveDateTime` or a `{{year, month, day}, {hour,
  minute, second}}` tuple, the last three read as UTC. The scale of a returned instant is
  its abbreviation, such as `"GPST"`.

  No function here changes the time scale. A conversion that cannot be made returns
  `{:error, %Sidereon.GNSS.Time.ConversionError{}}`, and an unknown scale
  `{:error, {:unknown_time_scale, scale}}`.
  """

  use Sidereon.Validation.OptionKeys

  alias Sidereon.GNSS.Time
  alias Sidereon.GNSS.Time.ConversionError
  alias Sidereon.NIF
  alias Sidereon.Validation.{Numbers, OptionKeys, Terms}

  @type t :: {:julian_date, String.t(), float(), float()} | {:nanos, String.t(), integer()}
  @type input :: tuple() | DateTime.t() | NaiveDateTime.t()
  @type unit :: :second | :microsecond | :nanosecond
  @type error :: ConversionError.t() | {:unknown_time_scale, term()} | {:invalid_option, atom()}
  @type calendar :: {{integer(), 1..12, 1..31}, {0..23, 0..59, number()}}

  @units [:second, :microsecond, :nanosecond]

  @doc """
  The instant of a calendar time in `scale`: a `NaiveDateTime` or a
  `{{year, month, day}, {hour, minute, second}}` tuple. Second 60 is taken in UTC and
  GLONASST on a day that ends with a leap second.

      iex> {:ok, instant} = Sidereon.GNSS.Time.Instant.from_calendar(:gpst, {{2020, 6, 25}, {9, 0, 0.5}})
      iex> Sidereon.GNSS.Time.Instant.to_gnss_week(instant)
      {:ok, %{week: 2111, tow_s: 378000.5}}
  """
  @spec from_calendar(Time.time_scale(), NaiveDateTime.t() | calendar()) :: {:ok, t()} | {:error, error()}
  def from_calendar(scale, time) do
    with {:ok, scale} <- Time.scale_abbrev(scale),
         {:ok, {year, month, day, hour, minute, second}} <- civil(time) do
      NIF.instant_from_calendar(scale, {year, month, day}, {hour, minute, second}) |> result()
    end
  end

  @doc "The calendar fields of an instant in its own scale."
  @spec to_calendar(input()) ::
          {:ok, %{scale: String.t(), date: {integer(), 1..12, 1..31}, time: {0..23, 0..59, float()}}}
          | {:error, error()}
  def to_calendar(instant) do
    with {:ok, instant} <- instant(instant),
         {:ok, {scale, date, time}} <- result(NIF.instant_to_calendar(instant)),
         do: {:ok, %{scale: scale, date: date, time: time}}
  end

  @doc "The instant of a year and a day of the year with its fraction; 1 January 00:00 is `1.0`."
  @spec from_day_of_year(Time.time_scale(), integer(), number()) :: {:ok, t()} | {:error, error()}
  def from_day_of_year(scale, year, day) do
    with {:ok, scale} <- Time.scale_abbrev(scale),
         {:ok, year} <- integer(year, :i32, "year"),
         {:ok, day} <- float(day, "day_of_year"),
         do: NIF.instant_from_day_of_year(scale, year, day) |> result()
  end

  @doc "The year and the day of the year with its fraction."
  @spec to_day_of_year(input()) :: {:ok, {integer(), float()}} | {:error, error()}
  def to_day_of_year(instant) do
    with {:ok, instant} <- instant(instant), do: NIF.instant_to_day_of_year(instant) |> result()
  end

  @doc """
  The instant of a week and the seconds of the week, `0.0` up to a week. `scale` is one with
  a week count: GPST, GST, QZSST or BDT.
  """
  @spec from_gnss_week(Time.time_scale(), non_neg_integer(), number()) :: {:ok, t()} | {:error, error()}
  def from_gnss_week(scale, week, tow_s) do
    with {:ok, scale, week, tow_s} <- week_parts(scale, week, tow_s),
         do: NIF.instant_from_gnss_week(scale, week, tow_s) |> result()
  end

  @doc "The week and the seconds of the week of an instant in a scale with a week count."
  @spec to_gnss_week(input()) :: {:ok, %{week: non_neg_integer(), tow_s: float()}} | {:error, error()}
  def to_gnss_week(instant) do
    with {:ok, instant} <- instant(instant), do: NIF.instant_to_gnss_week(instant) |> result() |> week()
  end

  @doc "Move whole weeks out of seconds of the week that are negative or a week and more."
  @spec normalize_gnss_week(Time.time_scale(), non_neg_integer(), number()) ::
          {:ok, %{week: non_neg_integer(), tow_s: float()}} | {:error, error()}
  def normalize_gnss_week(scale, week, tow_s) do
    with {:ok, scale, week, tow_s} <- week_parts(scale, week, tow_s),
         do: NIF.gnss_week_normalized(scale, week, tow_s) |> result() |> week()
  end

  @doc "The full week of a broadcast week number after `rollovers` rollovers of it."
  @spec unrolled_gnss_week(Time.time_scale(), non_neg_integer(), non_neg_integer()) ::
          {:ok, non_neg_integer()} | {:error, error()}
  def unrolled_gnss_week(scale, week, rollovers) do
    with {:ok, scale} <- Time.scale_abbrev(scale),
         {:ok, week} <- integer(week, :u32, "week"),
         {:ok, rollovers} <- integer(rollovers, :u32, "rollovers"),
         do: NIF.gnss_week_unrolled(scale, week, rollovers) |> result()
  end

  @doc "The week that holds a date of `scale`."
  @spec gnss_week_of_date(Time.time_scale(), {integer(), integer(), integer()}) ::
          {:ok, non_neg_integer()} | {:error, error()}
  def gnss_week_of_date(scale, date) do
    with {:ok, scale} <- Time.scale_abbrev(scale),
         {:ok, date} <- integers(date, "date"),
         do: NIF.gnss_week_from_calendar(scale, date) |> result()
  end

  @doc "The seconds since Sunday 00:00 of a date and a whole second."
  @spec seconds_of_week({integer(), integer(), integer()}, {integer(), integer(), integer()}) ::
          {:ok, float()} | {:error, error()}
  def seconds_of_week(date, clock) do
    with {:ok, date} <- integers(date, "date"),
         {:ok, clock} <- integers(clock, "clock"),
         do: NIF.gnss_seconds_of_week(date, clock) |> result()
  end

  @doc "Split seconds since the start of a week count into `{week, seconds_of_week}`, both floats."
  @spec split_week_seconds(number()) :: {:ok, {float(), float()}} | {:error, error()}
  def split_week_seconds(seconds) do
    with {:ok, seconds} <- float(seconds, "seconds"), do: {:ok, NIF.gnss_week_and_seconds(seconds)}
  end

  @doc "The Julian day number of the day on which the week count of `scale` starts."
  @spec gnss_week_epoch(Time.time_scale()) :: {:ok, integer()} | {:error, error()}
  def gnss_week_epoch(scale) do
    with {:ok, scale} <- Time.scale_abbrev(scale), do: NIF.gnss_week_epoch_julian_day_number(scale) |> result()
  end

  @doc "The instant of seconds since the J2000 epoch in `scale`; an integer is taken exactly."
  @spec from_j2000_seconds(Time.time_scale(), number()) :: {:ok, t()} | {:error, error()}
  def from_j2000_seconds(scale, seconds) when is_integer(seconds) do
    with {:ok, scale} <- Time.scale_abbrev(scale),
         {:ok, seconds} <- integer(seconds, :i64, "seconds"),
         do: NIF.instant_from_whole_j2000_seconds(scale, seconds) |> result()
  end

  def from_j2000_seconds(scale, seconds) do
    with {:ok, scale} <- Time.scale_abbrev(scale),
         {:ok, seconds} <- float(seconds, "seconds"),
         do: NIF.instant_from_j2000_seconds(scale, seconds) |> result()
  end

  @doc "The seconds since the J2000 epoch in the scale of the instant, as a float."
  @spec to_j2000_seconds(input()) :: {:ok, float()} | {:error, error()}
  def to_j2000_seconds(instant) do
    with {:ok, instant} <- instant(instant), do: NIF.instant_to_j2000_seconds(instant) |> result()
  end

  @doc """
  The whole seconds since the J2000 epoch in the scale of the instant.

  Without an option an instant between two seconds, or in a leap second, is refused.

  ## Options

    * `:rounding` - `:nearest` (a half goes to the later second) or `:floor`. With only
      `:leap_second` stated it is `:nearest`.
    * `:leap_second` - what happens to second 60, which the count cannot hold: `:refuse`
      (default) or `:following_second`, the count of the second after it.
  """
  @spec to_whole_j2000_seconds(input(), keyword()) :: {:ok, integer()} | {:error, error()}
  @option_keys [:rounding, :leap_second]
  def to_whole_j2000_seconds(instant, opts \\ []) do
    with {:ok, instant} <- instant(instant),
         {:ok, rounding, leap_second} <- rounding(opts),
         do: NIF.instant_to_whole_j2000_seconds(instant, rounding, leap_second) |> result()
  end

  @doc "The instant of a Julian date in two parts, whose sum may be split in any way."
  @spec from_julian_date(Time.time_scale(), Time.jd_parts()) :: {:ok, t()} | {:error, error()}
  def from_julian_date(scale, {whole, fraction}) do
    with {:ok, scale} <- Time.scale_abbrev(scale),
         {:ok, whole} <- float(whole, "jd_whole"),
         {:ok, fraction} <- float(fraction, "fraction"),
         do: NIF.instant_from_normalized_julian_date(scale, whole, fraction) |> result()
  end

  def from_julian_date(_scale, _date), do: invalid("julian_date", "must be {jd_whole, fraction}")

  @doc "The Julian date of an instant as `{jd_whole, fraction}`."
  @spec to_julian_date(input()) :: {:ok, {float(), float()}} | {:error, error()}
  def to_julian_date(instant) do
    with {:ok, instant} <- instant(instant), do: NIF.instant_to_julian_date(instant) |> result()
  end

  @doc """
  The instant of a count since 1970-01-01 00:00:00 in `scale` itself, in `:second` (default),
  `:microsecond` or `:nanosecond`. For a count of UTC, which files and systems state, use
  `from_utc_unix/3`.
  """
  @spec from_unix(Time.time_scale(), integer(), unit()) :: {:ok, t()} | {:error, error()}
  def from_unix(scale, count, unit \\ :second), do: from_count(scale, count, unit, false)

  @doc "The instant in `scale` of a Unix time, a count of UTC since 1970-01-01 00:00:00."
  @spec from_utc_unix(Time.time_scale(), integer(), unit()) :: {:ok, t()} | {:error, error()}
  def from_utc_unix(scale, count, unit \\ :second), do: from_count(scale, count, unit, true)

  @doc """
  The count since 1970-01-01 00:00:00 in the scale of the instant.

  Takes the options of `to_whole_j2000_seconds/2`. `:nanosecond` is the resolution of an
  instant and refuses them.
  """
  @spec to_unix(input(), unit(), keyword()) :: {:ok, integer()} | {:error, error() | {:unsupported_option, atom()}}
  @option_keys [:rounding, :leap_second]
  def to_unix(instant, unit \\ :second, opts \\ []), do: to_count(instant, unit, opts, false)

  @doc "The Unix time of an instant, a count of UTC. Options as for `to_unix/3`."
  @spec to_utc_unix(input(), unit(), keyword()) :: {:ok, integer()} | {:error, error() | {:unsupported_option, atom()}}
  @option_keys [:rounding, :leap_second]
  def to_utc_unix(instant, unit \\ :second, opts \\ []), do: to_count(instant, unit, opts, true)

  defp from_count(scale, count, unit, utc) do
    with {:ok, scale} <- Time.scale_abbrev(scale),
         {:ok, unit} <- unit(unit),
         {:ok, count} <- integer(count, :i128, "unix_time"),
         do: NIF.instant_from_unix(scale, unit, count, utc) |> result()
  end

  defp to_count(instant, unit, opts, utc) do
    with {:ok, instant} <- instant(instant),
         {:ok, unit} <- unit(unit),
         :ok <- count_options(unit, opts),
         {:ok, rounding, leap_second} <- rounding(opts),
         do: NIF.instant_to_unix(instant, unit, utc, rounding, leap_second) |> result()
  end

  defp count_options(:nanosecond, opts), do: OptionKeys.idle(opts, [:rounding, :leap_second], :unsupported_option)
  defp count_options(_unit, _opts), do: :ok

  defp rounding(opts) do
    with {:ok, rounding} <- label(opts, :rounding, [:nearest, :floor]),
         {:ok, leap_second} <- label(opts, :leap_second, [:refuse, :following_second]),
         do: {:ok, rounding, leap_second}
  end

  defp label(opts, key, allowed) do
    with {:ok, value} <- Terms.member(Keyword.get(opts, key), [nil | allowed], fn _ -> {:invalid_option, key} end),
         do: {:ok, value && Atom.to_string(value)}
  end

  defp unit(unit), do: Terms.member(unit, @units, fn _ -> refusal("unit", "must be one of #{inspect(@units)}") end)

  defp instant(value), do: Terms.gnss_instant(value, fn _ -> refusal("instant", "is not an instant") end)

  defp civil(time) do
    case Time.civil_fields(time) do
      {:ok, fields} -> {:ok, fields}
      {:error, {_reason, field, _value}} -> invalid(Atom.to_string(field), "is not a calendar field")
      {:error, _reason} -> invalid("time", "is not a calendar time")
    end
  end

  defp week_parts(scale, week, tow_s) do
    with {:ok, scale} <- Time.scale_abbrev(scale),
         {:ok, week} <- integer(week, :u32, "week"),
         {:ok, tow_s} <- float(tow_s, "tow_s"),
         do: {:ok, scale, week, tow_s}
  end

  defp integers({a, b, c}, field) do
    with {:ok, a} <- integer(a, :i64, field),
         {:ok, b} <- integer(b, :i64, field),
         {:ok, c} <- integer(c, :i64, field),
         do: {:ok, {a, b, c}}
  end

  defp integers(_other, field), do: invalid(field, "must hold three integers")

  defp integer(value, type, field),
    do: Numbers.integer(value, type, on_error: fn _ -> refusal(field, "is not an integer in range") end)

  defp float(value, field), do: Numbers.finite_float(value, on_error: fn _ -> refusal(field, "is not finite") end)

  defp week({:ok, {week, tow_s}}), do: {:ok, %{week: week, tow_s: tow_s}}
  defp week(error), do: error

  defp result({:ok, _} = result), do: result
  defp result({:error, fields}), do: {:error, struct!(ConversionError, fields)}

  defp invalid(field, reason), do: {:error, refusal(field, reason)}

  defp refusal(field, reason) do
    %ConversionError{kind: :invalid_input, field: field, reason: reason, message: "#{field} #{reason}"}
  end
end

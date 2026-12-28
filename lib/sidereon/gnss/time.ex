defmodule Sidereon.GNSS.Time do
  @moduledoc """
  Epoch conversions shared by the GNSS correction wrappers.

  These helpers turn an Elixir `NaiveDateTime` or a
  `{{year, month, day}, {hour, minute, second}}` tuple into the two
  representations the `sidereon-core` crate consumes:

    * a split Julian date `{jd_whole, fraction}` where `jd_whole` is the `*.5`
      midnight boundary of the civil day and `fraction` is the within-day part
      (the same convention the SP3 reader uses);
    * integer or continuous seconds since the J2000 epoch (JD 2451545.0), used
      by NIF calls that consume either exact product epoch axes or fractional
      receive times.

  No leap-second shifting is applied: the epoch stays in the time scale the
  caller supplied it in (typically GPS time for these models).
  """

  use Sidereon.Validation.OptionKeys

  alias Sidereon.CoreDefaults
  alias Sidereon.EOP
  alias Sidereon.EOP.TimeScales
  alias Sidereon.EOP.TimeTables
  alias Sidereon.GNSS.Ionosphere.CivilFields
  alias Sidereon.GNSS.Ionosphere.Numeric
  alias Sidereon.GNSS.Time.ExactEpoch

  # Named time scales the core resolves, mapped to the abbreviations the NIF
  # boundary expects. GLONASST and QZSST are the GNSS scales added with the
  # multi-system catalog work; GLONASST (like UTC) is leap-second-based.
  alias Sidereon.Iers2010EarthOrientationProvider.FrameTransformError
  alias Sidereon.NIF
  alias Sidereon.Validation.{Numbers, Terms}

  @time_scales %{
    utc: "UTC",
    tai: "TAI",
    tt: "TT",
    tcg: "TCG",
    tdb: "TDB",
    tcb: "TCB",
    gpst: "GPST",
    gst: "GST",
    bdt: "BDT",
    glonasst: "GLONASST",
    qzsst: "QZSST"
  }

  @typedoc """
  A time scale, named either by atom (`:gpst`, `:utc`, `:glonasst`, ...) or by
  its uppercase abbreviation string (`"GPST"`, `"UTC"`, ...).
  """
  @type time_scale :: atom() | String.t()

  @type jd_parts :: {number(), number()}
  @typedoc """
  A refusal of an epoch by the conversions of this module. See
  `epoch_to_split_jd/1`.
  """
  @type epoch_error ::
          {:invalid_epoch_field, :year | :month | :day | :hour | :minute | :second, term()}
          | {:value_out_of_range, :year | :month | :day | :hour | :minute | :second, integer()}
          | :bad_epoch
          | :non_integer_second_epoch
  @type time_error :: %{kind: atom(), detail: map(), message: String.t()}

  @doc "Return TAI minus UTC in seconds at a UTC Julian date, with coverage starting on 1960-01-01."
  @spec try_find_leap_seconds(number()) :: {:ok, float()} | {:error, time_error()}
  def try_find_leap_seconds(jd_utc) do
    with {:ok, jd} <- jd_number(jd_utc, "jd_utc"), do: NIF.try_find_leap_seconds(jd)
  end

  @doc """
  Convert a two-part UTC quasi-Julian date to TAI, retaining the order of the parts.
  The UTC fraction counts the actual length of its day, including any leap second.
  """
  @spec utc_to_tai_jd(jd_parts()) :: {:ok, jd_parts()} | {:error, time_error()}
  def utc_to_tai_jd(utc), do: convert_jd(utc, "utc_jd", &NIF.utc_to_tai_jd/1)

  @doc "Convert a two-part TAI Julian date to UTC, retaining the order of the parts."
  @spec tai_to_utc_jd(jd_parts()) :: {:ok, jd_parts()} | {:error, time_error()}
  def tai_to_utc_jd(tai), do: convert_jd(tai, "tai_jd", &NIF.tai_to_utc_jd/1)

  defp convert_jd({a, b}, field, convert) do
    with {:ok, a} <- jd_number(a, field),
         {:ok, b} <- jd_number(b, field) do
      convert.({a, b})
    end
  end

  defp convert_jd(_date, field, _convert), do: jd_error(field, "invalid_parts")

  defp jd_number(value, field) do
    case Numeric.float(value) do
      {:ok, _} = number -> number
      {:out_of_range, _} -> jd_error(field, "out_of_range")
      :not_a_number -> jd_error(field, "float_parse")
    end
  end

  defp jd_error(field, reason) do
    {:error, %{kind: :invalid_input, detail: %{field: field, reason: reason}, message: "Invalid #{field} (#{reason})"}}
  end

  @type leap_second_table :: %{
          source: String.t(),
          first_mjd: integer(),
          last_mjd: integer(),
          entries: non_neg_integer()
        }

  @type ut1_coverage :: %{
          source: String.t(),
          first_mjd: integer(),
          last_mjd: integer(),
          first_jd_tt: float(),
          last_jd_tt: float(),
          entries: non_neg_integer()
        }

  @doc """
  Fixed inter-system time offset `to - from`, in seconds.

  Returns the value that, added to a reading in the `from` scale, yields the
  `to`-scale reading of the same instant. Defined only for the atomic scales
  (TAI/TT/GPST/GST/QZSST/BDT) whose mutual offset is a constant.

  Returns `{:error, {:epoch_required, scale}}` for the UTC-based scales (UTC and
  GLONASST) whose offset carries the leap-second count (use
  `timescale_offset_at/3` with an epoch), and `{:error, {:unsupported, "TDB"}}`
  for TDB (its offset from TT is an epoch-dependent periodic term).

      iex> Sidereon.GNSS.Time.timescale_offset(:gpst, :tai)
      {:ok, 19.0}

      iex> Sidereon.GNSS.Time.timescale_offset(:gpst, :utc)
      {:error, {:epoch_required, "UTC"}}
  """
  @spec timescale_offset(time_scale(), time_scale()) :: {:ok, float()} | {:error, term()}
  def timescale_offset(from, to) do
    with {:ok, from} <- scale_abbrev(from),
         {:ok, to} <- scale_abbrev(to) do
      NIF.timescale_offset(from, to)
    end
  end

  @doc """
  Leap-aware inter-system time offset `to - from`, in seconds, at `utc_jd`.

  `utc_jd` is the UTC Julian date of the instant; it only affects the result
  when `from` or `to` is UTC-based (UTC/GLONASST), resolving the leap-second
  count. For purely atomic pairs it is ignored and the result matches
  `timescale_offset/2`.

      iex> {:ok, off} = Sidereon.GNSS.Time.timescale_offset_at(:glonasst, :utc, 2_451_545.0)
      iex> Float.round(off, 1)
      -10800.0
  """
  @spec timescale_offset_at(time_scale(), time_scale(), number()) ::
          {:ok, float()} | {:error, term()}
  def timescale_offset_at(from, to, utc_jd) when is_number(utc_jd) do
    with {:ok, from} <- scale_abbrev(from),
         {:ok, to} <- scale_abbrev(to),
         {:ok, utc_jd} <- Numbers.finite_float(utc_jd, on_error: fn _ -> {:invalid_input, :utc_jd} end) do
      NIF.timescale_offset_at(from, to, utc_jd)
    end
  end

  @doc """
  TAI minus UTC, in seconds, in effect at a UTC calendar date.

  Delegates to `sidereon_core::astro::time::scales::julian_day_number` and
  `sidereon_core::astro::time::scales::find_leap_seconds`.
  """
  @spec leap_seconds(integer(), integer(), integer()) :: float() | {:error, {:invalid_input, atom()}}
  def leap_seconds(year, month, day) when is_integer(year) and is_integer(month) and is_integer(day) do
    with {:ok, {year, month, day}} <- civil_date({year, month, day}), do: NIF.leap_seconds(year, month, day)
  end

  @doc """
  GPS minus UTC, in seconds, in effect at a UTC calendar date.

  This is the IS-GPS-200 quantity broadcast in the navigation message (the leap
  seconds a GPS receiver applies): 18 s from 2017. It is `leap_seconds/3` minus
  the constant 19 s `TAI - GPST`, so it is the value to use whenever you mean
  "GPS - UTC", not `leap_seconds/3` (which is `TAI - UTC`).
  """
  @spec gps_utc_offset_s(integer(), integer(), integer()) :: float() | {:error, {:invalid_input, atom()}}
  def gps_utc_offset_s(year, month, day) when is_integer(year) and is_integer(month) and is_integer(day) do
    with {:ok, {year, month, day}} <- civil_date({year, month, day}), do: NIF.gps_utc_offset_s(year, month, day)
  end

  @doc """
  TAI minus UTC, in seconds, in effect at a UTC calendar date.

  The unambiguously named alias of `leap_seconds/3` (the IERS Bulletin C
  quantity, 37 s from 2017); it returns the identical value. Use
  `gps_utc_offset_s/3` for the GNSS "GPS - UTC" offset instead.
  """
  @spec tai_utc_offset_s(integer(), integer(), integer()) :: float() | {:error, {:invalid_input, atom()}}
  def tai_utc_offset_s(year, month, day) when is_integer(year) and is_integer(month) and is_integer(day) do
    with {:ok, {year, month, day}} <- civil_date({year, month, day}), do: NIF.tai_utc_offset_s(year, month, day)
  end

  @doc """
  TAI minus UTC for a list of UTC calendar dates.

  Each date is `{year, month, day}` and each result delegates to the same core
  functions as `leap_seconds/3`. An entry that is no date of the calendar is
  `{:error, {:invalid_date, index}}`.
  """
  @spec leap_seconds_batch([{integer(), integer(), integer()}]) ::
          [float()] | {:error, {:invalid_date, non_neg_integer()}}
  def leap_seconds_batch(dates) when is_list(dates) do
    case Enum.find_index(dates, &(not date?(&1))) do
      nil -> NIF.leap_seconds_batch(dates)
      index -> {:error, {:invalid_date, index}}
    end
  end

  defp date?({_year, _month, _day} = date), do: match?({:ok, _}, civil_date(date))
  defp date?(_other), do: false

  @doc """
  Provenance and coverage of the embedded leap-second table.
  """
  @spec leap_second_table_info() :: leap_second_table()
  def leap_second_table_info do
    {source, first_mjd, last_mjd, entries} = NIF.leap_second_table_info()

    %{
      source: source,
      first_mjd: first_mjd,
      last_mjd: last_mjd,
      entries: entries
    }
  end

  @doc """
  Provenance and coverage of the embedded UT1/EOP table.
  """
  @spec ut1_coverage_info() :: ut1_coverage()
  def ut1_coverage_info do
    {source, first_mjd, last_mjd, first_jd_tt, last_jd_tt, entries} =
      NIF.ut1_coverage_info()

    %{
      source: source,
      first_mjd: first_mjd,
      last_mjd: last_mjd,
      first_jd_tt: first_jd_tt,
      last_jd_tt: last_jd_tt,
      entries: entries
    }
  end

  @doc "The supported time-scale atoms."
  @spec time_scales() :: [atom()]
  def time_scales, do: Map.keys(@time_scales)

  @doc false
  def scale_abbrev(scale) when is_atom(scale) do
    case Map.fetch(@time_scales, scale) do
      {:ok, abbrev} -> {:ok, abbrev}
      :error -> {:error, {:unknown_time_scale, scale}}
    end
  end

  def scale_abbrev(scale) when is_binary(scale) do
    upcased = String.upcase(scale)

    if upcased in Map.values(@time_scales) do
      {:ok, upcased}
    else
      {:error, {:unknown_time_scale, scale}}
    end
  end

  def scale_abbrev(scale), do: {:error, {:unknown_time_scale, scale}}

  @doc """
  Convert an epoch to the split Julian date `{:ok, {jd_whole, fraction}}`.

  The calendar arithmetic lives in `sidereon-core`
  (`sidereon_core::astro::time::civil::split_julian_date`); this module only
  marshals the epoch into civil `(year, month, day, hour, minute, second)`
  fields. A field the core cannot take is named rather than raised; see
  "Epoch refusals" below.

  ## Epoch refusals

  Every epoch helper here reads the fields it passes through the one check the
  IONEX epochs use, so a `NaiveDateTime` and a tuple holding the same fields are
  refused the same way:

    * `{:invalid_epoch_field, field, value}` - a `year`, `month`, `day`, `hour`
      or `minute` that is not an integer, or a `second` that is not a number,
    * `{:value_out_of_range, field, value}` - one of the first five outside the
      signed 32-bit range the core takes, a month outside 1 to 12, a day that the
      month does not have, or an integer `second` larger in magnitude than the
      largest finite double,
    * `:bad_epoch` - a value that is neither a `NaiveDateTime` nor a
      `{{year, month, day}, {hour, minute, second}}` tuple.
  """
  @spec epoch_to_split_jd(NaiveDateTime.t() | tuple()) :: {:ok, {float(), float()}} | {:error, epoch_error()}
  def epoch_to_split_jd(epoch) do
    with {:ok, {year, month, day, hour, minute, second}} <- civil_fields(epoch) do
      {:ok, NIF.civil_split_julian_date(year, month, day, hour, minute, second)}
    end
  end

  @doc """
  Seconds-of-day in `[0, 86400)`, formed from the epoch's clock fields, as
  `{:ok, seconds}`.

  Used by the Klobuchar diurnal term, which takes the GPS second-of-day
  directly. The arithmetic delegates to
  `sidereon_core::astro::time::civil::second_of_day`. Only the clock fields are
  read, so only `hour`, `minute` and `second` are checked; the refusals are
  those of `epoch_to_split_jd/1`.
  """
  @spec second_of_day(NaiveDateTime.t() | tuple()) :: {:ok, float()} | {:error, epoch_error()}
  def second_of_day(epoch) do
    with {:ok, {hour, minute, second}} <- clock_fields(epoch) do
      {:ok, NIF.civil_second_of_day(hour, minute, second)}
    end
  end

  @doc """
  Convert an epoch to integer seconds since the J2000 epoch (JD 2451545.0).

  A whole-second epoch yields an exact integer (the core returns the exact
  whole-second value, which is converted back to an integer here). Returns
  `{:ok, seconds}` or `{:error, :non_integer_second_epoch}` if the epoch carries
  a sub-second part, with the field refusals of `epoch_to_split_jd/1`. The
  continuous seconds come from `sidereon_core::astro::time::civil::j2000_seconds`.
  """
  @spec epoch_to_j2000_seconds(NaiveDateTime.t() | tuple()) ::
          {:ok, integer()} | {:error, epoch_error()}
  def epoch_to_j2000_seconds(%NaiveDateTime{} = ndt) do
    {micro, _precision} = ndt.microsecond

    if micro == 0 do
      epoch_to_j2000_seconds({{ndt.year, ndt.month, ndt.day}, {ndt.hour, ndt.minute, ndt.second}})
    else
      {:error, :non_integer_second_epoch}
    end
  end

  def epoch_to_j2000_seconds({{_year, _month, _day}, {_hour, _minute, second}} = epoch) when is_integer(second) do
    with {:ok, {year, month, day, hour, minute, second}} <- civil_fields(epoch) do
      {:ok, trunc(NIF.civil_j2000_seconds(year, month, day, hour, minute, second))}
    end
  end

  def epoch_to_j2000_seconds(_other), do: {:error, :non_integer_second_epoch}

  @doc """
  Convert an epoch to continuous floating-point seconds since J2000.

  Unlike `epoch_to_j2000_seconds/1`, this accepts sub-second `NaiveDateTime`
  values and tuple epochs with a floating-point seconds field. Delegates to
  `sidereon_core::astro::time::civil::j2000_seconds`. Returns `{:ok, seconds}`
  or the refusals of `epoch_to_split_jd/1`; a value of another shape is
  `{:error, :non_integer_second_epoch}`.
  """
  @spec epoch_to_j2000_seconds_fractional(NaiveDateTime.t() | tuple()) ::
          {:ok, float()} | {:error, epoch_error()}
  def epoch_to_j2000_seconds_fractional(%NaiveDateTime{} = epoch), do: j2000_seconds_fractional(epoch)

  def epoch_to_j2000_seconds_fractional({{_year, _month, _day}, {_hour, _minute, _second}} = epoch),
    do: j2000_seconds_fractional(epoch)

  def epoch_to_j2000_seconds_fractional(_other), do: {:error, :non_integer_second_epoch}

  @doc "Build an exact epoch label from a civil time value."
  @spec exact_epoch(NaiveDateTime.t() | tuple()) :: {:ok, ExactEpoch.t()} | {:error, term()}
  def exact_epoch(epoch) do
    with {:ok, {year, month, day, hour, minute, second}} <- civil_fields(epoch) do
      ExactEpoch.from_civil(year, month, day, hour, minute, second)
    end
  end

  @doc """
  Fractional day-of-year of the epoch, as `{:ok, day}` with the `float` the
  Niell troposphere seasonal term consumes.

  January 1 00:00 is 1.0. The continuous day-of-year comes from
  `sidereon_core::astro::time::civil::day_of_year`, matching the crate's
  fractional `SolveInputs.day_of_year` convention, so the SPP troposphere and
  `Sidereon.GNSS.Troposphere` agree for the same epoch. The refusals are those
  of `epoch_to_split_jd/1`.
  """
  @spec day_of_year(NaiveDateTime.t() | tuple()) :: {:ok, float()} | {:error, epoch_error()}
  def day_of_year(epoch) do
    with {:ok, {year, month, day, hour, minute, second}} <- civil_fields(epoch) do
      {:ok, NIF.civil_day_of_year(year, month, day, hour, minute, second)}
    end
  end

  @doc """
  Validated UTC instant for an epoch, as the split Julian date `{jd_whole, fraction}`.

  Delegates to `sidereon_core::astro::time::model::Instant::from_utc_civil`, the
  entry the ionosphere/troposphere delay dispatchers build their `epoch` argument
  from. Unlike `epoch_to_split_jd/1`, this runs the core's `JulianDateSplit`
  guard, so an out-of-day clock field is rejected as `{:error, :invalid_instant}`
  rather than producing an out-of-range fraction. A field the core cannot take
  is refused as in `epoch_to_split_jd/1`.

      iex> {:ok, {jd_whole, _fraction}} =
      ...>   Sidereon.GNSS.Time.utc_instant_split({{2020, 6, 25}, {12, 0, 0}})
      iex> jd_whole
      2_459_025.5
  """
  @spec utc_instant_split(NaiveDateTime.t() | tuple()) ::
          {:ok, {float(), float()}} | {:error, term()}
  def utc_instant_split(epoch) do
    with {:ok, {year, month, day, hour, minute, second}} <- civil_fields(epoch) do
      NIF.civil_utc_instant_split(year, month, day, hour, minute, second)
    end
  end

  @typedoc """
  The complete `TimeModelError::InvalidInput` detail returned by the detailed
  UTC split endpoint. `family` is `TimeModelError`, `kind` is
  `TIME_MODEL_INVALID_INPUT`, and `field`/`reason` preserve the core values.
  The family and kind fields are strings with those fixed values; they use
  `String.t()` because Elixir typespecs cannot express binary-string literals.
  """
  @type time_model_error_detail() :: %{
          required(:family) => String.t(),
          required(:kind) => String.t(),
          required(:message) => String.t(),
          required(:field) => String.t(),
          required(:reason) => String.t(),
          required(:debug) => nil
        }

  @doc """
  Typed counterpart to `utc_instant_split/1` that returns the full core time-model
  refusal detail while retaining the legacy endpoint's `:invalid_instant` result.
  """
  @spec utc_instant_split_detailed(NaiveDateTime.t() | tuple()) ::
          {:ok, {float(), float()}}
          | {:error, {:invalid_input, time_model_error_detail()}}
          | {:error, {:invalid_epoch_field, atom(), term()}}
          | {:error, {:value_out_of_range, atom(), integer() | float()}}
          | {:error, :bad_epoch}
  def utc_instant_split_detailed(epoch) do
    with {:ok, {year, month, day, hour, minute, second}} <- civil_fields(epoch) do
      NIF.civil_utc_instant_split_detailed(year, month, day, hour, minute, second)
    end
  end

  defp j2000_seconds_fractional(epoch) do
    with {:ok, {year, month, day, hour, minute, second}} <- civil_fields(epoch) do
      {:ok, NIF.civil_j2000_seconds(year, month, day, hour, minute, second)}
    end
  end

  # Marshal an epoch into civil `(year, month, day, hour, minute, second)` fields
  # with a floating-point seconds component (sub-second microseconds folded in),
  # after checking each against the parameter the core takes it as.
  @doc false
  def civil_fields(%NaiveDateTime{} = ndt) do
    with :ok <- CivilFields.calendar(ndt),
         :ok <- CivilFields.date(ndt.year, ndt.month, ndt.day) do
      {micro, _precision} = ndt.microsecond
      {:ok, {ndt.year, ndt.month, ndt.day, ndt.hour, ndt.minute, ndt.second + micro / 1_000_000.0}}
    end
  end

  def civil_fields({{year, month, day}, {hour, minute, second}} = epoch) do
    with :ok <- CivilFields.calendar(epoch),
         :ok <- CivilFields.date(year, month, day),
         {:ok, second} <- float_second(second) do
      {:ok, {year, month, day, hour, minute, second}}
    end
  end

  def civil_fields(_other), do: {:error, :bad_epoch}

  # The clock fields alone, for a helper that reads no date.
  defp clock_fields(%NaiveDateTime{} = ndt) do
    with :ok <- CivilFields.clock(ndt) do
      {micro, _precision} = ndt.microsecond
      {:ok, {ndt.hour, ndt.minute, ndt.second + micro / 1_000_000.0}}
    end
  end

  defp clock_fields({{_year, _month, _day}, {hour, minute, second}} = epoch) do
    with :ok <- CivilFields.clock(epoch),
         {:ok, second} <- float_second(second) do
      {:ok, {hour, minute, second}}
    end
  end

  defp clock_fields(_other), do: {:error, :bad_epoch}

  defp float_second(second) do
    case Numeric.float(second) do
      {:ok, float} -> {:ok, float}
      {:out_of_range, value} -> {:error, {:value_out_of_range, :second, value}}
      :not_a_number -> {:error, {:invalid_epoch_field, :second, second}}
    end
  end

  @doc "Return TDB minus TT in seconds at TT seconds past J2000."
  @spec tdb_minus_tt_seconds(number()) :: float() | {:error, {:invalid_input, :epoch}}
  def tdb_minus_tt_seconds(epoch) do
    with {:ok, epoch} <- finite_epoch(epoch), do: NIF.tdb_minus_tt_seconds(epoch)
  end

  @doc "Convert TT seconds past J2000 to TDB seconds past J2000."
  @spec tdb_from_tt_j2000_seconds(number()) :: float() | {:error, {:invalid_input, :epoch}}
  def tdb_from_tt_j2000_seconds(epoch) do
    with {:ok, epoch} <- finite_epoch(epoch), do: NIF.tdb_from_tt_j2000_seconds(epoch)
  end

  @doc "Convert TDB seconds past J2000 to TT seconds past J2000."
  @spec tt_from_tdb_j2000_seconds(number()) :: float() | {:error, {:invalid_input, :epoch}}
  def tt_from_tdb_j2000_seconds(epoch) do
    with {:ok, epoch} <- finite_epoch(epoch), do: NIF.tt_from_tdb_j2000_seconds(epoch)
  end

  @doc """
  Evaluate `Sidereon.EOP.TimeScales` at a UTC calendar instant using caller-loaded
  `Sidereon.EOP.TimeTables`.
  """
  @spec time_scales_from_utc_with_tables(
          TimeTables.t(),
          integer(),
          integer(),
          integer(),
          integer(),
          integer(),
          number(),
          :strict | :permissive
        ) ::
          {:ok, %{time_scales: TimeScales.t(), degraded: :before_coverage | :after_coverage | nil}}
          | {:error, FrameTransformError.t()}
  def time_scales_from_utc_with_tables(
        tables,
        year,
        month,
        day,
        hour,
        minute,
        second,
        validity \\ CoreDefaults.get(:time_tables, :validity)
      ) do
    Sidereon.EOP.time_scales_from_utc_with_tables(
      tables,
      year,
      month,
      day,
      hour,
      minute,
      second,
      validity
    )
  end

  @doc """
  Evaluate `Sidereon.EOP.TimeScales` at a calendar instant labelled in `scale`
  using caller-loaded `Sidereon.EOP.TimeTables`.
  """
  @spec time_scales_from_scale_validated_with_tables(
          TimeTables.t(),
          time_scale(),
          integer(),
          integer(),
          integer(),
          integer(),
          integer(),
          number(),
          :strict | :permissive
        ) ::
          {:ok, %{time_scales: TimeScales.t(), degraded: :before_coverage | :after_coverage | nil}}
          | {:error, FrameTransformError.t()}
  def time_scales_from_scale_validated_with_tables(
        tables,
        scale,
        year,
        month,
        day,
        hour,
        minute,
        second,
        validity \\ CoreDefaults.get(:time_tables, :validity)
      ) do
    Sidereon.EOP.time_scales_from_scale_validated_with_tables(
      tables,
      scale,
      year,
      month,
      day,
      hour,
      minute,
      second,
      validity
    )
  end

  @doc """
  Evaluate `Sidereon.EOP.TimeScales` from a split TT Julian date
  (`jd_whole + tt_fraction`). See `Sidereon.EOP.time_scales_from_tt_split/2`.
  """
  @spec time_scales_from_tt_split(number(), number()) ::
          {:ok, TimeScales.t()} | {:error, FrameTransformError.t()}
  defdelegate time_scales_from_tt_split(jd_whole, tt_fraction), to: Sidereon.EOP

  @doc """
  Coverage-policy-enforced variant of `time_scales_from_tt_split/2`. See
  `Sidereon.EOP.time_scales_from_tt_split_validated/3`.
  """
  @spec time_scales_from_tt_split_validated(number(), number(), :strict | :permissive) ::
          {:ok, %{time_scales: TimeScales.t(), degraded: :before_coverage | :after_coverage | nil}}
          | {:error, FrameTransformError.t()}
  def time_scales_from_tt_split_validated(jd_whole, tt_fraction, validity \\ CoreDefaults.get(:time_tables, :validity)) do
    Sidereon.EOP.time_scales_from_tt_split_validated(jd_whole, tt_fraction, validity)
  end

  @doc """
  The time scales of an instant, with UT1 from a table.

  `time` is a `DateTime`, a `NaiveDateTime` or a civil tuple in UTC, an instant in any scale
  (see `Sidereon.GNSS.Time.Instant`), or a Unix time `{:unix_second, count}`,
  `{:unix_microsecond, count}` or `{:unix_nanosecond, count}`.

  ## Options

    * `:tables` - a `Sidereon.EOP.TimeTables`; the built-in tables without it.
    * `:validity` - `:strict` (default) refuses an instant outside the UT1 table,
      `:permissive` uses the long-term UT1 there and names the side in `:degraded`.
  """
  @spec time_scales_at(DateTime.t() | NaiveDateTime.t() | tuple(), keyword()) ::
          {:ok, %{time_scales: TimeScales.t(), degraded: :before_coverage | :after_coverage | nil}}
          | {:error, FrameTransformError.t() | {:invalid_option, atom()}}
  @option_keys [:tables, :validity]
  def time_scales_at(time, opts \\ []) do
    with {:ok, tables} <- tables_option(opts),
         {:ok, validity} <- EOP.validity_option(opts),
         {:ok, time} <- time_term(time) do
      case NIF.time_scales_at(time, tables, validity) do
        {:ok, {scales, side}} -> {:ok, %{time_scales: struct!(TimeScales, scales), degraded: side}}
        {:error, details} -> {:error, struct!(FrameTransformError, details)}
      end
    end
  end

  @doc """
  Check a TT Julian date against the UT1 table before a computation.

  Returns `{:ok, nil}` inside the table. Outside it `:strict` returns an error of kind
  `:ut1_outside_coverage` and `:permissive` `{:ok, :before_coverage}` or
  `{:ok, :after_coverage}`. The options are those of `time_scales_at/2`.
  """
  @spec check_ut1_coverage(number(), keyword()) ::
          {:ok, :before_coverage | :after_coverage | nil}
          | {:error, FrameTransformError.t() | {:invalid_option, atom()} | {:invalid_input, :jd_tt}}
  @option_keys [:tables, :validity]
  def check_ut1_coverage(jd_tt, opts \\ []) do
    with {:ok, tables} <- tables_option(opts),
         {:ok, validity} <- EOP.validity_option(opts),
         {:ok, jd_tt} <- finite(jd_tt, :jd_tt) do
      with {:error, details} <- NIF.check_ut1_coverage_at(jd_tt, tables, validity),
           do: {:error, struct!(FrameTransformError, details)}
    end
  end

  defp tables_option(opts) do
    case Keyword.get(opts, :tables) do
      nil -> {:ok, nil}
      %TimeTables{handle: handle} -> {:ok, handle}
      _other -> {:error, {:invalid_option, :tables}}
    end
  end

  defp time_term({unit, count}) when unit in [:unix_second, :unix_microsecond, :unix_nanosecond] do
    with {:ok, count} <- Numbers.integer(count, :i128, on_error: fn _ -> not_a_time() end), do: {:ok, {unit, count}}
  end

  # A leap second and a fraction of a microsecond are kept in the fields.
  defp time_term({{_, _, _} = date, {hour, minute, second}}) when is_float(second),
    do: time_term({:utc_civil, elem(date, 0), elem(date, 1), elem(date, 2), hour, minute, second})

  defp time_term(time) when is_struct(time) or tuple_size(time) == 2,
    do: Terms.utc_datetime_nif_tuple(time, fn _ -> not_a_time() end)

  defp time_term(time) when is_tuple(time), do: Terms.gnss_instant(time, fn _ -> not_a_time() end)
  defp time_term(_time), do: {:error, not_a_time()}

  defp not_a_time do
    %FrameTransformError{
      kind: :invalid_input,
      detail: %{field: "time", reason: "is not an instant"},
      message: "time is not an instant"
    }
  end

  @doc "Convert a TT Julian date to TCG."
  @spec tt_to_tcg_jd(number()) :: float() | {:error, {:invalid_input, :jd}}
  def tt_to_tcg_jd(jd), do: coordinate_scale_jd("TT", "TCG", jd)

  @doc "Convert a TCG Julian date to TT."
  @spec tcg_to_tt_jd(number()) :: float() | {:error, {:invalid_input, :jd}}
  def tcg_to_tt_jd(jd), do: coordinate_scale_jd("TCG", "TT", jd)

  @doc "Convert a TDB Julian date to TCB."
  @spec tdb_to_tcb_jd(number()) :: float() | {:error, {:invalid_input, :jd}}
  def tdb_to_tcb_jd(jd), do: coordinate_scale_jd("TDB", "TCB", jd)

  @doc "Convert a TCB Julian date to TDB."
  @spec tcb_to_tdb_jd(number()) :: float() | {:error, {:invalid_input, :jd}}
  def tcb_to_tdb_jd(jd), do: coordinate_scale_jd("TCB", "TDB", jd)

  defp coordinate_scale_jd(from, to, jd) do
    with {:ok, jd} <- finite(jd, :jd), do: NIF.coordinate_scale_jd(from, to, jd)
  end

  @doc "Add seconds to a Julian date in two parts; the fraction of the result is in `[0, 1)`."
  @spec julian_date_add_seconds(jd_parts(), number()) :: {:ok, {float(), float()}} | {:error, {:invalid_input, atom()}}
  def julian_date_add_seconds(date, seconds) do
    with {:ok, date} <- jd_pair(date, :julian_date),
         {:ok, seconds} <- finite(seconds, :seconds),
         do: {:ok, NIF.julian_date_add_seconds(date, seconds)}
  end

  @doc "The seconds from the Julian date `earlier` to `later`, both in two parts."
  @spec seconds_between_julian_dates(jd_parts(), jd_parts()) :: {:ok, float()} | {:error, {:invalid_input, atom()}}
  def seconds_between_julian_dates(later, earlier) do
    with {:ok, later} <- jd_pair(later, :later),
         {:ok, earlier} <- jd_pair(earlier, :earlier),
         do: {:ok, NIF.seconds_between_julian_dates(later, earlier)}
  end

  @doc "The calendar time of a Julian date in two parts, as `{{year, month, day}, {hour, minute, second}}`."
  @spec civil_from_julian_date(jd_parts()) ::
          {:ok, {{integer(), 1..12, 1..31}, {0..23, 0..59, float()}}} | {:error, {:invalid_input, atom()}}
  def civil_from_julian_date(date) do
    with {:ok, date} <- jd_pair(date, :julian_date), do: {:ok, NIF.civil_from_julian_date(date)}
  end

  @doc "The calendar time of whole seconds since the J2000 epoch, without a leap second."
  @spec civil_from_j2000_seconds(integer()) ::
          {:ok, {{integer(), 1..12, 1..31}, {0..23, 0..59, 0..59}}} | {:error, {:invalid_input, :seconds}}
  def civil_from_j2000_seconds(seconds) do
    with {:ok, seconds} <- Numbers.integer(seconds, :i64, on_error: fn _ -> {:invalid_input, :seconds} end),
         do: {:ok, NIF.civil_from_j2000_seconds(seconds)}
  end

  @doc "The Julian day number of a calendar date. A month or a day that the calendar does not have is refused."
  @spec julian_day_number(integer(), integer(), integer()) :: {:ok, integer()} | {:error, {:invalid_input, atom()}}
  def julian_day_number(year, month, day) do
    with {:ok, {year, month, day}} <- civil_date({year, month, day}),
         do: {:ok, NIF.civil_julian_day_number(year, month, day)}
  end

  @doc "The calendar date of a Julian day number."
  @spec civil_from_julian_day_number(integer()) ::
          {:ok, {integer(), 1..12, 1..31}} | {:error, {:invalid_input, :julian_day_number}}
  def civil_from_julian_day_number(number) do
    with {:ok, number} <- Numbers.integer(number, :i64, on_error: fn _ -> {:invalid_input, :julian_day_number} end),
         do: {:ok, NIF.civil_from_julian_day_number(number)}
  end

  @doc """
  Whether the epoch label `label_s` states the instant `time_s`, both in seconds since J2000.

  `time_s` counts in `scale`. The label agrees if it is that count, or the same instant in
  GPS time, UTC, BeiDou time or TAI, within 0.1 ms. TDB, TCG and TCB differ from TT by a
  value that changes, and agree within 0.01 s, 2 s and 45 s. Without a scale `time_s` can
  be in any of the four, or in GLONASS time.
  """
  @spec label_states_time?(number(), number(), time_scale() | nil) :: {:ok, boolean()} | {:error, term()}
  def label_states_time?(label_s, time_s, scale \\ nil) do
    with {:ok, label_s} <- finite(label_s, :label_s),
         {:ok, time_s} <- finite(time_s, :time_s),
         {:ok, scale} <- if(is_nil(scale), do: {:ok, nil}, else: scale_abbrev(scale)),
         do: {:ok, NIF.time_label_states_time(label_s, time_s, scale)}
  end

  defp jd_pair(date, field), do: Numbers.finite_pair(date, on_error: fn _ -> {:invalid_input, field} end)

  defp finite(value, field), do: Numbers.finite_float(value, on_error: fn _ -> {:invalid_input, field} end)

  defp finite_epoch(epoch), do: Numbers.finite_float(epoch, on_error: fn _ -> {:invalid_input, :epoch} end)

  defp civil_date({year, month, day}) do
    case CivilFields.date(year, month, day) do
      :ok -> {:ok, {year, month, day}}
      {:error, {_kind, field, _value}} -> {:error, {:invalid_input, field}}
    end
  end
end

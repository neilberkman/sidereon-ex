defmodule Sidereon.GNSS.TimeInstantTest do
  use ExUnit.Case, async: true

  alias Sidereon.EOP.LeapSecondEntry
  alias Sidereon.EOP.TimeScales
  alias Sidereon.EOP.TimeTables
  alias Sidereon.EOP.Ut1Entry
  alias Sidereon.GNSS.Time
  alias Sidereon.GNSS.Time.ConversionError
  alias Sidereon.GNSS.Time.Instant
  alias Sidereon.Iers2010EarthOrientationProvider.FrameTransformError

  doctest Instant

  @calendar {{2020, 6, 25}, {9, 0, 0.5}}

  test "a calendar time comes back from every form of an instant" do
    {:ok, instant} = Instant.from_calendar(:gpst, @calendar)
    assert {:ok, %{scale: "GPST", date: {2020, 6, 25}, time: {9, 0, 0.5}}} = Instant.to_calendar(instant)

    {:ok, %{week: week, tow_s: tow_s}} = Instant.to_gnss_week(instant)
    {:ok, from_week} = Instant.from_gnss_week(:gpst, week, tow_s)
    {:ok, date} = Instant.to_julian_date(instant)
    {:ok, from_date} = Instant.from_julian_date(:gpst, date)
    {:ok, seconds} = Instant.to_j2000_seconds(instant)
    {:ok, from_seconds} = Instant.from_j2000_seconds(:gpst, seconds)
    {:ok, nanoseconds} = Instant.to_unix(instant, :nanosecond)
    {:ok, from_unix} = Instant.from_unix(:gpst, nanoseconds, :nanosecond)
    {:ok, {2020, day}} = Instant.to_day_of_year(instant)
    assert {:ok, ^day} = Time.day_of_year(@calendar)

    for again <- [from_week, from_date, from_seconds, from_unix] do
      assert {:ok, %{scale: "GPST", date: {2020, 6, 25}, time: {9, 0, second}}} = Instant.to_calendar(again)
      assert_in_delta second, 0.5, 1.0e-4
    end

    {:ok, from_day} = Instant.from_day_of_year(:gpst, 2020, 177)
    assert {:ok, %{date: {2020, 6, 25}, time: {0, 0, +0.0}}} = Instant.to_calendar(from_day)
  end

  test "whole seconds take a stated rounding and are refused without one" do
    {:ok, half} = Instant.from_calendar(:tt, @calendar)
    {:ok, whole} = Time.epoch_to_j2000_seconds({{2020, 6, 25}, {9, 0, 0}})

    assert {:error, %ConversionError{kind: :not_whole_unit}} = Instant.to_whole_j2000_seconds(half)
    assert {:ok, ^whole} = Instant.to_whole_j2000_seconds(half, rounding: :floor)
    assert Instant.to_whole_j2000_seconds(half, rounding: :nearest) == {:ok, whole + 1}
    assert {:error, {:invalid_option, :rounding}} = Instant.to_whole_j2000_seconds(half, rounding: :up)
    {:ok, exact} = Instant.from_j2000_seconds(:tt, whole)
    assert {:ok, ^whole} = Instant.to_whole_j2000_seconds(exact)
  end

  test "a leap second is refused or counted as the second after it" do
    leap = {:utc_civil, 2016, 12, 31, 23, 59, 60.0}
    next = DateTime.to_unix(~U[2017-01-01 00:00:00Z])

    assert {:error, %ConversionError{kind: :invalid_leap_second, scale: "UTC"}} = Instant.to_utc_unix(leap)
    assert {:ok, ^next} = Instant.to_utc_unix(leap, :second, leap_second: :following_second)
    assert {:error, {:unsupported_option, :rounding}} = Instant.to_utc_unix(leap, :nanosecond, rounding: :floor)
  end

  test "unix time counts in the scale itself or in UTC" do
    time = ~U[2020-06-25 09:00:00Z]
    unix = DateTime.to_unix(time)
    {:ok, gps} = Instant.from_utc_unix(:gpst, unix)
    {:ok, offset} = Time.timescale_offset_at(:utc, :gpst, 2_459_026.0)

    assert {:ok, ^unix} = Instant.to_utc_unix(gps)
    assert Instant.to_unix(gps) == {:ok, unix + round(offset)}
    assert {:ok, ^unix} = Instant.to_unix(time)
    assert Instant.to_utc_unix(gps, :microsecond) == {:ok, unix * 1_000_000}
    assert {:error, %ConversionError{field: "unit"}} = Instant.from_unix(:gpst, unix, :minute)
  end

  test "weeks are normalized, unrolled and taken from a date" do
    assert {:ok, %{week: 2112, tow_s: 1.0}} = Instant.normalize_gnss_week(:gpst, 2111, 604_801)
    assert {:ok, %{week: 2110, tow_s: 604_799.0}} = Instant.normalize_gnss_week(:gpst, 2111, -1)
    assert {:ok, 2111} = Instant.gnss_week_of_date(:gpst, {2020, 6, 25})
    assert {:ok, 378_000.0} = Instant.seconds_of_week({2020, 6, 25}, {9, 0, 0})
    assert {:ok, {2.0, 5.0}} = Instant.split_week_seconds(2 * 604_800 + 5)
    assert Instant.gnss_week_epoch(:gpst) == Time.julian_day_number(1980, 1, 6)
    assert {:ok, 2111} = Instant.unrolled_gnss_week(:gpst, 2111 - 2 * 1024, 2)

    assert {:error, %ConversionError{field: "scale"}} = Instant.gnss_week_epoch(:utc)
    assert {:error, %ConversionError{}} = Instant.gnss_week_of_date(:gpst, {1979, 1, 1})
    assert {:error, %ConversionError{field: "date"}} = Instant.seconds_of_week({2020, 13, 1}, {0, 0, 0})
    assert {:error, %ConversionError{field: "week"}} = Instant.from_gnss_week(:gpst, -1, 0.0)
    assert {:error, %ConversionError{field: "tow_s"}} = Instant.from_gnss_week(:gpst, 1, nil)
    assert {:error, {:unknown_time_scale, :ut1}} = Instant.from_gnss_week(:ut1, 1, 0.0)
  end

  test "an instant that is none and a date outside the calendar are refused" do
    assert {:error, %ConversionError{kind: :invalid_input, field: "instant"}} = Instant.to_calendar(:now)
    assert {:error, %ConversionError{}} = Instant.from_calendar(:tt, {{2020, 13, 1}, {0, 0, 0}})
    assert {:error, %ConversionError{field: "month"}} = Instant.from_calendar(:tt, {{2020, 300, 1}, {0, 0, 0}})
    assert {:error, %ConversionError{message: message}} = Instant.from_julian_date(:tt, 1.0)
    assert is_binary(message)
  end

  test "the scales of an instant are the same from every form of it" do
    time = ~U[2020-06-25 09:00:00Z]
    {:ok, %{time_scales: %TimeScales{} = scales, degraded: nil}} = Time.time_scales_at(time)

    assert {:ok, %{time_scales: ^scales}} = Time.time_scales_at({:unix_second, DateTime.to_unix(time)})

    assert {:ok, %{time_scales: ^scales}} =
             Time.time_scales_at({:unix_microsecond, DateTime.to_unix(time, :microsecond)})

    assert {:ok, %{time_scales: ^scales}} = Time.time_scales_at({:unix_nanosecond, DateTime.to_unix(time, :nanosecond)})
    assert {:ok, %{time_scales: ^scales}} = Time.time_scales_at({{2020, 6, 25}, {9, 0, 0.0}})

    {:ok, date} = TimeScales.julian_date(scales, :tt)
    {:ok, instant} = Instant.from_julian_date(:tt, date)
    {:ok, %{time_scales: from_tt}} = Time.time_scales_at(instant)
    assert_in_delta from_tt.jd_ut1, scales.jd_ut1, 1.0e-9

    {:ok, {whole, fraction}} = TimeScales.julian_date(scales, :tcg)
    assert_in_delta whole + fraction, Time.tt_to_tcg_jd(scales.jd_tt), 1.0e-8
    {:ok, {whole, fraction}} = TimeScales.julian_date(scales, :tcb)
    assert_in_delta whole + fraction, Time.tdb_to_tcb_jd(scales.jd_tdb), 1.0e-8
  end

  test "an instant outside the UT1 table is refused or named" do
    before = ~U[1965-01-01 00:00:00Z]
    assert {:error, %FrameTransformError{kind: :ut1_outside_coverage}} = Time.time_scales_at(before)
    assert {:ok, %{degraded: :before_coverage}} = Time.time_scales_at(before, validity: :permissive)
    assert {:error, {:invalid_option, :validity}} = Time.time_scales_at(before, validity: :loose)
    assert {:error, {:invalid_option, :tables}} = Time.time_scales_at(before, tables: [])
    assert {:error, %FrameTransformError{kind: :invalid_input}} = Time.time_scales_at(:now)

    %{first_jd_tt: first, last_jd_tt: last} = Time.ut1_coverage_info()
    assert {:ok, nil} = Time.check_ut1_coverage(first + 1)
    assert {:error, %FrameTransformError{kind: :ut1_outside_coverage}} = Time.check_ut1_coverage(last + 1)
    assert {:ok, :after_coverage} = Time.check_ut1_coverage(last + 1, validity: :permissive)
  end

  test "own tables replace the built-in ones" do
    {:ok, tables} =
      TimeTables.new(
        [%LeapSecondEntry{mjd: 57_754, tai_utc: 37.0}],
        for(mjd <- 59_020..59_030, do: %Ut1Entry{mjd: mjd, ut1_utc: 0.25})
      )

    {:ok, %{time_scales: scales}} = Time.time_scales_at(~U[2020-06-25 09:00:00Z], tables: tables)
    assert_in_delta (scales.jd_ut1 - 2_459_025.875) * 86_400, 0.25, 1.0e-3
    assert {:ok, nil} = Time.check_ut1_coverage(scales.jd_tt, tables: tables)
    assert {:ok, :after_coverage} = Time.check_ut1_coverage(scales.jd_tt + 30, tables: tables, validity: :permissive)
  end

  test "coordinate time scales and split Julian dates are each other's inverse" do
    jd = 2_459_025.875
    assert_in_delta Time.tcg_to_tt_jd(Time.tt_to_tcg_jd(jd)), jd, 1.0e-9
    assert_in_delta Time.tcb_to_tdb_jd(Time.tdb_to_tcb_jd(jd)), jd, 1.0e-9
    assert Time.tdb_to_tcb_jd(jd) > Time.tt_to_tcg_jd(jd)
    assert {:error, {:invalid_input, :jd}} = Time.tt_to_tcg_jd("now")

    date = {2_459_025.5, 0.875}
    {:ok, {2_459_026.5, _} = later} = Time.julian_date_add_seconds(date, 43_200)
    assert {:ok, seconds} = Time.seconds_between_julian_dates(later, date)
    assert_in_delta seconds, 43_200.0, 1.0e-9
    assert {:ok, {{2020, 6, 25}, {21, 0, +0.0}}} = Time.civil_from_julian_date(date)
    assert {:ok, {{2000, 1, 1}, {12, 0, 5}}} = Time.civil_from_j2000_seconds(5)
    {:ok, number} = Time.julian_day_number(2020, 6, 25)
    assert {:ok, {2020, 6, 25}} = Time.civil_from_julian_day_number(number)
    assert {:error, {:invalid_input, :julian_date}} = Time.civil_from_julian_date(5)
  end

  test "a label states a time in one of the scales of observation files" do
    assert {:ok, true} = Time.label_states_time?(646_315_200.0, 646_315_200.0, :gpst)
    # GPS time and TT differ by 51.184 s.
    assert {:ok, true} = Time.label_states_time?(646_315_200.0, 646_315_251.184, :tt)
    assert {:ok, false} = Time.label_states_time?(646_315_200.0, 646_315_251.184, :gpst)
    assert {:ok, false} = Time.label_states_time?(646_315_200.0, 646_315_260.0)
    assert {:error, {:invalid_input, :label_s}} = Time.label_states_time?(nil, 0.0)
  end
end

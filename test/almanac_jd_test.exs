defmodule Sidereon.Astro.AlmanacJdTest do
  use ExUnit.Case, async: true

  alias Sidereon.Astro.Almanac
  alias Sidereon.Test.CoreGolden

  defp golden, do: CoreGolden.load("astro_47.json")["almanac_jd"]

  defp assert_same_bits(actual, expected_hex), do: assert(CoreGolden.bits(actual) == CoreGolden.bits(expected_hex))

  test "seasons_jd, moon_phases_jd, moon_phase_deg_jd, and lunar_solar_eclipses_jd match core bit-for-bit" do
    ref = golden()
    w_2025 = {{2_460_676.5, 0.0}, {2_461_041.5, 0.0}}

    assert {:ok, seasons_tt} = Almanac.seasons_jd(:tt, w_2025)
    assert length(seasons_tt) == ref["seasons_tt_count"]
    s0 = hd(seasons_tt)
    assert s0.scale == :tt
    assert s0.kind == :march_equinox
    {w, f} = s0.time_jd
    assert_same_bits(w, ref["seasons_tt_0"]["jd_whole"])
    assert_same_bits(f, ref["seasons_tt_0"]["fraction"])

    assert {:ok, seasons_tdb} = Almanac.seasons_jd(:tdb, w_2025)
    assert hd(seasons_tdb).scale == :tdb
    {wt, ft} = hd(seasons_tdb).time_jd
    assert_same_bits(wt, ref["seasons_tdb_0"]["jd_whole"])
    assert_same_bits(ft, ref["seasons_tdb_0"]["fraction"])

    # The first year of the span of the analytic series
    assert {:ok, seasons_first} = Almanac.seasons_jd(:tt, {{2_378_495.0, 0.0}, {2_378_860.0, 0.0}})
    assert length(seasons_first) == ref["seasons_first_count"]
    {wn, fn_} = hd(seasons_first).time_jd
    assert_same_bits(wn, ref["seasons_first_0"]["jd_whole"])
    assert_same_bits(fn_, ref["seasons_first_0"]["fraction"])

    assert {:ok, phases} = Almanac.moon_phases_jd(:tt, {{2_460_676.5, 0.0}, {2_460_706.5, 0.0}})
    assert length(phases) == ref["phases_tt_count"]
    {pw, pf} = hd(phases).time_jd
    assert_same_bits(pw, ref["phases_tt_0"]["jd_whole"])
    assert_same_bits(pf, ref["phases_tt_0"]["fraction"])

    assert {:ok, deg} = Almanac.moon_phase_deg_jd(:tdb, {2_460_690.5, 0.25})
    assert_same_bits(deg, ref["phase_deg_tdb"])

    assert {:ok, eclipses} = Almanac.lunar_solar_eclipses_jd(:tt, w_2025)
    assert length(eclipses) == ref["eclipses_tt_count"]
    e0 = hd(eclipses)
    assert e0.scale == :tt
    {ew, ef} = e0.maximum_time_jd
    assert_same_bits(ew, ref["eclipses_tt_0"]["jd_whole"])
    assert_same_bits(ef, ref["eclipses_tt_0"]["fraction"])
    assert_same_bits(e0.magnitude, ref["eclipses_tt_0"]["magnitude"])
    assert_same_bits(e0.gamma, ref["eclipses_tt_0"]["gamma"])

    # Domain bounds and non-finite inputs are rejected cleanly
    assert {:error, _} = Almanac.seasons_jd(:tt, {{2.0e9, 0.0}, {2.0e9 + 10.0, 0.0}})
    assert {:error, _} = Almanac.moon_phase_deg_jd(:tt, {:nan, 0.0})
    assert {:error, _} = Almanac.moon_phase_deg_jd(:utc, {2_460_690.5, 0.0})
  end

  test "searches take the step and the tolerance of the core unless they are stated" do
    station = {52.0, 13.0, 0.0}
    window = {~U[2024-03-01 00:00:00Z], ~U[2024-05-01 00:00:00Z]}
    stated = [step_seconds: 86_400.0, time_tolerance_seconds: 1.0]

    for search <- [:seasons, :moon_phases, :lunar_solar_eclipses] do
      assert {:ok, [_ | _]} = found = apply(Almanac, search, [window, []])
      assert apply(Almanac, search, [window, stated]) == found
    end

    transits = &Almanac.meridian_transits(:sun, station, {~U[2024-03-01 00:00:00Z], ~U[2024-03-03 00:00:00Z]}, &1)
    assert {:ok, [_ | _]} = found = transits.([])
    assert transits.(step_seconds: 1_800.0, time_tolerance_seconds: 1.0) == found
  end

  test "the analytic source refuses dates outside two centuries around J2000.0" do
    first = 2_378_495.0
    last = 2_524_595.0

    for {from, to} <- [{first - 1.0, first + 30.0}, {last - 30.0, last + 1.0}, {-100_000.5, -99_635.5}] do
      window = {{from, 0.0}, {to, 0.0}}
      assert {:error, _} = Almanac.seasons_jd(:tt, window)
      assert {:error, _} = Almanac.moon_phases_jd(:tt, window)
      assert {:error, _} = Almanac.lunar_solar_eclipses_jd(:tt, window)
    end

    assert {:ok, _} = Almanac.moon_phases_jd(:tt, {{first, 0.0}, {first + 30.0, 0.0}})
    assert {:ok, _} = Almanac.moon_phases_jd(:tt, {{last - 30.0, 0.0}, {last, 0.0}})
    assert {:ok, _} = Almanac.moon_phase_deg_jd(:tt, {first, 0.0})
    assert {:ok, _} = Almanac.moon_phase_deg_jd(:tt, {last, 0.0})
    assert {:error, _} = Almanac.moon_phase_deg_jd(:tt, {first, -1.0e-6})
    assert {:error, _} = Almanac.moon_phase_deg_jd(:tt, {last, 1.0e-6})
  end
end

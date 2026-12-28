defmodule Sidereon.ReversedWindowTest do
  @moduledoc "A window that ends before it starts is an error, one with equal ends is one instant."
  use ExUnit.Case, async: true

  alias Sidereon.Astro.Almanac
  alias Sidereon.Bodies
  alias Sidereon.GNSS.{Broadcast, BroadcastComparison, Ephemeris, SBAS, SP3, SSR}

  @nav Path.join(__DIR__, "fixtures/nav/ESBC00DNK_R_20201770000_01D_MN.rnx")
  @sp3 Path.join(__DIR__, "fixtures/sp3/COD0MGXFIN_20201770000_01D_05M_ORB.SP3")
  @station {51.5, 0.0, 0.0}
  @earlier ~N[2020-06-25 02:00:00]
  @later ~N[2020-06-25 03:00:00]

  test "searches for events" do
    for search <- [
          &Bodies.find_moon_elevation_crossings(@station, &1, &2),
          &Bodies.find_moon_transits(@station, &1, &2),
          &Almanac.lunar_solar_eclipses({&1, &2})
        ] do
      assert {:error, _reason} = search.(@later, @earlier)
      assert search.(@earlier, @earlier) == {:ok, []}
    end
  end

  test "an eclipse at the instant of a window with equal ends is not in it" do
    {:ok, eclipses} = Almanac.lunar_solar_eclipses({~N[2024-03-01 00:00:00], ~N[2024-04-20 00:00:00]})
    assert length(eclipses) == 2
    for %{maximum_time: at} <- eclipses, do: assert(Almanac.lunar_solar_eclipses({at, at}) == {:ok, []})

    {:ok, eclipses} = Almanac.lunar_solar_eclipses_jd(:tt, {{2_460_370.5, 0.0}, {2_460_420.5, 0.0}})
    assert length(eclipses) == 2
    for %{maximum_time_jd: at} <- eclipses, do: assert(Almanac.lunar_solar_eclipses_jd(:tt, {at, at}) == {:ok, []})
  end

  test "sampled ephemerides" do
    sp3 = SP3.load!(@sp3)
    nav = Broadcast.load!(@nav)

    for series <- [
          &SSR.sample(nav, SSR.new(), ["G01"], {&1, &2}, 600),
          &SBAS.sample(nav, SBAS.new(), "S120", ["G01"], {&1, &2}, 600)
        ] do
      assert {:error, _reason} = series.(@later, @earlier)
      assert {:ok, [_one]} = series.(@earlier, @earlier)
    end

    window = %{from: @later, to: @earlier, step_s: 600}
    assert_raise ArgumentError, fn -> Ephemeris.sample(sp3, ["G01"], window) end
    assert_raise ArgumentError, fn -> BroadcastComparison.compare(nav, sp3, ["G01"], window) end
  end
end

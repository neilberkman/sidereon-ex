defmodule Sidereon.OutOfRangeIntegersTest do
  @moduledoc """
  An Elixir integer has no limit; the numbers of the core do. One that does not
  fit is a tagged error wherever it is given.
  """
  use ExUnit.Case, async: true

  alias Sidereon.Bodies
  alias Sidereon.Collision
  alias Sidereon.Ephemeris
  alias Sidereon.Geoid
  alias Sidereon.GNSS.Positioning
  alias Sidereon.GNSS.QC
  alias Sidereon.GNSS.SP3
  alias Sidereon.GNSS.Staleness
  alias Sidereon.GNSS.Time
  alias Sidereon.Propagator

  @fixtures Path.expand("fixtures", __DIR__)
  @huge Integer.pow(10, 400)

  test "in the options and the arguments of a propagation" do
    state = {{7000.0, 0.0, 0.0}, {0.0, 7.5, 0.0}}
    epoch = [epoch_tdb_seconds: 0.0]
    assert {:ok, _} = Propagator.propagate(state, 60.0, epoch)

    for value <- [@huge, -@huge] do
      assert Propagator.propagate(state, value) == {:error, {:invalid_input, :dt_seconds}}

      assert Propagator.propagate({{value, 0.0, 0.0}, {0.0, 7.5, 0.0}}, 60.0) ==
               {:error, {:invalid_input, :position_km}}

      assert Propagator.propagate({{7000.0, 0.0, 0.0}, {0.0, value, 0.0}}, 60.0) ==
               {:error, {:invalid_input, :velocity_km_s}}

      for key <- [:tolerance, :abs_tol, :rel_tol, :initial_step, :min_step, :max_step, :max_steps, :epoch_tdb_seconds] do
        assert Propagator.propagate(state, 60.0, Keyword.put(epoch, key, value)) == {:error, {:invalid_option, key}}
      end
    end
  end

  test "in the events and positions of Sun and Moon" do
    station = {40.0, -105.0, 1.6}
    from = ~U[2024-01-01 00:00:00Z]
    until = ~U[2024-01-02 00:00:00Z]

    for find <- [&Bodies.find_moon_transits/4, &Bodies.find_moon_elevation_crossings/4],
        key <- [:step_seconds, :time_tolerance_seconds],
        value <- [@huge, "60"] do
      assert find.(station, from, until, [{key, value}]) == {:error, {:invalid_option, key}}
      assert find.(station, from, until, [{key, nil}]) == find.(station, from, until, [])
    end

    assert Bodies.find_moon_elevation_crossings(station, from, until, elevation_threshold_deg: @huge) ==
             {:error, {:invalid_option, :elevation_threshold_deg}}

    refused = {:error, {:invalid_input, :station}}
    assert Bodies.find_moon_transits({@huge, 0.0, 0.0}, from, until) == refused
    assert Bodies.sun_az_el({@huge, 0.0, 0.0}, from) == refused
    assert Bodies.moon_az_el(%{latitude_deg: 0.0, longitude_deg: @huge, altitude_km: 0.0}, from) == refused

    for fun <- [&Bodies.sun_moon_gcrs/1, &Bodies.sun_moon_gcrs_at_tdb_seconds/1], value <- [@huge, "0"] do
      assert {:ok, _} = fun.(0)
      assert {:error, %{kind: :invalid_input, detail: %{field: :epoch}}} = fun.(value)
    end
  end

  test "in a collision radius" do
    unit = [[1.0, 0.0, 0.0], [0.0, 1.0, 0.0], [0.0, 0.0, 1.0]]

    params = %{
      r1: {7000.0, 0.0, 0.0},
      v1: {0.0, 7.5, 0.0},
      cov1: unit,
      r2: {7000.1, 0.0, 0.0},
      v2: {0.0, 0.0, 7.5},
      cov2: unit,
      hard_body_radius_km: 1
    }

    assert {:ok, _} = Collision.probability(params)

    assert Collision.probability(%{params | hard_body_radius_km: @huge}) ==
             {:error, {:invalid_input, :hard_body_radius_km}}
  end

  test "in the epoch of an ephemeris" do
    {:ok, spk} = Ephemeris.load(Path.join(@fixtures, "body_frames/moon_mars_de440s_excerpt.bsp"))
    assert Ephemeris.state(spk, :moon, :earth, @huge) == {:error, {:invalid_input, :et_seconds}}
    assert Ephemeris.position(spk, :moon, :earth, @huge) == {:error, {:invalid_datetime, @huge}}
  end

  test "in the time functions" do
    for fun <- [&Time.tdb_minus_tt_seconds/1, &Time.tdb_from_tt_j2000_seconds/1, &Time.tt_from_tdb_j2000_seconds/1] do
      assert is_float(fun.(0))
      assert fun.(@huge) == {:error, {:invalid_input, :epoch}}
    end

    assert Time.timescale_offset_at(:utc, :tai, @huge) == {:error, {:invalid_input, :utc_jd}}

    for fun <- [&Time.leap_seconds/3, &Time.tai_utc_offset_s/3, &Time.gps_utc_offset_s/3] do
      assert is_float(fun.(2020, 1, 1))
      assert fun.(@huge, 1, 1) == {:error, {:invalid_input, :year}}
      assert fun.(2020, @huge, 1) == {:error, {:invalid_input, :month}}
      assert fun.(2020, 1, -@huge) == {:error, {:invalid_input, :day}}
    end
  end

  test "in a geoid lookup, a staleness cap and an elevation" do
    assert Geoid.undulation(@huge, 0.0) == {:error, {:invalid_input, :position}}
    assert Geoid.undulation(0.0, @huge) == {:error, {:invalid_input, :position}}

    assert %Staleness.Policy{max_staleness_s: 86_400.0} = Staleness.Policy.days(1)
    assert Staleness.Policy.days(@huge) == {:error, {:invalid_input, :days}}
    assert Staleness.Policy.days(Integer.pow(10, 306)) == {:error, {:invalid_input, :days}}
    assert Staleness.Policy.seconds(@huge) == {:error, {:invalid_input, :seconds}}
    epoch = ~N[2020-06-25 00:00:00]
    assert Staleness.select_sp3([], epoch, Staleness.Policy.days(@huge)) == {:error, {:invalid_input, :policy}}
    assert Staleness.select_ionex([], epoch, nil) == {:error, {:invalid_input, :policy}}

    assert QC.pseudorange_variance(@huge) == {:error, :invalid_elevation}
  end

  test "in the observations, limits and start search of a solve" do
    sp3 = SP3.load!(Path.join(@fixtures, "sp3/COD0MGXFIN_20201770000_01D_05M_ORB.SP3"))
    epoch = ~N[2020-06-25 00:00:00]
    rows = for n <- 1..5, do: {"G0#{n}", 2.1e7 + n}
    solves = [&Positioning.solve/4, fn a, b, c, opts -> Positioning.solve_batch(a, [{b, c}], opts) end]

    for solve <- solves, key <- [:coarse_search, :max_pdop] do
      assert solve.(sp3, rows, epoch, [{key, @huge}]) == {:error, {:invalid_option, key}}
    end

    # In the options of one epoch the refusal is that of the epoch.
    for key <- [:coarse_search, :max_pdop] do
      batch = Positioning.solve_batch(sp3, [{rows, epoch}, {rows, epoch, [{key, @huge}]}], [])
      assert inspect(batch) =~ "{:invalid_option, #{inspect(key)}}"
    end

    assert Positioning.solve(sp3, [{"G01", @huge} | rows], epoch) == {:error, :invalid_input}
  end
end

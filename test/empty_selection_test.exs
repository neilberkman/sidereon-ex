defmodule Sidereon.EmptySelectionTest do
  @moduledoc """
  A filter that comes out empty is refused where leaving it out means all, so that it
  does not turn into all satellites; only `nil` does. An empty list of satellites as an
  argument has no satellite to compute.
  """
  use ExUnit.Case, async: true

  alias Sidereon.GNSS.Broadcast
  alias Sidereon.GNSS.BroadcastComparison
  alias Sidereon.GNSS.Ephemeris
  alias Sidereon.GNSS.Geometry
  alias Sidereon.GNSS.IonosphereFree
  alias Sidereon.GNSS.PreciseEphemeris.Interpolant
  alias Sidereon.GNSS.PredictionQuality
  alias Sidereon.GNSS.PredictionQuality.PredictionSpan
  alias Sidereon.GNSS.RINEX.Observations
  alias Sidereon.GNSS.SatelliteEvents
  alias Sidereon.GNSS.SatelliteEvents.SatelliteEvent
  alias Sidereon.GNSS.SatelliteEvents.SatelliteEventError
  alias Sidereon.GNSS.SatelliteEvents.SatelliteEventReport
  alias Sidereon.GNSS.SBAS
  alias Sidereon.GNSS.SP3
  alias Sidereon.GNSS.SPP
  alias Sidereon.GNSS.SSR
  alias Sidereon.GNSS.StaticPositioning
  alias Sidereon.GNSS.Time
  alias Sidereon.OrbitDetermination
  alias Sidereon.OrbitScoring
  alias Sidereon.OrbitScoring.BroadcastOrbit
  alias Sidereon.OrbitScoring.OrbitScoreOptions

  @fixtures Path.join(__DIR__, "fixtures")
  @receiver {3_582_105.291, 532_589.7313, 5_232_754.8054}
  @epoch ~N[2020-06-25 00:00:00]
  @window {@epoch, ~N[2020-06-25 01:00:00]}

  setup_all do
    {:ok,
     sp3: SP3.load!(Path.join(@fixtures, "sp3/COD0MGXFIN_20201770000_01D_05M_ORB.SP3")),
     nav: Broadcast.load!(Path.join(@fixtures, "nav/ESBC00DNK_R_20201770000_01D_MN.rnx")),
     obs: Observations.load!(Path.join(@fixtures, "obs/ESBC00DNK_R_20201770000_01D_30S_MO_trim.rnx")),
     events_nav: Broadcast.load!(Path.join(@fixtures, "nav/BRDC00IGS_R_20240050000_01D_MN_G03_G04_G05.rnx"))}
  end

  test "Geometry.visible/4", ctx do
    visible = &Geometry.visible(ctx.sp3, @receiver, @epoch, &1)
    assert [_ | _] = all = visible.([])
    assert visible.(systems: nil) == all
    assert visible.(systems: []) == {:error, {:invalid_option, :systems}}
  end

  test "Geometry.dop/4", ctx do
    dop = &Geometry.dop(ctx.sp3, @receiver, @epoch, &1)
    assert %{n_satellites: _} = all = dop.([])

    for key <- [:satellites, :systems] do
      assert dop.([{key, nil}]) == all
      assert dop.([{key, []}]) == {:error, {:invalid_option, key}}
    end
  end

  test "Geometry.dop_series/5", ctx do
    series = &Geometry.dop_series(ctx.sp3, @receiver, @window, 1800, &1)
    assert [_, _, _] = all = series.([])

    for key <- [:satellites, :systems] do
      assert series.([{key, nil}]) == all
      assert series.([{key, []}]) == {:error, {:invalid_option, key}}
    end
  end

  test "Geometry.visibility_series/5", ctx do
    series = &Geometry.visibility_series(ctx.sp3, @receiver, @window, 1800, &1)
    assert Enum.all?(all = series.([]), &(&1.n_visible > 0))
    assert series.(systems: nil) == all
    assert series.(systems: []) == {:error, {:invalid_option, :systems}}
  end

  test "Geometry.passes/5", ctx do
    passes = &Geometry.passes(ctx.sp3, @receiver, @window, 1800, &1)
    assert [_ | _] = all = passes.([])
    assert passes.(systems: nil) == all
    assert passes.(systems: []) == {:error, {:invalid_option, :systems}}
  end

  test "SPP.spp_inputs_from_rinex_obs/3", ctx do
    inputs = &SPP.spp_inputs_from_rinex_obs(ctx.nav, ctx.obs, &1)
    assert {:ok, [%{observations: [_ | _]} | _]} = all = inputs.([])
    assert inputs.(satellites: nil) == all
    assert inputs.(satellites: []) == {:error, {:invalid_option, :satellites}}
  end

  test "SPP.solve_spp_from_rinex_obs/3", ctx do
    solve = &SPP.solve_spp_from_rinex_obs(ctx.nav, ctx.obs, [codes: %{"G" => ["C1C"]}] ++ &1)
    assert {:ok, [_ | _]} = all = solve.([])
    assert solve.(satellites: nil) == all
    assert solve.(satellites: []) == {:error, {:invalid_option, :satellites}}
  end

  test "SP3.merge/2 and SP3.merge_input_identity/2", ctx do
    for call <- [&SP3.merge([ctx.sp3, ctx.sp3], &1), &SP3.merge_input_identity([], &1)] do
      refute call.(systems: nil) == {:error, {:invalid_merge_policy, :systems}}
      assert call.(systems: []) == {:error, {:invalid_merge_policy, :systems}}
    end
  end

  test "IonosphereFree.iono_free_from_obs/3", ctx do
    combine = &IonosphereFree.iono_free_from_obs(ctx.obs, 0, &1)
    assert {:ok, {[_ | _], _dropped}} = all = combine.([])
    assert combine.(codes: nil) == all
    assert combine.(codes: %{}) == {:error, {:invalid_option, :codes}}

    # A file without the two codes of any system has no pair.
    header = &(String.pad_trailing(&1, 60) <> &2)

    {:ok, single} =
      Observations.parse("""
      #{header.("     3.05           OBSERVATION DATA    M (MIXED)", "RINEX VERSION / TYPE")}
      #{header.("G    1 C1C", "SYS / # / OBS TYPES")}
      #{header.("", "END OF HEADER")}
      > 2020 01 01 00 00  0.0000000  0  1
      G01  20000000.000
      """)

    assert IonosphereFree.iono_free_from_obs(single, 0) == {:ok, {[], []}}
    assert IonosphereFree.iono_free_from_obs(single, 9) == {:error, :epoch_out_of_range}
  end

  test "the weights of a static epoch", ctx do
    {:ok, [first | _]} = SPP.spp_inputs_from_rinex_obs(ctx.nav, ctx.obs, codes: %{"G" => ["C1C"]})
    solve = &StaticPositioning.solve(ctx.nav, [{first.observations, @epoch}], [initial_position: @receiver] ++ &1)
    assert {:ok, _} = all = solve.([])
    assert solve.(weights: nil) == all
    assert solve.(weights: []) == {:error, {:invalid_option, :weights}}
  end

  test "the event searches of SatelliteEvents", ctx do
    sp3 = SP3.load!(Path.join(@fixtures, "sp3/IGS0OPSFIN_20240050000_01D_15M_ORB_G03_G04_G05.SP3"))

    for search <- [
          &SatelliteEvents.sp3_orbit_events([sp3], &1),
          &SatelliteEvents.sp3_clock_events([sp3], &1),
          &SatelliteEvents.broadcast_events(ctx.events_nav, &1)
        ] do
      assert {:ok, %SatelliteEventReport{satellites: all}} = search.([])
      assert map_size(all) > 0
      assert {:ok, %{satellites: ^all}} = search.(satellites: nil)

      for empty <- [{:satellites, []}, []],
          do: assert({:error, %SatelliteEventError{kind: :invalid_option}} = search.(satellites: empty))
    end

    refused = {:error, SatelliteEventError}
    kind = fn {:error, error} -> {:error, error.__struct__} end
    assert kind.(SatelliteEvents.clock_series_jumps("G03", [{0.0, 0.0}, {30.0, 0.0}], satellites: [])) == refused
    {:ok, report} = SatelliteEvents.broadcast_events(ctx.events_nav, [])
    [%SatelliteEvent{} = event | _] = SatelliteEventReport.events(report)
    assert kind.(SatelliteEvents.post_event_broadcast_seed(ctx.events_nav, event, nil, satellites: [])) == refused
  end

  test "functions that take the satellites as an argument", ctx do
    {:ok, start} = Time.epoch_to_j2000_seconds(@epoch)
    {:ok, span} = PredictionSpan.new(start * 1.0, start + 1800.0, 900.0)
    {:ok, orbit} = BroadcastOrbit.new(ctx.nav, %{time_scale: "GPST", nanos_since_j2000: start * 1_000_000_000})
    scoring = %OrbitScoreOptions{horizon_bin_edges_s: [-1.0e7, 1.0e7]}
    {from, to} = @window
    window = %{from: from, to: to, step_s: 900}

    assert {:ok, %{per_satellite: []}} = PredictionQuality.assess_prediction(ctx.nav, ctx.sp3, [], span)
    assert {:ok, %{per_satellite: []}} = PredictionQuality.prediction_continuity(ctx.sp3, ctx.sp3, [], span)
    assert {:ok, %{per_satellite: []}} = OrbitScoring.score_orbit(orbit, ctx.sp3, [], scoring)
    assert Ephemeris.sample(ctx.sp3, [], window) == []
    assert Ephemeris.sample(ctx.nav, [], window) == []
    assert BroadcastComparison.compare(ctx.nav, ctx.sp3, [], window).overall.count == 0
    assert {:ok, %{results: []}} = Interpolant.states_at_shared_j2000_s(ctx.sp3, [], start * 1.0)
    assert Ephemeris.sample(SSR.CorrectedEphemeris.new(ctx.nav, SSR.new()), [], window) == []
    assert Ephemeris.sample(SBAS.CorrectedEphemeris.new(ctx.nav, SBAS.new(), "S120"), [], window) == []

    for fit <- [
          fn -> OrbitDetermination.fit_sp3_precise_orbits(ctx.sp3, []) end,
          fn -> OrbitDetermination.fit_sp3_ecef_precise_orbits(ctx.sp3, []) end,
          fn -> OrbitDetermination.fit_precise_ephemeris_sample_orbits([], []) end,
          fn -> OrbitDetermination.fit_precise_ephemeris_state_sample_orbits([], []) end
        ] do
      assert fit.() == {:error, :empty_selection}
    end
  end
end

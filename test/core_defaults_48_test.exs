defmodule Sidereon.CoreDefaults48Test do
  @moduledoc """
  Defaults that come from sidereon-core, the options that replace them, and what
  the core refuses.
  """
  use ExUnit.Case, async: true

  alias Sidereon.CoreDefaults
  alias Sidereon.EOP.FinalsConversionOptions
  alias Sidereon.EOP.FinalsTable
  alias Sidereon.GeodeticTimeSeries
  alias Sidereon.GeodeticTimeSeries.TrajectoryModel
  alias Sidereon.GNSS.Broadcast
  alias Sidereon.GNSS.Broadcast.WeekTow
  alias Sidereon.GNSS.BroadcastFit
  alias Sidereon.GNSS.Data
  alias Sidereon.GNSS.Distribution
  alias Sidereon.GNSS.ExactCache
  alias Sidereon.GNSS.Observables
  alias Sidereon.GNSS.Positioning
  alias Sidereon.GNSS.PreciseEphemeris.Interpolant
  alias Sidereon.GNSS.RINEX.Observations
  alias Sidereon.GNSS.RTK
  alias Sidereon.GNSS.SBAS.IonoGrid
  alias Sidereon.GNSS.SP3
  alias Sidereon.GNSS.SPP
  alias Sidereon.GNSS.StaticPositioning
  alias Sidereon.Iers2010EarthOrientationProvider
  alias Sidereon.Propagator

  @fixtures Path.join(__DIR__, "fixtures")
  @receiver {4_484_127.992325785, 550_581.6865701446, 4_487_560.540900275}

  setup_all do
    nav = Broadcast.load!(Path.join(@fixtures, "nav/ESBC00DNK_R_20201770000_01D_MN.rnx"))
    obs = Observations.load!(Path.join(@fixtures, "obs/ESBC00DNK_R_20201770000_01D_30S_MO_trim.rnx"))
    sp3 = SP3.load!(Path.join(@fixtures, "sp3/COD0MGXFIN_20201770000_01D_05M_ORB.SP3"))
    {:ok, nav: nav, obs: obs, sp3: sp3}
  end

  describe "the codes of the observation readers" do
    test "nil selects as no option does, an empty map selects nothing", %{obs: obs, nav: nav} do
      assert {:ok, [_ | _]} = Observations.pseudoranges(obs, 0)

      for {read, none} <- [
            {&Observations.pseudoranges(obs, 0, &1), []},
            {&Observations.values(obs, 0, &1), %{}},
            {&Observations.cycle_slips(obs, 0, &1), %{}},
            {&Observations.phases(obs, 0, &1), %{}}
          ] do
        assert {:ok, all} = read.([])
        assert read.(codes: nil) == {:ok, all}
        assert read.(codes: %{}) == {:ok, none}
        assert read.(codes: []) == {:ok, none}
      end

      assert {:ok, inputs} = SPP.spp_inputs_from_rinex_obs(nav, obs, codes: %{})
      assert Enum.all?(inputs, &(&1.observations == []))
    end
  end

  describe "a state outside the records of a product" do
    setup %{sp3: sp3} do
      last = List.last(SP3.epochs_j2000_seconds(sp3))
      sat = Enum.find(SP3.satellite_ids(sp3), &String.starts_with?(&1, "G"))
      {:ok, last: last, sat: sat}
    end

    test "is refused unless extrapolation is stated", %{sp3: sp3, last: last, sat: sat} do
      states = &Interpolant.states_at_j2000_s(sp3, [sat, sat], [last, last + 60.0], &1)

      for opts <- [[], [extrapolate: false], [extrapolate: nil]] do
        assert {:ok, %{results: [:ok, {:error, :epoch_out_of_range}]}} = states.(opts)
      end

      assert {:ok, %{results: [:ok, :ok]}} = states.(extrapolate: true)
      assert states.(extrapolate: 1) == {:error, {:invalid_option, :extrapolate}}
    end

    test "is refused by a prediction and by a position", %{sp3: sp3, sat: sat} do
      epoch = ~N[2020-06-26 00:05:00]
      assert {:error, _} = Observables.predict(sp3, sat, @receiver, epoch)
      assert {:ok, _} = Observables.predict(sp3, sat, @receiver, epoch, extrapolate: true)
      assert SP3.position(sp3, sat, epoch) == {:error, :outside_coverage}
      assert {:ok, _} = SP3.position(sp3, sat, epoch, extrapolate: true)
      assert SP3.position(sp3, sat, epoch, extrapolate: :yes) == {:error, {:invalid_option, :extrapolate}}
    end

    test "is named in the result of a solve that used it", %{sp3: sp3} do
      solve = fn epoch ->
        rows =
          for sat <- SP3.satellite_ids(sp3),
              String.starts_with?(sat, "G"),
              {:ok, seen} <- [Observables.predict(sp3, sat, @receiver, epoch, extrapolate: true)],
              seen.elevation_deg > 15.0 do
            {sat, seen.geometric_range_m - 299_792_458.0 * (seen.sat_clock_s || 0.0)}
          end

        {x, y, z} = @receiver
        opts = [initial_guess: {x, y, z, 0.0}]
        assert {:ok, solution} = Positioning.solve(sp3, rows, epoch, opts)
        assert {:ok, static} = StaticPositioning.solve(sp3, [{rows, epoch}], initial_position: @receiver)
        {solution, static}
      end

      {inside, static_inside} = solve.(~N[2020-06-25 12:00:00])
      assert inside.extrapolated_sats == []
      assert static_inside.extrapolated_sats == [[]]
      {outside, static_outside} = solve.(~N[2020-06-24 23:55:00])
      assert Enum.sort(outside.extrapolated_sats) == Enum.sort(outside.used_sats)
      assert [[_ | _]] = static_outside.extrapolated_sats
    end
  end

  test "blank fields of an EOP file are kept, filled with zero or left out as stated" do
    text = File.read!(Path.join(@fixtures, "eop/finals2000A_all_excerpt.txt"))
    # The length of day of one row, columns 80 to 86, is blanked.
    [first, second | rest] = String.split(text, "\n")
    second = String.slice(second, 0, 79) <> String.duplicate(" ", 14) <> String.slice(second, 93..-1//1)
    {:ok, table} = Sidereon.EOP.parse_finals2000a(Enum.join([first, second | rest], "\n"))
    samples = fn opts -> FinalsTable.to_iers2010_samples(table, struct!(FinalsConversionOptions, opts)) end

    assert {:ok, kept} = samples.([])
    assert samples.(missing_lod: :keep, missing_celestial_pole: :keep) == {:ok, kept}
    assert Enum.at(kept, 1).lod_s == nil
    assert {:ok, zeros} = samples.(missing_lod: :zero)
    assert Enum.at(zeros, 1).lod_s == 0.0
    assert {:ok, fewer} = samples.(missing_lod: :skip_row)
    assert length(fewer) == length(kept) - Enum.count(kept, &is_nil(&1.lod_s))
    assert {:error, _} = samples.(missing_lod: :guess)
    assert {:ok, _provider} = Iers2010EarthOrientationProvider.new(kept)
  end

  test "an integrator setting that has no effect is refused with a reason" do
    state = {0.0, {7000.0, 0.0, 0.0}, {0.0, 7.546049108166282, 0.0}}
    propagate = &Propagator.propagate_state(state, [60.0], &1)
    assert {:ok, _} = propagate.([])
    assert {:error, _} = propagate.(rel_tol: 1.0e-9)
    assert {:ok, _} = propagate.(integrator: :dp54, rel_tol: 1.0e-9)
    assert {:error, _} = propagate.(integrator: :rk4, abs_tol: 1.0e-6)
  end

  test "an arc double difference takes the highest satellite where elevations are stated" do
    rows = for id <- ["G01", "G02", "G03"], do: {id, 21_000_000.0, 110_000_000.0}
    difference = &RTK.double_differences(rows, rows, &1)
    assert {:ok, by_name} = difference.([])
    assert {:ok, highest} = difference.(elevations: %{"G01" => 10.0, "G02" => 70.0, "G03" => 40.0})
    assert difference.(reference_satellite_id: "G01") == {:ok, by_name}
    assert difference.(reference_satellite_id: "G02") == {:ok, highest}
    refute by_name == highest

    assert difference.(elevations: %{"G01" => 1.0}, reference_satellite_id: "G02") ==
             {:error, {:unsupported_option, :elevations}}

    assert difference.(elevations: [1.0]) == {:error, {:invalid_option, :elevations}}
  end

  describe "the continuity check" do
    test "names the samples that it did not judge", %{sp3: sp3} do
      assert {:ok, report} = SP3.check_continuity(sp3)
      assert length(report.untested) == report.residuals_skipped
      assert report.attested? == (report.defects == [] and report.untested == [])
      assert Enum.all?(report.untested, &(&1.reason in reasons()))
      assert SP3.check_continuity(sp3, orbit_residual_tolerance: []) == {:ok, report}
    end

    test "takes either tolerance, not both", %{sp3: sp3} do
      assert {:ok, strict} = SP3.check_continuity(sp3, orbit_residual_tolerance: [base_m: 0.0, bound_factor: 0.0])
      assert strict.defects != []
      assert {:ok, off} = SP3.check_continuity(sp3, orbit_residual_tolerance: nil)
      assert off.residuals_checked == 0
      assert {:ok, flat} = SP3.check_continuity(sp3, residual_tolerance_m: 1.0)
      assert Enum.all?(flat.untested, &(&1.reason in [:no_prediction, :outside_nodes]))

      assert {:error, {:continuity_options, %{reason: :conflicting_residual_tolerance}}} =
               SP3.check_continuity(sp3, residual_tolerance_m: 1.0, orbit_residual_tolerance: [])

      assert {:error, {:continuity_options, %{field: :base}}} =
               SP3.check_continuity(sp3, orbit_residual_tolerance: [base: 1.0])

      assert {:error, {:continuity_options, %{field: :base_m}}} =
               SP3.check_continuity(sp3, orbit_residual_tolerance: [base_m: "1"])
    end
  end

  describe "the exact product cache" do
    setup do
      root = Path.join(System.tmp_dir!(), "sidereon-cache-48-#{System.unique_integer([:positive])}")
      File.mkdir_p!(root)
      on_exit(fn -> File.rm_rf!(root) end)
      {:ok, product} = Data.mgex_sp3(:cod, ~D[2026-07-12])
      {:ok, %{identity: identity}} = Data.request(product, [Distribution.in_memory(<<>>, compression: :none)])
      {:ok, path} = Distribution.cache_path(identity, :in_memory, cache_dir: root)

      {:ok, hit} =
        ExactCache.with_lock(path, identity, :in_memory, 1_000, fn cache ->
          ExactCache.publish(cache, "product", "archive", "{}")
        end)

      {:ok, root: root, identity: identity, path: path, hit: hit}
    end

    test "is pruned by age and size, and first shown by a dry run", %{root: root} do
      prune = &Data.prune_exact_cache([cache_dir: root] ++ &1)
      assert prune.([]) == {:error, :no_limit}
      assert prune.(max_age_s: "1") == {:error, {:invalid_option, :max_age_s}}
      assert prune.(max_total_bytes: -1) == {:error, {:invalid_option, :max_total_bytes}}
      assert prune.(dry_run: 1, max_age_s: 1) == {:error, {:invalid_option, :dry_run}}
      assert prune.(max_age: 1) == {:error, {:invalid_option, :max_age}}

      assert {:ok, %{entries_seen: 1, items: []}} = prune.(max_age_s: 3600)

      assert {:ok, %{dry_run: true, items: [%{reason: :total_size}]} = shown} =
               prune.(max_total_bytes: 0, dry_run: true)

      assert {:ok, %{dry_run: false, items: [item]} = done} = prune.(max_total_bytes: 0)
      assert done.bytes_before == shown.bytes_before
      assert done.bytes_after == 0
      assert %DateTime{} = item.committed_at
      assert item.action == :retired
      assert {:ok, %{items: [%{action: :removed}]}} = prune.(max_total_bytes: 0, path_grace_s: 0)
    end

    test "gives an entry back, or the right to replace it", %{identity: identity, path: path, hit: hit} do
      open = &ExactCache.open_single_flight(path, identity, :in_memory, &1)
      assert open.(wait_timeout_ms: 0) == {:hit, hit}
      assert open.(replace_entry: 1) == {:error, {:invalid_option, :replace_entry}}
      assert open.(replace_unreadable: 1) == {:error, {:invalid_option, :replace_unreadable}}
      assert {:owner, owner} = open.(replace_entry: hit.entry_id, wait_timeout_ms: 0)
      assert open.(replace_entry: hit.entry_id, wait_timeout_ms: 0) == {:error, :single_flight_timeout}
      assert :ok = ExactCache.abandon(owner)
      assert open.([]) == {:hit, hit}
    end
  end

  test "a merge policy the core refuses ends the fetch before any request" do
    client = fn _url, _opts -> flunk("no request is made") end

    for policy <- [[precedence_scope: :satellite_arc], [verify_continuity: [residual_tolerance_m: -1.0]]] do
      assert {:error, _} =
               Data.fetch_merged_sp3(~D[2020-06-25], [:cod, :gfz], [http_client: client] ++ policy)
    end
  end

  test "the trust-region step of the fits is stated or that of the core", %{sp3: sp3} do
    toe = %WeekTow{system: "GPS", week: 2111, tow_s: 388_800.0}
    fit = &BroadcastFit.fit_broadcast_ephemeris(sp3, "G01", toe, &1)
    assert CoreDefaults.get(:least_squares, :subproblem) == :minpack_lmpar
    assert fit.([]) == fit.(subproblem: :minpack_lmpar)
    assert fit.(subproblem: :other) == {:error, {:invalid_option, :subproblem}}

    samples = for day <- 0..1500//5, do: {2020.0 + day / 365.25, {0.001 * day, 0.0, 0.002 * day}}
    trajectory = &GeodeticTimeSeries.fit_trajectory(samples, %TrajectoryModel{}, &1)
    assert {:ok, _} = trajectory.([])
    assert trajectory.(subproblem: :minpack_lmpar) == trajectory.([])
    assert {:ok, _} = trajectory.(subproblem: :scipy)
    assert trajectory.(subproblem: 1) == {:error, {:invalid_option, :subproblem}}
  end

  test "a grid without a variance model takes that of DO-229" do
    {:ok, grid} = IonoGrid.new([{40.0, -100.0, 1.5, 0.25, 0.0}], 1)
    assert IonoGrid.variance_model(grid) == :do229
  end

  test "defaults that the documentation names" do
    for {group, key, value} <- [
          {:positioning, :troposphere_model, :saastamoinen_niell},
          {:rtk_preprocessing, :cycle_slip, :split_arc},
          {:rtk, :min_ambiguity_epochs, 2},
          {:wide_lane, :min_epochs, 10},
          {:wide_lane, :tolerance_cycles, 0.5},
          {:wide_lane, :skip_short_fragments, true},
          {:downloads, :max_attempts, 32},
          {:downloads, :cache_lock_timeout_ms, 1_800_000}
        ] do
      assert CoreDefaults.get(group, key) == value, "#{group} #{key}"
    end
  end

  defp reasons, do: [:no_prediction, :outside_nodes, :tolerance_above_maximum, :no_orbit_limits]
end

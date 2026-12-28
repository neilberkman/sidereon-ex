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
  alias Sidereon.GNSS.PrecisePositioning
  alias Sidereon.GNSS.QC
  alias Sidereon.GNSS.RINEX.Observations
  alias Sidereon.GNSS.RTK
  alias Sidereon.GNSS.SBAS
  alias Sidereon.GNSS.SBAS.IonoGrid
  alias Sidereon.GNSS.SP3
  alias Sidereon.GNSS.SPP
  alias Sidereon.GNSS.StaticPositioning
  alias Sidereon.GNSS.Time.ExactEpoch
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
    test "nil selects as no option does, an empty map is refused", %{obs: obs, nav: nav} do
      assert {:ok, [_ | _]} = Observations.pseudoranges(obs, 0)

      refused = {:error, {:invalid_option, :codes}}

      for read <- [
            &Observations.pseudoranges(obs, 0, &1),
            &Observations.values(obs, 0, &1),
            &Observations.cycle_slips(obs, 0, &1),
            &Observations.phases(obs, 0, &1)
          ] do
        assert {:ok, all} = read.([])
        assert read.(codes: nil) == {:ok, all}
        assert read.(codes: %{}) == refused
        assert read.(codes: []) == refused
      end

      for codes <- [%{}, []] do
        assert SPP.spp_inputs_from_rinex_obs(nav, obs, codes: codes) == refused
        assert SPP.solve_spp_from_rinex_obs(nav, obs, codes: codes) == refused
      end

      assert SPP.solve_spp_from_rinex_obs(nav, obs, codes: [G: ["C1C"]]) ==
               SPP.solve_spp_from_rinex_obs(nav, obs, codes: %{"G" => ["C1C"]})
    end

    test "an empty list of a system is all its codes, or no code to prefer", %{obs: obs, nav: nav} do
      gps = [codes: %{"G" => []}]

      for read <- [&Observations.values/3, &Observations.phases/3, &Observations.cycle_slips/3] do
        assert {:ok, all} = read.(obs, 0, [])
        assert read.(obs, 0, gps) == {:ok, Map.filter(all, fn {sat, _} -> String.starts_with?(sat, "G") end)}
      end

      assert {:ok, %{"G02" => _}} = Observations.values(obs, 0, gps)

      # An order of preference needs a code.
      assert Observations.pseudoranges(obs, 0, gps) == {:error, {:invalid_option, :codes}}
      assert SPP.solve_spp_from_rinex_obs(nav, obs, gps) == {:error, {:invalid_option, :codes}}
    end
  end

  describe "the atmosphere that is not stated" do
    test "is the ionosphere of the navigation product in an SBAS solve without a grid", %{nav: nav, obs: obs} do
      {:ok, rows} = Observations.pseudoranges(obs, 0, codes: %{"G" => ["C1C"]})
      rows = Enum.filter(rows, fn {sat, _range} -> String.starts_with?(sat, "G") end)
      header = Observations.header(obs)
      {x, y, z} = header.approx_position_m
      epoch = {{2020, 6, 25}, {0, 0, 0}}
      {:ok, exact} = ExactEpoch.from_civil(2020, 6, 25, 0, 0, 0.0)

      igps =
        for lat <- 20..80//5, lon <- -60..80//5, do: {lat / 1.0, lon / 1.0, 1.5, 0.25, 0.0}

      {:ok, grid} = IonoGrid.new(igps, 1)

      for solve <- [
            &SBAS.solve_broadcast(nav, SBAS.new(), "S120", rows, epoch, &1 ++ [initial_guess: {x, y, z, 0.0}]),
            &SBAS.solve_broadcast_at_exact_epoch(
              nav,
              SBAS.new(),
              "S120",
              rows,
              epoch,
              exact,
              &1 ++ [initial_guess: {x, y, z, 0.0}]
            )
          ] do
        assert {:ok, unstated} = solve.([])
        assert unstated.metadata.ionosphere_models == %{"G" => :gps_klobuchar}
        assert solve.(ionosphere: true) == {:ok, unstated}
        assert {:ok, %{metadata: %{ionosphere_applied: false}}} = solve.(ionosphere: false)
        assert {:ok, %{metadata: %{ionosphere_models: %{"G" => :sbas_grid}}}} = solve.(sbas_iono_grid: grid)
      end
    end

    test "is refused where it is stated in part", %{sp3: sp3, nav: nav, obs: obs} do
      epoch = ~N[2020-06-25 12:00:00]
      {x, y, z} = @receiver
      whole = [pressure_hpa: 990.0, temperature_k: 280.0, relative_humidity: 0.4]
      guess = [initial_guess: {x, y, z, 0.0}]
      rows = for prn <- 1..5, do: {"G0#{prn}", 2.2e7}
      phases = for {sat, range} <- rows, do: %{satellite_id: sat, code_m: range, phase_m: range}
      emitted = [{"G01", 646_272_000.0}]

      for {missing, _} <- whole, opts = [troposphere: true] ++ Keyword.delete(whole, missing) do
        for solve <- [
              &Positioning.solve(sp3, rows, epoch, &1 ++ guess),
              &Positioning.solve_broadcast(nav, rows, epoch, &1 ++ guess),
              &QC.fde(sp3, rows, epoch, &1 ++ guess),
              &SBAS.solve_broadcast(nav, SBAS.new(), "S120", rows, epoch, &1 ++ guess),
              &SPP.solve_spp_from_rinex_obs(nav, obs, &1),
              &SPP.spp_inputs_from_rinex_obs(nav, obs, &1),
              &StaticPositioning.solve(sp3, [{rows, epoch}], [initial_position: @receiver] ++ &1),
              &PrecisePositioning.solve_float(sp3, phases, epoch, &1 ++ guess),
              &Observables.emission_media_batch(sp3, emitted, @receiver, &1),
              &Observables.emission_media_batch(sp3, emitted, @receiver, troposphere: Keyword.delete(&1, :troposphere))
            ] do
          assert solve.(opts) == {:error, {:missing_field, missing}}
        end

        # An epoch may complete what the whole call states.
        epochs = [{rows, epoch, Keyword.take(whole, [missing])}]
        static = StaticPositioning.solve(sp3, epochs, [initial_position: @receiver] ++ opts)

        assert static ==
                 StaticPositioning.solve(
                   sp3,
                   [{rows, epoch}],
                   [initial_position: @receiver, troposphere: true] ++ whole
                 )

        # What a troposphere that is off leaves unread may be a part.
        assert Positioning.solve(sp3, rows, epoch, Keyword.put(opts, :troposphere, false) ++ guess) ==
                 Positioning.solve(sp3, rows, epoch, guess)
      end
    end

    test "is refused where all of it is zero", %{sp3: sp3, nav: nav, obs: obs} do
      epoch = ~N[2020-06-25 12:00:00]
      {:ok, exact} = ExactEpoch.from_civil(2020, 6, 25, 12, 0, 0.0)
      {x, y, z} = @receiver
      guess = [initial_guess: {x, y, z, 0.0}]
      rows = for prn <- 1..5, do: {"G0#{prn}", 2.2e7}
      doppler = for prn <- 1..5, do: {"G0#{prn}", 0.0, 1_575_420_000.0}
      phases = for {sat, range} <- rows, do: %{satellite_id: sat, code_m: range, phase_m: range}
      later = ~N[2020-06-25 12:15:00]
      arc = [%{epoch: epoch, observations: phases}, %{epoch: later, observations: phases}]
      static = [initial_position: @receiver]
      refused = {:error, {:invalid_option, :pressure_hpa}}

      for zeros <- [
            [pressure_hpa: 0, temperature_k: 0, relative_humidity: 0],
            [pressure_hpa: 0.0, temperature_k: -0.0, relative_humidity: 0.0]
          ] do
        for {name, solve} <- [
              solve: &Positioning.solve(sp3, rows, epoch, &1 ++ guess),
              doppler: &Positioning.solve_with_doppler(sp3, rows, doppler, epoch, &1 ++ guess),
              fallback: &Positioning.solve_with_fallback([sp3], nav, rows, epoch, &1 ++ guess),
              broadcast: &Positioning.solve_broadcast(nav, rows, epoch, &1 ++ guess),
              fde: &QC.fde(sp3, rows, epoch, &1 ++ guess),
              robust_fde: &QC.robust_fde(sp3, rows, epoch, &1 ++ guess),
              sbas: &SBAS.solve_broadcast(nav, SBAS.new(), "S120", rows, epoch, &1 ++ guess),
              sbas_exact:
                &SBAS.solve_broadcast_at_exact_epoch(nav, SBAS.new(), "S120", rows, epoch, exact, &1 ++ guess),
              rinex: &SPP.solve_spp_from_rinex_obs(nav, obs, &1),
              rinex_inputs: &SPP.spp_inputs_from_rinex_obs(nav, obs, &1),
              static: &StaticPositioning.solve(sp3, [{rows, epoch}], static ++ &1),
              static_epoch:
                &StaticPositioning.solve(
                  sp3,
                  [{rows, epoch, Keyword.delete(&1, :troposphere)}],
                  [troposphere: true] ++ static
                ),
              point: &PrecisePositioning.solve_float(sp3, phases, epoch, &1 ++ guess),
              spp_met:
                &PrecisePositioning.solve_ppp_auto_init_float(sp3, arc,
                  spp_troposphere: true,
                  spp_met: Map.new(Keyword.delete(&1, :troposphere))
                )
            ] do
          assert {name, solve.([troposphere: true] ++ zeros)} == {name, refused}
        end

        # A troposphere that is off does not read them.
        assert Positioning.solve(sp3, rows, epoch, [troposphere: false] ++ zeros ++ guess) ==
                 Positioning.solve(sp3, rows, epoch, guess)
      end
    end

    test "is the weather at the height of the receiver", %{sp3: sp3} do
      epoch = ~N[2020-06-25 12:00:00]
      {x, y, z} = @receiver

      rows =
        for sat <- SP3.satellite_ids(sp3),
            String.starts_with?(sat, "G"),
            {:ok, seen} <- [Observables.predict(sp3, sat, @receiver, epoch)],
            seen.elevation_deg > 15.0 do
          {sat, seen.geometric_range_m - 299_792_458.0 * (seen.sat_clock_s || 0.0)}
        end

      sea_level = [pressure_hpa: 1013.25, temperature_k: 288.15, relative_humidity: 0.5]

      for solve <- [
            &Positioning.solve(sp3, rows, epoch, [ionosphere: false, initial_guess: {x, y, z, 0.0}] ++ &1),
            &StaticPositioning.solve(sp3, [{rows, epoch}], [ionosphere: false, initial_position: @receiver] ++ &1)
          ] do
        assert {:ok, unstated} = solve.([])
        assert {:ok, stated} = solve.(sea_level)
        assert {:ok, beside} = solve.(Keyword.put(sea_level, :pressure_hpa, 1013.2501))
        # The stated values take effect, and as closely as those beside them.
        assert abs(stated.geodetic.height_m - unstated.geodetic.height_m) > 0.05
        assert_in_delta stated.geodetic.height_m, beside.geodetic.height_m, 1.0e-4
        assert solve.(Enum.map(sea_level, fn {key, _} -> {key, nil} end)) == {:ok, unstated}
        assert {:ok, _dry} = solve.(Keyword.put(sea_level, :relative_humidity, 0.0))
      end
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
        off = [ionosphere: false, troposphere: false]
        opts = [initial_guess: {x, y, z, 0.0}] ++ off
        assert {:ok, solution} = Positioning.solve(sp3, rows, epoch, opts)
        assert {:ok, static} = StaticPositioning.solve(sp3, [{rows, epoch}], [initial_position: @receiver] ++ off)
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
    toe = %WeekTow{system: "GPST", week: 2111, tow_s: 388_800.0}
    fit = &BroadcastFit.fit_broadcast_ephemeris(sp3, "G01", toe, &1)
    assert CoreDefaults.get(:least_squares, :subproblem) == :minpack_lmpar
    assert {:ok, %BroadcastFit.BroadcastFit{}} = stated = fit.(subproblem: :minpack_lmpar)
    assert fit.([]) == stated
    assert {:ok, _} = fit.(subproblem: :scipy)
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

defmodule Sidereon.GNSS.PrecisePositioningTest do
  @moduledoc false

  use ExUnit.Case, async: true

  alias Sidereon.Coordinates
  alias Sidereon.CoreDefaults
  alias Sidereon.GNSS.Antex
  alias Sidereon.GNSS.EphemerisSource.WithIonosphere
  alias Sidereon.GNSS.Observables
  alias Sidereon.GNSS.PreciseEphemeris.Interpolant
  alias Sidereon.GNSS.PrecisePositioning
  alias Sidereon.GNSS.PrecisePositioning.FixedSolution
  alias Sidereon.GNSS.PrecisePositioning.Kinematic
  alias Sidereon.GNSS.PrecisePositioning.RAIM
  alias Sidereon.GNSS.PrecisePositioning.Solution
  alias Sidereon.GNSS.SP3
  alias Sidereon.GNSS.SPP.RinexSppSource
  alias Sidereon.GNSS.Troposphere
  alias Sidereon.Test.ModelClock

  @sp3_path Path.join(__DIR__, "fixtures/sp3/GRG0MGXFIN_20201760000_01D_15M_ORB.SP3")
  @epoch ~N[2020-06-24 12:00:00]
  @epoch2 ~N[2020-06-24 12:15:00]
  @epoch3 ~N[2020-06-24 12:30:00]
  @epochs [@epoch, @epoch2, @epoch3]
  @truth {3_512_900.0, 780_500.0, 5_248_700.0}
  @clock_m 12.5
  @epoch_clocks_m [12.5, -8.25, 4.0]
  @met %{pressure_hpa: 1013.25, temperature_k: 288.15, relative_humidity: 0.5}
  @c 299_792_458.0
  @f_l1 1_575_420_000.0
  @l1_wavelength_m @c / @f_l1
  @residual_ztd_m 0.18

  setup_all do
    sp3 = SP3.load!(@sp3_path)

    sats =
      sp3
      |> SP3.satellite_ids()
      |> Enum.filter(&String.starts_with?(&1, "G"))
      |> Enum.flat_map(fn sat ->
        case Observables.predict(sp3, sat, @truth, @epoch) do
          {:ok, obs} when obs.elevation_deg > 10.0 -> [{sat, obs}]
          _ -> []
        end
      end)
      |> Enum.take(8)

    multi_sats =
      sp3
      |> SP3.satellite_ids()
      |> Enum.filter(&String.starts_with?(&1, "G"))
      |> Enum.flat_map(fn sat ->
        with [_ | _] = predictions <-
               Enum.map(@epochs, fn epoch ->
                 case Observables.predict(sp3, sat, @truth, epoch) do
                   {:ok, obs} when obs.elevation_deg > 10.0 -> {epoch, obs}
                   _ -> nil
                 end
               end),
             false <- Enum.any?(predictions, &is_nil/1) do
          [{sat, predictions}]
        else
          _ -> []
        end
      end)
      |> Enum.take(8)

    true = length(sats) >= 6
    true = length(multi_sats) >= 6

    {:ok,
     sp3: sp3,
     sats: sats,
     observations: synth_observations(sp3, sats),
     tropo_observations: synth_observations(sp3, sats, troposphere: true, epoch: @epoch),
     multi_sats: multi_sats,
     epoch_observations: synth_epoch_observations(sp3, multi_sats),
     tropo_epoch_observations: synth_epoch_observations(sp3, multi_sats, troposphere: true),
     ztd_epoch_observations:
       synth_epoch_observations(sp3, multi_sats,
         troposphere: true,
         residual_ztd_m: @residual_ztd_m
       ),
     fixed_epoch_observations: synth_fixed_epoch_observations(sp3, multi_sats)}
  end

  describe "solve_float/4" do
    test "recovers position, receiver clock, and float ambiguities from exact code+phase", ctx do
      # Known-truth round trip: the observations are synthesized from the SP3 forward
      # model with hidden receiver position, clock, and per-satellite float
      # ambiguities. The estimator must recover those hidden values from a
      # separate initial guess; it is not checked against its own output.
      assert {:ok, %Solution{} = sol} =
               PrecisePositioning.solve_float(ctx.sp3, ctx.observations, @epoch,
                 initial_guess: {3_513_400.0, 780_100.0, 5_249_000.0, -20.0}
               )

      assert sol.metadata.posterior_variance_factor_estimated == true
      assert position_error(sol.position, @truth) < 1.0e-3
      assert abs(sol.rx_clock_m - @clock_m) < 1.0e-4
      assert abs(sol.rx_clock_s - @clock_m / @c) < 1.0e-13

      for {sat, expected} <- true_ambiguities(ctx.sats) do
        assert abs(sol.ambiguities_m[sat] - expected) < 1.0e-4
      end

      for {_sat, residual} <- sol.residuals_m do
        assert abs(residual.code_m) < 1.0e-4
        assert abs(residual.phase_m) < 1.0e-4
      end

      assert sol.used_sats == Enum.map(ctx.sats, &elem(&1, 0))
      assert sol.metadata.converged
      assert sol.metadata.status == :position_tolerance
      assert sol.metadata.code_rms_m < 1.0e-4
      assert sol.metadata.phase_rms_m < 1.0e-4
    end

    test "applies a-priori troposphere to code and phase", ctx do
      assert {:ok, %Solution{} = sol} =
               PrecisePositioning.solve_float(ctx.sp3, ctx.tropo_observations, @epoch,
                 initial_guess: {3_513_400.0, 780_100.0, 5_249_000.0, -20.0},
                 troposphere: true,
                 pressure_hpa: @met.pressure_hpa,
                 temperature_k: @met.temperature_k,
                 relative_humidity: @met.relative_humidity
               )

      assert position_error(sol.position, @truth) < 1.0e-3
      assert abs(sol.rx_clock_m - @clock_m) < 1.0e-4
      assert sol.metadata.troposphere_applied
      assert sol.metadata.code_rms_m < 1.0e-4
      assert sol.metadata.phase_rms_m < 1.0e-4

      assert {:ok, uncorrected} =
               PrecisePositioning.solve_float(ctx.sp3, ctx.tropo_observations, @epoch,
                 initial_guess: {3_513_400.0, 780_100.0, 5_249_000.0, -20.0}
               )

      refute uncorrected.metadata.troposphere_applied
      assert uncorrected.metadata.code_rms_m > sol.metadata.code_rms_m + 0.1
    end

    test "accepts the VMF1 tropospheric mapping (B1)", ctx do
      # MJD 59024.0 is 2020-06-24 00:00 UTC; supply a site-wise VMF1 `a`
      # coefficient series bracketing the noon epoch (00/06/12/18 UT nodes).
      vmf1_samples = [
        %{mjd: 59_024.0, ah: 0.001_23, aw: 0.000_56},
        %{mjd: 59_024.25, ah: 0.001_24, aw: 0.000_57},
        %{mjd: 59_024.5, ah: 0.001_25, aw: 0.000_58},
        %{mjd: 59_024.75, ah: 0.001_26, aw: 0.000_59}
      ]

      assert {:ok, %Solution{} = sol} =
               PrecisePositioning.solve_float(ctx.sp3, ctx.tropo_observations, @epoch,
                 initial_guess: {3_513_400.0, 780_100.0, 5_249_000.0, -20.0},
                 troposphere: true,
                 tropo_mapping: {:vmf1, vmf1_samples},
                 pressure_hpa: @met.pressure_hpa,
                 temperature_k: @met.temperature_k,
                 relative_humidity: @met.relative_humidity
               )

      assert sol.metadata.converged
      assert sol.metadata.troposphere_applied

      # The observations were synthesized with the Niell mapping, so a VMF1 solve
      # differs from the Niell solve; the difference proves the mapping selection
      # reaches the core (and stays physically small).
      assert {:ok, niell} =
               PrecisePositioning.solve_float(ctx.sp3, ctx.tropo_observations, @epoch,
                 initial_guess: {3_513_400.0, 780_100.0, 5_249_000.0, -20.0},
                 troposphere: true,
                 pressure_hpa: @met.pressure_hpa,
                 temperature_k: @met.temperature_k,
                 relative_humidity: @met.relative_humidity
               )

      delta =
        position_error(sol.position, {niell.position.x_m, niell.position.y_m, niell.position.z_m})

      assert delta > 0.0
      assert delta < 1.0
    end

    test "rejects an empty VMF1 site series", ctx do
      assert {:error, {:invalid_option, :tropo_mapping}} =
               PrecisePositioning.solve_float(ctx.sp3, ctx.tropo_observations, @epoch,
                 initial_guess: {3_513_400.0, 780_100.0, 5_249_000.0, -20.0},
                 troposphere: true,
                 tropo_mapping: {:vmf1, []}
               )
    end

    test "can seed itself from the code-only SPP solution", ctx do
      assert {:ok, %Solution{} = sol} =
               PrecisePositioning.solve_float(ctx.sp3, ctx.observations, @epoch,
                 spp_initial_guess: {3_513_400.0, 780_100.0, 5_249_000.0, 0.0}
               )

      assert position_error(sol.position, @truth) < 1.0e-3
      assert abs(sol.rx_clock_m - @clock_m) < 1.0e-4
    end

    test "a phase fault appears in the phase residuals, not the code residuals", ctx do
      [{bad_sat, _obs} | _] = ctx.sats

      faulted =
        Enum.map(ctx.observations, fn
          %{satellite_id: ^bad_sat} = obs -> %{obs | phase_m: obs.phase_m + 1.25}
          obs -> obs
        end)

      assert {:ok, %Solution{} = sol} =
               PrecisePositioning.solve_float(ctx.sp3, faulted, @epoch,
                 initial_guess: {3_513_400.0, 780_100.0, 5_249_000.0, -20.0}
               )

      assert abs(sol.residuals_m[bad_sat].code_m) < 1.0e-3

      # A float ambiguity per satellite absorbs a constant phase offset on a
      # one-epoch solve, so the residual stays small and the ambiguity records
      # the faulted offset.
      assert abs(sol.residuals_m[bad_sat].phase_m) < 1.0e-3

      assert abs(
               sol.ambiguities_m[bad_sat] -
                 (Map.fetch!(true_ambiguities(ctx.sats), bad_sat) + 1.25)
             ) < 1.0e-3
    end
  end

  describe "ephemeris sources" do
    alias Sidereon.GNSS.EphemerisSource

    setup ctx do
      zeros = {0.0, 0.0, 0.0, 0.0}
      {:ok, interpolant} = Interpolant.from_sp3(ctx.sp3)
      {:ok, with_sets} = WithIonosphere.new(ctx.sp3, gps: %{alpha: zeros, beta: zeros})

      {:ok, function} =
        EphemerisSource.Function.new(
          fn satellite, t, remainder ->
            t = t + remainder

            case EphemerisSource.try_position_optional_clock_selected_at_j2000_s(ctx.sp3, satellite, t, t) do
              {:ok, %{clock_s: _} = state} -> Map.take(state, [:position_m, :clock_s])
              _none -> nil
            end
          end,
          time_scale: :gpst
        )

      start = [initial_guess: {3_513_400.0, 780_100.0, 5_249_000.0, -20.0}]
      {:ok, seed} = PrecisePositioning.solve_float_epochs(ctx.sp3, ctx.fixed_epoch_observations, seed_options())

      initial = %{
        position_m: seed.position,
        clocks_m: Enum.map(seed.epoch_clocks, & &1.rx_clock_m),
        ambiguities_m: seed.ambiguities_m
      }

      fixed = [ambiguity_wavelength_m: @l1_wavelength_m]

      solves = [
        &PrecisePositioning.solve_float(&1, ctx.observations, @epoch, start),
        &RAIM.fde_float_epoch(&1, ctx.observations, @epoch, start),
        &RAIM.solve_float_epoch_with_raim(&1, ctx.observations, @epoch, start),
        &PrecisePositioning.solve_float_epochs(&1, ctx.epoch_observations, seed_options()),
        &PrecisePositioning.solve_fixed_epochs(&1, ctx.fixed_epoch_observations, fixed ++ seed_options()),
        &PrecisePositioning.solve_ppp_float(&1, ctx.fixed_epoch_observations, initial),
        &PrecisePositioning.solve_ppp_float_detailed(&1, ctx.fixed_epoch_observations, initial),
        &PrecisePositioning.solve_ppp_fixed(&1, ctx.fixed_epoch_observations, seed, fixed),
        &PrecisePositioning.solve_ppp_fixed_detailed(&1, ctx.fixed_epoch_observations, seed, fixed),
        &Kinematic.solve_kinematic_ppp(&1, ctx.epoch_observations, kinematic_config())
      ]

      {:ok,
       same: [interpolant, with_sets, RinexSppSource.new(ctx.sp3)],
       function: function,
       solves: solves,
       seed: seed,
       initial: initial}
    end

    test "every solve takes every source", ctx do
      for solve <- ctx.solves do
        assert {:ok, expected} = solve.(ctx.sp3)
        for source <- ctx.same, do: assert(solve.(source) == {:ok, expected})
        assert {:ok, found} = solve.(ctx.function)
        assert position_error(place(found), place(expected)) < 5.0e-3
        assert solve.(:sp3) == {:error, :invalid_source}
      end
    end

    test "the corrections computed before a solve take an SP3 product", ctx do
      start = [initial_guess: {3_513_400.0, 780_100.0, 5_249_000.0, -20.0}, solid_earth_tide: true]
      [interpolant | wrapped] = ctx.same
      solve = &PrecisePositioning.solve_float(&1, ctx.observations, @epoch, start)
      assert {:ok, _} = expected = solve.(ctx.sp3)
      for source <- wrapped, do: assert(solve.(source) == expected)

      for source <- [interpolant, ctx.function],
          do: assert(solve.(source) == {:error, {:unsupported_option, :solid_earth_tide}})
    end

    test "a stated start and a stated float solution take a strategy", ctx do
      epochs = ctx.fixed_epoch_observations
      fixed = [ambiguity_wavelength_m: @l1_wavelength_m]
      # Both start away from the solution, so that each strategy has steps to compute.
      displaced = &Map.update!(&1, :x_m, fn x -> x + 40.0 end)
      seed = %{ctx.seed | position: displaced.(ctx.seed.position)}
      initial = %{ctx.initial | position_m: seed.position}

      for {solve, opts} <- [
            {&PrecisePositioning.solve_ppp_float(ctx.sp3, epochs, initial, &1), []},
            {&PrecisePositioning.solve_ppp_float_detailed(ctx.sp3, epochs, initial, &1), []},
            {&PrecisePositioning.solve_ppp_fixed(ctx.sp3, epochs, seed, &1), fixed},
            {&PrecisePositioning.solve_ppp_fixed_detailed(ctx.sp3, epochs, seed, &1), fixed},
            {&PrecisePositioning.solve_float_epochs(ctx.sp3, epochs, &1), seed_options()},
            {&PrecisePositioning.solve_fixed_epochs(ctx.sp3, epochs, &1), fixed ++ seed_options()}
          ] do
        assert {:ok, plain} = solve.(opts)
        assert solve.([strategy: :reference] ++ opts) == {:ok, plain}
        assert {:ok, canonical} = solve.([strategy: :canonical] ++ opts)
        assert canonical != plain
        assert position_error(canonical.position, place(plain)) < 1.0e-6
        assert solve.([strategy: :owned_deterministic] ++ opts) == {:error, {:invalid_option, :strategy}}
      end

      assert PrecisePositioning.solve_ppp_fixed(ctx.sp3, epochs, ctx.initial, fixed) ==
               {:error, {:invalid_field, :float_solution}}
    end

    defp seed_options, do: [initial_guess: %{position: {3_513_400.0, 780_100.0, 5_249_000.0}, clock_m: -20.0}]

    defp place(solutions) when is_list(solutions), do: List.last(solutions).position_m
    defp place(%{solution: solution}), do: place(solution)
    defp place(%{position: %{x_m: x, y_m: y, z_m: z}}), do: {x, y, z}
  end

  describe "precise-positioning RAIM/FDE" do
    test "both snapshot drivers preserve the noncentrality limit refusal", ctx do
      opts = [initial_guess: {3_513_400.0, 780_100.0, 5_249_000.0, -20.0}]
      config = %{RAIM.config() | chi_square_threshold: 1.0e12}

      for fun <- [&RAIM.fde_float_epoch/5, &RAIM.solve_float_epoch_with_raim/5] do
        assert {:error, %RAIM.Error{kind: :unsupported_noncentrality}} =
                 fun.(ctx.sp3, ctx.observations, @epoch, opts, config)
      end
    end

    test "an option that is nil is not stated", ctx do
      opts = [initial_guess: {3_513_400.0, 780_100.0, 5_249_000.0, -20.0}, troposphere: true]

      for fun <- [&RAIM.fde_float_epoch/4, &RAIM.solve_float_epoch_with_raim/4] do
        assert {:ok, _} = plain = fun.(ctx.sp3, ctx.observations, @epoch, opts)

        for key <- [:pressure_hpa, :tropo_mapping, :estimate_ztd, :position_tolerance_m, :max_iterations, :code_bias] do
          assert fun.(ctx.sp3, ctx.observations, @epoch, [{key, nil} | opts]) == plain, inspect(key)
        end
      end
    end

    test "zero redundancy FDE reports untested", ctx do
      opts = [initial_guess: {3_513_400.0, 780_100.0, 5_249_000.0, -20.0}]
      assert {:ok, result} = RAIM.fde_float_epoch(ctx.sp3, Enum.take(ctx.observations, 4), @epoch, opts)
      assert result.status == :untested
      assert result.raim.status == :not_enough_redundancy
      assert result.raim.redundancy == 0
      assert result.solution.metadata.posterior_variance_factor_estimated == false
    end

    test "both drivers preserve the core invalid RAIM configuration detail", ctx do
      opts = [initial_guess: {3_513_400.0, 780_100.0, 5_249_000.0, -20.0}]
      config = %{RAIM.config() | false_alarm_probability: 0.0}

      for fun <- [&RAIM.fde_float_epoch/5, &RAIM.solve_float_epoch_with_raim/5] do
        assert {:error, %RAIM.Error{} = error} = fun.(ctx.sp3, ctx.observations, @epoch, opts, config)
        assert error.kind == :invalid_config
        assert error.field == "false_alarm_probability"
        assert error.reason == "must be inside (0, 1)"
        assert to_string(error) == "invalid RAIM configuration false_alarm_probability: must be inside (0, 1)"
      end
    end
  end

  describe "two signals of one satellite" do
    @start {3_513_400.0, 780_100.0, 5_249_000.0, -20.0}
    @codes %{code1: "1C", code2: "2W", phase1: "1C", phase2: "2W"}

    # The second signal of the first satellite, with an ambiguity of its own.
    defp with_second_signal([first | rest], fields) do
      second = Map.merge(first, Map.merge(%{ambiguity_id: "second", phase_m: first.phase_m + 5.0}, fields))
      [first, second | rest]
    end

    test "are solved with an ambiguity each", ctx do
      [first | rest] = ctx.observations
      first = Map.put(first, :signals, @codes)
      other = %{signals: %{@codes | code2: "2L", phase2: "2L"}}

      for start <- [[initial_guess: @start], []] do
        assert {:ok, sol} =
                 PrecisePositioning.solve_float(ctx.sp3, with_second_signal([first | rest], other), @epoch, start)

        assert position_error(sol.position, @truth) < 1.0e-3
        assert_in_delta sol.ambiguities_m["second"] - sol.ambiguities_m[first.satellite_id], 5.0, 1.0e-3
        assert %{code_m: _, phase_m: _} = sol.residuals_m["second"]
        assert map_size(sol.residuals_m) == length(ctx.observations) + 1
      end

      # Four observations of three satellites are too few.
      three = with_second_signal(Enum.take([first | rest], 3), other)

      assert PrecisePositioning.solve_float(ctx.sp3, three, @epoch, initial_guess: @start) ==
               {:error, {:too_few_satellites, 3, 4}}
    end

    test "are solved over an arc, and refused without different signals or carriers", ctx do
      arc = fn fields ->
        for %{observations: [first | rest]} = epoch <- ctx.epoch_observations,
            do: %{
              epoch
              | observations: with_second_signal([Map.merge(first, %{f1_hz: 1.0e9, f2_hz: 2.0e9}) | rest], fields)
            }
      end

      solve = &PrecisePositioning.solve_float_epochs(ctx.sp3, &1, initial_guess: @start)
      assert {:ok, sol} = solve.(arc.(%{f2_hz: 2.5e9}))
      assert position_error(sol.position, @truth) < 1.0e-3
      assert sol.ambiguities_m["second"]
      assert solve.(arc.(%{})) == {:error, {:missing_ambiguity, "second"}}

      assert {:error, error} = Kinematic.solve_kinematic_ppp(ctx.sp3, arc.(%{}), kinematic_config())
      assert %{kind: :invalid_input, field: "kinematic PPP epoch observations"} = error
    end
  end

  describe "kinematic precise positioning" do
    alias Sidereon.GNSS.PrecisePositioning.Kinematic

    test "corrects one predicted state and solves the ordered arc", ctx do
      config = kinematic_config()
      first = hd(ctx.epoch_observations)
      ambiguity_ids = Enum.map(first.observations, & &1.satellite_id)

      assert {:ok, predicted} =
               Kinematic.predict_kinematic_state(
                 config.initial_state,
                 config.initial_covariance_m2,
                 0.0,
                 ambiguity_ids,
                 config
               )

      assert {:ok, corrected} =
               Kinematic.correct_kinematic_state(
                 ctx.sp3,
                 ctx.epoch_observations,
                 0,
                 predicted.state,
                 predicted.covariance_m2,
                 config
               )

      assert corrected.summary.used_sats == ambiguity_ids
      assert corrected.summary.innovation_rms_m >= 0.0
      assert corrected.summary.ssr_bias_exclusions == []
      assert corrected.summary.unplaced_observations == []

      assert {:ok, solutions} = Kinematic.solve_kinematic_ppp(ctx.sp3, ctx.epoch_observations, config)
      assert length(solutions) == 3
      assert Enum.all?(solutions, &(&1.status == :updated))
      assert List.last(solutions).used_sats == ambiguity_ids

      for key <- [:troposphere, :pressure_hpa, :tropo_mapping, :code_bias] do
        assert Kinematic.solve_kinematic_ppp(ctx.sp3, ctx.epoch_observations, config, [{key, nil}]) == {:ok, solutions}

        assert Kinematic.correct_kinematic_state(
                 ctx.sp3,
                 ctx.epoch_observations,
                 0,
                 predicted.state,
                 predicted.covariance_m2,
                 config,
                 [{key, nil}]
               ) == {:ok, corrected}
      end

      assert position_error(List.last(solutions).position_m, @truth) < 10.0
    end

    test "preserves invalid covariance field, reason, and display text", ctx do
      config = %{kinematic_config() | initial_covariance_m2: [[1.0]]}

      assert {:error, %Kinematic.Error{} = error} =
               Kinematic.solve_kinematic_ppp(ctx.sp3, ctx.epoch_observations, config)

      assert error.kind == :invalid_input
      assert error.field == "kinematic PPP covariance row count"
      assert is_binary(error.reason)
      assert to_string(error) =~ "invalid kinematic PPP input kinematic PPP covariance"
    end
  end

  describe "solve_float_epochs/3" do
    test "recovers static position, per-epoch clocks, and constant ambiguities", ctx do
      assert {:ok, sol} =
               PrecisePositioning.solve_float_epochs(ctx.sp3, ctx.epoch_observations,
                 initial_guess: {3_513_400.0, 780_100.0, 5_249_000.0, -20.0}
               )

      assert position_error(sol.position, @truth) < 1.0e-3
      assert sol.epochs == @epochs
      expected_sats = ctx.multi_sats |> Enum.map(&elem(&1, 0)) |> Enum.sort()
      assert sol.used_sats == expected_sats
      assert sol.metadata.n_epochs == 3
      assert sol.metadata.n_observations == 24
      assert sol.metadata.converged
      assert sol.metadata.status == :state_tolerance

      for {clock, expected} <- Enum.zip(sol.epoch_clocks, @epoch_clocks_m) do
        assert abs(clock.rx_clock_m - expected) < 1.0e-4
        assert abs(clock.rx_clock_s - expected / @c) < 1.0e-13
      end

      for {sat, expected} <- true_ambiguities(ctx.multi_sats) do
        assert abs(sol.ambiguities_m[sat] - expected) < 1.0e-4
      end

      for residual <- sol.residuals_m do
        assert abs(residual.code_m) < 1.0e-4
        assert abs(residual.phase_m) < 1.0e-4
      end
    end

    test "multi-epoch arcs apply a-priori troposphere consistently", ctx do
      assert {:ok, sol} =
               PrecisePositioning.solve_float_epochs(ctx.sp3, ctx.tropo_epoch_observations,
                 initial_guess: {3_513_400.0, 780_100.0, 5_249_000.0, -20.0},
                 troposphere: true,
                 pressure_hpa: @met.pressure_hpa,
                 temperature_k: @met.temperature_k,
                 relative_humidity: @met.relative_humidity
               )

      assert position_error(sol.position, @truth) < 1.0e-3
      assert sol.metadata.troposphere_applied
      assert sol.metadata.code_rms_m < 1.0e-4
      assert sol.metadata.phase_rms_m < 1.0e-4
    end

    test "multi-epoch arcs estimate a residual zenith troposphere delay", ctx do
      assert {:ok, sol} =
               PrecisePositioning.solve_float_epochs(ctx.sp3, ctx.ztd_epoch_observations,
                 initial_guess: {3_513_400.0, 780_100.0, 5_249_000.0, -20.0},
                 troposphere: true,
                 estimate_ztd: true,
                 pressure_hpa: @met.pressure_hpa,
                 temperature_k: @met.temperature_k,
                 relative_humidity: @met.relative_humidity
               )

      assert position_error(sol.position, @truth) < 1.0e-3
      assert abs(sol.ztd_residual_m - @residual_ztd_m) < 1.0e-4
      assert sol.metadata.troposphere_applied
      assert sol.metadata.ztd_estimated
      assert sol.metadata.code_rms_m < 1.0e-4
      assert sol.metadata.phase_rms_m < 1.0e-4
    end

    test "multi-epoch arcs expose temporal covariance and troposphere gradients", ctx do
      assert {:ok, sol} =
               PrecisePositioning.solve_float_epochs(ctx.sp3, ctx.tropo_epoch_observations,
                 initial_guess: {3_513_400.0, 780_100.0, 5_249_000.0, -20.0},
                 troposphere: true,
                 estimate_tropo_gradients: true,
                 pressure_hpa: @met.pressure_hpa,
                 temperature_k: @met.temperature_k,
                 relative_humidity: @met.relative_humidity
               )

      assert position_error(sol.position, @truth) < 1.0e-3
      assert abs(sol.tropo_gradient_north_m) < 1.0e-4
      assert abs(sol.tropo_gradient_east_m) < 1.0e-4
      assert square_matrix?(sol.tropo_gradient_covariance_m2, 2)
      assert square_matrix?(sol.formal_tropo_gradient_covariance_m2, 2)
      assert square_matrix?(sol.temporal_position_covariance.ecef_m2, 3)
      assert square_matrix?(sol.temporal_position_covariance.enu_m2, 3)
      assert sol.metadata.tropo_gradients_estimated
      assert sol.metadata.temporal_position_covariance_scale_factor >= 1.0
      assert sol.metadata.temporal_correlation.nominal_sample_count == 48
      assert sol.metadata.temporal_correlation.arcs_used > 0
    end

    test "elevation cutoff reaches the core PPP solver", ctx do
      assert {:error, {:insufficient_observations_after_elevation_cutoff, 89.0, retained, required}} =
               PrecisePositioning.solve_float_epochs(ctx.sp3, ctx.epoch_observations,
                 initial_guess: {3_513_400.0, 780_100.0, 5_249_000.0, -20.0},
                 elevation_cutoff_deg: 89.0
               )

      assert retained < required
    end

    test "can seed a multi-epoch arc from code-only SPP solutions", ctx do
      assert {:ok, sol} =
               PrecisePositioning.solve_float_epochs(ctx.sp3, ctx.epoch_observations,
                 spp_initial_guess: {3_513_400.0, 780_100.0, 5_249_000.0, 0.0}
               )

      assert position_error(sol.position, @truth) < 1.0e-3
      assert abs(hd(Enum.map(sol.epoch_clocks, & &1.rx_clock_m)) - hd(@epoch_clocks_m)) < 1.0e-4
    end

    test "multi-epoch input errors are tagged", ctx do
      one = [hd(ctx.epoch_observations)]

      assert {:error, {:too_few_epochs, 1, 2}} =
               PrecisePositioning.solve_float_epochs(ctx.sp3, one)

      duplicated = [hd(ctx.epoch_observations), hd(ctx.epoch_observations)]

      assert {:error, {:duplicate_epoch, @epoch}} =
               PrecisePositioning.solve_float_epochs(ctx.sp3, duplicated)

      assert {:error, {:invalid_option, :ambiguity_tolerance_m}} =
               PrecisePositioning.solve_float_epochs(ctx.sp3, ctx.epoch_observations,
                 initial_guess: {3_513_400.0, 780_100.0, 5_249_000.0, -20.0},
                 ambiguity_tolerance_m: -1.0
               )

      assert {:error, {:invalid_option, :estimate_ztd}} =
               PrecisePositioning.solve_float_epochs(ctx.sp3, ctx.epoch_observations,
                 initial_guess: {3_513_400.0, 780_100.0, 5_249_000.0, -20.0},
                 estimate_ztd: true
               )

      assert {:error, {:invalid_option, :ztd_tolerance_m}} =
               PrecisePositioning.solve_float_epochs(ctx.sp3, ctx.epoch_observations,
                 initial_guess: {3_513_400.0, 780_100.0, 5_249_000.0, -20.0},
                 troposphere: true,
                 estimate_ztd: true,
                 ztd_tolerance_m: -1.0
               )
    end
  end

  describe "solve_ppp_auto_init_float/3 (core auto-init driver delegation)" do
    test "auto-inits from the SPP code seed and recovers static truth", ctx do
      assert {:ok, sol} =
               PrecisePositioning.solve_ppp_auto_init_float(ctx.sp3, ctx.epoch_observations,
                 spp_initial_guess: {3_513_400.0, 780_100.0, 5_249_000.0, 0.0}
               )

      assert position_error(sol.position, @truth) < 1.0e-3
      assert sol.epochs == @epochs

      for {clock, expected} <- Enum.zip(sol.epoch_clocks, @epoch_clocks_m) do
        assert abs(clock.rx_clock_m - expected) < 1.0e-4
      end

      for {sat, expected} <- true_ambiguities(ctx.multi_sats) do
        assert abs(sol.ambiguities_m[sat] - expected) < 1.0e-4
      end
    end

    test "matches the default solve_float_epochs/3 entry point on the same arc", ctx do
      base = [spp_initial_guess: {3_513_400.0, 780_100.0, 5_249_000.0, 0.0}]

      assert {:ok, driven} =
               PrecisePositioning.solve_ppp_auto_init_float(ctx.sp3, ctx.epoch_observations, base)

      assert {:ok, reference} =
               PrecisePositioning.solve_float_epochs(ctx.sp3, ctx.epoch_observations, base)

      assert driven == reference
      assert :erlang.term_to_binary(driven) == :erlang.term_to_binary(reference)
    end

    test "applies the residual ionosphere and refuses what the start or the model does not read", ctx do
      solve = &PrecisePositioning.solve_ppp_auto_init_float(ctx.sp3, ctx.epoch_observations, &1)
      start = [spp_initial_guess: {3_513_400.0, 780_100.0, 5_249_000.0, 0.0}]
      guess = [initial_guess: %{position: {3_513_400.0, 780_100.0, 5_249_000.0}, clock_m: -20.0}]

      assert {:ok, %{residual_ionosphere_m: estimated}} = solve.([estimate_residual_ionosphere: true] ++ start)
      assert map_size(estimated) > 0

      assert solve.(guess ++ start) == {:error, {:invalid_option, :spp_initial_guess}}
      assert solve.([spp_troposphere: true] ++ guess) == {:error, {:invalid_option, :spp_troposphere}}
      assert {:ok, _} = solve.([spp_troposphere: false] ++ guess)
      met = [spp_met: %{@met | pressure_hpa: 900.0}]
      assert solve.(met ++ start) == {:error, {:option_requires, :spp_met, :spp_troposphere}}
      assert solve.(met ++ [spp_troposphere: false] ++ start) == solve.(start)
      assert solve.(met ++ [spp_troposphere: false] ++ guess) == solve.(guess)
      assert solve.(met ++ guess) == {:error, {:invalid_option, :spp_met}}

      # Without an effect here, and still checked for its names.
      misspelled = [spp_met: Map.put(@met, :bogus_key, 1), spp_troposphere: false]
      assert solve.(misspelled ++ start) == {:error, {:invalid_option, :bogus_key}}

      part = [spp_troposphere: true, spp_met: Map.delete(@met, :temperature_k)]
      assert solve.(part ++ start) == {:error, {:missing_field, :temperature_k}}
      assert solve.([spp_troposphere: true, spp_met: %{}] ++ start) == solve.([spp_troposphere: true] ++ start)

      assert solve.([pressure_hpa: 900.0] ++ start) == {:error, {:option_requires, :pressure_hpa, :troposphere}}
      assert solve.([ztd_tolerance_m: 1.0] ++ start) == {:error, {:invalid_option, :ztd_tolerance_m}}

      # The start of the solve over epochs takes the troposphere of the solve.
      epochs = &PrecisePositioning.solve_float_epochs(ctx.sp3, ctx.epoch_observations, &1 ++ start)
      assert {:ok, _} = plain = epochs.([])
      assert epochs.(met) == {:error, {:option_requires, :spp_met, :spp_troposphere}}
      assert epochs.([troposphere: false] ++ met) == plain

      data = [pressure_hpa: 900.0, temperature_k: 280.0, relative_humidity: 0.1, tropo_mapping: :niell]
      assert solve.([troposphere: false] ++ data ++ start) == solve.(start)

      assert solve.([troposphere: true, ztd_tolerance_m: 1.0] ++ start) ==
               {:error, {:invalid_option, :ztd_tolerance_m}}

      defaults = [tropo_mapping: :niell, ztd_tolerance_m: CoreDefaults.get(:ppp, :ztd_tolerance_m)]

      assert solve.(defaults ++ start) == solve.(start)
      assert solve.(Enum.map(defaults, fn {key, _} -> {key, nil} end) ++ start) == solve.(start)
      assert solve.([spp_initial_guess: {0, 0, 0, 0}, spp_met: nil] ++ guess) == solve.(guess)
      assert solve.([spp_met: @met] ++ guess) == {:error, {:invalid_option, :spp_met}}

      assert PrecisePositioning.solve_float(
               ctx.sp3,
               ctx.observations,
               @epoch,
               [initial_guess: {3_513_400.0, 780_100.0, 5_249_000.0, -20.0}] ++ start
             ) == {:error, {:invalid_option, :spp_initial_guess}}
    end

    test "accepts an explicit initial guess that bypasses the SPP seed", ctx do
      assert {:ok, sol} =
               PrecisePositioning.solve_ppp_auto_init_float(ctx.sp3, ctx.epoch_observations,
                 initial_guess: %{
                   position: {3_513_400.0, 780_100.0, 5_249_000.0},
                   clock_m: -20.0
                 }
               )

      assert position_error(sol.position, @truth) < 1.0e-3
    end

    test "enabled SPP troposphere rejects invalid seed meteorology", ctx do
      assert {:error, {:code_seed_failed, 0, "invalid SPP input met.pressure_hpa: not positive"}} =
               PrecisePositioning.solve_ppp_auto_init_float(ctx.sp3, ctx.epoch_observations,
                 spp_initial_guess: {3_513_400.0, 780_100.0, 5_249_000.0, 0.0},
                 spp_troposphere: true,
                 spp_met: %{pressure_hpa: 0.0, temperature_k: 288.15, relative_humidity: 0.5}
               )
    end
  end

  describe "solve_ppp_auto_init_fixed/3 (core auto-init driver delegation)" do
    test "auto-inits, solves the float arc, and fixes integers", ctx do
      assert {:ok, %FixedSolution{} = sol} =
               PrecisePositioning.solve_ppp_auto_init_fixed(ctx.sp3, ctx.fixed_epoch_observations,
                 initial_guess: %{
                   position: {3_513_400.0, 780_100.0, 5_249_000.0},
                   clock_m: -20.0
                 },
                 ambiguity_wavelength_m: @l1_wavelength_m
               )

      assert position_error(sol.position, @truth) < 1.0e-3
      assert sol.metadata.integer_status == :fixed

      for {sat, cycles} <- true_fixed_cycles(ctx.multi_sats) do
        assert sol.fixed_ambiguities_cycles[sat] == cycles
      end
    end

    test "matches the default solve_fixed_epochs/3 entry point on the same arc", ctx do
      base = [
        spp_initial_guess: {3_513_400.0, 780_100.0, 5_249_000.0, 0.0},
        ambiguity_wavelength_m: @l1_wavelength_m
      ]

      assert {:ok, %FixedSolution{} = driven} =
               PrecisePositioning.solve_ppp_auto_init_fixed(ctx.sp3, ctx.fixed_epoch_observations, base)

      assert {:ok, %FixedSolution{} = reference} =
               PrecisePositioning.solve_fixed_epochs(ctx.sp3, ctx.fixed_epoch_observations, base)

      assert driven == reference
      assert :erlang.term_to_binary(driven) == :erlang.term_to_binary(reference)
    end
  end

  describe "strategy-selecting PPP auto-init drivers" do
    test "reference strategy recovers the independently synthesized float truth", ctx do
      assert {:ok, solution} =
               PrecisePositioning.solve_ppp_auto_init_float(ctx.sp3, ctx.epoch_observations,
                 strategy: :reference,
                 initial_guess: %{position: @truth, clock_m: @clock_m}
               )

      assert position_error(solution.position, @truth) < 1.0e-3
      assert solution.metadata.status == :state_tolerance
      assert Enum.uniq([:reference, :reference]) == [:reference]
      assert MapSet.size(MapSet.new([:reference, :canonical])) == 2
    end

    test "canonical strategy reaches the core fixed driver", ctx do
      assert {:ok, solution} =
               PrecisePositioning.solve_ppp_auto_init_fixed(ctx.sp3, ctx.fixed_epoch_observations,
                 strategy: :canonical,
                 initial_guess: %{position: @truth, clock_m: @clock_m},
                 ambiguity_wavelength_m: @l1_wavelength_m
               )

      assert position_error(solution.position, @truth) < 1.0e-3
      assert solution.metadata.integer_status == :fixed
    end

    test "refuses an unknown strategy before entering native code", ctx do
      assert {:error, {:invalid_option, :strategy}} =
               PrecisePositioning.solve_ppp_auto_init_float(ctx.sp3, ctx.epoch_observations, strategy: :other)

      assert {:error, {:invalid_option, :strategy}} =
               PrecisePositioning.solve_ppp_auto_init_fixed(ctx.sp3, ctx.fixed_epoch_observations, strategy: :other)
    end
  end

  describe "detailed PPP solve errors" do
    test "float and fixed paths retain the core field and reason additively", ctx do
      base = [initial_guess: {3_513_400.0, 780_100.0, 5_249_000.0, -20.0}]
      assert {:ok, seed} = PrecisePositioning.solve_float_epochs(ctx.sp3, ctx.fixed_epoch_observations, base)

      initial_state = %{
        position_m: position_tuple(seed.position),
        clocks_m: Enum.map(seed.epoch_clocks, & &1.rx_clock_m),
        ambiguities_m: seed.ambiguities_m
      }

      expected =
        {:error,
         {:invalid_solve_option, "max_iterations", "must be positive",
          "invalid PPP solve option max_iterations: must be positive"}}

      assert ^expected =
               PrecisePositioning.solve_ppp_float_detailed(
                 ctx.sp3,
                 ctx.fixed_epoch_observations,
                 initial_state,
                 max_iterations: 0
               )

      assert {:ok, float} =
               PrecisePositioning.solve_ppp_float(ctx.sp3, ctx.fixed_epoch_observations, initial_state)

      assert ^expected =
               PrecisePositioning.solve_ppp_fixed_detailed(
                 ctx.sp3,
                 ctx.fixed_epoch_observations,
                 float,
                 ambiguity_wavelength_m: @l1_wavelength_m,
                 max_iterations: 0
               )

      assert {:error, {:invalid_option, :max_iterations}} =
               PrecisePositioning.solve_ppp_float(
                 ctx.sp3,
                 ctx.fixed_epoch_observations,
                 initial_state,
                 max_iterations: 0
               )
    end
  end

  describe "solve_ppp_float/4 and solve_ppp_fixed/4 direct core delegations" do
    test "fixes integers from an existing float PPP solution", ctx do
      base = [initial_guess: {3_513_400.0, 780_100.0, 5_249_000.0, -20.0}]

      assert {:ok, float_seed} =
               PrecisePositioning.solve_float_epochs(ctx.sp3, ctx.fixed_epoch_observations, base)

      initial_state = %{
        position_m: position_tuple(float_seed.position),
        clocks_m: Enum.map(float_seed.epoch_clocks, & &1.rx_clock_m),
        ambiguities_m: float_seed.ambiguities_m
      }

      assert {:ok, float_direct} =
               PrecisePositioning.solve_ppp_float(
                 ctx.sp3,
                 ctx.fixed_epoch_observations,
                 initial_state,
                 estimate_residual_ionosphere: true
               )

      assert float_direct.metadata.posterior_variance_factor_estimated == true
      assert position_error(float_direct.position, @truth) < 1.0e-3
      assert map_size(float_direct.residual_ionosphere_m) == length(float_direct.used_sats)
      assert square_matrix?(float_direct.temporal_position_covariance.ecef_m2, 3)

      assert {:ok, %FixedSolution{} = fixed_direct} =
               PrecisePositioning.solve_ppp_fixed(
                 ctx.sp3,
                 ctx.fixed_epoch_observations,
                 float_seed,
                 ambiguity_wavelength_m: @l1_wavelength_m
               )

      assert fixed_direct.metadata.integer_status == :fixed
      assert fixed_direct.metadata.posterior_variance_factor_estimated == true
      assert fixed_direct.float_solution == float_seed
      assert fixed_direct.solved_epoch_indices == [0, 1, 2]
      assert fixed_direct.ssr_bias_exclusions == []
      assert fixed_direct.unplaced_observations == []

      for residual <- fixed_direct.residuals_m do
        assert residual.ambiguity_id == residual.satellite_id
        assert Enum.at(fixed_direct.epochs, residual.epoch_index) == residual.epoch
      end

      assert fixed_direct.residual_ionosphere_m == %{}
      assert square_matrix?(fixed_direct.temporal_position_covariance.ecef_m2, 3)

      for {sat, cycles} <- true_fixed_cycles(ctx.multi_sats) do
        assert fixed_direct.fixed_ambiguities_cycles[sat] == cycles
      end
    end
  end

  describe "estimate_residual_ionosphere" do
    test "gives one float solution from every start, with delays that sum to zero", ctx do
      solve = fn offset_m, clock_m ->
        {x, y, z} = @truth

        state = %{
          position_m: {x + offset_m, y, z},
          clocks_m: Enum.map(@epochs, fn _epoch -> clock_m end),
          ambiguities_m: Map.new(ctx.multi_sats, fn {sat, _} -> {sat, 0.0} end)
        }

        assert {:ok, solution} =
                 PrecisePositioning.solve_ppp_float(ctx.sp3, ctx.epoch_observations, state,
                   estimate_residual_ionosphere: true
                 )

        solution
      end

      first = solve.(0.0, 0.0)
      assert first.metadata.converged
      assert map_size(first.residual_ionosphere_m) == length(ctx.multi_sats)

      for {offset_m, clock_m} <- [{1.0, 1.0}, {100.0, 100.0}, {-30.0, 8_000.0}] do
        other = solve.(offset_m, clock_m)
        assert other.metadata.converged
        assert abs(Enum.sum(Map.values(other.residual_ionosphere_m))) < 1.0e-6
        assert position_error(other.position, @truth) < 1.0e-3

        for {clock, expected} <- Enum.zip(other.epoch_clocks, @epoch_clocks_m) do
          assert abs(clock.rx_clock_m - expected) < 1.0e-3
        end

        for {sat, delay} <- other.residual_ionosphere_m do
          assert abs(delay - first.residual_ionosphere_m[sat]) < 1.0e-4
        end
      end
    end

    test "is refused by the fixed solves, stated or in the float solution", ctx do
      refused = {:error, {:unsupported_option, :estimate_residual_ionosphere}}
      wavelength = [ambiguity_wavelength_m: @l1_wavelength_m]
      stated = [estimate_residual_ionosphere: true] ++ wavelength
      epochs = ctx.fixed_epoch_observations
      start = [spp_initial_guess: {3_513_400.0, 780_100.0, 5_249_000.0, 0.0}]

      assert PrecisePositioning.solve_fixed_epochs(ctx.sp3, epochs, stated ++ start) == refused
      assert PrecisePositioning.solve_ppp_auto_init_fixed(ctx.sp3, epochs, stated ++ start) == refused

      for strategy <- [:reference, :canonical] do
        assert PrecisePositioning.solve_ppp_auto_init_fixed(ctx.sp3, epochs, [strategy: strategy] ++ stated ++ start) ==
                 refused
      end

      assert {:ok, %FixedSolution{}} =
               PrecisePositioning.solve_ppp_auto_init_fixed(
                 ctx.sp3,
                 epochs,
                 [estimate_residual_ionosphere: false] ++ wavelength ++ start
               )

      assert {:ok, plain} = PrecisePositioning.solve_float_epochs(ctx.sp3, epochs, start)

      assert {:ok, with_delays} =
               PrecisePositioning.solve_float_epochs(
                 ctx.sp3,
                 epochs,
                 [estimate_residual_ionosphere: true] ++ start
               )

      assert PrecisePositioning.solve_ppp_fixed(ctx.sp3, epochs, plain, stated) == refused

      assert PrecisePositioning.solve_ppp_fixed(ctx.sp3, epochs, with_delays, wavelength) ==
               {:error, {:invalid_field, :residual_ionosphere_m}}

      assert {:error, {:invalid_input, "estimate_residual_ionosphere", reason, _message}} =
               PrecisePositioning.solve_ppp_fixed_detailed(ctx.sp3, epochs, plain, stated)

      assert reason =~ "not available in a fixed solve"

      assert {:error, {:invalid_input, "ppp float_solution residual_ionosphere_m", ^reason, _message}} =
               PrecisePositioning.solve_ppp_fixed_detailed(ctx.sp3, epochs, with_delays, wavelength)
    end

    test "is singular with the observations of one epoch", ctx do
      assert PrecisePositioning.solve_float(ctx.sp3, ctx.observations, @epoch,
               initial_guess: {3_513_400.0, 780_100.0, 5_249_000.0, -20.0},
               estimate_residual_ionosphere: true
             ) == {:error, :singular_geometry}
    end
  end

  describe "float solution fields the fixed solve continues from" do
    test "carry the solved epochs, options and left-out observations", ctx do
      base = [initial_guess: {3_513_400.0, 780_100.0, 5_249_000.0, -20.0}, max_iterations: 12]

      assert {:ok, float} = PrecisePositioning.solve_float_epochs(ctx.sp3, ctx.fixed_epoch_observations, base)

      assert float.solved_epoch_indices == [0, 1, 2]
      assert Enum.map(float.epoch_clocks, & &1.epoch_index) == [0, 1, 2]
      assert float.ssr_bias_exclusions == []
      assert float.unplaced_observations == []
      assert float.residual_screen_removals == []
      assert float.metadata.solve_options.max_iterations == 12
      assert is_boolean(float.metadata.residual_screen)
    end

    test "an observation with a code that is not positive is left out, reported and passed back", ctx do
      base = [initial_guess: {3_513_400.0, 780_100.0, 5_249_000.0, -20.0}]

      assert {:ok, float_seed} =
               PrecisePositioning.solve_float_epochs(ctx.sp3, ctx.fixed_epoch_observations, base)

      [first, %{observations: [dropped | kept]} = second | rest] = ctx.fixed_epoch_observations
      epochs = [first, %{second | observations: [%{dropped | code_m: 0.0} | kept]} | rest]

      initial_state = %{
        position_m: position_tuple(float_seed.position),
        clocks_m: Enum.map(float_seed.epoch_clocks, & &1.rx_clock_m),
        ambiguities_m: float_seed.ambiguities_m
      }

      assert {:ok, float} = PrecisePositioning.solve_ppp_float(ctx.sp3, epochs, initial_state)

      assert float.unplaced_observations == [
               %{
                 epoch_index: 1,
                 satellite_id: dropped.satellite_id,
                 ambiguity_id: dropped.satellite_id,
                 reason: :code_not_positive
               }
             ]

      assert {:ok, %FixedSolution{} = fixed} =
               PrecisePositioning.solve_ppp_fixed(ctx.sp3, epochs, float, ambiguity_wavelength_m: @l1_wavelength_m)

      assert fixed.float_solution == float
      assert fixed.unplaced_observations == float.unplaced_observations

      typed_refusal = %{
        float
        | unplaced_observations: [
            %{
              epoch_index: 1,
              satellite_id: dropped.satellite_id,
              ambiguity_id: dropped.satellite_id,
              reason: {:ssr_correction_exceeds_limit, %{orbit_m: 0.31, clock_m: 0.44}}
            }
          ]
      }

      assert {:ok, ^typed_refusal} =
               PrecisePositioning.__float_solution_round_trip__(typed_refusal, epochs)
    end

    test "SSR bias exclusions cross the boundary with every field and reach the fixed solve", ctx do
      base = [initial_guess: {3_513_400.0, 780_100.0, 5_249_000.0, -20.0}]

      assert {:ok, float} = PrecisePositioning.solve_float_epochs(ctx.sp3, ctx.fixed_epoch_observations, base)

      [%{observations: [excluded | _]} | _] = ctx.fixed_epoch_observations
      sat = excluded.satellite_id
      solution = %{source: :rtcm_ssr, provider_id: 7, solution_id: 2}
      l1c = %{system: "G", code: "1C"}

      code_query = %{
        sat: sat,
        signal: {:physical, l1c},
        source_signal: %{source: :rtcm_ssr, system: "G", index: 0},
        status: :expired,
        bias_m: -1.25,
        solution: solution,
        iod_ssr: 4,
        ref_epoch_j2000_s: 646_229_000.5,
        lifetime: {:rtcm_update_interval, 5.0},
        details: {:epoch_expired, %{expiry_epoch_j2000_s: 646_229_090.5, query_epoch_j2000_s: 646_229_100.25}}
      }

      phase_query = %{
        sat: sat,
        signal: {:unknown, %{source: :galileo_has, system: "G", index: 13}},
        source_signal: %{source: :galileo_has, system: "G", index: 13},
        status: :unknown_signal,
        bias_m: 0.03,
        bias_cycles: 0.125,
        solution: %{source: :galileo_has, provider_id: 0, solution_id: 0},
        iod_ssr: nil,
        ref_epoch_j2000_s: 646_229_000.0,
        lifetime: {:galileo_has_validity_interval, 300.0},
        continuity_token: nil,
        discontinuity_indicator: {:galileo_has_pdi, 2},
        discontinuity_details: {:solution_changed, %{previous: solution, current: %{solution | solution_id: 3}}},
        details: {:unknown_signal, %{source: :galileo_has, system: "G", index: 13}}
      }

      detailed = %{
        epoch_index: 0,
        satellite_id: sat,
        ambiguity_id: sat,
        code_bias_missing: true,
        phase_bias_missing: false,
        transmit_time_failure:
          {:bias_record, %{transmit_time_j2000_s: 646_229_099.925, signal: {:physical, l1c}, status: :available}},
        application: %{
          epoch_index: 0,
          sat: sat,
          satellite_id: sat,
          ambiguity_id: sat,
          transmit_time_j2000_s: 646_229_099.925,
          applied_orbit_clock_solution: solution,
          observation_signals: %{code1: "1C", code2: "2W", phase1: "1C", phase2: "2W"},
          code_status: {:ut1_outside_coverage, :after_coverage},
          applied_code_if_m: nil,
          code1_report: %{epoch_index: 0, sat: sat, ambiguity_id: sat, signal: l1c, query_result: code_query},
          code2_report: nil,
          phase_status: :orbit_clock_solution_mismatch,
          applied_phase_if_m: 0.5,
          phase1_report: %{epoch_index: 0, sat: sat, ambiguity_id: sat, signal: l1c, query_result: phase_query},
          phase2_report: nil
        }
      }

      with_exclusion = %{float | ssr_bias_exclusions: [detailed]}

      # The native decoder builds the core records from the terms and the encoder
      # writes them back: every field survives the trip.
      assert {:ok, ^with_exclusion} =
               PrecisePositioning.__float_solution_round_trip__(with_exclusion, ctx.fixed_epoch_observations)

      for failure <- [
            :source_without_ssr_corrections,
            :transmit_time_unavailable,
            {:orbit_clock_solution, %{transmit_time_j2000_s: 646_229_099.925, applied: nil}}
          ] do
        variant = %{float | ssr_bias_exclusions: [%{detailed | transmit_time_failure: failure, application: nil}]}

        assert {:ok, ^variant} =
                 PrecisePositioning.__float_solution_round_trip__(variant, ctx.fixed_epoch_observations)
      end

      # A value this binding marks as not carried is refused on the way back.
      unrecognized = %{float | ssr_bias_exclusions: [%{detailed | transmit_time_failure: :unrecognized}]}

      assert {:error, message} =
               PrecisePositioning.__float_solution_round_trip__(unrecognized, ctx.fixed_epoch_observations)

      assert message =~ "unrecognized"

      # The fixed solve starts from the float solution's exclusions and reports them.
      assert {:ok, %FixedSolution{} = fixed} =
               PrecisePositioning.solve_ppp_fixed(
                 ctx.sp3,
                 ctx.fixed_epoch_observations,
                 with_exclusion,
                 ambiguity_wavelength_m: @l1_wavelength_m
               )

      assert fixed.ssr_bias_exclusions == [detailed]
      assert fixed.float_solution.ssr_bias_exclusions == [detailed]
    end
  end

  describe "solve_fixed_epochs/3" do
    test "recovers position, clocks, and integer ambiguities from exact code+phase", ctx do
      assert {:ok, %FixedSolution{} = sol} =
               PrecisePositioning.solve_fixed_epochs(ctx.sp3, ctx.fixed_epoch_observations,
                 initial_guess: {3_513_400.0, 780_100.0, 5_249_000.0, -20.0},
                 ambiguity_wavelength_m: @l1_wavelength_m
               )

      assert position_error(sol.position, @truth) < 1.0e-3
      assert sol.epochs == @epochs
      assert sol.used_sats == ctx.multi_sats |> Enum.map(&elem(&1, 0)) |> Enum.sort()
      assert sol.metadata.integer_status == :fixed
      assert sol.metadata.integer_method == :lambda
      assert sol.metadata.integer_ratio > 1.0e6
      assert sol.metadata.integer_candidates == 2

      for {clock, expected} <- Enum.zip(sol.epoch_clocks, @epoch_clocks_m) do
        assert abs(clock.rx_clock_m - expected) < 1.0e-4
      end

      for {sat, cycles} <- true_fixed_cycles(ctx.multi_sats) do
        assert sol.fixed_ambiguities_cycles[sat] == cycles
        assert abs(sol.fixed_ambiguities_m[sat] - cycles * @l1_wavelength_m) < 1.0e-9
      end

      for residual <- sol.residuals_m do
        assert abs(residual.code_m) < 1.0e-4
        assert abs(residual.phase_m) < 1.0e-4
      end
    end

    test "exports ambiguity covariance for independent ILS scoring", ctx do
      assert {:ok, %FixedSolution{} = sol} =
               PrecisePositioning.solve_fixed_epochs(ctx.sp3, ctx.fixed_epoch_observations,
                 initial_guess: {3_513_400.0, 780_100.0, 5_249_000.0, -20.0},
                 ambiguity_wavelength_m: @l1_wavelength_m
               )

      search = sol.metadata.ambiguity_search
      assert search.order == sol.used_sats
      assert Map.keys(search.float_cycles) |> Enum.sort() == search.order
      assert square_matrix?(search.covariance_cycles, length(search.order))
      assert square_matrix?(search.covariance_inverse_cycles, length(search.order))

      [{best_score, best_cycles}, {second_score, _second_cycles} | _] =
        brute_force_ils(search, 1)

      assert best_cycles == sol.fixed_ambiguities_cycles

      assert_in_delta best_score,
                      sol.metadata.integer_best_score,
                      abs(best_score) * 1.0e-6 + 1.0e-12

      assert_in_delta second_score,
                      sol.metadata.integer_second_best_score,
                      abs(second_score) * 1.0e-6 + 1.0e-12
    end

    test "bounded ILS gate catches non-rounding low-ratio candidates", ctx do
      [sat_a, sat_b | _] = ctx.multi_sats |> Enum.map(&elem(&1, 0)) |> Enum.sort()

      biased =
        bias_fixed_epoch_phases(ctx.fixed_epoch_observations, %{
          sat_a => 0.47,
          sat_b => -0.47
        })

      assert {:ok, %FixedSolution{} = sol} =
               PrecisePositioning.solve_fixed_epochs(ctx.sp3, biased,
                 initial_guess: {3_513_400.0, 780_100.0, 5_249_000.0, -20.0},
                 ambiguity_wavelength_m: @l1_wavelength_m
               )

      search = sol.metadata.ambiguity_search
      rounded = coordinate_rounded_cycles(search)
      [{best_score, best_cycles}, {second_score, _second_cycles} | _] = brute_force_ils(search, 1)

      assert sol.metadata.integer_status == :not_fixed
      assert best_cycles == sol.fixed_ambiguities_cycles
      assert best_cycles != rounded

      assert_in_delta best_score,
                      sol.metadata.integer_best_score,
                      abs(best_score) * 1.0e-6 + 1.0e-12

      assert_in_delta second_score,
                      sol.metadata.integer_second_best_score,
                      abs(second_score) * 1.0e-6 + 1.0e-12
    end

    test "fixed-ambiguity arcs apply a-priori troposphere consistently", ctx do
      fixed_tropo = synth_fixed_epoch_observations(ctx.sp3, ctx.multi_sats, troposphere: true)

      assert {:ok, %FixedSolution{} = sol} =
               PrecisePositioning.solve_fixed_epochs(ctx.sp3, fixed_tropo,
                 initial_guess: {3_513_400.0, 780_100.0, 5_249_000.0, -20.0},
                 ambiguity_wavelength_m: @l1_wavelength_m,
                 troposphere: true,
                 pressure_hpa: @met.pressure_hpa,
                 temperature_k: @met.temperature_k,
                 relative_humidity: @met.relative_humidity
               )

      assert position_error(sol.position, @truth) < 1.0e-3
      assert sol.metadata.troposphere_applied
      assert sol.metadata.integer_status == :fixed
      assert sol.metadata.code_rms_m < 1.0e-4
      assert sol.metadata.phase_rms_m < 1.0e-4
    end

    test "fixed-ambiguity arcs can down-weight low elevations", ctx do
      assert {:ok, %FixedSolution{} = sol} =
               PrecisePositioning.solve_fixed_epochs(ctx.sp3, ctx.fixed_epoch_observations,
                 initial_guess: {3_513_400.0, 780_100.0, 5_249_000.0, -20.0},
                 ambiguity_wavelength_m: @l1_wavelength_m,
                 elevation_weighting: true
               )

      assert position_error(sol.position, @truth) < 1.0e-3
      assert sol.metadata.integer_status == :fixed
      assert sol.metadata.code_rms_m < 1.0e-4
      assert sol.metadata.phase_rms_m < 1.0e-4

      code_weights = Enum.map(sol.residuals_m, & &1.code_weight)
      phase_weights = Enum.map(sol.residuals_m, & &1.phase_weight)

      assert Enum.all?(code_weights, &(&1 > 0.0 and &1 <= 1.0))
      assert Enum.any?(code_weights, &(&1 < 0.95))
      assert Enum.all?(phase_weights, &(&1 > 0.0 and &1 <= 100.0))
    end

    test "fixed-ambiguity arcs estimate a residual zenith troposphere delay", ctx do
      fixed_tropo =
        synth_fixed_epoch_observations(ctx.sp3, ctx.multi_sats,
          troposphere: true,
          residual_ztd_m: @residual_ztd_m
        )

      assert {:ok, %FixedSolution{} = sol} =
               PrecisePositioning.solve_fixed_epochs(ctx.sp3, fixed_tropo,
                 initial_guess: {3_513_400.0, 780_100.0, 5_249_000.0, -20.0},
                 ambiguity_wavelength_m: @l1_wavelength_m,
                 troposphere: true,
                 estimate_ztd: true,
                 pressure_hpa: @met.pressure_hpa,
                 temperature_k: @met.temperature_k,
                 relative_humidity: @met.relative_humidity
               )

      assert position_error(sol.position, @truth) < 1.0e-3
      assert abs(sol.ztd_residual_m - @residual_ztd_m) < 1.0e-4
      assert sol.metadata.troposphere_applied
      assert sol.metadata.ztd_estimated
      assert sol.metadata.integer_status == :fixed
      assert sol.metadata.code_rms_m < 1.0e-4
      assert sol.metadata.phase_rms_m < 1.0e-4
    end

    test "fixed-ambiguity input errors are tagged", ctx do
      assert {:error, :ambiguity_wavelength_required} =
               PrecisePositioning.solve_fixed_epochs(ctx.sp3, ctx.fixed_epoch_observations,
                 initial_guess: {3_513_400.0, 780_100.0, 5_249_000.0, -20.0}
               )

      # The search has neither a radius nor a limit on its candidates.
      for option <- [:integer_search_radius_cycles, :integer_candidate_limit], value <- [-1, 2] do
        assert {:error, {:unsupported_option, ^option, :lambda_search}} =
                 PrecisePositioning.solve_fixed_epochs(ctx.sp3, ctx.fixed_epoch_observations, [
                   {option, value},
                   initial_guess: {3_513_400.0, 780_100.0, 5_249_000.0, -20.0},
                   ambiguity_wavelength_m: @l1_wavelength_m
                 ])
      end

      assert {:error, {:invalid_option, :elevation_weighting}} =
               PrecisePositioning.solve_fixed_epochs(ctx.sp3, ctx.fixed_epoch_observations,
                 initial_guess: {3_513_400.0, 780_100.0, 5_249_000.0, -20.0},
                 ambiguity_wavelength_m: @l1_wavelength_m,
                 elevation_weighting: :yes
               )

      solve =
        &PrecisePositioning.solve_fixed_epochs(ctx.sp3, ctx.fixed_epoch_observations,
          initial_guess: {3_513_400.0, 780_100.0, 5_249_000.0, -20.0},
          ambiguity_wavelength_m: @l1_wavelength_m,
          integer_ratio_threshold: &1
        )

      # The ratio is at least 1, so a threshold between 0 and 1 tests nothing. 0 states no test.
      for ratio <- [0.5, 0.999, -1.0, "3"] do
        assert solve.(ratio) == {:error, {:invalid_option, :integer_ratio_threshold}}
      end

      assert {:ok, tested} = solve.(3.0)
      assert {:ok, untested} = solve.(0)
      assert untested.metadata.integer_status == :fixed
      assert untested.position == tested.position
    end
  end

  describe "solve_float_epochs/3 precise satellite clock (RINEX 30s)" do
    test "rejects a non-clock satellite_clock option", ctx do
      assert {:error, {:invalid_option, :satellite_clock}} =
               PrecisePositioning.solve_float_epochs(ctx.sp3, ctx.epoch_observations,
                 initial_guess: {3_513_400.0, 780_100.0, 5_249_000.0, -20.0},
                 satellite_clock: :not_a_clock
               )
    end
  end

  describe "solve_float/4 errors" do
    test "empty and too-few observation sets are tagged", ctx do
      assert {:error, :no_observations} = PrecisePositioning.solve_float(ctx.sp3, [], @epoch)

      few = Enum.take(ctx.observations, 3)

      assert {:error, {:too_few_satellites, 3, 4}} =
               PrecisePositioning.solve_float(ctx.sp3, few, @epoch)
    end

    test "duplicate and malformed observations are tagged", ctx do
      [first | rest] = ctx.observations
      first_sat = first.satellite_id

      assert {:error, {:duplicate_observation, ^first_sat}} =
               PrecisePositioning.solve_float(ctx.sp3, [first, first | rest], @epoch)

      # A satellite stated twice without two signals, whose ambiguities have their own names.
      second = Map.put(first, :ambiguity_id, first_sat <> "#2")

      assert PrecisePositioning.solve_float(ctx.sp3, [first, second | rest], @epoch, initial_guess: @start) ==
               {:error, {:missing_ambiguity, first_sat <> "#2"}}

      assert {:error, {:invalid_observation, {"G01", :bad, 1.0}}} =
               PrecisePositioning.solve_float(ctx.sp3, [{"G01", :bad, 1.0}], @epoch)
    end

    test "bad initial guess and bad sigmas are tagged", ctx do
      assert {:error, :invalid_initial_guess} =
               PrecisePositioning.solve_float(ctx.sp3, ctx.observations, @epoch, initial_guess: {:bad, 0.0, 0.0, 0.0})

      assert {:error, {:invalid_sigma, :code_sigma_m}} =
               PrecisePositioning.solve_float(ctx.sp3, ctx.observations, @epoch,
                 initial_guess: {3_513_400.0, 780_100.0, 5_249_000.0, -20.0},
                 code_sigma_m: 0.0
               )

      solve =
        &PrecisePositioning.solve_float(
          ctx.sp3,
          ctx.observations,
          @epoch,
          [initial_guess: {3_513_400.0, 780_100.0, 5_249_000.0, -20.0}] ++ &1
        )

      # A weight is the inverse of the standard deviation, for each kind on its own.
      assert {:ok, _solution} = stated = solve.(code_sigma_m: 0.5, phase_sigma_m: 0.004)
      assert solve.(code_weight: 2, phase_weight: 250.0) == stated
      assert solve.(code_weight: 2, phase_sigma_m: 0.004) == stated
      assert solve.(code_sigma_m: 0.5, phase_weight: 250.0) == stated
      refute solve.([]) == stated

      assert solve.(code_sigma_m: 0.5, code_weight: 2.0) ==
               {:error, {:incompatible_options, [:code_sigma_m, :code_weight]}}

      assert solve.(phase_sigma_m: 0.004, phase_weight: 250.0) ==
               {:error, {:incompatible_options, [:phase_sigma_m, :phase_weight]}}

      for key <- [:code_weight, :phase_weight], value <- [0.0, -1, "1", :nan] do
        assert solve.([{key, value}]) == {:error, {:invalid_option, key}}
      end

      for key <- [:code_sigma_m, :phase_sigma_m], value <- [0.0, -1, "1", 1.0e-320] do
        assert solve.([{key, value}]) == {:error, {:invalid_sigma, key}}
      end

      assert {:error, {:invalid_option, :max_iterations}} =
               PrecisePositioning.solve_float(ctx.sp3, ctx.observations, @epoch,
                 initial_guess: {3_513_400.0, 780_100.0, 5_249_000.0, -20.0},
                 max_iterations: 0
               )

      assert {:error, {:invalid_option, :position_tolerance_m}} =
               PrecisePositioning.solve_float(ctx.sp3, ctx.observations, @epoch,
                 initial_guess: {3_513_400.0, 780_100.0, 5_249_000.0, -20.0},
                 position_tolerance_m: -1.0
               )

      assert {:error, {:invalid_option, :troposphere}} =
               PrecisePositioning.solve_float(ctx.sp3, ctx.observations, @epoch,
                 initial_guess: {3_513_400.0, 780_100.0, 5_249_000.0, -20.0},
                 troposphere: :yes
               )

      assert {:error, {:invalid_option, :estimate_ztd}} =
               PrecisePositioning.solve_float(ctx.sp3, ctx.observations, @epoch,
                 initial_guess: {3_513_400.0, 780_100.0, 5_249_000.0, -20.0},
                 troposphere: true,
                 estimate_ztd: true
               )

      assert {:error, {:invalid_option, :pressure_hpa}} =
               PrecisePositioning.solve_float(ctx.sp3, ctx.observations, @epoch,
                 initial_guess: {3_513_400.0, 780_100.0, 5_249_000.0, -20.0},
                 troposphere: true,
                 pressure_hpa: :bad
               )

      assert {:error, {:invalid_option, :relative_humidity}} =
               PrecisePositioning.solve_float(ctx.sp3, ctx.observations, @epoch,
                 initial_guess: {3_513_400.0, 780_100.0, 5_249_000.0, -20.0},
                 troposphere: true,
                 relative_humidity: 1.5
               )
    end
  end

  describe "range corrections: receiver ANTEX (INCR 1)" do
    @atx_small Path.join(__DIR__, "fixtures/antex/igs20_mmet_usal_gps.atx")

    setup do
      antex = Antex.load!(@atx_small)
      rx = Antex.antenna(antex, "LEIAR20         NONE") || raise "ANTEX missing LEIAR20"
      {:ok, antex: antex, receiver_antenna: %{antenna: rx, freq1: "G01", freq2: "G02"}}
    end

    test "applying the receiver antenna shifts the recovered position", ctx do
      # Observations are synthesized WITHOUT any antenna correction. Solving with
      # the receiver antenna applies the marker->phase-center projection, so the
      # recovered position must move by the (cm-scale) PCO/PCV magnitude.
      base = [initial_guess: {3_513_400.0, 780_100.0, 5_249_000.0, -20.0}]

      {:ok, plain} = PrecisePositioning.solve_float_epochs(ctx.sp3, ctx.epoch_observations, base)

      {:ok, corrected} =
        PrecisePositioning.solve_float_epochs(
          ctx.sp3,
          ctx.epoch_observations,
          Keyword.put(base, :receiver_antenna, ctx.receiver_antenna)
        )

      shift = position_error(corrected.position, position_tuple(plain.position))

      # LEIAR20 GPS PCO is dominated by a ~10 cm up offset; the IF combination is
      # a few cm to ~0.1 m. The shift must be nonzero and physically small.
      assert shift > 0.005
      assert shift < 0.5
    end

    test "rejects a malformed receiver_antenna option", ctx do
      assert {:error, {:invalid_option, :receiver_antenna}} =
               PrecisePositioning.solve_float_epochs(
                 ctx.sp3,
                 ctx.epoch_observations,
                 initial_guess: {3_513_400.0, 780_100.0, 5_249_000.0, -20.0},
                 receiver_antenna: %{antenna: :not_an_antenna, freq1: "G01", freq2: "G02"}
               )
    end

    test "rejects unsupported ANTEX frequency labels before NIF term construction", ctx do
      assert {:error, {:unsupported_frequency, "X99"}} =
               PrecisePositioning.solve_float_epochs(
                 ctx.sp3,
                 ctx.epoch_observations,
                 initial_guess: {3_513_400.0, 780_100.0, 5_249_000.0, -20.0},
                 receiver_antenna: %{ctx.receiver_antenna | freq1: "X99"}
               )

      assert {:error, {:unsupported_frequency, "X99"}} =
               PrecisePositioning.solve_float_epochs(
                 ctx.sp3,
                 ctx.epoch_observations,
                 initial_guess: {3_513_400.0, 780_100.0, 5_249_000.0, -20.0},
                 satellite_antenna: %{antex: ctx.antex, freq1: "X99", freq2: "G02"}
               )
    end
  end

  describe "range corrections: SP3-clock relativity (INCR 2)" do
    test "the eccentricity term equals 2*dot(r_sat, v_sat)/c and is meter-scale" do
      # Direct check of the exposed satellite position/velocity and the relativity
      # magnitude on a real SP3 satellite.
      {:ok, pred} = @sp3_path |> SP3.load!() |> Observables.predict("G07", @truth, @epoch)

      {rx, ry, rz} = pred.sat_pos_ecef_m
      {vx, vy, vz} = pred.sat_velocity_m_s
      expected = 2.0 * (rx * vx + ry * vy + rz * vz) / @c

      # GPS eccentricity relativity is bounded by ~|2*sqrt(a)*e*... | -> tens of
      # nanoseconds, i.e. a few metres of range; assert it is in that band.
      assert abs(expected) < 25.0
    end

    test "applying relativity shifts the recovered position", ctx do
      base = [initial_guess: {3_513_400.0, 780_100.0, 5_249_000.0, -20.0}]

      {:ok, plain} = PrecisePositioning.solve_float_epochs(ctx.sp3, ctx.epoch_observations, base)

      {:ok, corrected} =
        PrecisePositioning.solve_float_epochs(
          ctx.sp3,
          ctx.epoch_observations,
          Keyword.put(base, :satellite_clock_relativity, true)
        )

      shift = position_error(corrected.position, position_tuple(plain.position))
      assert shift > 0.0
    end

    test "rejects a non-boolean satellite_clock_relativity option", ctx do
      assert {:error, {:invalid_option, :satellite_clock_relativity}} =
               PrecisePositioning.solve_float_epochs(
                 ctx.sp3,
                 ctx.epoch_observations,
                 initial_guess: {3_513_400.0, 780_100.0, 5_249_000.0, -20.0},
                 satellite_clock_relativity: :yes
               )
    end
  end

  describe "res_ppp post-fit residual screen (INCR 3)" do
    test "excludes a single injected outlier and recovers the clean position", ctx do
      [{bad_sat, _} | _] = ctx.multi_sats
      base = [initial_guess: {3_513_400.0, 780_100.0, 5_249_000.0, -20.0}]

      # Inject a large code+phase outlier on one satellite at the first epoch.
      outlier_epoch = @epoch

      contaminated =
        Enum.map(ctx.epoch_observations, fn epoch_row ->
          if epoch_row.epoch == outlier_epoch do
            observations =
              Enum.map(epoch_row.observations, fn
                %{satellite_id: ^bad_sat} = o ->
                  %{o | code_m: o.code_m + 50.0, phase_m: o.phase_m + 50.0}

                o ->
                  o
              end)

            %{epoch_row | observations: observations}
          else
            epoch_row
          end
        end)

      # Without the screen the outlier corrupts the static position.
      {:ok, unscreened} =
        PrecisePositioning.solve_float_epochs(ctx.sp3, contaminated, base)

      # With the screen the worst observation is excluded and the position
      # recovers close to truth.
      {:ok, screened} =
        PrecisePositioning.solve_float_epochs(
          ctx.sp3,
          contaminated,
          Keyword.put(base, :residual_screen, true)
        )

      assert position_error(screened.position, @truth) <
               position_error(unscreened.position, @truth)

      assert position_error(screened.position, @truth) < 1.0e-2
    end

    test "a clean arc is unchanged by the screen", ctx do
      base = [initial_guess: {3_513_400.0, 780_100.0, 5_249_000.0, -20.0}]

      {:ok, plain} = PrecisePositioning.solve_float_epochs(ctx.sp3, ctx.epoch_observations, base)

      {:ok, screened} =
        PrecisePositioning.solve_float_epochs(
          ctx.sp3,
          ctx.epoch_observations,
          Keyword.put(base, :residual_screen, true)
        )

      assert position_error(screened.position, position_tuple(plain.position)) < 1.0e-9
      assert screened.used_sats == plain.used_sats
    end

    test "rejects a non-boolean residual_screen option", ctx do
      assert {:error, {:invalid_option, :residual_screen}} =
               PrecisePositioning.solve_float_epochs(
                 ctx.sp3,
                 ctx.epoch_observations,
                 initial_guess: {3_513_400.0, 780_100.0, 5_249_000.0, -20.0},
                 residual_screen: :yes
               )
    end
  end

  defp synth_observations(sp3, sats, opts \\ []) do
    epoch = Keyword.get(opts, :epoch, @epoch)

    sats
    |> Enum.with_index()
    |> Enum.map(fn {{sat, obs}, idx} ->
      code = ppp_code_m(sp3, sat, obs, epoch, @clock_m, opts)
      ambiguity = ambiguity_m(idx)

      %{
        satellite_id: sat,
        code_m: code,
        phase_m: code + ambiguity
      }
    end)
  end

  defp synth_epoch_observations(sp3, multi_sats, opts \\ []) do
    @epochs
    |> Enum.zip(@epoch_clocks_m)
    |> Enum.map(fn {epoch, clock_m} ->
      observations =
        Enum.map(multi_sats, fn {sat, predictions} ->
          {_epoch, obs} =
            Enum.find(predictions, fn {prediction_epoch, _obs} -> prediction_epoch == epoch end)

          code = ppp_code_m(sp3, sat, obs, epoch, clock_m, opts)
          idx = Enum.find_index(multi_sats, fn {candidate, _} -> candidate == sat end)

          %{
            satellite_id: sat,
            code_m: code,
            phase_m: code + ambiguity_m(idx)
          }
        end)

      %{epoch: epoch, observations: observations}
    end)
  end

  defp synth_fixed_epoch_observations(sp3, multi_sats, opts \\ []) do
    @epochs
    |> Enum.zip(@epoch_clocks_m)
    |> Enum.map(fn {epoch, clock_m} ->
      observations =
        Enum.map(multi_sats, fn {sat, predictions} ->
          {_epoch, obs} =
            Enum.find(predictions, fn {prediction_epoch, _obs} -> prediction_epoch == epoch end)

          code = ppp_code_m(sp3, sat, obs, epoch, clock_m, opts)
          idx = Enum.find_index(multi_sats, fn {candidate, _} -> candidate == sat end)

          %{
            satellite_id: sat,
            code_m: code,
            phase_m: code + fixed_ambiguity_cycles(idx) * @l1_wavelength_m
          }
        end)

      %{epoch: epoch, observations: observations}
    end)
  end

  # The code pseudorange of `sat` at `epoch` for the truth receiver with
  # receiver clock `clock_m`, as the PPP rows model it: the range of the
  # satellite placed from the pseudorange itself (RTKLIB `satposs`, `geodist`),
  # less the SP3 clock, plus the receiver clock and the synthetic troposphere at
  # that geometry. `prediction` seeds the placement.
  defp ppp_code_m(sp3, sat, prediction, epoch, clock_m, opts) do
    delay = fn geometry -> -@c * geometry.sat_clock_s + clock_m + synthetic_tropo_m(geometry, epoch, opts) end

    ModelClock.placed_pseudorange(
      sp3,
      sat,
      @truth,
      epoch,
      prediction.geometric_range_m + delay.(prediction),
      delay
    )
  end

  defp synthetic_tropo_m(prediction, epoch, opts) do
    if Keyword.get(opts, :troposphere, false) do
      {x, y, z} = @truth
      geo = Coordinates.to_geodetic({x / 1000.0, y / 1000.0, z / 1000.0})
      height_m = geo.altitude_km * 1000.0

      {:ok, delay_m} =
        Troposphere.slant_delay(
          prediction.elevation_deg,
          geo.latitude,
          geo.longitude,
          height_m,
          @met,
          epoch
        )

      delay_m + synthetic_residual_ztd_m(prediction, geo.latitude, height_m, epoch, opts)
    else
      0.0
    end
  end

  defp synthetic_residual_ztd_m(prediction, latitude_deg, height_m, epoch, opts) do
    case Keyword.get(opts, :residual_ztd_m, 0.0) do
      residual_ztd_m when is_number(residual_ztd_m) ->
        {:ok, %{wet: wet_mapping}} =
          Troposphere.mapping(prediction.elevation_deg, latitude_deg, height_m, epoch)

        residual_ztd_m * wet_mapping

      _other ->
        0.0
    end
  end

  defp true_ambiguities(sats) do
    sats
    |> Enum.with_index()
    |> Map.new(fn {{sat, _obs}, idx} -> {sat, ambiguity_m(idx)} end)
  end

  defp ambiguity_m(idx), do: 15_000.0 + idx * 17.25
  defp fixed_ambiguity_cycles(idx), do: 80_000 + idx * 37

  defp true_fixed_cycles(sats) do
    sats
    |> Enum.with_index()
    |> Map.new(fn {{sat, _obs}, idx} -> {sat, fixed_ambiguity_cycles(idx)} end)
  end

  defp bias_fixed_epoch_phases(epoch_observations, biases_cycles_by_sat) do
    Enum.map(epoch_observations, fn epoch_row ->
      observations =
        Enum.map(epoch_row.observations, fn obs ->
          case Map.fetch(biases_cycles_by_sat, obs.satellite_id) do
            {:ok, bias_cycles} ->
              %{obs | phase_m: obs.phase_m + bias_cycles * @l1_wavelength_m}

            :error ->
              obs
          end
        end)

      %{epoch_row | observations: observations}
    end)
  end

  defp square_matrix?(matrix, n) do
    length(matrix) == n and Enum.all?(matrix, &(length(&1) == n))
  end

  defp brute_force_ils(search, radius) do
    floats = Enum.map(search.order, &Map.fetch!(search.float_cycles, &1))

    floats
    |> Enum.map(&round/1)
    |> integer_box(radius)
    |> Enum.map(fn cycles ->
      {quadratic_integer_score(floats, cycles, search.covariance_inverse_cycles),
       Map.new(Enum.zip(search.order, cycles))}
    end)
    |> Enum.sort_by(fn {score, fixed_cycles} ->
      {score, Enum.map(search.order, &Map.fetch!(fixed_cycles, &1))}
    end)
  end

  defp coordinate_rounded_cycles(search) do
    coordinate_rounded_cycles(search.order, search.float_cycles)
  end

  defp coordinate_rounded_cycles(order, float_cycles) do
    Map.new(order, fn sat -> {sat, Map.fetch!(float_cycles, sat) |> round()} end)
  end

  defp integer_box(rounded_cycles, radius) do
    rounded_cycles
    |> Enum.reduce([[]], fn center, acc ->
      for prefix <- acc, value <- (center - radius)..(center + radius), do: [value | prefix]
    end)
    |> Enum.map(&Enum.reverse/1)
  end

  defp quadratic_integer_score(float_cycles, fixed_cycles, q_inv) do
    deltas =
      fixed_cycles
      |> Enum.zip(float_cycles)
      |> Enum.map(fn {z, a} -> a - z end)

    n = length(deltas)

    Enum.reduce(0..(n - 1), 0.0, fn i, acc ->
      Enum.reduce(0..(n - 1), acc, fn j, inner ->
        inner + Enum.at(deltas, i) * (q_inv |> Enum.at(i) |> Enum.at(j)) * Enum.at(deltas, j)
      end)
    end)
  end

  defp kinematic_config do
    config = Kinematic.config()

    %{
      config
      | initial_state: %{config.initial_state | position_m: @truth},
        initial_covariance_m2: Enum.map(0..4, fn i -> Enum.map(0..4, fn j -> if i == j, do: 100.0, else: 0.0 end) end)
    }
  end

  defp position_error({x, y, z}, {tx, ty, tz}), do: :math.sqrt((x - tx) ** 2 + (y - ty) ** 2 + (z - tz) ** 2)

  defp position_error(%{x_m: x, y_m: y, z_m: z}, {tx, ty, tz}) do
    :math.sqrt((x - tx) * (x - tx) + (y - ty) * (y - ty) + (z - tz) * (z - tz))
  end

  defp position_tuple(%{x_m: x, y_m: y, z_m: z}), do: {x, y, z}
end

defmodule Sidereon.StatedOptionsTest do
  use ExUnit.Case, async: true

  alias Sidereon.Astro.Relative.State
  alias Sidereon.CoreDefaults
  alias Sidereon.Drag
  alias Sidereon.GNSS.Ionosphere.SlantPolicy
  alias Sidereon.GNSS.Observables
  alias Sidereon.GNSS.SatelliteEvents.Sp3OrbitEventOptions
  alias Sidereon.GNSS.SP3
  alias Sidereon.GNSS.Time.Ccsds
  alias Sidereon.GNSS.Time.Iso8601
  alias Sidereon.NIF
  alias Sidereon.OrbitDetermination
  alias Sidereon.OrbitDetermination.OrbitFitOptions
  alias Sidereon.OrbitDetermination.Parameters
  alias Sidereon.OrbitDetermination.Parameters.OrbitParameterFitOptions
  alias Sidereon.Propagator
  alias Sidereon.Propagator.IntegratorOptions
  alias Sidereon.Terrain.DtedLookupOptions
  alias Sidereon.Test.CoreGolden

  @reference Path.expand("fixtures/sp3/GBM0MGXRAP_20201770000_01D_05M_ORB_73epoch.sp3", __DIR__)

  describe "the integrator of a decay estimate" do
    setup do
      {:ok, drag} = Drag.from_bc_factor(2.0, cutoff_altitude_km: 120.0)
      state = %State{epoch_tdb_seconds: 0.0, position_km: {6_530.0, 0.0, 0.0}, velocity_km_s: {0.0, 7.81, 0.0}}

      opts = [force_model: :j2, reentry_altitude_km: 140.0, max_duration_s: 10_000.0]

      {:ok,
       run: fn extra ->
         assert {:ok, estimate} = Drag.estimate_decay(state, drag, opts ++ extra)
         estimate
       end}
    end

    test "runs when it is stated without a method", %{run: run} do
      tolerances = [abs_tol: 1.0e-7, rel_tol: 1.0e-9, max_step: 120.0, initial_step: 10.0]
      dp54 = run.([integrator: :dp54] ++ tolerances)
      assert dp54 === run.([integrator: :dp54, method: nil] ++ tolerances)
      assert dp54 === run.([method: :dormand_prince_54] ++ tolerances)
      assert run.(integrator: :rk4) === run.(method: :runge_kutta_4)
      refute run.(integrator: :dp54) === run.([])
    end

    test "gives way to a stated method, and is the automatic one without either", %{run: run} do
      assert run.([]) === run.(method: :automatic)
      refute run.(abs_tol: 1.0e-3) === run.([])
      assert run.([]) === run.(method: :dormand_prince_853)
      assert run.(integrator: :dp54, method: :dormand_prince_853) === run.([])
    end
  end

  describe "the settings of a decay estimate" do
    setup do
      {:ok, drag} = Drag.from_bc_factor(2.0, cutoff_altitude_km: 120.0)
      state = %State{epoch_tdb_seconds: 0.0, position_km: {6_530.0, 0.0, 0.0}, velocity_km_s: {0.0, 7.81, 0.0}}
      opts = [reentry_altitude_km: 140.0, max_duration_s: 10_000.0, integrator: :dp54]
      {:ok, run: &Drag.estimate_decay(state, drag, opts ++ &1)}
    end

    test "take effect one by one", %{run: run} do
      assert {:ok, plain} = run.([])

      # A loose relative tolerance leaves the step to the absolute one.
      assert {:ok, tight} = run.(rel_tol: 1.0e-14, abs_tol: 1.0e-9)
      assert {:ok, loose} = run.(rel_tol: 1.0e-14, abs_tol: 1.0e-2)
      refute tight === loose

      for change <- [[rel_tol: 1.0e-4], [max_step: 20.0], [initial_step: 1.0]] do
        assert {:ok, changed} = run.(change)
        refute changed === plain, inspect(change)
      end

      assert {:error, _reason} = run.(max_steps: 2)
    end
  end

  describe "the settings of a relative propagation" do
    setup do
      state = {{7000.0, 0.0, 0.0}, {0.0, 7.5, 1.0}}
      {:ok, run: &Propagator.propagate(state, 5400.0, [epoch_tdb_seconds: 0.0] ++ &1)}
    end

    test "take effect one by one", %{run: run} do
      assert {:ok, plain} = run.([])

      for change <- [
            [abs_tol: 1.0e-3],
            [max_step: 20.0],
            [integrator: :dp54, initial_step: 1.0],
            [integrator: :dp54],
            [integrator: :rk4]
          ] do
        assert {:ok, changed} = run.(change)
        refute changed === plain, inspect(change)
      end

      assert {:error, _reason} = run.(max_steps: 2)
    end

    test "a tolerance is the absolute and the relative one", ctx do
      # DP853 derives its relative tolerances from the absolute one, and RK4 has none.
      assert {:error, {:invalid_input, "rel_tol: Dormand-Prince 8(5,3)" <> _}} = ctx.run.(rel_tol: 1.0e-4)
      assert {:error, {:invalid_input, "initial_step: Dormand-Prince 8(5,3)" <> _}} = ctx.run.(initial_step: 1.0)
      assert {:error, {:invalid_input, "abs_tol: Runge-Kutta 4" <> _}} = ctx.run.(integrator: :rk4, abs_tol: 1.0e-4)
      assert ctx.run.(rel_tol: 1.0e-12, initial_step: 60.0) === ctx.run.([])
      assert ctx.run.(tolerance: 1.0e-4) === ctx.run.(abs_tol: 1.0e-4)
      run = &ctx.run.([integrator: :dp54] ++ &1)
      both = run.(abs_tol: 1.0e-5, rel_tol: 1.0e-5)
      assert {:ok, _} = both
      assert run.(tolerance: 1.0e-5) === both
      refute run.(abs_tol: 1.0e-5) === both
      refute run.(rel_tol: 1.0e-5) === both
      assert run.(tolerance: 1.0e-5, rel_tol: 1.0e-9) === run.(abs_tol: 1.0e-5, rel_tol: 1.0e-9)
    end

    test "those of another function are refused", %{run: run} do
      for key <- [:force_model, :mu_km3_s2, :dense_output] do
        assert run.([{key, true}]) == {:error, {:unsupported_option, key}}
      end
    end

    test "hold for a trajectory and a covariance too" do
      initial = {0.0, {7000.0, 0.0, 0.0}, {0.0, 7.5, 1.0}}
      covariance = for i <- 0..5, do: for(j <- 0..5, do: if(i == j, do: 1.0e-6, else: 0.0))
      epochs = [0.0, 5400.0]

      propagations = [
        &Propagator.propagate_state(initial, epochs, &1),
        &Propagator.propagate_to_with_context(initial, 5400.0, &1),
        &Propagator.propagate_covariance(
          {{7000.0, 0.0, 0.0}, {0.0, 7.5, 1.0}},
          covariance,
          epochs,
          [epoch_tdb_seconds: 0.0] ++ &1
        )
      ]

      for run <- propagations do
        assert {:ok, _} = run.([])
        refute run.(tolerance: 1.0e-4) === run.([])
        assert run.(tolerance: 1.0e-4) === run.(abs_tol: 1.0e-4)
        refute run.(max_step: 20.0) === run.([])
        assert {:error, _reason} = run.(max_steps: 2)
      end
    end
  end

  describe "integration settings of an orbit parameter fit" do
    setup do
      expected = CoreGolden.load("orbit_assessment.json")["fit"]

      samples =
        Enum.map(expected["samples"], fn [epoch, position] ->
          %Parameters.InertialPositionSample{
            epoch: %{time_scale: "TDB", nanos_since_j2000: epoch},
            position_gcrf_m: CoreGolden.tuple3(position)
          }
        end)

      {:ok,
       fit: fn integration, stated ->
         options = struct!(%OrbitParameterFitOptions{forces: [:twobody], integrator_options: integration}, stated)
         assert {:ok, fit} = Parameters.fit_inertial_orbit_parameters(samples, "G01", options: options)
         {fit.initial_state, fit.condition_number}
       end}
    end

    test "change alone", %{fit: run} do
      fit = &run.(&1, [])
      defaults = struct!(IntegratorOptions, NIF.orbit_parameter_fit_integration_defaults())
      assert fit.(nil) === fit.(defaults)
      assert fit.([]) === fit.(nil)

      for change <- [[abs_tol: 1.0e-3], [max_step: 30.0], [max_step: 30]] do
        assert fit.(change) === fit.(struct!(defaults, Enum.map(change, fn {key, value} -> {key, value / 1.0} end)))
      end

      refute fit.(max_step: 30.0) === fit.(nil)
    end

    test "take a stated integrator that they do not name", %{fit: run} do
      defaults = struct!(IntegratorOptions, NIF.orbit_parameter_fit_integration_defaults())
      dp54 = run.(%{defaults | method: :dormand_prince_54}, [])
      dp853 = run.(%{defaults | method: :dormand_prince_853}, [])
      refute dp54 === dp853

      for integration <- [nil, [], defaults, [method: :automatic], [method: nil]] do
        assert run.(integration, integrator: :dp54) === dp54
      end

      assert run.(nil, []) === dp853
      assert run.([method: :dormand_prince_853], integrator: :dp54) === dp853
      assert run.(nil, integrator: :rk4) === run.(%{defaults | method: :runge_kutta_4}, [])
    end

    test "are refused when they are no setting" do
      for integration <- [[tolerance: 1.0], [abs_tol: :small], [:abs_tol], :fast] do
        options = %OrbitParameterFitOptions{forces: [:twobody], integrator_options: integration}
        assert {:error, _reason} = Parameters.fit_inertial_orbit_parameters([], "G01", options: options)
      end
    end
  end

  describe "integration settings of a precise orbit fit" do
    setup do
      product = SP3.load!(@reference)

      {:ok,
       fit: fn opts ->
         assert {:ok, fit} = OrbitDetermination.fit_sp3_precise_orbit(product, "G01", [forces: [:twobody]] ++ opts)
         fit
       end}
    end

    @tag timeout: 300_000
    test "change alone, beside a stated tolerance", %{fit: fit} do
      defaults = struct!(IntegratorOptions, NIF.orbit_fit_integration_defaults())
      plain = fit.([])
      assert plain === fit.(integrator_options: defaults)
      assert plain === fit.(integrator_options: [])

      stepped = fit.(integrator_options: [max_step: 60.0])
      assert stepped === fit.(integrator_options: %{defaults | max_step: 60.0})
      refute stepped === plain

      loose = %{defaults | max_step: 60.0, abs_tol: 1.0e-2}
      assert fit.(tolerance: 1.0e-2, integrator_options: [max_step: 60.0]) === fit.(integrator_options: loose)

      assert fit.(abs_tol: 1.0e-2, integrator_options: %{defaults | max_step: 60.0}) === fit.(integrator_options: loose)

      # A tolerance is both; one alone gives another fit with DP54, which reads both.
      both = fit.(integrator_options: %{defaults | method: :dormand_prince_54, abs_tol: 1.0e-6, rel_tol: 1.0e-13})
      assert fit.(integrator: :dp54, abs_tol: 1.0e-6, rel_tol: 1.0e-13) === both
      assert fit.(integrator: :dp54, tolerance: 1.0e-6, rel_tol: 1.0e-13) === both
      refute fit.(integrator: :dp54, abs_tol: 1.0e-10, rel_tol: 1.0e-13) === both
      tolerance = fit.(integrator: :dp54, tolerance: 1.0e-10)
      assert tolerance === fit.(integrator: :dp54, abs_tol: 1.0e-10, rel_tol: 1.0e-10)
      refute tolerance === fit.(integrator: :dp54, abs_tol: 1.0e-10)
    end

    @tag timeout: 300_000
    test "take a stated integrator that they do not name", %{fit: fit} do
      dp54 = fit.(integrator_options: [method: :dormand_prince_54])
      dp853 = fit.(integrator_options: [method: :dormand_prince_853])
      refute dp54 === dp853

      assert fit.(integrator: :dp54) === dp54
      assert fit.(integrator: :dp54, integrator_options: [method: :automatic]) === dp54
      assert fit.(integrator: :dp54, integrator_options: [method: :dormand_prince_853]) === dp853
      assert fit.(integrator: :rk4) === fit.(integrator_options: [method: :runge_kutta_4])
    end
  end

  describe "options that are left out" do
    test "have the value of the core" do
      defaults = NIF.core_option_defaults()

      for {group, options} <- defaults, {key, value} <- options do
        assert CoreDefaults.get(group, key) === value
        assert CoreDefaults.option(%{}, key, group, key) === value
        assert CoreDefaults.option(%{key => nil}, key, group, key) === value
        assert CoreDefaults.option(%{key => :stated}, key, group, key) == :stated
      end

      assert CoreDefaults.option(%{second: false}, [:first, :second], :predict, :sagnac) == false
    end

    test "take the label of the core in a slant policy and a terrain lookup" do
      slant = NIF.core_option_defaults().ionex_slant
      assert slant == %{coverage: :strict, missing_nodes: :strict, mapping: :single_layer}
      assert {:ok, ^slant} = SlantPolicy.to_nif_map(%SlantPolicy{})
      assert {:ok, ^slant} = SlantPolicy.to_nif_map([])
      assert SlantPolicy.new() == {:ok, struct!(SlantPolicy, slant)}
      assert SlantPolicy.hold() == struct!(SlantPolicy, %{slant | coverage: :hold})
      assert SlantPolicy.renormalize() == struct!(SlantPolicy, %{slant | missing_nodes: :renormalize})
      assert SlantPolicy.new(mapping: nil) == SlantPolicy.new()

      assert Map.from_struct(DtedLookupOptions.new()) == NIF.core_option_defaults().dted
      assert DtedLookupOptions.new().interpolation == :bilinear
    end

    test "take the labels of the core in the time functions" do
      defaults = NIF.core_option_defaults()

      assert defaults.time_tables == %{validity: :strict}
      assert defaults.cds == %{day_width: :bits_16, resolution: :none}
      assert defaults.iso8601_format == %{date_format: :calendar, separator: :t, utc_suffix: :auto}
      assert defaults.c04_conversion == %{use_pole_rates: true, missing_lod: :keep, missing_celestial_pole: :keep}

      assert defaults.finals_conversion == %{
               prefer_bulletin_b: true,
               include_predictions: true,
               missing_lod: :keep,
               missing_celestial_pole: :keep
             }

      epoch = ~N[2024-06-17 12:30:45.5]
      stated = Map.to_list(defaults.iso8601_format)
      assert {:ok, text} = Iso8601.format(epoch, stated)
      assert Iso8601.format(epoch, %Iso8601.FormatOptions{}) == {:ok, text}
      assert Iso8601.format(epoch, date_format: :calendar) == {:ok, text}

      assert {:ok, cds} = Ccsds.cds_from_instant(epoch, Map.to_list(defaults.cds))
      assert Ccsds.cds_from_instant(epoch) == {:ok, cds}
    end

    test "equal the defaults of the options structs" do
      # The two fields whose `nil` has a meaning of its own hold the value itself.
      integration = NIF.integration_defaults()
      assert IntegratorOptions.default() == struct!(IntegratorOptions, integration)
      stated = Map.take(integration, [:abs_tol, :rel_tol, :min_step, :max_step, :initial_step, :max_steps])
      assert struct!(IntegratorOptions, stated) == IntegratorOptions.default()

      events = %Sp3OrbitEventOptions{}

      assert Map.take(events, [:product_disagreement_bound_m, :hold_out_tolerance_m]) ==
               NIF.core_option_defaults().orbit_events

      fit = %OrbitFitOptions{}

      assert %{max_nfev: fit.max_nfev, min_ledger_samples: fit.min_ledger_samples} in [
               NIF.core_option_defaults().orbit_fit,
               %{max_nfev: nil, min_ledger_samples: nil}
             ]
    end

    test "do not change a batch, whose rows are predicted in parallel" do
      sp3 = SP3.load!(@reference)
      station = {3_512_900.0, 780_500.0, 5_248_700.0}

      requests = [
        {"G01", station, ~N[2020-06-25 01:00:00]},
        {"G01", station, ~N[2020-06-25 01:00:30]},
        {"G77", station, ~N[2020-06-25 01:00:00]},
        {"G01", station, ~N[2021-06-25 01:00:00]},
        {"nothing", station, ~N[2020-06-25 01:00:00]},
        {"G02", {1.0, :two, 3.0}, ~N[2020-06-25 01:00:00]},
        {"G01", station, ~N[0000-01-01 00:00:00]}
      ]

      for call <- [&Observables.predict_batch/3, &Observables.predict_batch_detailed/3] do
        serial = call.(sp3, requests, parallel: false)
        assert call.(sp3, requests, []) === serial
        assert [{:ok, _}, {:ok, _} | refused] = serial
        assert Enum.all?(refused, &match?({:error, _reason}, &1))
      end
    end
  end
end

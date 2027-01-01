defmodule Sidereon.GNSS.RTKTest do
  use ExUnit.Case, async: true

  alias Sidereon.CoreDefaults
  alias Sidereon.GeometryQuality
  alias Sidereon.GNSS.PreciseEphemeris.Interpolant
  alias Sidereon.GNSS.RINEX.Observations, as: RinexObservations
  alias Sidereon.GNSS.RTK

  alias Sidereon.GNSS.RTK.{
    ArcConfig,
    ArcCycleSlipSplit,
    ArcEpochSolution,
    ArcPreprocessing,
    ArcSolution,
    ArcState,
    ArcUpdateOptions,
    FixedOptions,
    FloatOptions,
    IonosphereFreeArcConfig,
    MeasurementModel,
    ResidualValidationOptions,
    StaticArcConfig,
    StaticArcSolution,
    WideLaneArcConfig,
    WideLaneArcSolution,
    WideLaneFixedMetadata,
    WideLaneOptions
  }

  alias Sidereon.GNSS.SP3
  alias Sidereon.GNSS.SPP.RinexSppSource
  alias Sidereon.GNSS.Time.ExactEpoch
  alias Sidereon.Test.CoreGolden

  @base {1_110_000.0, -4_840_000.0, 3_980_000.0}
  @truth_baseline {12.5, -4.25, 2.75}
  @rtk_sp3_path Path.join(__DIR__, "fixtures/sp3/made_up_day_20201770000_02H_05M.sp3")
  @wtzr_obs_path Path.join(__DIR__, "fixtures/obs/WTZR00DEU_R_20201770000_01D_30S_MO_120epoch.rnx")
  @wtzz_obs_path Path.join(__DIR__, "fixtures/obs/WTZZ00DEU_R_20201770000_01D_30S_MO_120epoch.rnx")
  @wtzr_marker {4_075_580.3111, 931_854.0543, 4_801_568.2808}
  @wtzz_marker {4_075_579.1913, 931_853.3696, 4_801_569.1897}
  @c 299_792_458.0
  @f_l1 1_575_420_000.0
  @f_l2 1_227_600_000.0
  @l1_wavelength_m @c / @f_l1
  @sat_positions [
    %{
      "G01" => {21_000_000.0, 14_000_000.0, 20_000_000.0},
      "G02" => {-18_000_000.0, 19_000_000.0, 18_500_000.0},
      "G03" => {15_000_000.0, -21_000_000.0, 17_000_000.0},
      "G04" => {-20_000_000.0, -12_000_000.0, 21_000_000.0},
      "G05" => {24_000_000.0, -5_000_000.0, 16_000_000.0}
    },
    %{
      "G01" => {21_020_000.0, 13_960_000.0, 20_010_000.0},
      "G02" => {-18_030_000.0, 19_020_000.0, 18_470_000.0},
      "G03" => {15_040_000.0, -20_970_000.0, 17_020_000.0},
      "G04" => {-19_980_000.0, -12_050_000.0, 21_030_000.0},
      "G05" => {23_960_000.0, -4_970_000.0, 16_050_000.0}
    },
    %{
      "G01" => {21_050_000.0, 13_910_000.0, 20_030_000.0},
      "G02" => {-18_070_000.0, 19_050_000.0, 18_430_000.0},
      "G03" => {15_090_000.0, -20_930_000.0, 17_060_000.0},
      "G04" => {-19_950_000.0, -12_090_000.0, 21_060_000.0},
      "G05" => {23_930_000.0, -4_940_000.0, 16_100_000.0}
    }
  ]
  @fixed_cycles %{"G01" => 0, "G02" => 5, "G03" => -7, "G04" => 12, "G05" => -4}
  @ambiguity_ids ["G02", "G03", "G04", "G05"]

  describe "double_differences/3" do
    test "receiver clocks and common satellite errors cancel" do
      base = [{"G01", 100.0, 102.0}, {"G02", 210.0, 211.0}, {"G03", 320.0, 324.0}]
      rover = [{"G01", 106.0, 109.0}, {"G02", 221.0, 225.0}, {"G03", 340.0, 343.0}]

      assert {:ok, result} = RTK.double_differences(base, rover, reference_satellite_id: "G01")

      assert result.reference_satellite_id == "G01"
      assert result.dropped_sats == []

      assert result.double_differences == [
               %{
                 satellite_id: "G02",
                 reference_satellite_id: "G01",
                 ambiguity_id: "G02",
                 code_m: 5.0,
                 phase_m: 7.0
               },
               %{
                 satellite_id: "G03",
                 reference_satellite_id: "G01",
                 ambiguity_id: "G03",
                 code_m: 14.0,
                 phase_m: 12.0
               }
             ]
    end

    test "bad inputs are tagged" do
      assert RTK.double_differences([{"G01", 1.0, 2.0}], [{"G01", 1.0, 2.0}]) ==
               {:error, {:too_few_common_satellites, 1, 2}}

      assert RTK.double_differences([{"G01", :bad, 2.0}], [{"G01", 1.0, 2.0}]) ==
               {:error, {:invalid_base_observations, {"G01", :bad, 2.0}}}

      assert RTK.double_differences(
               [{"G01", 1.0, 2.0}, {"G02", 3.0, 4.0}],
               [{"G01", 1.0, 2.0}, {"G02", 3.0, 4.0}],
               reference_satellite: "G01"
             ) == {:error, {:invalid_option, :reference_satellite}}
    end
  end

  describe "solve_rtk_float/1" do
    test "delegates direct prepared epochs to the core float solver" do
      assert {:ok, solution} =
               RTK.solve_rtk_float(%{
                 epochs: prepared_epochs(),
                 base: @base,
                 ambiguity_ids: @ambiguity_ids,
                 model: model(),
                 initial_baseline_m: {0.0, 0.0, 0.0},
                 options: %{max_iterations: 20}
               })

      assert norm(sub3(ecef_tuple(solution.baseline_m), @truth_baseline)) < 1.0e-3
      assert solution.used_sats == @ambiguity_ids
      assert solution.metadata.converged
      assert solution.metadata.n_epochs == 3

      assert %GeometryQuality{
               tier: :nominal,
               raim_checkable: true,
               covariance_validated: true
             } = solution.metadata.geometry_quality
    end

    test "takes a strategy, as the fixed solve does" do
      config = %{
        epochs: prepared_epochs(),
        base: @base,
        ambiguity_ids: @ambiguity_ids,
        ambiguity_satellites: Map.new(@ambiguity_ids, &{&1, &1}),
        wavelengths_m: Map.new(@ambiguity_ids, &{&1, @l1_wavelength_m}),
        offsets_m: Map.new(@ambiguity_ids, &{&1, 0.0}),
        model: model(),
        initial_baseline_m: {0.0, 0.0, 0.0}
      }

      float = Map.drop(config, [:ambiguity_satellites, :wavelengths_m, :offsets_m])

      for {solve, config} <- [{&RTK.solve_rtk_float/1, float}, {&RTK.solve_rtk_fixed/1, config}] do
        assert {:ok, plain} = solve.(config)
        assert solve.(Map.put(config, :strategy, :reference)) == {:ok, plain}
        assert {:ok, canonical} = solve.(Map.put(config, :strategy, :canonical))
        assert canonical != plain
        assert norm(sub3(ecef_tuple(canonical.baseline_m), ecef_tuple(plain.baseline_m))) < 1.0e-6

        assert solve.(Map.put(config, :strategy, :owned_deterministic)) == {:error, {:invalid_option, :strategy}}
      end
    end

    test "rank-deficient geometry returns the singular error" do
      assert RTK.solve_rtk_float(%{
               epochs: rank_deficient_prepared_epochs(),
               base: @base,
               ambiguity_ids: @ambiguity_ids,
               model: model(),
               initial_baseline_m: {0.0, 0.0, 0.0},
               options: %{max_iterations: 20}
             }) == {:error, :singular_geometry}
    end
  end

  describe "solve_rtk_fixed/1" do
    test "public residual refusal retains the complete selected outlier" do
      assert {:error,
              {:residual_validation_failed,
               {epoch_index, "G05", "G01", "G05", "code", residual_m, sigma_m, normalized_residual, 6.0}, []}} =
               RTK.solve_rtk_fixed(%{
                 epochs: residual_validation_epochs(),
                 base: {4_075_580.0, 931_854.0, 4_801_568.0},
                 ambiguity_ids: ["G02", "G03", "G04", "G05"],
                 ambiguity_satellites: Map.new(["G02", "G03", "G04", "G05"], &{&1, &1}),
                 wavelengths_m: Map.new(["G02", "G03", "G04", "G05"], &{&1, @l1_wavelength_m}),
                 offsets_m: Map.new(["G02", "G03", "G04", "G05"], &{&1, 0.0}),
                 model: %{
                   code_sigma_m: 0.3,
                   phase_sigma_m: 0.003,
                   stochastic: :simple,
                   elevation_weighting: false,
                   sagnac: false
                 },
                 initial_baseline_m: {-30.0, 25.0, -10.0},
                 float_options: %{
                   position_tol_m: 1.0e-3,
                   ambiguity_tol_m: 1.0e-6,
                   max_iterations: 10
                 },
                 fixed_options: %{
                   position_tol_m: 1.0e-3,
                   ambiguity_tol_m: 1.0e-6,
                   max_iterations: 10,
                   ratio_threshold: 3.0,
                   partial_ambiguity_resolution: false,
                   partial_min_ambiguities: 4
                 },
                 residual_options: %{threshold_sigma: 6.0, max_exclusions: 0}
               })

      assert epoch_index in 0..2
      assert is_float(residual_m) and is_float(sigma_m) and sigma_m > 0.0
      assert is_float(normalized_residual)

      assert_in_delta normalized_residual,
                      residual_m / sigma_m,
                      2.0 * 2.220446049250313e-16 * max(1.0, abs(normalized_residual))

      assert abs(normalized_residual) > 6.0
    end

    test "delegates direct prepared epochs to the core fixed solver" do
      assert {:ok, solution} =
               RTK.solve_rtk_fixed(%{
                 epochs: prepared_epochs(),
                 base: @base,
                 ambiguity_ids: @ambiguity_ids,
                 ambiguity_satellites: Map.new(@ambiguity_ids, &{&1, &1}),
                 wavelengths_m: Map.new(@ambiguity_ids, &{&1, @l1_wavelength_m}),
                 offsets_m: Map.new(@ambiguity_ids, &{&1, 0.0}),
                 model: model(),
                 initial_baseline_m: {0.0, 0.0, 0.0},
                 float_options: %{max_iterations: 20},
                 fixed_options: %{ratio_threshold: 3.0},
                 residual_options: %{threshold_sigma: nil, max_exclusions: 0},
                 float_only_systems: []
               })

      assert norm(sub3(ecef_tuple(solution.baseline_m), @truth_baseline)) < 1.0e-3
      assert solution.metadata.integer_status == :fixed

      assert Map.take(solution.fixed_ambiguities_cycles, @ambiguity_ids) ==
               Map.take(@fixed_cycles, @ambiguity_ids)
    end
  end

  describe "residual validation without :max_exclusions" do
    test "leaves no satellite out, as the engine's default" do
      ids = ["G02", "G03", "G04", "G05"]

      config = fn residual_options ->
        %{
          epochs: residual_validation_epochs(),
          base: {4_075_580.0, 931_854.0, 4_801_568.0},
          ambiguity_ids: ids,
          ambiguity_satellites: Map.new(ids, &{&1, &1}),
          wavelengths_m: Map.new(ids, &{&1, @l1_wavelength_m}),
          offsets_m: Map.new(ids, &{&1, 0.0}),
          model: %{
            code_sigma_m: 0.3,
            phase_sigma_m: 0.003,
            stochastic: :simple,
            elevation_weighting: false,
            sagnac: false
          },
          initial_baseline_m: {-30.0, 25.0, -10.0},
          float_options: %{position_tol_m: 1.0e-3, ambiguity_tol_m: 1.0e-6, max_iterations: 10},
          fixed_options: %{position_tol_m: 1.0e-3, ambiguity_tol_m: 1.0e-6, max_iterations: 10, ratio_threshold: 3.0},
          residual_options: residual_options
        }
      end

      unstated = RTK.solve_rtk_fixed(config.(%{threshold_sigma: 6.0}))
      assert {:error, {:residual_validation_failed, _outlier, []}} = unstated
      assert unstated == RTK.solve_rtk_fixed(config.(%{threshold_sigma: 6.0, max_exclusions: 0}))
      assert unstated == RTK.solve_rtk_fixed(config.(%ResidualValidationOptions{threshold_sigma: 6.0}))
      refute unstated == RTK.solve_rtk_fixed(config.(%{threshold_sigma: 6.0, max_exclusions: 1}))
    end
  end

  test "a required setting that is missing or nil is an error with its name" do
    ids = %{ambiguity_ids: @ambiguity_ids, ambiguity_satellites: Map.new(@ambiguity_ids, &{&1, &1})}

    direct =
      %{
        epochs: prepared_epochs(),
        base: @base,
        wavelengths_m: Map.new(@ambiguity_ids, &{&1, @l1_wavelength_m}),
        offsets_m: Map.new(@ambiguity_ids, &{&1, 0.0}),
        model: model()
      }
      |> Map.merge(ids)

    static =
      Map.merge(arc_config(), %{
        float_opts: float_opts(),
        fixed_opts: fixed_opts(),
        residual_opts: residual_opts(),
        float_only_systems: []
      })
      |> Map.drop([:baseline_prior_sigma_m, :ambiguity_prior_sigma_m, :update_opts])

    {:ok, %{final_state: state}} = RTK.solve_arc(arc_epochs(), arc_config())
    {:ok, %{wide_lane_cycles: cycles}} = RTK.fix_wide_lane_rtk_arc(dual_frequency_epochs(), wide_lane_config())
    free = %{base_m: @base, initial_baseline_m: {0.0, 0.0, 0.0}, reference: :auto, apply_troposphere: false}
    # The troposphere, on unless stated, reads the date.
    dated = Enum.map(dual_frequency_epochs(), &Map.merge(&1, %{jd_whole: 2_459_025.5, jd_fraction: 0.0}))
    unstated = Map.delete(free, :apply_troposphere)
    on = RTK.prepare_ionosphere_free_rtk_arc(dated, cycles, %{free | apply_troposphere: true})
    assert RTK.prepare_ionosphere_free_rtk_arc(dated, cycles, unstated) == on
    refute RTK.prepare_ionosphere_free_rtk_arc(dated, cycles, free) == on
    sigmas = [:code_sigma_m, :phase_sigma_m]
    arc = [:base_m, :model, :wavelengths_m, :offsets_m]

    for {solve, config, required} <- [
          {&RTK.solve_rtk_float/1, Map.drop(direct, [:ambiguity_satellites, :wavelengths_m, :offsets_m]),
           [:epochs, :ambiguity_ids, :model | sigmas]},
          {&RTK.solve_rtk_fixed/1, direct,
           [:epochs, :ambiguity_ids, :ambiguity_satellites, :wavelengths_m, :offsets_m, :model | sigmas]},
          {&RTK.solve_arc(arc_epochs(), &1), arc_config(),
           [:baseline_prior_sigma_m, :ambiguity_prior_sigma_m, :update_opts] ++ arc ++ sigmas},
          {&RTK.update_epoch(state, hd(prepared_epochs()), &1), arc_config(), [:update_opts] ++ arc ++ sigmas},
          {&RTK.solve_static_arc(arc_epochs(), &1), static,
           [:float_opts, :fixed_opts, :residual_opts, :float_only_systems] ++ arc ++ sigmas},
          {&RTK.fix_wide_lane_rtk_arc(dual_frequency_epochs(), &1), wide_lane_config(), [:base_m, :reference]},
          {&RTK.prepare_ionosphere_free_rtk_arc(dated, cycles, &1), free, Map.keys(free) -- [:apply_troposphere]}
        ] do
      assert {:ok, _} = solve.(config)

      missing =
        for {path, _value} <- settings(config) do
          {_, without} = pop_in(config, path)
          result = solve.(without)
          assert solve.(put_in(config, path, nil)) == result, inspect(path)
          {List.last(path), result}
        end

      assert Enum.sort(for {key, {:error, {:missing_field, key}}} <- missing, do: key) == Enum.sort(required)
    end
  end

  # The settings of a config and of the maps in it, with their paths.
  defp settings(config) do
    Enum.flat_map(config, fn {key, value} ->
      nested = if key in [:model, :float_opts, :fixed_opts, :residual_opts, :update_opts], do: value, else: %{}
      [{[key], value} | Enum.map(nested, fn {inner, value} -> {[key, inner], value} end)]
    end)
  end

  describe "solve_arc/2" do
    test "declares carried state ambiguity and information vectors as flat float lists" do
      assert {:ok, types} = Code.Typespec.fetch_types(ArcState)

      assert {:type, {:t, {:type, _, :map, fields}, []}} =
               Enum.find(types, fn
                 {:type, {:t, _, []}} -> true
                 _ -> false
               end)

      for field <- [:sd_ambiguities_m, :information] do
        assert {:type, _, :map_field_exact, [{:atom, _, ^field}, {:type, _, :list, [{:type, _, :float, []}]}]} =
                 Enum.find(fields, fn
                   {:type, _, :map_field_exact, [{:atom, _, ^field}, _]} -> true
                   _ -> false
                 end)
      end
    end

    test "a stated map without positions is refused, and one left out takes the common positions" do
      common = Enum.map(arc_epochs(), &Map.drop(&1, [:base_satellite_positions_m, :rover_satellite_positions_m]))
      static = %{base_m: @base, model: arc_config().model}

      for key <- [:base_satellite_positions_m, :rover_satellite_positions_m] do
        [first, second | rest] = common
        empty = [first, Map.put(second, key, %{}) | rest]
        refused = {:error, {:empty_satellite_positions, key, 1}}
        assert RTK.solve_arc(empty, arc_config()) == refused
        assert RTK.solve_static_arc(empty, static) == refused

        copied = Enum.map(common, &Map.put(&1, key, &1.satellite_positions_m))
        unstated = Enum.map(common, &Map.put(&1, key, nil))
        assert {:ok, solution} = RTK.solve_arc(common, arc_config())
        assert RTK.solve_arc(copied, arc_config()) == {:ok, solution}
        assert RTK.solve_arc(unstated, arc_config()) == {:ok, solution}
      end
    end

    test "a ratio threshold of 0 states no ratio test, and one between 0 and 1 is refused" do
      solve = fn ratio ->
        RTK.solve_arc(arc_epochs(), Map.update!(arc_config(), :update_opts, &Map.put(&1, :ratio_threshold, ratio)))
      end

      assert {:ok, untested} = solve.(0)
      assert List.last(untested.epochs).integer_fixed
      assert {:error, _reason} = solve.(0.5)
      assert {:ok, tested} = solve.(1.0)
      assert List.last(tested.epochs).integer_fixed
    end

    test "delegates raw arc epochs to the core sequential arc solver" do
      assert {:ok, solution} = RTK.solve_arc(arc_epochs(), arc_config())

      assert %ArcSolution{final_state: %ArcState{}, epochs: [%ArcEpochSolution{} | _]} = solution
      assert Enum.all?(solution.split_cycle_slip_arcs, &match?(%ArcCycleSlipSplit{}, &1))
      assert Map.has_key?(solution.references, "G")
      assert length(solution.epochs) == 3

      for epoch <- solution.epochs do
        assert epoch.reference_satellite_ids == ["G01"]
        assert epoch.elevation_masked_satellite_ids == []
        assert epoch.elevation_mask_converged
        assert epoch.released_holds == []
      end

      assert List.last(solution.epochs).integer_fixed
      assert norm(sub3(List.last(solution.epochs).reported_baseline_m, @truth_baseline)) < 1.0e-3
    end

    test "a satellite named twice in an epoch is refused, as in a static arc" do
      static =
        arc_config()
        |> Map.drop([:baseline_prior_sigma_m, :ambiguity_prior_sigma_m, :update_opts])
        |> Map.merge(%{float_opts: float_opts(), fixed_opts: fixed_opts(), residual_opts: residual_opts()})
        |> Map.merge(%{float_only_systems: [], wavelengths_m: {"scalar", @l1_wavelength_m, []}})
        |> Map.put(:offsets_m, {"none", 0.0, []})

      for side <- [:base, :rover] do
        epochs = List.update_at(arc_epochs(), 1, &Map.update!(&1, side, fn [row | rows] -> [row, row | rows] end))
        assert RTK.solve_arc(epochs, arc_config()) == {:error, {:duplicate_observation, "G01"}}
        assert RTK.solve_static_arc(epochs, static) == {:error, {:duplicate_observation, "G01"}}
      end
    end

    test "carried filter state refuses a missing held integer" do
      assert {:ok, solution} = RTK.solve_arc(arc_epochs(), arc_config())
      state = solution.final_state
      assert map_size(state.fixed_m) > 0
      broken = %{state | fixed_cycles: %{}}

      assert {:error, {:invalid_input, "state.fixed_cycles", "missing"}} =
               RTK.update_epoch(broken, hd(prepared_epochs()), arc_config())
    end

    test "a carried state of another version, or with an ambiguity named twice, is refused" do
      assert {:ok, solution} = RTK.solve_arc(arc_epochs(), arc_config())
      state = solution.final_state
      update = &RTK.update_epoch(&1, hd(prepared_epochs()), arc_config())

      assert {:error, {:invalid_input, "state.version", _}} = update.(%{state | version: state.version + 1})

      [first, _second | rest] = state.sd_ambiguity_ids
      assert {:error, reason} = update.(%{state | sd_ambiguity_ids: [first, first | rest]})
      assert reason == {:missing_ambiguity_column, first}
    end

    test "an absent held reference column is refused before ambiguity search" do
      assert {:ok, solution} = RTK.solve_arc(arc_epochs(), arc_config())
      state = solution.final_state

      broken = %{
        state
        | references: Map.put(state.references, "E", "E01"),
          fixed_cycles: Map.put(state.fixed_cycles, "E02", 2),
          fixed_m: Map.put(state.fixed_m, "E02", 0.4)
      }

      # Observed epoch columns are inserted before the update. A held column
      # absent from this epoch reaches the core's singular hold-block refusal.
      assert {:error, :singular_geometry} = RTK.update_epoch(broken, hd(prepared_epochs()), arc_config())
    end

    test "reference changes report released holds from the core fixture" do
      fixture = File.read!(Path.join(__DIR__, "fixtures/rtk/rtk_hold_transport.json")) |> Jason.decode!()

      for {case_data, reason} <- [
            {fixture["fdma_scenario"], :incompatible_wavelengths},
            {hd(fixture["scenarios"]), :unheld_reference}
          ] do
        {epochs, config} = hold_transport_case(fixture, case_data)

        epochs =
          if reason == :unheld_reference do
            new_reference = get_in(case_data, ["epochs", Access.at(1), "reference"])

            List.update_at(epochs, 0, fn epoch ->
              %{
                epoch
                | base: Enum.reject(epoch.base, &(&1.satellite_id == new_reference)),
                  rover: Enum.reject(epoch.rover, &(&1.satellite_id == new_reference))
              }
            end)
          else
            epochs
          end

        assert {:ok, first} = RTK.solve_arc(Enum.take(epochs, 1), config)
        assert {:ok, changed} = RTK.solve_arc(Enum.take(epochs, 2), config)
        expected_ids = first.final_state.fixed_cycles |> Map.keys() |> Enum.sort()
        refute expected_ids == []
        released = Enum.at(changed.epochs, 1).released_holds
        assert Enum.sort(Enum.map(released, & &1.ambiguity_id)) == expected_ids
        assert Enum.all?(released, &(&1.reason == reason))

        assert Enum.at(changed.epochs, 1).reference_satellite_ids == [
                 get_in(case_data, ["epochs", Access.at(1), "reference"])
               ]
      end
    end

    test "accepts typed arc config structs on the real sequential solver path" do
      assert {:ok, solution} = RTK.solve_arc(arc_epochs(), typed_arc_config())

      assert %ArcSolution{final_state: %ArcState{}, epochs: [%ArcEpochSolution{} | _]} = solution
      assert List.last(solution.epochs).integer_fixed
      assert norm(sub3(List.last(solution.epochs).reported_baseline_m, @truth_baseline)) < 1.0e-3
      assert is_list(solution.measurement_covariance)
      refute Enum.empty?(solution.measurement_covariance)
    end

    test "exact prediction epochs distinguish labels collapsed by seconds-since-J2000 floats" do
      {:ok, first_exact} = ExactEpoch.new(9_007_199_254_741_392, 0)
      {:ok, second_exact} = ExactEpoch.new(9_007_199_254_741_393, 0)
      assert ExactEpoch.j2000_seconds(first_exact) == ExactEpoch.j2000_seconds(second_exact)
      prediction_time_s = ExactEpoch.j2000_seconds(first_exact)

      exact_epochs =
        arc_epochs()
        |> Enum.take(2)
        |> Enum.with_index()
        |> Enum.map(fn {epoch, index} ->
          Map.merge(epoch, %{
            velocity_mps: {1.0, 0.0, 0.0},
            prediction_time_s: prediction_time_s,
            prediction_epoch: if(index == 0, do: first_exact, else: second_exact)
          })
        end)

      legacy_epochs = Enum.map(exact_epochs, &Map.delete(&1, :prediction_epoch))
      config = put_in(arc_config(), [:update_opts, :dynamics_model], :velocity_propagated)

      assert {:ok, exact_solution} = RTK.solve_arc(exact_epochs, config)
      assert {:ok, legacy_solution} = RTK.solve_arc(legacy_epochs, config)

      refute Enum.at(exact_solution.epochs, 1).float_baseline_m ==
               Enum.at(legacy_solution.epochs, 1).float_baseline_m
    end
  end

  describe "solve_static_arc/2" do
    test "delegates raw arc epochs to the core static arc solver" do
      assert {:ok, solution} =
               RTK.solve_static_arc(
                 arc_epochs(),
                 arc_config()
                 |> Map.drop([:baseline_prior_sigma_m, :ambiguity_prior_sigma_m, :update_opts])
                 |> Map.put(:float_opts, float_opts())
                 |> Map.put(:fixed_opts, fixed_opts())
                 |> Map.put(:residual_opts, residual_opts())
                 |> Map.put(:float_only_systems, [])
                 |> Map.put(:wavelengths_m, {"scalar", @l1_wavelength_m, []})
                 |> Map.put(:offsets_m, {"none", 0.0, []})
               )

      assert %StaticArcSolution{elevation_mask_converged: true} = solution
      assert Enum.all?(solution.split_cycle_slip_arcs, &match?(%ArcCycleSlipSplit{}, &1))
      assert solution.references == %{"G" => "G01"}
      assert solution.ambiguity_ids == @ambiguity_ids
      assert solution.dropped_sats == []

      assert %GeometryQuality{
               tier: :nominal,
               raim_checkable: true,
               covariance_validated: true
             } = solution.geometry_quality
    end

    test "applies the limits stated for the fixed solve" do
      config = typed_static_arc_config()
      solve = &RTK.solve_static_arc(arc_epochs(), %{config | fixed_options: struct!(config.fixed_options, &1)})

      assert {:ok, plain} = solve.([])
      assert {:ok, short} = solve.(max_iterations: 1, position_tolerance_m: 1.0e-12, ambiguity_tolerance_m: 1.0e-12)
      assert short.float_term == plain.float_term
      refute short.fixed_term == plain.fixed_term

      # The limit alone counts, because no solve converges within these tolerances.
      endless = [position_tolerance_m: 1.0e-300, ambiguity_tolerance_m: 1.0e-300]
      assert {:ok, one} = solve.([max_iterations: 1] ++ endless)
      assert {:ok, three} = solve.([max_iterations: 3] ++ endless)
      refute one.fixed_term == three.fixed_term
    end

    test "refuses the priors and the settings of the sequential update" do
      config = typed_static_arc_config()
      solve = &RTK.solve_static_arc(arc_epochs(), %{config | arc: struct!(config.arc, &1)})
      update = &solve.(update_opts: struct!(ArcUpdateOptions, &1))
      assert {:ok, _} = update.(dynamics_model: :constant_position, report_residuals?: false)

      for key <- [:baseline_prior_sigma_m, :ambiguity_prior_sigma_m] do
        assert solve.([{key, 5.0}]) == {:error, {:unsupported_option, key}}
      end

      assert solve.(baseline_prior_sigma_m: 30, ambiguity_prior_sigma_m: 30.0) == solve.([])
      assert update.(CoreDefaults.settings(:rtk_update)) == solve.([])

      for {key, _} = option <- [
            hold_sigma_m: 1.0e-2,
            position_tol_m: 1.0e-2,
            ambiguity_tol_m: 1.0e-2,
            max_iterations: 20,
            process_noise_baseline_sigma_m: 1.0,
            ratio_threshold: 2.0,
            ar_arming_sigma_m: 0.1,
            dynamics_model: :velocity_propagated,
            report_residuals?: true,
            float_only_systems: ["R"]
          ] do
        assert update.([option]) == {:error, {:unsupported_option, key}}
      end
    end

    test "refuses unknown names in the config and its options" do
      base =
        arc_config()
        |> Map.put(:float_opts, float_opts())
        |> Map.put(:fixed_opts, fixed_opts())
        |> Map.put(:residual_opts, residual_opts())

      assert RTK.solve_static_arc(arc_epochs(), Map.put(base, :refernce, "G01")) ==
               {:error, {:invalid_option, :refernce}}

      for key <- [:model, :float_opts, :fixed_opts, :residual_opts] do
        config = Map.update!(base, key, &Map.put(&1, :unheard_of, 1))
        assert RTK.solve_static_arc(arc_epochs(), config) == {:error, {:invalid_option, :unheard_of}}
      end
    end

    test "accepts typed static arc config structs on the real static solver path" do
      assert {:ok, solution} = RTK.solve_static_arc(arc_epochs(), typed_static_arc_config())

      assert %StaticArcSolution{} = solution
      assert solution.references == %{"G" => "G01"}
      assert solution.ambiguity_ids == @ambiguity_ids

      assert %GeometryQuality{
               tier: :nominal,
               raim_checkable: true,
               covariance_validated: true
             } = solution.geometry_quality
    end
  end

  describe "fix_wide_lane_rtk_arc/2" do
    test "combined sequential wide-lane driver accepts GPS and Galileo fixture observations" do
      fixture = File.read!(Path.join(__DIR__, "fixtures/rtk/rtk_hold_transport.json")) |> Jason.decode!()
      case_data = hd(fixture["scenarios"])
      row = hd(case_data["epochs"])
      {_, arc} = hold_transport_case(fixture, case_data)
      reference = {:per_system, %{"G" => "G01", "E" => "E01"}}

      observations =
        for system <- ["G", "E"], {obs, n} <- Enum.with_index(row["observations"], 1) do
          id = system <> String.pad_leading(Integer.to_string(n), 2, "0")

          make = fn side ->
            %{
              satellite_id: id,
              ambiguity_id: id,
              p1_m: obs[side <> "_code"],
              p2_m: obs[side <> "_code"],
              phi1_cyc: obs[side <> "_phi1"],
              phi2_cyc: obs[side <> "_phi2"],
              f1_hz: @f_l1,
              f2_hz: @f_l2
            }
          end

          {make.("base"), make.("rover")}
        end

      positions =
        for system <- ["G", "E"], {pos, n} <- Enum.with_index(row["positions"], 1), into: %{} do
          {system <> String.pad_leading(Integer.to_string(n), 2, "0"), List.to_tuple(pos)}
        end

      epochs =
        for idx <- 0..1,
            do: %{
              epoch: idx,
              base_observations: Enum.map(observations, &elem(&1, 0)),
              rover_observations: Enum.map(observations, &elem(&1, 1)),
              satellite_positions_m: positions
            }

      wide = wide_lane_config() |> Map.merge(%{base_m: arc.base_m, reference: reference})

      ionosphere = %{
        base_m: arc.base_m,
        reference: reference,
        initial_baseline_m: arc.initial_baseline_m,
        apply_troposphere: false
      }

      arc =
        arc
        |> Map.put(:reference, reference)
        |> Map.put(:preprocessing, %{})
        |> put_in([:update_opts, :dynamics_model], :constant_position)

      assert {:ok, result} = RTK.solve_wide_lane_fixed_arc(epochs, wide, ionosphere, arc)
      assert result.wide_lane.references == %{"G" => "G01", "E" => "E01"}
      assert result.ionosphere_free.references == %{"G" => "G01", "E" => "E01"}
      assert result.solution.references == %{"G" => "G01", "E" => "E01"}
      assert result.metadata.integer_method == :wide_lane_narrow_lane_sequential
    end

    test "uses exact gap epochs while preserving the legacy float fallback" do
      {:ok, first_exact} = ExactEpoch.new(9_007_199_254_741_392, 0)
      {:ok, second_exact} = ExactEpoch.new(9_007_199_254_741_393, 0)
      assert ExactEpoch.j2000_seconds(first_exact) == ExactEpoch.j2000_seconds(second_exact)

      exact_epochs =
        dual_frequency_epochs()
        |> Enum.take(2)
        |> Enum.with_index()
        |> Enum.map(fn {epoch, index} ->
          Map.merge(epoch, %{
            epoch: 0,
            gap_epoch: if(index == 0, do: first_exact, else: second_exact)
          })
        end)

      # The exact gap epochs are one second apart while their binary64 J2000
      # seconds are equal, so a half-second gap limit is exceeded only when the
      # exact epochs reach the core.
      config =
        wide_lane_config()
        |> Map.put(:cycle_slip, %{
          policy: :error,
          gf_threshold_m: 0.05,
          mw_threshold_cycles: 4.0,
          min_arc_gap_s: 0.5
        })

      assert {:error, {:cycle_slip_detected, _receiver, _satellite, _epoch, [:data_gap]}} =
               RTK.fix_wide_lane_rtk_arc(exact_epochs, config)

      legacy_epochs = Enum.map(exact_epochs, &Map.delete(&1, :gap_epoch))
      assert {:ok, _solution} = RTK.fix_wide_lane_rtk_arc(legacy_epochs, config)
    end

    test "surfaces geometry quality for a synthetic dual-frequency arc" do
      assert {:ok, solution} =
               RTK.fix_wide_lane_rtk_arc(dual_frequency_epochs(), wide_lane_config())

      assert %WideLaneArcSolution{} = solution
      assert Enum.all?(solution.split_arcs, &match?(%ArcCycleSlipSplit{}, &1))
      assert map_size(solution.wide_lane_cycles) == 3

      assert %GeometryQuality{
               tier: :nominal,
               raim_checkable: true,
               covariance_validated: true
             } = solution.geometry_quality
    end

    test "accepts typed wide-lane and ionosphere-free arc config structs" do
      assert {:ok, wide_lane} =
               RTK.fix_wide_lane_rtk_arc(dual_frequency_epochs(), typed_wide_lane_config())

      assert %WideLaneArcSolution{} = wide_lane
      assert map_size(wide_lane.wide_lane_cycles) == 3

      assert {:ok, if_solution} =
               RTK.prepare_ionosphere_free_rtk_arc(
                 dual_frequency_epochs(),
                 wide_lane.wide_lane_cycles,
                 %IonosphereFreeArcConfig{
                   base_m: @base,
                   initial_baseline_m: {0.0, 0.0, 0.0},
                   reference: :auto,
                   apply_troposphere: false
                 }
               )

      assert Map.has_key?(if_solution.references, "G")
      assert length(if_solution.epochs) == 3
      assert map_size(if_solution.wavelengths_m) == 4
      assert map_size(if_solution.offsets_m) == 4
    end
  end

  describe "RINEX RTK baseline conveniences" do
    setup do
      base_obs = RinexObservations.load!(@wtzr_obs_path)
      rover_obs = RinexObservations.load!(@wtzz_obs_path)
      base_arp = arp_position(@wtzr_marker, base_obs)
      rover_arp = arp_position(@wtzz_marker, rover_obs)

      {:ok,
       %{
         sp3: SP3.load!(@rtk_sp3_path),
         base_obs: base_obs,
         rover_obs: rover_obs,
         base_arp: base_arp,
         truth_baseline: sub3(rover_arp, base_arp)
       }}
    end

    test "solves the WTZR to WTZZ static baseline from raw RINEX", ctx do
      assert {:ok, solution} =
               RTK.solve_static_rinex_rtk_baseline(
                 ctx.sp3,
                 ctx.base_obs,
                 ctx.rover_obs,
                 ctx.base_arp,
                 rinex_oracle_opts()
               )

      assert solution.epoch_count == 120
      assert solution.skipped_epoch_count == 0
      assert solution.unresolved_carriers == []
      assert solution.references == %{"G" => "G30"}

      float_error_m = norm(sub3(ecef_tuple(solution.float_solution.baseline_m), ctx.truth_baseline))
      fixed_error_m = norm(sub3(ecef_tuple(solution.fixed_solution.baseline_m), ctx.truth_baseline))

      assert float_error_m < 0.02
      assert fixed_error_m < 0.01
      assert solution.fixed_solution.metadata.integer_status == :not_fixed
      assert solution.fixed_solution.metadata.integer_ratio < 3.0
      # Parts of one epoch that a slip cut off carry no ambiguity of their own.
      assert length(solution.float_solution.metadata.ambiguity_float.covariance_m) == 10
      solve = &RTK.solve_static_rinex_rtk_baseline(ctx.sp3, ctx.base_obs, ctx.rover_obs, ctx.base_arp, &1)
      assert {:ok, every_part} = solve.([min_ambiguity_epochs: 1] ++ rinex_oracle_opts())
      assert length(every_part.float_solution.metadata.ambiguity_float.covariance_m) == 11
      assert norm(sub3(ecef_tuple(every_part.fixed_solution.baseline_m), ctx.truth_baseline)) < 0.01

      # Slips split the arc where the caller says nothing about them.
      without = Keyword.delete(rinex_oracle_opts(), :preprocessing)
      assert solve.(without) == {:ok, solution}
      assert solve.([preprocessing: %{cycle_slip: nil}] ++ without) == {:ok, solution}
      assert {:ok, unlooked} = solve.([preprocessing: %{cycle_slip: false}] ++ without)
      refute unlooked == solution
    end

    test "takes a setting directly or in the arc options", ctx do
      solve = &RTK.solve_static_rinex_rtk_baseline(ctx.sp3, ctx.base_obs, ctx.rover_obs, ctx.base_arp, &1)
      base = Keyword.drop(rinex_oracle_opts(), [:max_epochs, :arc_options])

      assert {:ok, %{epoch_count: 24} = direct} = solve.([max_epochs: 24] ++ base)
      assert solve.([arc_options: [max_epochs: 24]] ++ base) == {:ok, direct}
      assert solve.([max_epochs: 24, arc_options: %{max_epochs: 24}] ++ base) == {:ok, direct}
      assert solve.([max_epochs: 24, arc_options: [max_epochs: 25]] ++ base) == {:error, {:invalid_option, :max_epochs}}
      assert solve.([arc_options: [max_epoch: 24]] ++ base) == {:error, {:invalid_option, :max_epoch}}
    end

    test "refuses what a static solve or the chosen path does not read", ctx do
      solves = [
        &RTK.solve_static_rinex_rtk_baseline/5,
        &RTK.solve_wide_lane_fixed_rinex_rtk_baseline/5,
        &RTK.solve_static_reference_station_rinex/5
      ]

      for solve <- solves do
        run = &solve.(ctx.sp3, ctx.base_obs, ctx.rover_obs, ctx.base_arp, &1)
        assert run.(baseline_prior_sigma_m: 5.0) == {:error, {:unsupported_option, :baseline_prior_sigma_m}}
        assert run.(update_options: %{hold_sigma_m: 1.0e-2}) == {:error, {:unsupported_option, :hold_sigma_m}}
        assert run.(update_opts: %{hold_sigma_m: 1.0e-2}) == {:error, {:unsupported_option, :hold_sigma_m}}

        assert run.(reference: "G30", reference_satellite_id: "G05") ==
                 {:error, {:invalid_option, :reference_satellite_id}}
      end

      station = &RTK.solve_static_reference_station_rinex(ctx.sp3, ctx.base_obs, ctx.rover_obs, ctx.base_arp, &1)
      # Without either path the core ends the solve at once.
      code = &station.([enable_code_dgnss: false, enable_carrier_rtk: false] ++ &1)
      assert {:error, reason} = plain = code.([])
      refute match?({:invalid_option, _}, reason)

      for {key, _} = option <- [
            float_options: %{max_iterations: 1},
            fixed_options: %{ratio_threshold: 9.0},
            residual_options: %{threshold_sigma: 1.0},
            initial_baseline_m: {1.0, 2.0, 3.0}
          ] do
        assert code.([option]) == {:error, {:invalid_option, key}}
      end

      defaults = [
        reference: :auto,
        reference_satellite_id: nil,
        fixed_options: %{ratio_threshold: CoreDefaults.get(:rtk_fixed, :ratio_threshold)},
        float_options: %{},
        baseline_prior_sigma_m: 30.0
      ]

      assert code.(defaults) == plain

      # The limits belong to the code solution.
      assert code.(max_pdop: 5.0) == {:error, {:invalid_option, :max_pdop}}
      assert code.(coarse_search: true) == {:error, {:invalid_option, :coarse_search}}
      assert code.(coarse_search: false) == plain
      assert station.(max_pdop: -1.0) == {:error, {:invalid_option, :max_pdop}}
    end

    test "a station solve takes every source and limits for its code solution", ctx do
      # Keep the multi-epoch code solution and cap the carrier arc one epoch earlier.
      base_obs = first_epochs(@wtzr_obs_path, 3)
      rover_obs = first_epochs(@wtzz_obs_path, 3)

      solve = fn source, opts ->
        RTK.solve_static_reference_station_rinex(
          source,
          base_obs,
          rover_obs,
          ctx.base_arp,
          opts
        )
      end

      short = [max_epochs: 2]
      assert {:ok, expected} = solve.(ctx.sp3, short)
      assert %{} = expected.code_solution
      assert length(expected.code_solution.diagnostics) == 3
      assert length(expected.carrier_solution.diagnostics) == 2
      {:ok, interpolant} = Interpolant.from_sp3(ctx.sp3)
      for source <- [interpolant, RinexSppSource.new(ctx.sp3)], do: assert(solve.(source, short) == {:ok, expected})
      assert solve.(:sp3, []) == {:error, :invalid_source}

      code = [enable_carrier_rtk: false]
      assert {:ok, only_code} = solve.(ctx.sp3, code)
      assert solve.(ctx.sp3, [max_pdop: 100.0] ++ code) == {:ok, only_code}
      assert {:error, _refused} = solve.(ctx.sp3, [max_pdop: 0.01] ++ code)
      assert {:error, _refused} = solve.(ctx.sp3, [max_plausible_radius_m: 6.35e6] ++ code)
    end

    test "solves the WTZR to WTZZ wide-lane fixed baseline from raw dual-frequency RINEX", ctx do
      assert {:ok, solution} =
               RTK.solve_wide_lane_fixed_rinex_rtk_baseline(
                 ctx.sp3,
                 ctx.base_obs,
                 ctx.rover_obs,
                 ctx.base_arp,
                 rinex_oracle_opts() |> Keyword.delete(:preprocessing) |> Keyword.put(:apply_troposphere, true)
               )

      assert solution.epoch_count == 120
      assert solution.skipped_epoch_count == 0
      assert solution.unresolved_carriers == []
      assert %WideLaneFixedMetadata{} = solution.wide_lane
      assert solution.wide_lane.fixed?
      assert solution.wide_lane.ambiguity_count == 7

      float_error_m = norm(sub3(ecef_tuple(solution.float_solution.baseline_m), ctx.truth_baseline))
      fixed_error_m = norm(sub3(ecef_tuple(solution.fixed_solution.baseline_m), ctx.truth_baseline))

      assert float_error_m < 0.1
      assert fixed_error_m < 0.01
      assert solution.fixed_solution.metadata.integer_status == :fixed
      assert solution.fixed_solution.metadata.integer_ratio > 3.0
      assert length(solution.float_solution.metadata.ambiguity_float.covariance_m) == 9

      # Leaving out the satellites with a slip, as before.
      opts = rinex_oracle_opts() |> Keyword.delete(:preprocessing) |> Keyword.put(:cycle_slip, policy: :drop_satellite)

      assert {:ok, dropped} =
               RTK.solve_wide_lane_fixed_rinex_rtk_baseline(ctx.sp3, ctx.base_obs, ctx.rover_obs, ctx.base_arp, opts)

      assert length(dropped.float_solution.metadata.ambiguity_float.covariance_m) == 7
      assert dropped.fixed_solution.metadata.integer_status == :fixed
    end

    test "solves the WTZR to WTZZ static reference-station coordinate", ctx do
      opts =
        rinex_oracle_opts()
        |> Keyword.put(:enable_code_dgnss, false)
        |> Keyword.put(:enable_carrier_rtk, true)
        |> Keyword.put(:with_geodetic, true)
        |> Keyword.put(:max_epochs, 24)
        |> Keyword.put(:arc_options, %{include_prediction_time: false})
        |> Keyword.put(:fixed_options, %{
          ratio_threshold: 3.0,
          partial_ambiguity_resolution?: true,
          partial_min_ambiguities: 4
        })

      # The expected values are the core's own solve with the same options and
      # reference position (test/generators/core_goldens).
      golden = CoreGolden.load("rtk_reference_station_wtzr_wtzz.json")
      reference_position = CoreGolden.tuple3(golden["reference_position_m"])
      assert norm(sub3(reference_position, ctx.base_arp)) < 1.0e-6

      assert {:ok, solution} =
               RTK.solve_static_reference_station_rinex(
                 ctx.sp3,
                 ctx.base_obs,
                 ctx.rover_obs,
                 reference_position,
                 opts
               )

      assert golden["mode"] == "CarrierFixed"
      assert golden["fix_status"] == "CarrierFixed"
      assert golden["integer_status"] == "Fixed"
      assert solution.mode == :carrier_fixed
      assert solution.fix_status == :carrier_fixed
      assert solution.code_solution == nil
      assert solution.carrier_solution.integer_status == :fixed
      assert solution.carrier_solution.integer_ratio == CoreGolden.f(golden["integer_ratio"])
      assert solution.carrier_solution.integer_ratio > 3.0
      assert length(solution.diagnostics) == 24
      assert length(solution.carrier_solution.diagnostics) == 24
      assert length(solution.mode_reports) == 1
      assert hd(solution.mode_reports).mode == :carrier_fixed
      assert hd(solution.mode_reports).status == :solved
      assert hd(solution.mode_reports).used_epochs == golden["mode_report"]["used_epochs"]
      assert hd(solution.mode_reports).skipped_epochs == golden["mode_report"]["skipped_epochs"]
      assert hd(solution.mode_reports).used_measurements == golden["mode_report"]["used_measurements"]
      assert norm(sub3(ecef_tuple(solution.baseline_vector_m), ctx.truth_baseline)) < 0.005

      assert solution.position_m |> ecef_tuple() |> Tuple.to_list() == CoreGolden.f(golden["position_m"])

      assert solution.baseline_vector_m |> ecef_tuple() |> Tuple.to_list() ==
               CoreGolden.f(golden["baseline_vector_m"])

      assert solution.covariance.position_ecef_m2 == CoreGolden.f(golden["covariance_position_ecef_m2"])
    end
  end

  defp residual_validation_epochs do
    base = {4_075_580.0, 931_854.0, 4_801_568.0}
    truth = {1.2, -0.85, 0.91}
    rover = add3(base, truth)

    satellites = [
      {"G01", {15_000_000.0, 7_000_000.0, 21_000_000.0}, 0},
      {"G02", {-12_000_000.0, 18_000_000.0, 19_000_000.0}, 4},
      {"G03", {20_000_000.0, -10_000_000.0, 17_000_000.0}, -7},
      {"G04", {-19_000_000.0, -13_000_000.0, 20_000_000.0}, 9},
      {"G05", {9_000_000.0, 22_000_000.0, 16_000_000.0}, -3}
    ]

    [40.0, -40.0, 40.0]
    |> Enum.map(fn g05_noise ->
      rows =
        Enum.map(satellites, fn {sat, position, cycles} ->
          base_range = norm(sub3(position, base))
          rover_range = norm(sub3(position, rover))
          noise = if sat == "G05", do: g05_noise, else: 0.0

          %{
            sat: sat,
            sd_ambiguity_id: sat,
            base_code_m: base_range,
            base_phase_m: base_range,
            rover_code_m: rover_range + noise,
            rover_phase_m: rover_range + cycles * @l1_wavelength_m,
            base_tx_pos: position,
            rover_tx_pos: position,
            pos: position
          }
        end)

      %{references: [hd(rows)], nonref: tl(rows), dt_s: 0.0}
    end)
  end

  defp prepared_epochs do
    @sat_positions
    |> Enum.with_index()
    |> Enum.map(fn {positions, idx} ->
      rows =
        positions
        |> Enum.sort_by(fn {sat, _position} -> sat end)
        |> Enum.map(fn {sat, position} -> prepared_sat(sat, position, idx) end)

      %{
        references: [Enum.find(rows, &(&1.sat == "G01"))],
        nonref: Enum.reject(rows, &(&1.sat == "G01")),
        dt_s: idx * 30.0
      }
    end)
  end

  defp rank_deficient_prepared_epochs do
    reference = prepared_sat("G01", {15_000_000.0, 7_000_000.0, 21_000_000.0}, 0)
    repeated = {-12_000_000.0, 18_000_000.0, 19_000_000.0}

    [
      %{
        references: [reference],
        nonref: Enum.map(@ambiguity_ids, &prepared_sat(&1, repeated, 0)),
        dt_s: 0.0
      }
    ]
  end

  defp prepared_sat(sat, sat_pos, idx) do
    rover = add3(@base, @truth_baseline)
    base_range = norm(sub3(sat_pos, @base))
    rover_range = norm(sub3(sat_pos, rover))
    base_clock_m = 120.0 - 3.0 * idx
    rover_clock_m = -45.0 + 7.0 * idx
    common_error_m = idx + String.to_integer(String.slice(sat, 1, 2)) * 0.25
    ambiguity_m = Map.fetch!(@fixed_cycles, sat) * @l1_wavelength_m

    %{
      sat: sat,
      sd_ambiguity_id: sat,
      base_code_m: base_range + base_clock_m + common_error_m,
      base_phase_m: base_range + base_clock_m + common_error_m,
      rover_code_m: rover_range + rover_clock_m + common_error_m,
      rover_phase_m: rover_range + rover_clock_m + common_error_m + ambiguity_m,
      base_tx_pos: sat_pos,
      rover_tx_pos: sat_pos,
      pos: sat_pos
    }
  end

  defp arc_epochs do
    prepared_epochs()
    |> Enum.map(fn epoch ->
      rows = epoch.references ++ epoch.nonref

      %{
        base: Enum.map(rows, &arc_observation(&1, :base)),
        rover: Enum.map(rows, &arc_observation(&1, :rover)),
        satellite_positions_m: Map.new(rows, &{&1.sat, &1.pos}),
        base_satellite_positions_m: Map.new(rows, &{&1.sat, &1.base_tx_pos}),
        rover_satellite_positions_m: Map.new(rows, &{&1.sat, &1.rover_tx_pos}),
        prediction_time_s: epoch.dt_s
      }
    end)
  end

  defp arc_observation(row, :base) do
    %{satellite_id: row.sat, ambiguity_id: row.sd_ambiguity_id, code_m: row.base_code_m, phase_m: row.base_phase_m}
  end

  defp arc_observation(row, :rover) do
    %{satellite_id: row.sat, ambiguity_id: row.sd_ambiguity_id, code_m: row.rover_code_m, phase_m: row.rover_phase_m}
  end

  defp arc_config do
    %{
      base_m: @base,
      reference: {:satellite, "G01"},
      model: model(),
      baseline_prior_sigma_m: 100.0,
      ambiguity_prior_sigma_m: 100.0,
      initial_baseline_m: {0.0, 0.0, 0.0},
      wavelengths_m: Map.new(Map.keys(@fixed_cycles), &{&1, @l1_wavelength_m}),
      offsets_m: Map.new(Map.keys(@fixed_cycles), &{&1, 0.0}),
      update_opts: %{
        hold_sigma_m: 1.0e-4,
        position_tol_m: 1.0e-4,
        ambiguity_tol_m: 1.0e-4,
        max_iterations: 20,
        process_noise_baseline_sigma_m: 0.0,
        ratio_threshold: 3.0,
        dynamics_model: :constant_position,
        float_only_systems: [],
        ar_arming_sigma_m: nil,
        report_residuals?: true
      },
      preprocessing: %{}
    }
  end

  defp typed_arc_config do
    raw = arc_config()

    %ArcConfig{
      base_m: raw.base_m,
      reference: raw.reference,
      model: struct!(MeasurementModel, raw.model),
      baseline_prior_sigma_m: raw.baseline_prior_sigma_m,
      ambiguity_prior_sigma_m: raw.ambiguity_prior_sigma_m,
      initial_baseline_m: raw.initial_baseline_m,
      wavelengths_m: raw.wavelengths_m,
      offsets_m: raw.offsets_m,
      update_opts: struct!(ArcUpdateOptions, raw.update_opts),
      preprocessing: %ArcPreprocessing{}
    }
  end

  defp typed_static_arc_config do
    %StaticArcConfig{
      arc: %{
        typed_arc_config()
        | baseline_prior_sigma_m: nil,
          ambiguity_prior_sigma_m: nil,
          update_opts: %ArcUpdateOptions{}
      },
      float_options: struct!(FloatOptions, float_opts()),
      fixed_options:
        struct!(
          FixedOptions,
          fixed_opts()
          |> Map.put(:position_tolerance_m, 1.0e-4)
          |> Map.put(:ambiguity_tolerance_m, 1.0e-4)
          |> Map.put(:max_iterations, 20)
        ),
      residual_options: struct!(ResidualValidationOptions, residual_opts()),
      float_only_systems: []
    }
  end

  defp hold_transport_case(fixture, case_data) do
    base = List.to_tuple(fixture["base_m"])

    epochs =
      case_data["epochs"]
      |> Enum.with_index()
      |> Enum.map(fn {row, index} ->
        observations = Enum.with_index(row["observations"], 1)

        make = fn side ->
          Enum.map(observations, fn {obs, n} ->
            id = "G" <> String.pad_leading(Integer.to_string(n), 2, "0")
            %{satellite_id: id, ambiguity_id: id, code_m: obs[side <> "_code"], phase_m: obs[side <> "_phase"]}
          end)
        end

        positions =
          row["positions"]
          |> Enum.with_index(1)
          |> Map.new(fn {position, n} ->
            {"G" <> String.pad_leading(Integer.to_string(n), 2, "0"), List.to_tuple(position)}
          end)

        previous = if index == 0, do: row["rover"], else: Enum.at(case_data["epochs"], index - 1)["rover"]
        velocity = Enum.zip_with(row["rover"], previous, &((&1 - &2) / 30.0)) |> List.to_tuple()

        %{
          base: make.("base"),
          rover: make.("rover"),
          satellite_positions_m: positions,
          velocity_mps: velocity,
          prediction_time_s: index * 30.0
        }
      end)

    baseline = Enum.zip_with(hd(case_data["epochs"])["rover"], fixture["base_m"], &(&1 - &2)) |> List.to_tuple()
    ids = for n <- 2..6, do: "G0#{n}"
    wavelengths = Map.get(case_data, "wavelengths_m", Map.new(ids, &{&1, case_data["wavelength_m"]}))

    config =
      arc_config()
      |> Map.merge(%{
        base_m: base,
        reference: {:per_system, %{"G" => "G01"}},
        initial_baseline_m: baseline,
        ambiguity_prior_sigma_m: 1000.0,
        wavelengths_m: wavelengths,
        offsets_m: Map.new(ids, &{&1, case_data["offset_m"]}),
        model: %{
          code_sigma_m: 1.0,
          phase_sigma_m: 0.01,
          stochastic_model: :simple,
          elevation_weighting?: false,
          sagnac?: false
        },
        preprocessing: %{elevation_mask_deg: fixture["mask_deg"]}
      })

    {epochs, put_in(config, [:update_opts, :dynamics_model], :velocity_propagated)}
  end

  defp dual_frequency_epochs do
    positions =
      @sat_positions
      |> hd()
      |> Map.take(["G01", "G02", "G03", "G04"])

    for idx <- 0..2 do
      rows = [
        dual_frequency_pair("G01", 2.0, 5.0),
        dual_frequency_pair("G02", 1.0, 7.0),
        dual_frequency_pair("G03", -2.0, 0.0),
        dual_frequency_pair("G04", 4.0, 8.0)
      ]

      %{
        epoch: idx,
        base_observations: Enum.map(rows, fn {base, _rover} -> base end),
        rover_observations: Enum.map(rows, fn {_base, rover} -> rover end),
        satellite_positions_m: positions
      }
    end
  end

  defp dual_frequency_pair(sat, base_wide_lane, rover_wide_lane) do
    base_code = 20_000_000.0 + base_wide_lane * 10.0
    rover_code = base_code + 25.0 + rover_wide_lane

    {
      dual_frequency_observation(sat, base_code, base_code + 2.0, base_wide_lane),
      dual_frequency_observation(sat, rover_code, rover_code + 2.5, rover_wide_lane)
    }
  end

  defp dual_frequency_observation(sat, p1_m, p2_m, wide_lane_phase_cycles) do
    %{
      satellite_id: sat,
      ambiguity_id: sat,
      p1_m: p1_m,
      p2_m: p2_m,
      phi1_cyc: wide_lane_phase_cycles,
      phi2_cyc: 0.0,
      f1_hz: @f_l1,
      f2_hz: @f_l2
    }
  end

  defp wide_lane_config do
    %{
      base_m: @base,
      reference: :auto,
      min_epochs: 2,
      tolerance_cycles: 0.5,
      skip_short_fragments: false,
      cycle_slip: nil
    }
  end

  defp typed_wide_lane_config do
    %WideLaneArcConfig{
      base_m: @base,
      reference: :auto,
      options: %WideLaneOptions{
        min_epochs: 2,
        tolerance_cycles: 0.5,
        skip_short_fragments: false
      },
      cycle_slip: nil
    }
  end

  defp rinex_oracle_opts do
    [
      max_epochs: 120,
      model: %{
        code_sigma_m: 2.0,
        phase_sigma_m: 0.01,
        stochastic_model: :simple,
        elevation_weighting?: true,
        sagnac?: true
      },
      preprocessing: %{cycle_slip: :split_arc},
      float_options: %{max_iterations: 10},
      fixed_options: %{ratio_threshold: 3.0},
      residual_options: %{threshold_sigma: nil, max_exclusions: 0}
    ]
  end

  defp first_epochs(path, count) do
    [header | epochs] = path |> File.read!() |> String.split("\n> ")
    {:ok, obs} = RinexObservations.parse(Enum.join([header | Enum.take(epochs, count)], "\n> ") <> "\n")
    obs
  end

  defp arp_position(marker, obs) do
    {height_m, east_m, north_m} = RinexObservations.antenna_delta_hen(obs)
    up = unit3(marker)
    east = unit3({-elem(up, 1), elem(up, 0), 0.0})
    north = unit3(cross3(up, east))

    marker
    |> add3(scale3(up, height_m))
    |> add3(scale3(east, east_m))
    |> add3(scale3(north, north_m))
  end

  defp model do
    %{
      code_sigma_m: 0.3,
      phase_sigma_m: 0.003,
      stochastic_model: :simple,
      elevation_weighting?: false,
      sagnac?: true
    }
  end

  defp float_opts do
    %{
      position_tolerance_m: 1.0e-4,
      ambiguity_tolerance_m: 1.0e-4,
      max_iterations: 20
    }
  end

  defp fixed_opts do
    %{
      ratio_threshold: 3.0,
      partial_ambiguity_resolution?: false,
      partial_min_ambiguities: 4
    }
  end

  defp residual_opts do
    %{threshold_sigma: nil, max_exclusions: 0}
  end

  defp ecef_tuple(%{x_m: x, y_m: y, z_m: z}), do: {x, y, z}

  defp add3({ax, ay, az}, {bx, by, bz}), do: {ax + bx, ay + by, az + bz}
  defp sub3({ax, ay, az}, {bx, by, bz}), do: {ax - bx, ay - by, az - bz}
  defp scale3({x, y, z}, scale), do: {x * scale, y * scale, z * scale}
  defp norm({x, y, z}), do: :math.sqrt(x * x + y * y + z * z)

  defp unit3(vec) do
    scale3(vec, 1.0 / norm(vec))
  end

  defp cross3({ax, ay, az}, {bx, by, bz}) do
    {ay * bz - az * by, az * bx - ax * bz, ax * by - ay * bx}
  end
end

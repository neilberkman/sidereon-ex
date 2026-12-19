defmodule Sidereon.GnssPositioningExtensionsTest do
  use ExUnit.Case, async: true

  alias Sidereon.GeometryQuality
  alias Sidereon.GeometryQuality.Thresholds
  alias Sidereon.GNSS.Broadcast
  alias Sidereon.GNSS.EphemerisSource
  alias Sidereon.GNSS.Observables
  alias Sidereon.GNSS.Positioning.Solution
  alias Sidereon.GNSS.PreciseEphemeris
  alias Sidereon.GNSS.PreciseEphemeris.Interpolant
  alias Sidereon.GNSS.PreciseEphemeris.InterpolantArtifact
  alias Sidereon.GNSS.PrecisePositioning
  alias Sidereon.GNSS.PrecisePositioning.FixedSolution
  alias Sidereon.GNSS.QC
  alias Sidereon.GNSS.RINEX.Observations
  alias Sidereon.GNSS.RTK

  alias Sidereon.GNSS.RTK.{
    ArcConfig,
    ArcSolution,
    FixedOptions,
    FloatOptions,
    ResidualValidationOptions,
    StaticArcConfig,
    StaticArcSolution
  }

  alias Sidereon.GNSS.SBAS
  alias Sidereon.GNSS.SP3
  alias Sidereon.GNSS.SPP
  alias Sidereon.GNSS.SPP.{EpochInputs, EpochSolution, RinexSppSource}
  alias Sidereon.GNSS.SSR

  @obs_path Path.join(__DIR__, "fixtures/obs/ESBC00DNK_R_20201770000_01D_30S_MO_trim.rnx")
  @nav_path Path.join(__DIR__, "fixtures/nav/ESBC00DNK_R_20201770000_01D_MN.rnx")
  @sp3_cod Path.join(__DIR__, "fixtures/sp3/COD0MGXFIN_20201770000_01D_05M_ORB.SP3")
  @sp3_grg Path.join(__DIR__, "fixtures/sp3/GRG0MGXFIN_20201760000_01D_15M_ORB.SP3")
  @sbas_log Path.join(__DIR__, "fixtures/sbas/g02.rtklib")

  @c 299_792_458.0
  @f_l1 1_575_420_000.0
  @f_l2 1_227_600_000.0
  @l1_wavelength_m @c / @f_l1

  describe "FDE solution validation limits" do
    test "forwards min/max plausible radius and converged residual RMS limits on broadcast and SP3 FDE" do
      obs = Observations.load!(@obs_path)
      nav = Broadcast.load!(@nav_path)
      assert {:ok, [first | _]} = SPP.spp_inputs_from_rinex_obs(nav, obs, codes: %{"G" => ["C1C"]})
      epoch = ~N[2020-06-25 00:00:00]
      base_opts = [initial_guess: first.initial_guess, ionosphere: false, troposphere: false]

      assert {:ok, baseline} = QC.fde(nav, first.observations, epoch, base_opts)
      %{x_m: x, y_m: y, z_m: z} = baseline.solution.position
      radius_m = :math.sqrt(x * x + y * y + z * z)

      for fun <- [&QC.fde/4, &QC.robust_fde/4] do
        assert {:error, {:implausible_position, reported_r}} =
                 fun.(nav, first.observations, epoch, base_opts ++ [min_plausible_radius_m: radius_m + 50_000.0])

        assert abs(reported_r - radius_m) < 50_000.0

        assert {:error, {:implausible_position, _}} =
                 fun.(nav, first.observations, epoch, base_opts ++ [max_plausible_radius_m: radius_m - 5_000.0])

        assert {:error, {:invalid_options, "plausible_radius_m"}} =
                 fun.(
                   nav,
                   first.observations,
                   epoch,
                   base_opts ++ [min_plausible_radius_m: 7_000_000.0, max_plausible_radius_m: 6_500_000.0]
                 )

        assert {:error, {:no_convergence, rms}} =
                 fun.(nav, first.observations, epoch, base_opts ++ [max_converged_residual_rms_m: 1.0e-9])

        assert rms > 1.0e-9

        assert {:error, {:invalid_options, "min_plausible_radius_m"}} =
                 fun.(nav, first.observations, epoch, base_opts ++ [min_plausible_radius_m: -1.0])

        assert {:error, {:invalid_option, :min_plausible_radius_m}} =
                 fun.(nav, first.observations, epoch, base_opts ++ [min_plausible_radius_m: :bad])

        assert {:error, {:invalid_option, :max_plausible_radius_m}} =
                 fun.(nav, first.observations, epoch, base_opts ++ [max_plausible_radius_m: :bad])

        assert {:error, {:invalid_option, :max_converged_residual_rms_m}} =
                 fun.(nav, first.observations, epoch, base_opts ++ [max_converged_residual_rms_m: :bad])
      end
    end
  end

  describe "geometry quality classifier and thresholds" do
    test "defaults, classification rules, boundaries, non-finite inputs, and tier labels match core" do
      defaults = Thresholds.default()
      assert defaults == %Thresholds{cond_cutoff: 1.0e8, gdop_cutoff: 10.0}

      thresholds = Thresholds.new(100.0, 10.0)

      assert GeometryQuality.classify(4, 4, 0, 3.0, 2.0, false, thresholds) == %GeometryQuality{
               tier: :zero_redundancy,
               redundancy: 0,
               rank: 4,
               condition_number: 3.0,
               gdop: 2.0,
               raim_checkable: false,
               covariance_validated: false
             }

      with_prior = GeometryQuality.classify(4, 4, 0, 3.0, 2.0, true, thresholds)
      assert with_prior.tier == :zero_redundancy
      assert with_prior.raim_checkable == false
      assert with_prior.covariance_validated == true

      rank_def = GeometryQuality.classify(3, 4, 2, 2.0e12, 30.0, true, thresholds)
      assert rank_def.tier == :rank_deficient
      assert rank_def.raim_checkable == false
      assert rank_def.covariance_validated == false

      assert GeometryQuality.classify(4, 4, 1, 100.0, 2.0, false, thresholds).tier == :nominal
      assert GeometryQuality.classify(4, 4, 1, 100.0 + 1.0e-9, 2.0, false, thresholds).tier == :weak
      assert GeometryQuality.classify(4, 4, 1, 3.0, 10.0, false, thresholds).tier == :nominal
      assert GeometryQuality.classify(4, 4, 1, 3.0, 10.0 + 1.0e-12, false, thresholds).tier == :weak
      assert GeometryQuality.classify(4, 4, 1, :infinity, 2.0, false, thresholds).tier == :weak
      assert GeometryQuality.classify(4, 4, 1, 3.0, :nan, false, thresholds).tier == :weak
      assert GeometryQuality.classify(4, 4, 2, 20.0, 4.0, false).tier == :nominal

      assert GeometryQuality.observability_tier_label(:rank_deficient) == "rank_deficient"
      assert GeometryQuality.observability_tier_label(:zero_redundancy) == "zero_redundancy"
      assert GeometryQuality.observability_tier_label(:weak) == "weak"
      assert GeometryQuality.observability_tier_label(:nominal) == "nominal"
    end

    test "raises ArgumentError when redundancy exceeds 32-bit signed integer bounds" do
      assert_raise ArgumentError, fn ->
        GeometryQuality.classify(4, 4, 3_000_000_000, 10.0, 2.0, false)
      end

      assert_raise ArgumentError, fn ->
        GeometryQuality.classify(4, 4, -3_000_000_000, 10.0, 2.0, false)
      end

      assert %GeometryQuality{tier: :nominal, redundancy: 2_147_483_647} =
               GeometryQuality.classify(4, 4, 2_147_483_647, 10.0, 2.0, false)

      assert %GeometryQuality{
               tier: :nominal,
               redundancy: -2_147_483_648,
               raim_checkable: false,
               covariance_validated: false
             } = GeometryQuality.classify(4, 4, -2_147_483_648, 10.0, 2.0, false)
    end
  end

  describe "RINEX OBS SPP assembly and solve over SP3 and RinexSppSource" do
    test "assembles and solves RINEX OBS with SP3, RinexSppSource.new, and RinexSppSource.with_broadcast_context" do
      obs = Observations.load!(@obs_path)
      nav = Broadcast.load!(@nav_path)
      sp3 = SP3.load!(@sp3_cod)
      {:ok, interp} = Interpolant.from_sp3(sp3)

      sp3_only_source = RinexSppSource.new(sp3)
      sp3_with_nav = RinexSppSource.with_broadcast_context(sp3, nav)
      interp_with_nav = RinexSppSource.with_broadcast_context(interp, nav)

      assert SPP.rinex_spp_receive_time_scale(sp3) == "GPST"
      assert SPP.rinex_spp_receive_time_scale(sp3_only_source) == "GPST"
      assert SPP.rinex_spp_receive_time_scale(sp3_with_nav) == "GPST"
      assert SPP.rinex_spp_receive_time_scale(interp_with_nav) == "GPST"

      opts = [codes: %{"G" => ["C1C"]}, ionosphere: false, troposphere: true]

      for source <- [sp3, sp3_only_source, sp3_with_nav, interp_with_nav] do
        assert {:ok, [%EpochInputs{} | _] = inputs} = SPP.spp_inputs_from_rinex_obs(source, obs, opts)
        assert {:ok, swapped} = SPP.spp_inputs_from_rinex_obs(obs, source, opts)
        assert inputs == swapped

        assert {:ok, [%EpochSolution{solved?: true, solution: {:ok, %Solution{} = sol}} | _]} =
                 SPP.solve_spp_from_rinex_obs(source, obs, opts)

        assert sol.used_sats != []
        assert is_float(sol.position.x_m)
      end

      # With ionosphere enabled, RinexSppSource.with_broadcast_context carries the
      # broadcast ionosphere/clock context and solves cleanly.
      assert {:ok, [%EpochSolution{solved?: true, solution: {:ok, %Solution{} = ctx_sol}} | _]} =
               SPP.solve_spp_from_rinex_obs(sp3_with_nav, obs, codes: %{"G" => ["C1C"]})

      assert ctx_sol.used_sats != []
    end

    test "rejects duplicate Observations arguments without looping and supports swapped solve arguments" do
      obs = Observations.load!(@obs_path)
      sp3 = SP3.load!(@sp3_cod)
      opts = [codes: %{"G" => ["C1C"]}, ionosphere: false, troposphere: true]

      assert {:ok, canonical} = SPP.solve_spp_from_rinex_obs(sp3, obs, opts)
      assert {:ok, swapped} = SPP.solve_spp_from_rinex_obs(obs, sp3, opts)
      assert canonical == swapped

      for call <- [
            fn -> SPP.spp_inputs_from_rinex_obs(obs, obs) end,
            fn -> SPP.spp_inputs_from_rinex_obs(obs, obs, opts) end,
            fn -> SPP.solve_spp_from_rinex_obs(obs, obs) end,
            fn -> SPP.solve_spp_from_rinex_obs(obs, obs, opts) end
          ] do
        task = Task.async(call)

        result =
          case Task.yield(task, 1_000) || Task.shutdown(task, :brutal_kill) do
            {:ok, value} -> value
            other -> other
          end

        assert result == {:error, :invalid_source}
      end

      for fun <- [&SPP.spp_inputs_from_rinex_obs/2, &SPP.solve_spp_from_rinex_obs/2] do
        assert {:error, :invalid_source} = fun.(obs, :bad)
        assert {:error, :invalid_source} = fun.(:bad, obs)
      end
    end
  end

  describe "misconfigured SSR and SBAS corrected sources" do
    setup do
      nav = Broadcast.load!(@nav_path)
      sbas = SBAS.store_from_rtklib!(File.read!(@sbas_log), allow_partial: true)
      %{nav: nav, ssr: SSR.new(), sbas: sbas}
    end

    test "rinex_spp_receive_time_scale raises ArgumentError", %{nav: nav, ssr: ssr, sbas: sbas} do
      valid = RinexSppSource.new(SSR.CorrectedEphemeris.new(nav, ssr, fallback_to_broadcast: true))
      assert SPP.rinex_spp_receive_time_scale(valid) == "GPST"

      for {source, message} <- [
            {SSR.CorrectedEphemeris.new(nav, ssr, satellite_attitude: :bad), ~r/invalid_ssr_satellite_configuration/},
            {SSR.CorrectedEphemeris.new(nav, ssr, correction_size_policy: :bad), ~r/correction size policy/},
            {SBAS.CorrectedEphemeris.new(nav, sbas, "BAD"), ~r/GNSS system letter/},
            {SBAS.CorrectedEphemeris.new(nav, sbas, "S120", mode: "bad"), ~r/SBAS solve mode/},
            {SBAS.CorrectedEphemeris.new(nav, sbas, "S120", mode: :bad), ~r/invalid_sbas_mode/},
            {%SSR.CorrectedEphemeris{broadcast: :bad, store: ssr}, ~r/expected a Broadcast, SP3, or RinexSppSource/}
          ] do
        assert_raise ArgumentError, message, fn ->
          SPP.rinex_spp_receive_time_scale(RinexSppSource.new(source))
        end
      end
    end

    test "result-returning calls return an error tuple", %{nav: nav, ssr: ssr, sbas: sbas} do
      obs = Observations.load!(@obs_path)
      t = 646_315_200.0

      assert {:error, :invalid_sbas_mode} =
               SBAS.try_position_optional_clock_selected_at_j2000_s(nav, sbas, "S120", "G02", t, t, mode: :bad)

      for {source, reason} <- [
            {SBAS.CorrectedEphemeris.new(nav, sbas, "S120", mode: :bad), :invalid_sbas_mode},
            {SBAS.CorrectedEphemeris.new(nav, sbas, "S120", mode: 1), :invalid_sbas_mode},
            {%SBAS.CorrectedEphemeris{broadcast: :bad, store: sbas, geo_id: "S120"}, :invalid_source},
            {%SBAS.CorrectedEphemeris{broadcast: nav, store: sbas, geo_id: 120}, :invalid_source},
            {%SSR.CorrectedEphemeris{broadcast: :bad, store: ssr}, :invalid_source},
            {%SSR.CorrectedEphemeris{broadcast: nav, store: ssr, opts: :bad}, :invalid_source}
          ] do
        assert {:error, ^reason} =
                 EphemerisSource.try_position_optional_clock_selected_at_j2000_s(source, "G02", t, t)

        assert {:error, ^reason} = PrecisePositioning.solve_ppp_auto_init_float(source, [], [])
        assert {:error, ^reason} = SPP.spp_inputs_from_rinex_obs(RinexSppSource.new(source), obs)
      end
    end
  end

  describe "PPP auto-init float and fixed across observable ephemeris sources" do
    setup do
      sp3 = SP3.load!(@sp3_grg)
      truth = {3_512_900.0, 780_500.0, 5_248_700.0}
      epochs = [~N[2020-06-24 12:00:00], ~N[2020-06-24 12:15:00], ~N[2020-06-24 12:30:00]]
      clocks = [12.5, -8.25, 4.0]

      sats =
        sp3
        |> SP3.satellite_ids()
        |> Enum.filter(&String.starts_with?(&1, "G"))
        |> Enum.filter(fn sat ->
          Enum.all?(epochs, fn epoch ->
            match?({:ok, %{elevation_deg: el}} when el > 10.0, Observables.predict(sp3, sat, truth, epoch))
          end)
        end)
        |> Enum.take(7)

      fixed_cycles =
        sats
        |> Enum.with_index(1)
        |> Map.new(fn {sat, idx} -> {sat, 40 + idx * 7} end)

      epoch_obs =
        Enum.zip(epochs, clocks)
        |> Enum.map(fn {epoch, clock_m} ->
          obs =
            for sat <- sats do
              {:ok, pred} = Observables.predict(sp3, sat, truth, epoch)
              range = pred.geometric_range_m + clock_m - @c * pred.sat_clock_s
              %{satellite_id: sat, code_m: range, phase_m: range + fixed_cycles[sat] * @l1_wavelength_m}
            end

          {epoch, obs}
        end)

      {:ok, sp3: sp3, truth: truth, epoch_obs: epoch_obs, fixed_cycles: fixed_cycles}
    end

    test "matches SP3 bit-for-bit across Interpolant, InterpolantArtifact, and PreciseEphemeris", ctx do
      {:ok, interp} = Interpolant.from_sp3(ctx.sp3)
      {:ok, bytes} = InterpolantArtifact.artifact_bytes(ctx.sp3)
      {:ok, artifact} = InterpolantArtifact.open(bytes)
      {:ok, samples} = PreciseEphemeris.from_samples(SP3.precise_ephemeris_samples(ctx.sp3))

      float_opts = [spp_initial_guess: {3_513_400.0, 780_100.0, 5_249_000.0, 0.0}]
      fixed_opts = float_opts ++ [ambiguity_wavelength_m: @l1_wavelength_m]

      {:ok, sp3_float} = PrecisePositioning.solve_ppp_auto_init_float(ctx.sp3, ctx.epoch_obs, float_opts)
      {:ok, sp3_fixed} = PrecisePositioning.solve_ppp_auto_init_fixed(ctx.sp3, ctx.epoch_obs, fixed_opts)

      {:ok, sp3_float_canon} =
        PrecisePositioning.solve_ppp_auto_init_float_with_strategy(ctx.sp3, ctx.epoch_obs, :canonical, float_opts)

      {:ok, sp3_fixed_canon} =
        PrecisePositioning.solve_ppp_auto_init_fixed_with_strategy(ctx.sp3, ctx.epoch_obs, :canonical, fixed_opts)

      for source <- [interp, artifact, samples] do
        assert {:ok, f} = PrecisePositioning.solve_ppp_auto_init_float(source, ctx.epoch_obs, float_opts)
        assert :erlang.term_to_binary(f) == :erlang.term_to_binary(sp3_float)

        assert {:ok, fx} = PrecisePositioning.solve_ppp_auto_init_fixed(source, ctx.epoch_obs, fixed_opts)
        assert :erlang.term_to_binary(fx) == :erlang.term_to_binary(sp3_fixed)

        assert {:ok, fc} =
                 PrecisePositioning.solve_ppp_auto_init_float_with_strategy(
                   source,
                   ctx.epoch_obs,
                   :canonical,
                   float_opts
                 )

        assert :erlang.term_to_binary(fc) == :erlang.term_to_binary(sp3_float_canon)

        assert {:ok, fxc} =
                 PrecisePositioning.solve_ppp_auto_init_fixed_with_strategy(
                   source,
                   ctx.epoch_obs,
                   :canonical,
                   fixed_opts
                 )

        assert :erlang.term_to_binary(fxc) == :erlang.term_to_binary(sp3_fixed_canon)
      end
    end

    test "accepts Broadcast, SSR.CorrectedEphemeris, and SBAS.CorrectedEphemeris sources" do
      nav = Broadcast.load!(@nav_path)
      ssr_source = SSR.CorrectedEphemeris.new(nav, SSR.new(), fallback_to_broadcast: true)
      sbas_store = SBAS.store_from_rtklib!(File.read!(@sbas_log), allow_partial: true)
      sbas_source = SBAS.CorrectedEphemeris.new(nav, sbas_store, "S120", mode: :mixed)

      truth = {3_582_105.291, 532_589.7313, 5_232_754.8054}
      epochs = [~N[2020-06-25 00:00:00], ~N[2020-06-25 00:05:00], ~N[2020-06-25 00:10:00]]

      sats =
        1..32
        |> Enum.map(&("G" <> String.pad_leading(Integer.to_string(&1), 2, "0")))
        |> Enum.filter(fn sat ->
          Enum.all?(epochs, fn epoch ->
            match?({:ok, %{elevation_deg: el}} when el > 10.0, Observables.predict(nav, sat, truth, epoch))
          end)
        end)
        |> Enum.take(7)

      epoch_obs =
        Enum.with_index(epochs)
        |> Enum.map(fn {epoch, idx} ->
          clock_m = -10.0 + idx * 0.5

          obs =
            for sat <- sats,
                {:ok, pred} <- [Observables.predict(nav, sat, truth, epoch)] do
              range = pred.geometric_range_m + clock_m - @c * pred.sat_clock_s
              %{satellite_id: sat, code_m: range, phase_m: range + 25 * @l1_wavelength_m}
            end

          {epoch, obs}
        end)

      float_opts = [spp_initial_guess: {3_582_100.0, 532_580.0, 5_232_750.0, 0.0}]
      fixed_opts = float_opts ++ [ambiguity_wavelength_m: @l1_wavelength_m]

      {:ok, nav_float} = PrecisePositioning.solve_ppp_auto_init_float(nav, epoch_obs, float_opts)
      {:ok, ssr_float} = PrecisePositioning.solve_ppp_auto_init_float(ssr_source, epoch_obs, float_opts)
      assert :erlang.term_to_binary(ssr_float) == :erlang.term_to_binary(nav_float)

      {:ok, %FixedSolution{}} = PrecisePositioning.solve_ppp_auto_init_fixed(nav, epoch_obs, fixed_opts)

      {:ok, _sbas_float} =
        PrecisePositioning.solve_ppp_auto_init_float_with_strategy(sbas_source, epoch_obs, :reference, float_opts)
    end
  end

  describe "wide-lane fixed static RTK solve over caller-built arcs" do
    test "solves caller-built dual-frequency arcs with StaticArcConfig via solve_wide_lane_fixed_arc and solve_wide_lane_fixed_static_arc" do
      fixture = File.read!(Path.join(__DIR__, "fixtures/rtk/rtk_hold_transport.json")) |> Jason.decode!()
      case_data = hd(fixture["scenarios"])
      row = hd(case_data["epochs"])
      base_m = List.to_tuple(fixture["base_m"])

      observations =
        for system <- ["G", "E"], {obs, n} <- Enum.with_index(row["observations"], 1) do
          sat = system <> String.pad_leading(Integer.to_string(n), 2, "0")

          make = fn side ->
            %{
              satellite_id: sat,
              ambiguity_id: sat,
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
        for idx <- 0..1 do
          %{
            epoch: idx,
            base_observations: Enum.map(observations, &elem(&1, 0)),
            rover_observations: Enum.map(observations, &elem(&1, 1)),
            satellite_positions_m: positions
          }
        end

      reference = {:per_system, %{"G" => "G01", "E" => "E01"}}

      wide = %{
        base_m: base_m,
        reference: reference,
        options: %{min_epochs: 2, tolerance_cycles: 0.25, skip_short_fragments: false},
        cycle_slip: nil
      }

      ionosphere = %{
        base_m: base_m,
        reference: reference,
        initial_baseline_m: {0.0, 0.0, 0.0},
        apply_troposphere: false
      }

      static_config = %StaticArcConfig{
        arc: %ArcConfig{
          base_m: base_m,
          reference: reference,
          model: %{code_sigma_m: 0.3, phase_sigma_m: 0.003, sagnac: false, stochastic: :rtklib},
          initial_baseline_m: {0.0, 0.0, 0.0},
          preprocessing: %{}
        },
        float_options: %FloatOptions{
          position_tolerance_m: 1.0e-4,
          ambiguity_tolerance_m: 1.0e-4,
          max_iterations: 20
        },
        fixed_options: %FixedOptions{
          ratio_threshold: 3.0,
          partial_ambiguity_resolution?: false,
          partial_min_ambiguities: 4
        },
        residual_options: %ResidualValidationOptions{
          threshold_sigma: nil,
          max_exclusions: 0
        },
        float_only_systems: []
      }

      assert {:ok, via_struct} = RTK.solve_wide_lane_fixed_arc(epochs, wide, ionosphere, static_config)
      assert {:ok, via_tagged} = RTK.solve_wide_lane_fixed_arc(epochs, wide, ionosphere, {:static, static_config})
      assert {:ok, via_direct} = RTK.solve_wide_lane_fixed_static_arc(epochs, wide, ionosphere, static_config)

      assert :erlang.term_to_binary(via_struct) == :erlang.term_to_binary(via_tagged)
      assert :erlang.term_to_binary(via_struct) == :erlang.term_to_binary(via_direct)

      assert %StaticArcSolution{} = via_struct.solution
      assert via_struct.wide_lane.references == %{"G" => "G01", "E" => "E01"}
      assert via_struct.ionosphere_free.references == %{"G" => "G01", "E" => "E01"}
      assert via_struct.solution.references == %{"G" => "G01", "E" => "E01"}
      assert via_struct.metadata.integer_method == :wide_lane_narrow_lane_lambda

      sequential_config = %ArcConfig{
        base_m: base_m,
        reference: reference,
        model: %{code_sigma_m: 0.3, phase_sigma_m: 0.003, sagnac: false, stochastic: :rtklib},
        baseline_prior_sigma_m: 10.0,
        ambiguity_prior_sigma_m: 100.0,
        initial_baseline_m: {0.0, 0.0, 0.0},
        wavelengths_m: %{},
        offsets_m: %{},
        preprocessing: %{}
      }

      assert {:ok, via_seq_struct} = RTK.solve_wide_lane_fixed_arc(epochs, wide, ionosphere, sequential_config)

      assert {:ok, via_seq_tagged} =
               RTK.solve_wide_lane_fixed_arc(epochs, wide, ionosphere, {:sequential, sequential_config})

      assert :erlang.term_to_binary(via_seq_struct) == :erlang.term_to_binary(via_seq_tagged)
      assert %ArcSolution{} = via_seq_struct.solution
      assert via_seq_struct.metadata.integer_method == :wide_lane_narrow_lane_sequential

      assert_raise FunctionClauseError, fn ->
        RTK.solve_wide_lane_fixed_arc(epochs, wide, ionosphere, {:sequential, static_config})
      end

      assert_raise FunctionClauseError, fn ->
        RTK.solve_wide_lane_fixed_arc(epochs, wide, ionosphere, {:static, sequential_config})
      end

      assert_raise FunctionClauseError, fn ->
        RTK.solve_wide_lane_fixed_static_arc(epochs, wide, ionosphere, sequential_config)
      end
    end
  end
end

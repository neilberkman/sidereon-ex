defmodule Sidereon.Release45ApisTest do
  use ExUnit.Case, async: true

  alias Sidereon.GNSS.Attitude
  alias Sidereon.GNSS.Attitude.DybAxes
  alias Sidereon.GNSS.Attitude.GnssAttitude
  alias Sidereon.GNSS.Attitude.GnssAttitudeError
  alias Sidereon.GNSS.Attitude.GnssAttitudeEvaluation
  alias Sidereon.GNSS.Attitude.GnssAttitudeLaw, as: Law
  alias Sidereon.GNSS.Attitude.GnssAttitudeProvider
  alias Sidereon.GNSS.Attitude.OrbitAttitudeTrajectory, as: Trajectory
  alias Sidereon.GNSS.Attitude.OrekitGnssAttitudeProvider
  alias Sidereon.GNSS.Broadcast
  alias Sidereon.GNSS.PreciseEphemeris
  alias Sidereon.GNSS.PreciseEphemeris.Interpolant
  alias Sidereon.GNSS.PreciseEphemeris.InterpolantArtifact
  alias Sidereon.GNSS.RINEX.Observations
  alias Sidereon.GNSS.SBAS
  alias Sidereon.GNSS.SP3
  alias Sidereon.GNSS.SPP
  alias Sidereon.GNSS.SSR
  alias Sidereon.GNSS.Staleness
  alias Sidereon.GNSS.Time.ExactEpoch
  alias Sidereon.GNSS.Time.ExactEpochQuery
  alias Sidereon.OrbitDetermination
  alias Sidereon.OrbitDetermination.OrbitFitEstimator
  alias Sidereon.OrbitDetermination.OrbitFitOptions
  alias Sidereon.Propagator.Analytic.CircularElements
  alias Sidereon.Propagator.Analytic.EcksteinHechlerPropagator
  alias Sidereon.Propagator.Analytic.ZonalHarmonics
  alias Sidereon.Test.CoreGolden

  @nav Path.expand("fixtures/nav/ESBC00DNK_R_20201770000_01D_MN.rnx", __DIR__)
  @sp3_grg Path.expand("fixtures/sp3/GRG0MGXFIN_20201760000_01D_15M_ORB.SP3", __DIR__)
  @sp3_gbm Path.expand("fixtures/sp3/GBM0MGXRAP_20201770000_01D_05M_ORB_73epoch.sp3", __DIR__)
  @sbas_g02 Path.expand("fixtures/sbas/g02.rtklib", __DIR__)

  defp assert_bits(actual, expected_hex) do
    assert :erlang.term_to_binary(actual) == :erlang.term_to_binary(CoreGolden.f(expected_hex))
  end

  defp assert_attitude(%GnssAttitude{} = actual, expected) do
    assert Atom.to_string(actual.mode) == expected["mode"]
    assert_bits(actual.yaw_rad, expected["yaw_rad"])
    assert_bits(actual.nominal_yaw_rad, expected["nominal_yaw_rad"])
    assert_bits(actual.beta_rad, expected["beta_rad"])
    assert_bits(actual.orbit_angle_rad, expected["orbit_angle_rad"])
    assert_bits(Tuple.to_list(actual.body_x), expected["body_x"])
    assert_bits(Tuple.to_list(actual.body_y), expected["body_y"])
    assert_bits(Tuple.to_list(actual.body_z), expected["body_z"])
    assert_dyb(actual.dyb, expected["dyb"])
  end

  defp assert_evaluation(%GnssAttitudeEvaluation{} = actual, expected) do
    assert Atom.to_string(actual.mode) == expected["mode"]
    assert_bits(actual.yaw_rad, expected["yaw_rad"])

    if is_nil(expected["nominal_yaw_rad"]) do
      assert is_nil(actual.nominal_yaw_rad)
    else
      assert_bits(actual.nominal_yaw_rad, expected["nominal_yaw_rad"])
    end

    assert_bits(actual.beta_rad, expected["beta_rad"])

    if is_nil(expected["orbit_angle_rad"]) do
      assert is_nil(actual.orbit_angle_rad)
    else
      assert_bits(actual.orbit_angle_rad, expected["orbit_angle_rad"])
    end

    assert_bits(Tuple.to_list(actual.body_x), expected["body_x"])
    assert_bits(Tuple.to_list(actual.body_y), expected["body_y"])
    assert_bits(Tuple.to_list(actual.body_z), expected["body_z"])
    assert_dyb(actual.dyb, expected["dyb"])
  end

  defp assert_dyb(nil, nil), do: :ok

  defp assert_dyb(%DybAxes{} = actual, expected) do
    assert_bits(Tuple.to_list(actual.d), expected["d"])
    assert_bits(Tuple.to_list(actual.y), expected["y"])
    assert_bits(Tuple.to_list(actual.b), expected["b"])
  end

  describe "query_time_scale and rinex_spp_receive_time_scale" do
    test "match engine time scales across exposed ephemeris and RINEX SPP sources" do
      expected = CoreGolden.load("positioning_models.json")["query_time_scales"]
      nav = Broadcast.load!(@nav)
      raw_sp3 = File.read!(@sp3_grg)
      sp3_gpst = SP3.load!(@sp3_grg)
      {:ok, sp3_utc} = SP3.parse(String.replace(raw_sp3, "cc GPS", "cc UTC"))
      {:ok, sp3_glo} = SP3.parse(String.replace(raw_sp3, "cc GPS", "cc GLO"))
      {:ok, interp_utc} = Interpolant.from_sp3(sp3_utc)
      {:ok, mmap_bytes} = InterpolantArtifact.artifact_bytes(sp3_utc)
      {:ok, mmap_utc} = InterpolantArtifact.open(mmap_bytes)
      {:ok, samples_utc} = PreciseEphemeris.from_samples(SP3.precise_ephemeris_samples(sp3_utc))
      ssr_store = SSR.new()
      sbas_store = SBAS.new()
      {:ok, selection} = Staleness.select_sp3([sp3_utc], ~N[2020-06-24 00:00:00])

      assert SP3.query_time_scale(sp3_gpst) == expected["sp3_gpst"]
      assert SP3.query_time_scale(sp3_utc) == expected["sp3_utc"]
      assert SP3.query_time_scale(sp3_glo) == expected["sp3_glo"]
      assert Broadcast.query_time_scale(nav) == expected["broadcast"]
      assert Interpolant.query_time_scale(sp3_gpst) == expected["sp3_gpst"]
      assert Interpolant.query_time_scale(nav) == expected["broadcast"]
      assert Interpolant.query_time_scale(samples_utc) == expected["sp3_utc"]
      assert Interpolant.query_time_scale(interp_utc) == expected["interpolant_utc"]
      assert Interpolant.query_time_scale(mmap_utc) == expected["mmap_utc"]
      assert SSR.query_time_scale(nav, ssr_store) == expected["ssr"]
      assert SBAS.query_time_scale(nav, sbas_store, "S120") == expected["sbas"]
      assert Staleness.Sp3Selection.query_time_scale(selection) == expected["sp3_utc"]

      assert SPP.rinex_spp_receive_time_scale(nav) == expected["rinex_receive_broadcast"]
      assert SPP.rinex_spp_receive_time_scale(sp3_gpst) == expected["rinex_receive_sp3_gpst"]
      assert SPP.rinex_spp_receive_time_scale(sp3_utc) == expected["rinex_receive_sp3_utc"]
      assert SPP.rinex_spp_receive_time_scale(sp3_glo) == expected["rinex_receive_sp3_glo"]
    end
  end

  describe "RinexSppError::UndefinedReceiveTime" do
    test "reports epoch index and both scales from RINEX assembly and solve" do
      expected = CoreGolden.load("positioning_models.json")["undefined_receive_time"]
      nav = Broadcast.load!(@nav)
      {:ok, obs} = Observations.parse(expected["rinex"])

      expected_error =
        {:error,
         {:undefined_receive_time, expected["epoch_index"], expected["observation_scale"], expected["target_scale"]}}

      assert SPP.spp_inputs_from_rinex_obs(nav, obs) == expected_error
      assert SPP.solve_spp_from_rinex_obs(nav, obs) == expected_error
    end
  end

  describe "split-epoch velocity queries" do
    test "match engine velocities bit-for-bit across SP3, interpolants, broadcast, SSR and SBAS" do
      expected = CoreGolden.load("positioning_models.json")["split_epoch_velocities"]
      sp3 = SP3.load!(@sp3_grg)
      {:ok, samples} = PreciseEphemeris.from_samples(SP3.precise_ephemeris_samples(sp3))
      {:ok, interp} = Interpolant.from_sp3(sp3)
      {:ok, mmap_bytes} = InterpolantArtifact.artifact_bytes(sp3)
      {:ok, mmap} = InterpolantArtifact.open(mmap_bytes)

      {:ok, sp3_base} = ExactEpoch.from_civil(2020, 6, 24, 12, 0, 0.0)
      sp3_offset = CoreGolden.f(expected["sp3_offset_s"])
      {:ok, sp3_epoch} = ExactEpochQuery.checked_sub_binary_seconds(ExactEpoch.query(sp3_base), sp3_offset)
      sp3_selection = CoreGolden.f(expected["sp3_selection_j2000_s"])
      sp3_sat = expected["sp3_sat"]

      assert {:ok, v_sp3} = SP3.velocity_selected_at_epoch_query(sp3, sp3_sat, sp3_epoch, sp3_selection)
      assert_bits(Tuple.to_list(v_sp3), expected["sp3"])

      assert {:ok, v_samples} =
               Interpolant.velocity_selected_at_epoch_query(samples, sp3_sat, sp3_epoch, sp3_selection)

      assert_bits(Tuple.to_list(v_samples), expected["samples"])

      assert {:ok, v_interp} =
               Interpolant.velocity_selected_at_epoch_query(interp, sp3_sat, sp3_epoch, sp3_selection)

      assert_bits(Tuple.to_list(v_interp), expected["interpolant"])

      assert {:ok, v_mmap} =
               Interpolant.velocity_selected_at_epoch_query(mmap, sp3_sat, sp3_epoch, sp3_selection)

      assert_bits(Tuple.to_list(v_mmap), expected["mmap"])

      nav = Broadcast.load!(@nav)
      {:ok, sbas_store} = SBAS.store_from_rtklib(File.read!(@sbas_g02), allow_partial: true)

      nav_sat = expected["nav_sat"]
      nav_selection = CoreGolden.f(expected["nav_selection_j2000_s"])
      nav_offset = CoreGolden.f(expected["nav_offset_s"])
      {:ok, nav_selection_query} = ExactEpochQuery.from_binary_j2000_seconds(nav_selection)
      {:ok, nav_epoch} = ExactEpochQuery.checked_sub_binary_seconds(nav_selection_query, nav_offset)

      assert {:ok, v_nav} = Broadcast.velocity_selected_at_epoch_query(nav, nav_sat, nav_epoch, nav_selection)
      assert_bits(Tuple.to_list(v_nav), expected["broadcast"])

      assert {:ok, v_rec_none} =
               Broadcast.record_velocity_at_epoch_query(nav, nav_sat, nav_epoch, nav_selection_query)

      assert_bits(Tuple.to_list(v_rec_none), expected["broadcast_record_no_iode"])

      assert {:ok, v_rec_74} =
               Broadcast.record_velocity_at_epoch_query(nav, nav_sat, nav_epoch, nav_selection_query, iode: 74)

      assert_bits(Tuple.to_list(v_rec_74), expected["broadcast_record_iode_74"])

      assert {:error, {:invalid_option, :iode}} =
               Broadcast.record_velocity_at_epoch_query(nav, nav_sat, nav_epoch, nav_selection_query, iode: 256)

      assert {:ok, v_sbas} =
               SBAS.velocity_selected_at_epoch_query(nav, sbas_store, "S120", nav_sat, nav_epoch, nav_selection,
                 mode: :sbas_only
               )

      assert_bits(Tuple.to_list(v_sbas), expected["sbas"])

      ssr_store = SSR.new()

      assert {:ok, v_ssr} =
               SSR.velocity_selected_at_epoch_query(nav, ssr_store, nav_sat, nav_epoch, nav_selection,
                 fallback_to_broadcast: true
               )

      assert_bits(Tuple.to_list(v_ssr), expected["ssr"])
    end
  end

  describe "GNSS attitude batch and provider APIs" do
    test "match engine batch evaluations bit-for-bit across geometric and Orekit paths" do
      expected = CoreGolden.load("orbit_attitude.json")["batch"]
      gravity = ZonalHarmonics.earth()

      {:ok, orbit} =
        EcksteinHechlerPropagator.from_mean_elements_with_terms(
          0.0,
          %CircularElements{
            a_km: 26_560.0,
            ex: 0.0,
            ey: 0.0,
            i_rad: 0.409,
            raan_rad: 0.0,
            mean_latitude_argument_rad: 0.0
          },
          gravity,
          :orekit
        )

      trajectory = Trajectory.from_eckstein_hechler(orbit)
      law = Law.gps_iir(Attitude.gps_iir_default_yaw_rate_rad_s())
      epochs = CoreGolden.f(expected["epochs"])

      assert {:ok, batch} = Attitude.gnss_attitude_batch(law, trajectory, epochs)
      assert length(batch) == length(epochs)
      Enum.zip(batch, expected["gps_iir_batch"]) |> Enum.each(fn {a, e} -> assert_attitude(a, e) end)

      assert {:ok, geom_evals} = Attitude.gnss_attitude_batch_with_turn_timing(law, trajectory, epochs, :geometric)

      Enum.zip(geom_evals, expected["gps_iir_geometric"])
      |> Enum.each(fn {a, e} -> assert_evaluation(a, e) end)

      assert {:ok, orekit_single} =
               Attitude.gnss_attitude_batch_with_turn_timing(law, trajectory, epochs, :orekit_single_epoch)

      Enum.zip(orekit_single, expected["gps_iir_orekit_single"])
      |> Enum.each(fn {a, e} -> assert_evaluation(a, e) end)

      assert {:error, %GnssAttitudeError{kind: :invalid_parameter}} =
               Attitude.gnss_attitude_batch_with_turn_timing(law, trajectory, epochs, :other)

      provider = GnssAttitudeProvider.new(law)
      assert {:ok, ^law} = GnssAttitudeProvider.law(provider)
      assert {:ok, provider_batch} = GnssAttitudeProvider.attitude_batch(provider, trajectory, epochs)
      assert provider_batch === batch
      assert :ok = GnssAttitudeProvider.clear_cache(provider)
      assert {:ok, provider_eval_batch} = GnssAttitudeProvider.evaluation_batch(provider, trajectory, epochs)
      assert provider_eval_batch === geom_evals
      assert {:ok, single} = GnssAttitudeProvider.attitude(provider, trajectory, hd(epochs))
      assert single === hd(batch)
      assert {:ok, single_eval} = GnssAttitudeProvider.evaluation(provider, trajectory, hd(epochs))
      assert single_eval === hd(geom_evals)

      orekit_provider = OrekitGnssAttitudeProvider.new(law)
      assert {:ok, orekit_batch} = OrekitGnssAttitudeProvider.attitude_batch(orekit_provider, trajectory, epochs)

      Enum.zip(orekit_batch, expected["gps_iir_orekit_provider"])
      |> Enum.each(fn {a, e} -> assert_evaluation(a, e) end)

      assert {:ok, []} = Attitude.gnss_attitude_batch(law, trajectory, [])
    end
  end

  describe "OrbitFitEstimator and OrbitFitOptions::trust_region" do
    test "match engine state-only orbit fits across estimators and linear solvers" do
      expected = CoreGolden.load("orbit_assessment.json")["state_orbit_fit_estimators"]
      sp3 = SP3.load!(@sp3_gbm)

      assert OrbitFitEstimator.default() == :auto
      assert OrbitFitEstimator.auto() == :auto
      assert OrbitFitEstimator.normalized_qr() == :normalized_qr
      assert OrbitFitEstimator.trust_region() == :trust_region

      cases = [
        {"auto", [forces: [:twobody], estimator: :auto]},
        {"normalized_qr", [forces: [:twobody], estimator: :normalized_qr]},
        {"trust_region_owned_gaussian_first_tie",
         %{OrbitFitOptions.trust_region(:owned_gaussian_first_tie) | forces: [:twobody], integrator: :dp54}},
        {"trust_region_nalgebra_lu",
         %{OrbitFitOptions.trust_region(:nalgebra_lu) | forces: [:twobody], integrator: :dp54}}
      ]

      for {key, opts} <- cases do
        assert {:ok, report} = OrbitDetermination.fit_sp3_ecef_precise_orbit(sp3, "G01", opts)
        assert [sol] = report.fits
        exp = expected[key]
        [exp_epoch, exp_pos, exp_vel] = exp["initial_state"]
        assert_bits(sol.initial_state.epoch_tdb_seconds, exp_epoch)
        assert_bits(Tuple.to_list(sol.initial_state.position_km), exp_pos)
        assert_bits(Tuple.to_list(sol.initial_state.velocity_km_s), exp_vel)
        assert_bits(sol.seed_rms_3d_m, exp["seed_rms_3d_m"])
        assert_bits(sol.fit_rms_3d_m, exp["fit_rms_3d_m"])
        assert sol.iterations == exp["iterations"]
        assert Atom.to_string(sol.covariance.kind) == exp["covariance_kind"]
      end

      assert {:ok, kw_tr} =
               OrbitDetermination.fit_sp3_ecef_precise_orbit(sp3, "G01",
                 forces: [:twobody],
                 estimator: :trust_region,
                 linear_solve: :owned_gaussian_first_tie
               )

      assert {:ok, struct_tr} =
               OrbitDetermination.fit_sp3_ecef_precise_orbit(
                 sp3,
                 "G01",
                 %{OrbitFitOptions.trust_region() | forces: [:twobody]}
               )

      assert kw_tr === struct_tr

      assert {:error, :invalid_option} =
               OrbitDetermination.fit_sp3_ecef_precise_orbit(sp3, "G01", estimator: :unknown)

      assert {:error, :invalid_option} =
               OrbitDetermination.fit_sp3_ecef_precise_orbit(sp3, "G01", linear_solve: :unknown)
    end
  end
end

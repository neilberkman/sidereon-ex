defmodule Sidereon.GNSSFusionTest do
  use ExUnit.Case

  alias Sidereon.GNSS.Fusion
  alias Sidereon.GNSS.Fusion.FusionRtsHistory
  alias Sidereon.GNSS.Fusion.FusionRtsHistoryBuilder
  alias Sidereon.GNSS.Fusion.GnssFixMeasurement
  alias Sidereon.GNSS.Fusion.SmoothedFusionTrajectory
  alias Sidereon.GNSS.Fusion.TightGnssEpoch
  alias Sidereon.GNSS.Fusion.TightGnssObservation
  alias Sidereon.GNSS.Fusion.TightRangeRateObservation
  alias Sidereon.GNSS.Fusion.TimeSyncHistoryConfig
  alias Sidereon.GNSS.SP3
  alias Sidereon.Test.CoreGolden

  @wgs84_a_m 6_378_137.0
  @omega_e_dot_rad_s 7.292_115_146_7e-5
  @sp3_path "test/fixtures/sp3/GBM0MGXRAP_20201770000_01D_05M_ORB_73epoch.sp3"

  describe "GNSS/INS fusion parity" do
    test "public inertial gravity and attitude helpers expose core results" do
      assert {:ok, gravity} = Fusion.normal_gravity_mps2(0.0, 0.0)
      assert_in_delta gravity, 9.780_325_335_9, 1.0e-12

      assert {:error, {:invalid_input, "lat_rad", "must be in [-pi/2, pi/2]"}} =
               Fusion.normal_gravity_mps2(:math.pi(), 0.0)

      assert {:ok, gravity_ecef} = Fusion.gravity_ecef_mps2({@wgs84_a_m, 0.0, 0.0})
      assert_in_delta elem(gravity_ecef, 0), -gravity, 1.0e-12
      assert {:ok, 1.0} = Fusion.gauss_markov_bias_decay(0.25, :infinity)
      assert {:ok, 0.5} = Fusion.gauss_markov_bias_variance_increment(2.0, 0.125, :infinity)

      identity = [{1.0, 0.0, 0.0}, {0.0, 1.0, 0.0}, {0.0, 0.0, 1.0}]
      assert {:ok, quaternion} = Fusion.attitude_quaternion_from_dcm(identity)
      assert_in_delta quaternion.w, 1.0, 1.0e-15
      assert quaternion.x == 0.0 and quaternion.y == 0.0 and quaternion.z == 0.0
      assert {:ok, ^identity} = Fusion.attitude_dcm_from_quaternion(quaternion)
      # Core forms pitch as asin(-C[2][0]), which is asin(-0.0) = -0.0 for the
      # identity; yaw and roll are atan2(+0.0, 1.0) = +0.0.
      assert {:ok, {+0.0, -0.0, +0.0}} = Fusion.attitude_yaw_pitch_roll_rad(identity)
      assert {:ok, ^quaternion} = Fusion.nav_state_attitude_quaternion(%{attitude_body_to_ecef: identity})

      spec = Fusion.ImuSpec.preset(:tactical)
      assert spec.accel_vrw_mps_sqrt_s > 0.0
      assert Fusion.strapdown_config(Fusion.MechanizationConfig.new()).coning_correction == :off
    end

    test "batch IMU simulation exposes samples and per-sample stochastic state" do
      increment = %Fusion.CorrectedImuIncrement{
        t_j2000_s: 0.1,
        delta_velocity_mps: {0.0, 0.0, 0.0},
        delta_theta_rad: {0.0, 0.0, 0.0},
        dt_s: 0.1
      }

      assert {:ok, sequence} =
               Fusion.simulate_imu_samples_from_increments([increment], :tactical, seed: 42)

      assert length(sequence.samples) == 1
      assert length(sequence.bias_history) == 1
      assert length(sequence.rate_random_walk_history) == 1
      assert %Fusion.ImuSample{kind: :increment, dt_s: 0.1} = hd(sequence.samples)
    end

    test "standalone mechanizer and IMU simulator use the shared inertial core" do
      nav_state = Map.delete(initial_state(), :covariance_diagonal)
      {:ok, mechanizer} = Fusion.StrapdownMechanizer.new(nav_state)
      {:ok, before} = Fusion.StrapdownMechanizer.state(mechanizer)
      assert before.t_j2000_s == 0.0

      sample = %Fusion.ImuSample{
        t_j2000_s: 0.1,
        kind: :increment,
        delta_velocity_mps: {0.0, 0.0, 0.0},
        delta_theta_rad: {0.0, 0.0, 0.0},
        dt_s: 0.1
      }

      assert {:ok, after_state} = Fusion.StrapdownMechanizer.propagate(mechanizer, sample)
      assert after_state.t_j2000_s == 0.1

      {:ok, simulator} = Fusion.ImuSimulator.new(:navigation, output: :increment, seed: 17)

      truth = %{
        t_j2000_s: 0.2,
        delta_velocity_mps: {0.0, 0.0, 0.0},
        delta_theta_rad: {0.0, 0.0, 0.0},
        dt_s: 0.1
      }

      assert {:ok, %Fusion.ImuSample{kind: :increment, t_j2000_s: 0.2}} =
               Fusion.ImuSimulator.sample_increment(simulator, truth)
    end

    test "standalone mechanizer preserves public inertial error variants" do
      nav_state = Map.delete(initial_state(), :covariance_diagonal)
      {:ok, mechanizer} = Fusion.StrapdownMechanizer.new(nav_state)

      non_monotonic_sample = %Fusion.ImuSample{
        t_j2000_s: 0.0,
        kind: :increment,
        delta_velocity_mps: {0.0, 0.0, 0.0},
        delta_theta_rad: {0.0, 0.0, 0.0},
        dt_s: 0.1
      }

      assert {:error, :non_monotonic_sample} =
               Fusion.StrapdownMechanizer.propagate(mechanizer, non_monotonic_sample)

      singular = diagonal3(-1.0)

      assert {:error, :singular_calibration} =
               Fusion.StrapdownMechanizer.new(nav_state,
                 imu_model: %{
                   accel_scale_misalignment: singular,
                   gyro_scale_misalignment: diagonal3(0.0)
                 }
               )

      assert {:error, {:invalid_input, "attitude_body_to_ecef", "matrix is not orthonormal"}} =
               Fusion.StrapdownMechanizer.new(%{
                 nav_state
                 | attitude_body_to_ecef: diagonal3(2.0)
               })
    end

    test "standalone IMU simulation preserves public inertial failure details" do
      invalid_spec = %{zero_imu_spec() | accel_vrw_mps_sqrt_s: -1.0}

      assert {:error, {:invalid_input, "accel_vrw_mps_sqrt_s", "must be non-negative"}} =
               Fusion.ImuSimulator.new(invalid_spec)

      assert {:error, :singular_calibration} =
               Fusion.ImuSimulator.new(:navigation,
                 calibration: %{accel_scale_misalignment: diagonal3(-1.0)}
               )

      {:ok, simulator} = Fusion.ImuSimulator.new(:navigation)

      invalid_increment = %{
        t_j2000_s: 0.0,
        delta_velocity_mps: {0.0, 0.0, 0.0},
        delta_theta_rad: {0.0, 0.0, 0.0},
        dt_s: 0.0
      }

      assert {:error, {:invalid_input, "increment.dt_s", "must be positive"}} =
               Fusion.ImuSimulator.sample_increment(simulator, invalid_increment)

      assert {:error, {:invalid_input, "increment.dt_s", "must be positive"}} =
               Fusion.simulate_imu_samples_from_increments([invalid_increment], :navigation)

      nav_state = Map.delete(initial_state(), :covariance_diagonal)

      assert {:error, {:invalid_input, "dt_s", "must be positive"}} =
               Fusion.true_imu_increment_between(nav_state, nav_state)

      assert {:error, {:invalid_input, "trajectory", "must contain at least two states"}} =
               Fusion.simulate_imu_samples([], :navigation)
    end

    test "encodes and decodes state bytes" do
      {:ok, filter} = Fusion.new(initial_state(), config(:ekf))
      assert {:ok, bytes} = Fusion.encode_state(filter)
      assert byte_size(bytes) > 0

      assert {:ok, restored} = Fusion.from_state_bytes(bytes, config(:ekf))
      assert {:ok, restored_state} = Fusion.state(restored)

      assert restored_state.nominal.position_ecef_m == [@wgs84_a_m, 0.0, 0.0]
      assert restored_state.nominal.velocity_ecef_mps == [0.0, 0.0, 0.0]
      assert restored_state.nominal.t_j2000_s == 0.0
      assert_close_matrix(top_left(restored_state.covariance, 3), diagonal3(1.0), 0.0)

      assert {:ok, _report} =
               Fusion.update_loose(filter, loose_measurement(0.0, {@wgs84_a_m + 0.25, -0.5, 0.75}))

      assert {:ok, updated_bytes} = Fusion.encode_state(filter)
      assert {:ok, updated_restored} = Fusion.from_state_bytes(updated_bytes, config(:ekf))
      assert {:ok, updated_state} = Fusion.state(updated_restored)

      assert_close_list(updated_state.nominal.position_ecef_m, [6_378_137.05, -0.1, 0.15], 1.0e-12)
    end

    test "typed loose measurements and encoded-state aliases use the real filter path" do
      typed_measurement =
        GnssFixMeasurement.position_velocity(
          0.0,
          {@wgs84_a_m + 0.25, -0.5, 0.75},
          {0.1, -0.2, 0.3},
          diagonal(6, 4.0),
          8,
          fix_status: :fixed
        )

      {:ok, filter} = Fusion.with_config(initial_state(), config(:ekf))
      assert {:ok, report} = Fusion.update_loose(filter, typed_measurement)

      assert report.rows == 6
      assert report.applied
      assert_close(report.nis, 0.20299999999999999, 0.0)
      assert_close_list(Enum.take(report.ekf.dx, 6), [-0.05, 0.1, -0.15, -0.02, 0.04, -0.06], 1.0e-16)

      assert {:ok, bytes} = Fusion.encode_state(filter)
      assert {:ok, restored} = Fusion.from_encoded_state(bytes, config(:ekf))
      assert {:ok, restored_state} = Fusion.state(restored)
      assert_close_list(restored_state.nominal.velocity_ecef_mps, [0.02, -0.04, 0.06], 1.0e-16)

      assert {:ok, status} = Fusion.configure_time_sync_history(restored, TimeSyncHistoryConfig.new(4, 4))
      assert status.imu_capacity == 4
      assert status.checkpoint_capacity == 4
      assert status.checkpoint_len == 1

      assert {:ok, same_status} = Fusion.time_sync_history_status(restored)
      assert same_status.checkpoint_len == status.checkpoint_len

      {:ok, blank} = Fusion.with_config(initial_state(), config(:ekf))
      assert {:ok, restored_state_again} = Fusion.restore_encoded_state(blank, bytes)
      assert_close_list(restored_state_again.nominal.position_ecef_m, [6_378_137.05, -0.1, 0.15], 1.0e-12)
    end

    test "pins loose EKF and UKF updates" do
      measurement = loose_measurement(0.0, {@wgs84_a_m + 0.25, -0.5, 0.75})

      {:ok, ekf} = Fusion.new(initial_state(), config(:ekf))
      assert {:ok, ekf_report} = Fusion.update_loose(ekf, measurement)
      assert ekf_report.rows == 3
      assert ekf_report.applied
      assert_close(ekf_report.nis, 0.175, 0.0)
      assert_close_list(Enum.take(ekf_report.ekf.dx, 3), [-0.05, 0.1, -0.15], 1.0e-16)

      assert {:ok, ekf_state} = Fusion.state(ekf)
      assert_close_list(ekf_state.nominal.position_ecef_m, [6_378_137.05, -0.1, 0.15], 1.0e-12)
      assert_close_matrix(top_left(ekf_state.covariance, 3), diagonal3(0.8), 0.0)

      {:ok, ukf} = Fusion.new(initial_state(), config(:ukf))
      assert {:ok, ukf_report} = Fusion.update_loose(ukf, measurement)
      assert ukf_report.rows == 3
      assert ukf_report.applied
      assert_close(ukf_report.nis, 0.175, 0.0)

      assert {:ok, ukf_state} = Fusion.state(ukf)
      assert_close_list(ukf_state.nominal.position_ecef_m, [6_378_137.05, -0.1, 0.15], 1.0e-12)
    end

    test "loose innovation and covariance match a literal linear model" do
      # H = [I3 0], P = I15, R = 4 I3 and v = [0.25, -0.5, 0.75].
      # Therefore S = H P H^T + R = 5 I3, NIS = 0.875 / 5,
      # and K v = v / 5. All inputs and expected values are independent
      # literals, not values recovered from the filter.
      state = %{
        t_j2000_s: 0.0,
        position_ecef_m: {6_378_137.0, 0.0, 0.0},
        velocity_ecef_mps: {0.0, 0.0, 0.0},
        attitude_body_to_ecef: diagonal3(1.0),
        covariance_diagonal: List.duplicate(1.0, 15)
      }

      options =
        Fusion.filter_config(zero_imu_spec(),
          filter_kind: :ekf,
          loose: %{update_options: %{innovation_gate: %{threshold_sigma: 4.0, min_rows: 1}}}
        )

      assert {:ok, filter} = Fusion.new(state, options)

      measurement = %{
        t_j2000_s: 0.0,
        position_ecef_m: {6_378_137.25, -0.5, 0.75},
        covariance: diagonal3(4.0),
        satellites_used: 8
      }

      assert {:ok, update} = Fusion.update_loose(filter, measurement)
      assert update.ekf.innovation_covariance == [[5.0, 0.0, 0.0], [0.0, 5.0, 0.0], [0.0, 0.0, 5.0]]
      assert update.nis == (0.25 * 0.25 + 0.5 * 0.5 + 0.75 * 0.75) / 5.0
      assert update.ekf.innovation_gate.max_abs_normalized_innovation == 0.75 / :math.sqrt(5.0)
      assert {:ok, result} = Fusion.state(filter)
      # Cholesky solves use two rounded divisions by sqrt(5), rather than
      # one division by 5; reproduce that arithmetic from the literal S.
      gain = 1.0 / :math.sqrt(5.0) * (1.0 / :math.sqrt(5.0))
      assert result.nominal.position_ecef_m == [6_378_137.0 + 0.25 * gain, -0.5 * gain, 0.75 * gain]
    end

    test "joint chi-square gates expose their report for EKF and UKF" do
      measurement = loose_measurement(0.0, {@wgs84_a_m + 0.25, -0.5, 0.75})

      for kind <- [:ekf, :ukf] do
        gate = %{joint_innovation_gate_probability: 0.01}
        options = if kind == :ekf, do: [loose: %{update_options: gate}], else: [ukf_update_options: gate]
        config = Fusion.filter_config(zero_imu_spec(), [filter_kind: kind] ++ options)

        assert {:ok, filter} = Fusion.new(initial_state(), config)
        assert {:ok, update} = Fusion.update_loose(filter, measurement)
        gate = update.ekf.joint_innovation_gate
        assert gate.accepted
        assert gate.degrees_of_freedom == 3
        assert gate.false_alarm_probability == 0.01
        # 0.25² + 0.5² + 0.75² over innovation variance 5.
        assert_in_delta gate.statistic, 0.175, 1.0e-12
        assert_in_delta gate.threshold, 11.344866730144373, 1.0e-12
      end
    end

    test "tight joint gates accept and reject using clock-only covariance" do
      sp3 = SP3.load!("test/fixtures/sp3/degenerate_coincident_5sat.sp3")
      epoch = SP3.coverage(sp3).start_j2000_s + 1800.0

      gates = CoreGolden.load("fusion_tight_sp3.json")["gates"]
      assert length(gates) == 4

      for expected <- gates do
        kind = String.to_existing_atom(expected["kind"])
        accepted = expected["accepted"]
        x = CoreGolden.f(expected["range"])
        y = CoreGolden.f(expected["rate"])
        gate = %{joint_innovation_gate_probability: 0.01}

        tight = %{
          light_time: false,
          sagnac: false,
          initial_clock_bias_variance_m2: 2.0,
          initial_clock_drift_variance_m2_s2: 3.0
        }

        options =
          if kind == :ekf,
            do: [tight: Map.put(tight, :update_options, gate)],
            else: [tight: tight, ukf_update_options: gate]

        config = Fusion.filter_config(zero_imu_spec(), [filter_kind: kind] ++ options)
        {:ok, filter} = Fusion.new(%{initial_state(0.0) | t_j2000_s: epoch}, config)
        {:ok, before} = Fusion.state(filter)
        {:ok, clock_before} = Fusion.tight_clock_state(filter)
        observation = tight_observation(epoch, x, y)
        assert {:ok, report} = Fusion.update_tight(filter, sp3, observation)
        joint = report.ekf.joint_innovation_gate
        assert joint.accepted == accepted
        assert joint.degrees_of_freedom == 2
        assert joint.false_alarm_probability == 0.01
        assert joint.threshold === CoreGolden.f(expected["threshold"])

        assert :erlang.term_to_binary(report.ekf.innovation_covariance) ===
                 :erlang.term_to_binary(CoreGolden.f(expected["covariance"]))

        assert joint.statistic === CoreGolden.f(expected["statistic"])
        assert report.applied == accepted
        assert {report.accepted_rows, report.rejected_rows} == if(accepted, do: {2, 0}, else: {0, 2})

        if accepted do
          assert {:ok, clock} = Fusion.tight_clock_state(filter)
          assert [clock.bias_m, clock.drift_m_s] === CoreGolden.f(expected["clock"])
        else
          assert {:ok, ^before} = Fusion.state(filter)
          assert {:ok, ^clock_before} = Fusion.tight_clock_state(filter)
        end
      end
    end

    test "rejected loose joint gate preserves tight cross covariance" do
      sp3 = SP3.load!("test/fixtures/sp3/degenerate_coincident_5sat.sp3")
      epoch = SP3.coverage(sp3).start_j2000_s + 1800.0

      config =
        Fusion.filter_config(zero_imu_spec(),
          loose: %{update_options: %{joint_innovation_gate_probability: 0.01}},
          tight: %{
            light_time: false,
            sagnac: false,
            initial_clock_bias_variance_m2: 2.0,
            initial_clock_drift_variance_m2_s2: 3.0
          }
        )

      {:ok, a} = Fusion.new(%{initial_state() | t_j2000_s: epoch}, config)
      {:ok, b} = Fusion.new(%{initial_state() | t_j2000_s: epoch}, config)
      assert {:ok, _} = Fusion.update_tight(a, sp3, tight_observation(epoch, 1.0, 2.0))
      assert {:ok, _} = Fusion.update_tight(b, sp3, tight_observation(epoch, 1.0, 2.0))
      assert {:ok, _} = Fusion.propagate(a, zero_increment_sample(epoch + 1.0, 1.0))
      assert {:ok, _} = Fusion.propagate(b, zero_increment_sample(epoch + 1.0, 1.0))

      assert {:ok, rejected} =
               Fusion.update_loose(a, loose_measurement(epoch + 1.0, {@wgs84_a_m + 1000.0, 1000.0, 1000.0}))

      refute rejected.applied
      refute rejected.ekf.joint_innovation_gate.accepted
      assert {:ok, _} = Fusion.propagate(a, zero_increment_sample(epoch + 2.0, 1.0))
      assert {:ok, _} = Fusion.propagate(b, zero_increment_sample(epoch + 2.0, 1.0))
      assert {:ok, report_a} = Fusion.update_tight(a, sp3, tight_observation(epoch + 2.0, 2.0, 1.0))
      assert {:ok, report_b} = Fusion.update_tight(b, sp3, tight_observation(epoch + 2.0, 2.0, 1.0))
      assert report_a == report_b
      assert Fusion.state(a) == Fusion.state(b)
      assert Fusion.tight_clock_state(a) == Fusion.tight_clock_state(b)
    end

    test "IGG III removing every row coasts with either gate" do
      for kind <- [:ekf, :ukf], gate_kind <- [:row, :joint] do
        gate =
          if gate_kind == :row,
            do: %{innovation_gate: %{threshold_sigma: 3.0, min_rows: 1}},
            else: %{joint_innovation_gate_probability: 0.01}

        loose = %{measurement_reweighting: :standard}

        options =
          if kind == :ekf,
            do: [loose: Map.put(loose, :update_options, gate)],
            else: [loose: loose, ukf_update_options: gate]

        config = Fusion.filter_config(zero_imu_spec(), [filter_kind: kind] ++ options)
        {:ok, filter} = Fusion.new(initial_state(), config)
        {:ok, before} = Fusion.state(filter)
        assert {:ok, report} = Fusion.update_loose(filter, loose_measurement(0.0, {@wgs84_a_m + 50.0, 50.0, 50.0}))
        refute report.applied
        assert report.ekf.accepted_rows == 0
        assert report.ekf.rejected_rows == 3
        assert report.ekf.joint_innovation_gate == nil

        if gate_kind == :row do
          assert report.ekf.innovation_gate.input_rows == 3
          assert report.ekf.innovation_gate.rejected_rows == 3
          assert report.ekf.innovation_gate.coasted
        end

        assert {:ok, ^before} = Fusion.state(filter)
      end
    end

    test "gate options validate on each filter path" do
      for gate <- [%{joint_innovation_gate_probability: 0.01}, %{innovation_gate: %{threshold_sigma: 3.0}}],
          {kind, path, field} <- [
            {:ekf, :ukf, "ukf_update_options"},
            {:ukf, :loose, "loose.update_options"},
            {:ukf, :tight, "tight.update_options"}
          ] do
        config = Fusion.filter_config(zero_imu_spec(), [filter_kind: kind] ++ gate_options(path, gate))
        assert {:error, {:invalid_input, ^field, _}} = Fusion.new(initial_state(), config)
      end

      for options <- [%{alpha: 0.6}, %{beta: 1.0}, %{kappa: 1.0}] do
        config = Fusion.filter_config(zero_imu_spec(), ukf_update_options: options)
        assert {:error, {:invalid_input, "ukf_update_options", _}} = Fusion.new(initial_state(), config)
      end

      for {kind, path} <- [{:ekf, :loose}, {:ekf, :tight}, {:ukf, :ukf}],
          probability <- [0.0, 1.0, -0.1] do
        options = gate_options(path, %{joint_innovation_gate_probability: probability})
        config = Fusion.filter_config(zero_imu_spec(), [filter_kind: kind] ++ options)

        assert {:error, {:invalid_input, "joint_innovation_gate_probability", "must be finite and in (0, 1)"}} =
                 Fusion.new(initial_state(), config)
      end

      for {kind, path} <- [{:ekf, :loose}, {:ekf, :tight}, {:ukf, :ukf}] do
        for gate <- [%{joint_innovation_gate_probability: 0.01}, %{innovation_gate: %{threshold_sigma: 3.0}}] do
          config = Fusion.filter_config(zero_imu_spec(), [filter_kind: kind] ++ gate_options(path, gate))
          assert {:ok, _} = Fusion.new(initial_state(), config)
        end

        options =
          gate_options(path, %{joint_innovation_gate_probability: 0.01, innovation_gate: %{threshold_sigma: 3.0}})

        config = Fusion.filter_config(zero_imu_spec(), [filter_kind: kind] ++ options)

        assert {:error, {:invalid_input, "innovation_gate", "per-row and joint gates are mutually exclusive"}} =
                 Fusion.new(initial_state(), config)
      end
    end

    test "marshals loose position-velocity fixes with 6x6 covariance" do
      measurement =
        0.0
        |> loose_measurement({@wgs84_a_m + 0.25, -0.5, 0.75})
        |> Map.put(:velocity_ecef_mps, {0.1, -0.2, 0.3})
        |> Map.put(:covariance, diagonal(6, 4.0))

      {:ok, filter} = Fusion.new(initial_state(), config(:ekf))
      assert {:ok, report} = Fusion.update_loose(filter, measurement)

      assert report.rows == 6
      assert report.applied
      assert_close(report.nis, 0.20299999999999999, 0.0)
      assert_close_list(Enum.take(report.ekf.dx, 6), [-0.05, 0.1, -0.15, -0.02, 0.04, -0.06], 1.0e-16)

      assert {:ok, state} = Fusion.state(filter)
      assert_close_list(state.nominal.position_ecef_m, [6_378_137.05, -0.1, 0.15], 1.0e-12)
      assert_close_list(state.nominal.velocity_ecef_mps, [0.02, -0.04, 0.06], 1.0e-16)
      assert_close_matrix(top_left(state.covariance, 6), diagonal(6, 0.8), 0.0)
    end

    test "field-mode omission keeps loose updates bit-identical" do
      {:ok, plain} = Fusion.new(initial_state(), Fusion.filter_config(zero_imu_spec_infinite()))
      {:ok, omitted} = Fusion.new(initial_state(), Fusion.filter_config(zero_imu_spec_infinite(), loose: %{}))

      assert {:ok, plain_update} = Fusion.update_loose(plain, position_velocity_fix())
      assert {:ok, omitted_update} = Fusion.update_loose(omitted, position_velocity_fix())
      assert plain_update == omitted_update

      assert {:ok, plain_state} = Fusion.state(plain)
      assert {:ok, omitted_state} = Fusion.state(omitted)
      assert plain_state == omitted_state
      assert {plain_update.rows, plain_update.accepted_rows, plain_update.rejected_rows} == {6, 6, 0}
      assert bits(plain_update.nis) == 0x401C6B851EB851E9

      assert Enum.map(plain_state.nominal.position_ecef_m, &bits/1) == [
               0x415854A660000000,
               0x3FEFFFFFFFFFFFFF,
               0xBFF7FFFFFFFFFFFF
             ]

      assert Enum.map(plain_state.nominal.velocity_ecef_mps, &bits/1) == [
               0x3FC9999999999999,
               0xBFB9999999999999,
               0x3FA9999999999999
             ]

      assert covariance_diag_bits(plain_state.covariance, 0, 6) ==
               List.duplicate(0x3FDFFFFFFFFFFFFF, 6)
    end

    test "stationary ZUPT and ZARU update matches core bits" do
      loose = %{
        stationary_updates: %{
          detector: %{
            window_len: 1,
            max_specific_force_norm_error_mps2: 100.0,
            max_body_rate_wrt_ecef_norm_rps: 1.0
          },
          zero_velocity_sigma_mps: 0.5,
          zero_angular_rate_sigma_rps: 0.05
        }
      }

      config = Fusion.filter_config(zero_imu_spec_infinite(), loose: loose)
      assert config.loose.stationary_updates.detector.window_len == 1
      assert config.loose.stationary_updates.zero_velocity_sigma_mps == 0.5
      assert config.loose.stationary_updates.zero_angular_rate_sigma_rps == 0.05

      {:ok, filter} = Fusion.new(initial_state(), config)
      assert {:ok, _state} = Fusion.propagate(filter, zero_increment_sample(1.0, 1.0))
      assert {:ok, update} = Fusion.update_stationary(filter)
      assert update.applied
      assert {update.rows, update.accepted_rows, update.rejected_rows} == {6, 6, 0}
      assert bits(update.nis) == 0x404541AF8E65B9FC

      assert {:ok, state} = Fusion.state(filter)

      assert Enum.map(state.nominal.velocity_ecef_mps, &bits/1) == [
               0xBFF16320EDFCD4C0,
               0xBDE64EF6EFBB7204,
               0x0000000000000000
             ]

      assert Enum.map(state.nominal.gyro_bias_rps, &bits/1) == [
               0x0000000000000000,
               0x0000000000000000,
               0xBF131173B6B2C903
             ]

      assert covariance_diag_bits(state.covariance, 3, 6) == [
               0x3FCC71C76E2F216E,
               0x3FCC71C6F3FF694D,
               0x3FCC71C6F3B73AFD,
               0x3FF00A36E71A6702,
               0x3FF00A36E71A6702,
               0x3FF00A36E71A2CB0
             ]

      {:ok, plain} = Fusion.new(initial_state(), Fusion.filter_config(zero_imu_spec_infinite()))
      assert Fusion.update_stationary(plain) == {:ok, nil}
    end

    test "fix-status weighting orders covariance by core bits" do
      loose = %{
        fix_status_weighting: %{single_sigma_multiplier: 3.0, float_sigma_multiplier: 2.0, fixed_sigma_multiplier: 1.0}
      }

      results =
        [:single, :float, :fixed]
        |> Map.new(fn status ->
          {:ok, filter} = Fusion.new(initial_state(), Fusion.filter_config(zero_imu_spec_infinite(), loose: loose))
          assert {:ok, update} = Fusion.update_loose(filter, position_velocity_fix(status))
          assert update.applied
          assert update.rows == 6
          {:ok, state} = Fusion.state(filter)
          {status, {update, state}}
        end)

      assert bits(elem(results.single, 0).nis) == 0x3FF6BC6A7EF9DB22
      assert bits(elem(results.float, 0).nis) == 0x4006BC6A7EF9DB22
      assert bits(elem(results.fixed, 0).nis) == 0x401C6B851EB851E9

      single_x = elem(results.single, 1).covariance |> hd() |> hd()
      float_x = elem(results.float, 1).covariance |> hd() |> hd()
      fixed_x = elem(results.fixed, 1).covariance |> hd() |> hd()
      assert fixed_x < float_x and float_x < single_x

      assert covariance_diag_bits(elem(results.fixed, 1).covariance, 0, 6) ==
               List.duplicate(0x3FDFFFFFFFFFFFFF, 6)

      assert covariance_diag_bits(elem(results.float, 1).covariance, 0, 6) ==
               List.duplicate(0x3FE999999999999A, 6)

      assert covariance_diag_bits(elem(results.single, 1).covariance, 0, 6) ==
               List.duplicate(0x3FECCCCCCCCCCCCD, 6)
    end

    test "velocity matching, IMU-to-body config, and NHC match core bits" do
      states = [
        %{t_j2000_s: 0.0, position_ecef_m: {0.0, 0.0, 0.0}, velocity_ecef_mps: {1.0, 0.0, 0.0}},
        %{t_j2000_s: 1.0, position_ecef_m: {1.0, 0.0, 0.0}, velocity_ecef_mps: {1.0, 0.0, 0.0}},
        %{t_j2000_s: 2.0, position_ecef_m: {2.0, 0.0, 0.0}, velocity_ecef_mps: {1.0, 0.0, 0.0}}
      ]

      assert {:ok, matched} =
               Fusion.velocity_match_outage(
                 states,
                 position_velocity_fix(:single, 2.0, {4.0, 1.0, 0.0}, {2.0, 0.0, 0.0}),
                 max_outage_duration_s: 5.0
               )

      assert Enum.map(matched.endpoint_position_correction_ecef_m, &bits/1) == [
               0x4000000000000000,
               0x3FF0000000000000,
               0x0000000000000000
             ]

      assert Enum.map(matched.endpoint_velocity_correction_ecef_mps, &bits/1) == [
               0x3FF0000000000000,
               0x0000000000000000,
               0x0000000000000000
             ]

      middle = Enum.at(matched.states, 1)

      assert Enum.map(middle.position_ecef_m, &bits/1) == [
               0x3FFC000000000000,
               0x3FE0000000000000,
               0x0000000000000000
             ]

      assert Enum.map(middle.velocity_ecef_mps, &bits/1) == [
               0x4002000000000000,
               0x3FE8000000000000,
               0x0000000000000000
             ]

      imu_to_body = [[0.0, -1.0, 0.0], [1.0, 0.0, 0.0], [0.0, 0.0, 1.0]]
      config = Fusion.filter_config(zero_imu_spec_infinite(), imu_to_body_dcm: imu_to_body)

      assert Enum.flat_map(config.imu_to_body_dcm, & &1) |> Enum.map(&bits/1) == [
               0x0000000000000000,
               0xBFF0000000000000,
               0x0000000000000000,
               0x3FF0000000000000,
               0x0000000000000000,
               0x0000000000000000,
               0x0000000000000000,
               0x0000000000000000,
               0x3FF0000000000000
             ]

      nhc_config =
        Fusion.filter_config(zero_imu_spec_infinite(),
          imu_to_body_dcm: imu_to_body,
          loose: %{
            non_holonomic: %{
              lateral_velocity_sigma_mps: 0.5,
              vertical_velocity_sigma_mps: 0.5,
              min_speed_mps: 0.1,
              max_body_rate_wrt_ecef_norm_rps: 1.0
            }
          }
        )

      {:ok, nhc_filter} =
        Fusion.new(%{initial_state() | velocity_ecef_mps: {2.0, 0.4, -0.2}}, nhc_config)

      assert {:ok, update} = Fusion.update_non_holonomic(nhc_filter)
      assert update.applied
      assert {update.rows, update.accepted_rows, update.rejected_rows} == {2, 2, 0}
      assert bits(update.nis) == 0x3FA3813813813814
      assert {:ok, state} = Fusion.state(nhc_filter)

      assert Enum.map(state.nominal.velocity_ecef_mps, &bits/1) == [
               0x4000000000000000,
               0x3FD4B94B94B94B95,
               0xBFC4B94B94B94B95
             ]
    end

    test "a loose update outside the range of a double returns an error" do
      far = %{initial_state() | position_ecef_m: {-1.7e308, 0.0, 0.0}}
      measurement = loose_measurement(0.0, {@wgs84_a_m, 0.0, 0.0})

      for update <- [&Fusion.update_loose/2, &Fusion.update_loose_time_sync/2] do
        {:ok, filter} = Fusion.new(far, config(:ekf))
        assert {:ok, _} = Fusion.configure_time_sync(filter, imu_capacity: 4, checkpoint_capacity: 4)
        assert update.(filter, measurement) == {:error, {:invalid_input, "result", "not finite"}}
      end
    end

    test "replays a late loose fix through time-sync checkpoints" do
      {:ok, filter} = Fusion.new(initial_state(), config(:ekf))
      assert {:ok, status0} = Fusion.configure_time_sync(filter, imu_capacity: 4, checkpoint_capacity: 4)
      assert status0.checkpoint_len == 1

      assert {:ok, _state} = Fusion.propagate(filter, increment_sample(1.0, 1.0))

      measurement = loose_measurement(0.75, {@wgs84_a_m + 0.125, -0.0625, 0.03125})
      assert {:ok, replay} = Fusion.update_loose_time_sync(filter, measurement)

      assert replay.late_measurement
      assert replay.replayed_imu_segments == 2
      assert replay.restored_checkpoint_epoch_j2000_s == 0.0
      assert replay.current_epoch_j2000_s == 1.0
      assert_close(replay.update.ekf.normalized_innovation_squared, 1.4621778929641867, 1.0e-15)

      assert {:ok, state} = Fusion.state(filter)

      assert_close_list(
        state.nominal.position_ecef_m,
        [6_378_133.079894195, -0.024082608777344475, 0.012045192861894557],
        1.0e-9
      )

      assert_close_list(
        state.nominal.velocity_ecef_mps,
        [-9.239849729735642, -0.018580347981844634, 0.009352192649096992],
        1.0e-12
      )

      assert_close_list(
        state.nominal.accel_bias_mps2,
        [-0.14311361988921348, 0.003005825348950222, -0.0015030196794807622],
        1.0e-15
      )

      assert_close_matrix(
        Enum.take(state.covariance, 3),
        [
          [1.6164049342830498, 3.9115321562775126e-5, -1.948803723289005e-5],
          [3.9115321562775126e-5, 1.616530643848043, 5.628511790746189e-6],
          [-1.948803723289005e-5, 5.628511790746189e-6, 1.6165390997724811]
        ],
        1.0e-15
      )

      assert {:ok, status} = Fusion.time_sync_status(filter)
      assert status.imu_len == 1
      assert status.checkpoint_len == 2
      assert status.newest_checkpoint_epoch_j2000_s == 0.75
    end

    test "applies tight pseudorange and range-rate rows from an SP3 source" do
      sp3 = SP3.load!(@sp3_path)
      # The core's own update on the same filter, source and observation
      # (test/generators/core_goldens): the pseudorange is the first G01 SP3
      # record's range from the filter position plus its clock, plus 2 m.
      golden = CoreGolden.load("fusion_tight_sp3.json")
      epoch = CoreGolden.f(golden["t_j2000_s"])
      assert epoch == SP3.coverage(sp3).start_j2000_s

      tight_config =
        Fusion.filter_config(zero_imu_spec(), filter_kind: :ekf, tight: %{light_time: false, sagnac: false})

      {:ok, filter} = Fusion.new(%{initial_state(100.0) | t_j2000_s: epoch}, tight_config)

      epoch_observation =
        TightGnssEpoch.new(epoch, [
          TightGnssObservation.new("G01", CoreGolden.f(golden["pseudorange_m"]), 10.0,
            range_rate: TightRangeRateObservation.new(0.5, 2.0, 0.0)
          )
        ])

      assert TightGnssEpoch.observation_count(epoch_observation) == 1

      # The binding hands the core the same filter and observation, and the
      # core's results are bit-identical across x86_64 and arm64, so the update
      # is the core's own, bit for bit.
      assert {:ok, report} = Fusion.update_tight(filter, sp3, epoch_observation)
      assert report.rows == golden["update"]["rows"]
      assert report.applied == golden["update"]["applied"]
      assert report.nis == CoreGolden.f(golden["update"]["nis"])
      assert report.ekf.dx == CoreGolden.f(golden["update"]["dx"])

      assert {:ok, clock} = Fusion.tight_clock_state(filter)
      assert clock.bias_m == CoreGolden.f(golden["clock"]["bias_m"])
      assert clock.drift_m_s == CoreGolden.f(golden["clock"]["drift_m_s"])
      assert clock.covariance == CoreGolden.f(golden["clock"]["covariance"])
    end

    test "records robust loose history and smooths fusion RTS output" do
      loose = %{
        update_options: %{innovation_gate: %{threshold_sigma: 4.0, min_rows: 2}},
        measurement_reweighting: :standard,
        prediction_adaptation: :standard
      }

      config = Fusion.filter_config(:mems, loose: loose)
      assert config.loose.measurement_reweighting.k0_sigma == 2.0
      assert config.loose.measurement_reweighting.k1_sigma == 5.0
      assert config.loose.prediction_adaptation.threshold == 1.0
      assert config.loose.prediction_adaptation.outlier_gate_probability == 0.99

      {:ok, filter} = Fusion.new(initial_state(1.0), config)
      assert {:ok, history_builder} = FusionRtsHistoryBuilder.from_filter(filter)

      rate_sample = %{
        t_j2000_s: 1.0,
        kind: :rate,
        specific_force_mps2: {0.0, 0.0, 0.0},
        angular_rate_rps: {0.0, 0.0, 0.0}
      }

      assert {:ok, _state} = Fusion.propagate_recorded(filter, rate_sample, history_builder)

      measurement = %{
        t_j2000_s: 1.0,
        position_ecef_m: {@wgs84_a_m + 0.35, 0.2, -0.1},
        covariance: diagonal3(0.5),
        satellites_used: 7
      }

      assert {:ok, update} = Fusion.update_loose_recorded(filter, measurement, history_builder)
      assert update.applied
      assert {update.rows, update.accepted_rows, update.rejected_rows} == {3, 3, 0}
      # No independent fixture covers this propagated robust case. These exact
      # pins changed when the core moved row gating to raw covariance and made
      # Yang adaptation operate on each observation group separately.
      assert bits(update.nis) == 0x4006EDD9DB69905B
      assert bits(update.ekf.innovation_gate.max_abs_normalized_innovation) == 0x4009469126FAF1B3
      assert update.ekf.innovation_gate.max_rejected_abs_normalized_innovation == nil
      assert {:ok, state} = Fusion.state(filter)

      assert Enum.map(state.nominal.position_ecef_m, &bits/1) == [
               0x415854A60D1A513E,
               0x3FC80027CCBBCC8D,
               0xBFB80027CC9D5EAC
             ]

      assert {:ok, recorded} = FusionRtsHistoryBuilder.finish(history_builder)
      recorded_epochs = FusionRtsHistory.epochs(recorded)
      assert FusionRtsHistory.epoch_count(recorded) == 2
      assert length(recorded_epochs) == 2
      assert hd(recorded_epochs).transition_from_previous == nil

      transition = Enum.at(recorded_epochs, 1).transition_from_previous
      assert length(transition) == 15
      assert transition |> hd() |> length() == 15

      assert [
               bits(Enum.at(Enum.at(transition, 0), 0)),
               bits(Enum.at(Enum.at(transition, 1), 1)),
               bits(Enum.at(Enum.at(transition, 2), 2))
             ] == [
               0x3FF000019D17A15A,
               0x3FEFFFFE650C7E2C,
               0x3FEFFFFE639F13D3
             ]

      assert {:ok, smoothed} = Fusion.smooth_fusion_rts(recorded)
      smoothed_epochs = SmoothedFusionTrajectory.epochs(smoothed)
      assert SmoothedFusionTrajectory.epoch_count(smoothed) == 2
      assert length(smoothed_epochs) == 2

      smoothed0 = Enum.at(smoothed_epochs, 0)
      smoothed1 = Enum.at(smoothed_epochs, 1)
      assert length(smoothed0.rts_gain_to_next) == 17
      assert smoothed0.rts_gain_to_next |> hd() |> length() == 17
      assert smoothed1.rts_gain_to_next == nil

      # No core fixture covers this exact propagated RTS scenario. These pins
      # change because core now gates on raw covariance before IGG inflation
      # and adapts prediction separately by observation group.
      assert Enum.map(smoothed0.snapshot.state.nominal.position_ecef_m, &bits/1) == [
               0x415854A6B46F12BB,
               0x3FB55372F3A0394B,
               0xBFA55372F4426F40
             ]

      assert Enum.map(smoothed1.snapshot.state.nominal.position_ecef_m, &bits/1) == [
               0x415854A60D1A513E,
               0x3FC80027CCBBCC8D,
               0xBFB80027CC9D5EAC
             ]

      assert smoothed0.error_state_correction |> Enum.take(6) |> Enum.map(&bits/1) == [
               0xBFFD1BC4AEC407B7,
               0xBFB55372F3A0394B,
               0x3FA55372F4426F40,
               0xBFFD1BBB609AED25,
               0xBFB55C25BFEEE608,
               0x3FA5537407157CDA
             ]

      assert Enum.map(0..2, fn i -> bits(Enum.at(Enum.at(smoothed0.covariance, i), i)) end) == [
               0x400164C3EDA0B8B5,
               0x3FFF16BF0C48C520,
               0x3FFF16BF0C9F3F2B
             ]

      assert length(smoothed0.error_state_correction) == 17
      assert Enum.all?(0..2, fn i -> Enum.at(Enum.at(smoothed0.covariance, i), i) > 0.0 end)
    end
  end

  defp config(kind), do: Fusion.filter_config(zero_imu_spec(), filter_kind: kind)

  defp gate_options(:loose, gate), do: [loose: %{update_options: gate}]
  defp gate_options(:tight, gate), do: [tight: %{update_options: gate}]
  defp gate_options(:ukf, gate), do: [ukf_update_options: gate]

  defp tight_observation(epoch, range_innovation, rate_innovation) do
    TightGnssEpoch.new(epoch, [
      TightGnssObservation.new("G01", 20_181_863.0 + range_innovation, 1.0,
        range_rate: TightRangeRateObservation.new(rate_innovation, 2.0, 0.0)
      )
    ])
  end

  defp zero_imu_spec do
    %{
      accel_vrw_mps_sqrt_s: 0.0,
      gyro_arw_rad_sqrt_s: 0.0,
      accel_bias_instab_mps2: 0.0,
      gyro_bias_instab_rps: 0.0,
      accel_bias_tau_s: 3_600.0,
      gyro_bias_tau_s: 3_600.0,
      accel_scale_instab_ppm: nil,
      gyro_scale_instab_ppm: nil
    }
  end

  defp zero_imu_spec_infinite do
    %{zero_imu_spec() | accel_bias_tau_s: nil, gyro_bias_tau_s: nil}
  end

  defp initial_state(covariance \\ 1.0) do
    %{
      t_j2000_s: 0.0,
      position_ecef_m: {@wgs84_a_m, 0.0, 0.0},
      velocity_ecef_mps: {0.0, 0.0, 0.0},
      attitude_body_to_ecef: diagonal3(1.0),
      covariance_diagonal: List.duplicate(covariance, 15)
    }
  end

  defp loose_measurement(t_j2000_s, position_ecef_m) do
    %{
      t_j2000_s: t_j2000_s,
      position_ecef_m: position_ecef_m,
      covariance: diagonal3(4.0),
      satellites_used: 8
    }
  end

  defp position_velocity_fix(
         status \\ :single,
         t_j2000_s \\ 0.0,
         position \\ {@wgs84_a_m + 1.0, 2.0, -3.0},
         velocity \\ {0.4, -0.2, 0.1}
       ) do
    %{
      t_j2000_s: t_j2000_s,
      position_ecef_m: position,
      velocity_ecef_mps: velocity,
      covariance: diagonal(6, 1.0),
      satellites_used: 8,
      fix_status: status
    }
  end

  defp increment_sample(t_j2000_s, dt_s) do
    %{
      t_j2000_s: t_j2000_s,
      kind: :increment,
      delta_velocity_mps: {0.015625 * dt_s, -0.0078125 * dt_s, 0.00390625 * dt_s},
      delta_theta_rad: {@omega_e_dot_rad_s * dt_s, 0.0009765625 * dt_s, -0.00048828125 * dt_s},
      dt_s: dt_s
    }
  end

  defp zero_increment_sample(t_j2000_s, dt_s) do
    %{
      t_j2000_s: t_j2000_s,
      kind: :increment,
      delta_velocity_mps: {0.0, 0.0, 0.0},
      delta_theta_rad: {0.0, 0.0, 0.0},
      dt_s: dt_s
    }
  end

  defp diagonal3(value), do: diagonal(3, value)

  defp diagonal(size, value) do
    Enum.map(0..(size - 1), fn row ->
      Enum.map(0..(size - 1), fn column ->
        if row == column, do: value, else: 0.0
      end)
    end)
  end

  defp assert_close(actual, expected, tolerance) do
    if tolerance == 0.0 do
      assert actual == expected
    else
      assert_in_delta actual, expected, tolerance
    end
  end

  defp bits(value) do
    <<bits::64>> = <<value::float-64>>
    bits
  end

  defp covariance_diag_bits(covariance, offset, count) do
    offset..(offset + count - 1)
    |> Enum.map(fn index -> covariance |> Enum.at(index) |> Enum.at(index) |> bits() end)
  end

  defp assert_close_list(actual, expected, tolerance) do
    if tolerance == 0.0 do
      assert actual == expected
    else
      actual
      |> Enum.zip(expected)
      |> Enum.each(fn {actual_value, expected_value} ->
        assert_in_delta actual_value, expected_value, tolerance
      end)
    end
  end

  defp assert_close_matrix(actual, expected, tolerance) do
    actual
    |> Enum.zip(expected)
    |> Enum.each(fn {actual_row, expected_row} ->
      assert_close_list(actual_row, expected_row, tolerance)
    end)
  end

  defp top_left(matrix, size) do
    matrix
    |> Enum.take(size)
    |> Enum.map(&Enum.take(&1, size))
  end

  describe "unknown names inside the settings" do
    test "are refused where the settings are made" do
      for key <- [:loose, :tight, :ukf_update_options, :imu_model, :mechanization] do
        assert_raise ArgumentError, ~r/unheard_of/, fn ->
          Fusion.filter_config(zero_imu_spec(), [{key, [unheard_of: 1]}])
        end
      end
    end
  end
end

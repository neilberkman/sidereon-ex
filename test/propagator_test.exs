defmodule Sidereon.PropagatorTest do
  use ExUnit.Case, async: true

  alias Sidereon.Forces
  alias Sidereon.Forces.J2
  alias Sidereon.Forces.TwoBody
  alias Sidereon.Propagator
  alias Sidereon.Propagator.{DenseOutput, IntegratorOptions, PropagationContext}
  alias Sidereon.Test.CoreGolden

  describe "force acceleration bindings" do
    test "two-body acceleration is delegated to the core force model" do
      acceleration = TwoBody.acceleration({7000.0, -1210.0, 1300.0}, {0.0, 0.0, 0.0})

      assert bits_tuple(acceleration) ==
               {13_798_562_943_973_640_097, 4_563_548_234_789_153_053, 13_787_359_517_156_423_902}
    end

    test "J2 acceleration is delegated to the core force model" do
      position = {7000.0, -1210.0, 1300.0}
      velocity = {0.0, 0.0, 0.0}
      expected = CoreGolden.load("numerical_orbits.json")["j2_acceleration"] |> CoreGolden.tuple3()
      assert J2.acceleration(position, velocity) === expected
      assert Forces.acceleration(:j2, {0.0, position, velocity}) === {:ok, expected}
    end

    test "an acceleration outside the range of a double raises with a message" do
      for model <- [TwoBody, J2], x <- [0.0, 1.0e-200] do
        error = assert_raise ArgumentError, fn -> model.acceleration({x, 0.0, 0.0}, {0.0, 0.0, 0.0}) end
        refute error.message == "argument error"
      end
    end
  end

  describe "the epoch of a state" do
    test "is required" do
      state = {{7000.0, 0.0, 0.0}, {0.0, 7.5, 0.0}}
      {:ok, covariance} = Sidereon.Covariance.from_diagonal6([1.0e-6, 2.0e-6, 3.0e-6, 1.0e-8, 2.0e-8, 3.0e-8])
      missing = {:error, {:missing_field, :epoch_tdb_seconds}}

      for opts <- [[], [epoch_tdb_seconds: nil], [forces: [:twobody, :j2]]] do
        assert Propagator.propagate(state, 60.0, opts) == missing
        assert Propagator.propagate_covariance(state, covariance, [60.0], opts) == missing

        assert {:error, %{kind: _, detail: %{reason: {:missing_field, :epoch_tdb_seconds}}}} =
                 Propagator.propagate_covariance_with_context(state, covariance, [60.0], PropagationContext.new(), opts)
      end

      assert {:ok, _} = Propagator.propagate(state, 60.0, epoch_tdb_seconds: 0)
    end

    test "decides where the Sun and the Moon are" do
      state = {{42_164.0, 0.0, 0.0}, {0.0, 3.0746, 0.0}}
      run = &Propagator.propagate(state, 86_400.0, forces: [:composite, :third_body], epoch_tdb_seconds: &1)

      assert {:ok, january} = run.(757_382_400.0)
      assert {:ok, april} = run.(765_158_400.0)
      assert january != april
    end
  end

  describe "J2 Perturbation (NIF)" do
    test "nodes regress for an inclined orbit" do
      r0 = {7000.0, 0.0, 0.0}
      v_mag = :math.sqrt(398_600.4418 / 7000.0)
      i = 98.0 * :math.pi() / 180.0
      v0 = {0.0, v_mag * :math.cos(i), v_mag * :math.sin(i)}
      state = {r0, v0}

      # Propagate for one orbit (~5828s)
      dt = 5828.5

      {:ok, final_kepler} = Propagator.propagate(state, dt, epoch_tdb_seconds: 0.0, forces: ["twobody"])
      {:ok, final_j2} = Propagator.propagate(state, dt, epoch_tdb_seconds: 0.0, forces: ["twobody", "j2"])

      {rk, _} = final_kepler
      {rj, _} = final_j2

      diff =
        :math.sqrt(
          (elem(rk, 0) - elem(rj, 0)) ** 2 +
            (elem(rk, 1) - elem(rj, 1)) ** 2 +
            (elem(rk, 2) - elem(rj, 2)) ** 2
        )

      # J2 should cause a several-kilometer difference after one orbit
      assert diff > 30.0
      assert diff < 40.0
    end
  end

  describe "Adaptive propagation with DP853" do
    test "an explicit DP54 integrator retains dense output" do
      initial = {0.0, {7000.0, 0.0, 0.0}, {0.0, 7.5, 0.0}}
      integration = %{IntegratorOptions.default() | dense_output: true}

      assert {:ok, selected} =
               Propagator.propagate_to_with_context(initial, 300.0, integrator: :dp54, integration: integration)

      assert %DenseOutput{} = selected.dense

      assert {:ok, dp54} =
               Propagator.propagate_to_with_context(initial, 300.0,
                 integration: %{integration | method: :dormand_prince_54}
               )

      assert selected.final_state === dp54.final_state
      assert selected.stats === dp54.stats
      assert {:ok, midpoint} = DenseOutput.eval(selected.dense, 150.0)
      assert DenseOutput.eval(dp54.dense, 150.0) === {:ok, midpoint}
      assert {:ok, [state]} = Propagator.propagate_state(initial, [300.0], integrator: :dp54, integration: integration)
      assert state === dp54.final_state

      assert {:error, %Propagator.DenseOutputError{kind: :non_finite_epoch}} =
               DenseOutput.eval(selected.dense, Integer.pow(2, 1024))
    end

    test "dense output keeps the automatic integrator and its steps" do
      initial = {0.0, {7000.0, 0.0, 0.0}, {0.0, 7.5, 0.0}}
      defaults = IntegratorOptions.default()

      assert {:ok, plain} = Propagator.propagate_to_with_context(initial, 300.0, integration: defaults)

      assert {:ok, dense} =
               Propagator.propagate_to_with_context(initial, 300.0, integration: %{defaults | dense_output: true})

      assert dense.final_state === plain.final_state
      assert dense.stats === plain.stats
      assert dense.dense == nil
    end

    test "explicit DP853 gives the accepted steps for dense output and no interpolant" do
      initial = {0.0, {7000.0, 0.0, 0.0}, {0.0, 7.5, 0.0}}
      integration = %{IntegratorOptions.default() | method: :dormand_prince_853, dense_output: true}

      assert {:ok, result} = Propagator.propagate_to_with_context(initial, 300.0, integration: integration)
      assert [_, _ | _] = result.points
      assert result.dense == nil
      assert {:ok, states} = Propagator.propagate_state(initial, [300.0], integration: integration)

      assert Propagator.propagate_state(initial, [300.0], integration: %{integration | dense_output: false}) ===
               {:ok, states}
    end

    test "covariance propagation honors an explicit DP54 integrator" do
      position = {7000.0, 0.0, 0.0}
      velocity = {0.0, 7.5, 0.0}
      {:ok, covariance} = Sidereon.Covariance.from_diagonal6([1.0e-6, 2.0e-6, 3.0e-6, 1.0e-8, 2.0e-8, 3.0e-8])

      integration = %IntegratorOptions{
        method: :dormand_prince_54,
        abs_tol: 1.0e-12,
        rel_tol: 1.0e-12,
        min_step: 1.0e-6,
        max_step: 300.0,
        initial_step: 1.0,
        max_steps: 100_000
      }

      context = PropagationContext.new()

      assert {:ok, {{300.0, expected_position, expected_velocity}, expected_covariance}} =
               Propagator.propagate_state_with_covariance_with_context(
                 {0.0, position, velocity},
                 covariance,
                 300.0,
                 context,
                 integration: integration
               )

      assert {:ok, [node]} =
               Propagator.propagate_covariance_with_context(
                 {position, velocity},
                 covariance,
                 [300.0],
                 context,
                 epoch_tdb_seconds: 0.0,
                 integrator: :dp54,
                 abs_tol: integration.abs_tol,
                 max_step: integration.max_step,
                 initial_step: integration.initial_step,
                 max_steps: integration.max_steps
               )

      assert node.state.position_km === expected_position
      assert node.state.velocity_km_s === expected_velocity
      assert node.covariance === expected_covariance
    end

    test "circular orbit integrates a TDB span over elapsed TT" do
      r_mag = 7000.0
      mu = 398_600.4418
      v_mag = :math.sqrt(mu / r_mag)
      period = 2.0 * :math.pi() * :math.sqrt(:math.pow(r_mag, 3) / mu)

      r0 = {r_mag, 0.0, 0.0}
      v0 = {0.0, v_mag, 0.0}
      state = {r0, v0}

      e0 = 0.5 * v_mag ** 2 - mu / r_mag

      # NIF Adaptive with strict tolerance
      {:ok, final_state} = Propagator.propagate(state, period, epoch_tdb_seconds: 0.0, tolerance: 1.0e-12)

      {rf, vf} = final_state
      [epoch, position, velocity] = CoreGolden.load("numerical_orbits.json")["circular_end"]
      assert period === CoreGolden.f(epoch)
      assert rf === CoreGolden.tuple3(position)
      assert vf === CoreGolden.tuple3(velocity)

      # Energy conservation
      rf_mag = :math.sqrt(elem(rf, 0) ** 2 + elem(rf, 1) ** 2 + elem(rf, 2) ** 2)
      vf_mag = :math.sqrt(elem(vf, 0) ** 2 + elem(vf, 1) ** 2 + elem(vf, 2) ** 2)
      ef = 0.5 * vf_mag ** 2 - mu / rf_mag

      assert_in_delta ef, e0, 1.0e-10
    end

    test "circular orbit with J2 matches analytical RAAN drift rate" do
      # Analytical RAAN drift rate: -1.5 * J2 * (Re/a)^2 * n * cos(i)
      r_mag = 7000.0
      inc_deg = 98.0
      inc_rad = inc_deg * :math.pi() / 180.0
      mu = 398_600.4418
      re = 6378.137
      j2 = 1.08262668e-3

      v_mag = :math.sqrt(mu / r_mag)
      r0 = {r_mag, 0.0, 0.0}
      v0 = {0.0, v_mag * :math.cos(inc_rad), v_mag * :math.sin(inc_rad)}
      state = {r0, v0}

      t_end = 86_400.0

      {:ok, {rf, vf}} =
        Propagator.propagate(state, t_end, epoch_tdb_seconds: 0.0, forces: ["twobody", "j2"], tolerance: 1.0e-12)

      n = :math.sqrt(mu / :math.pow(r_mag, 3))
      raan_drift_rate = -1.5 * j2 * :math.pow(re / r_mag, 2) * n * :math.cos(inc_rad)
      expected_drift = raan_drift_rate * t_end

      {rx, ry, rz} = rf
      {vx, vy, vz} = vf
      h = {ry * vz - rz * vy, rz * vx - rx * vz, rx * vy - ry * vx}
      node_vec = {-elem(h, 1), elem(h, 0), 0.0}
      actual_raan = :math.atan2(elem(node_vec, 1), elem(node_vec, 0))

      h0 = {0.0, -r_mag * v_mag * :math.sin(inc_rad), r_mag * v_mag * :math.cos(inc_rad)}
      n0 = {-elem(h0, 1), elem(h0, 0), 0.0}
      initial_raan = :math.atan2(elem(n0, 1), elem(n0, 0))

      actual_drift = actual_raan - initial_raan
      actual_drift = normalize_angle(actual_drift)

      assert_in_delta actual_drift, expected_drift, abs(expected_drift) * 0.01
    end
  end

  defp normalize_angle(angle) do
    cond do
      angle > :math.pi() -> normalize_angle(angle - 2 * :math.pi())
      angle <= -:math.pi() -> normalize_angle(angle + 2 * :math.pi())
      true -> angle
    end
  end

  defp bits_tuple({x, y, z}), do: {float_bits(x), float_bits(y), float_bits(z)}

  defp float_bits(value) do
    <<bits::64>> = <<value::float-64>>
    bits
  end
end

defmodule Sidereon.GNSS.FusionStepsTest do
  @moduledoc """
  The single steps of the inertial filter against the filter and against values by hand, and
  the updates with raw observations over every kind of ephemeris source.
  """
  use ExUnit.Case, async: true

  alias Sidereon.GNSS.EphemerisSource
  alias Sidereon.GNSS.EphemerisSource.Function
  alias Sidereon.GNSS.Fusion
  alias Sidereon.GNSS.Fusion.FusionRtsHistoryBuilder
  alias Sidereon.GNSS.Fusion.TightGnssEpoch
  alias Sidereon.GNSS.Fusion.TightGnssObservation
  alias Sidereon.GNSS.PreciseEphemeris.Interpolant
  alias Sidereon.GNSS.SP3
  alias Sidereon.GNSS.SPP.RinexSppSource

  @a_m 6_378_137.0
  @identity [{1.0, 0.0, 0.0}, {0.0, 1.0, 0.0}, {0.0, 0.0, 1.0}]
  @spec_values %{
    accel_vrw_mps_sqrt_s: 0.01,
    gyro_arw_rad_sqrt_s: 0.001,
    accel_bias_instab_mps2: 0.001,
    gyro_bias_instab_rps: 1.0e-5,
    accel_bias_tau_s: 3_600.0,
    gyro_bias_tau_s: 3_600.0,
    accel_scale_instab_ppm: nil,
    gyro_scale_instab_ppm: nil
  }

  defp nominal(t \\ 0.0),
    do: %{
      t_j2000_s: t,
      position_ecef_m: {@a_m, 0.0, 0.0},
      velocity_ecef_mps: {0.0, 0.0, 0.0},
      attitude_body_to_ecef: @identity
    }

  defp state(t \\ 0.0, variance \\ 100.0), do: Map.put(nominal(t), :covariance_diagonal, List.duplicate(variance, 15))

  defp diagonal(size, value),
    do: for(row <- 1..size, do: for(column <- 1..size, do: if(row == column, do: value, else: 0.0)))

  defp design(rows), do: for(row <- 0..(rows - 1), do: for(column <- 0..14, do: if(row == column, do: -1.0, else: 0.0)))
  defp close?(a, b, tolerance), do: abs(a - b) <= tolerance

  defp close_matrix?(a, b, tolerance),
    do: Enum.zip_with(List.flatten(a), List.flatten(b), &close?(&1, &2, tolerance)) |> Enum.all?()

  describe "updates with raw observations" do
    setup do
      sp3 = SP3.load!("test/fixtures/sp3/GBM0MGXRAP_20201770000_01D_05M_ORB_73epoch.sp3")
      t = SP3.coverage(sp3).start_j2000_s
      {:ok, interpolant} = Interpolant.from_sp3(sp3)
      {:ok, %{position_m: {x, y, z}, clock_s: clock}} = read(sp3, "G01", t)
      range = :math.sqrt((x - @a_m) ** 2 + y * y + z * z) - clock * 299_792_458.0

      {:ok,
       epoch: TightGnssEpoch.new(t, [TightGnssObservation.new("G01", range + 2.0, 10.0)]),
       sp3: sp3,
       t: t,
       wrapped: [interpolant, RinexSppSource.new(sp3)],
       function: function(&with_relativity(sp3, &1, &2))}
    end

    defp read(source, satellite, t),
      do: EphemerisSource.try_position_optional_clock_selected_at_j2000_s(source, satellite, t, t)

    # The relativistic part of a precise clock, which a function states itself.
    defp with_relativity(source, satellite, t) do
      {:ok, %{position_m: position} = state} = read(source, satellite, t)
      {:ok, %{position_m: later}} = read(source, satellite, t + 1.0e-3)
      # The binary64 time cannot hold a step of a millisecond.
      step = t + 1.0e-3 - t
      velocity = Enum.map(0..2, &((elem(later, &1) - elem(position, &1)) / step))
      dot = Enum.zip_with(Tuple.to_list(position), velocity, &(&1 * &2)) |> Enum.sum()
      {:ok, Map.put(state, :clock_relativity_s, -2.0 * dot / 299_792_458.0 ** 2)}
    end

    defp function(read) do
      {:ok, source} =
        Function.new(
          fn satellite, t, remainder ->
            case read.(satellite, t + remainder) do
              {:ok, %{} = state} -> Map.take(state, [:position_m, :clock_s, :clock_relativity_s])
              _none -> nil
            end
          end,
          time_scale: :gpst
        )

      source
    end

    defp filter(ctx, options \\ []) do
      config =
        Fusion.filter_config(@spec_values, [filter_kind: :ekf, tight: %{light_time: false, sagnac: false}] ++ options)

      {:ok, filter} = Fusion.new(state(ctx.t), config)
      filter
    end

    test "are the same over every source with the states of the product", ctx do
      run = fn source ->
        plain = filter(ctx)
        recorded = filter(ctx)
        synced = filter(ctx)
        {:ok, history} = FusionRtsHistoryBuilder.from_filter(recorded)
        {:ok, _settings} = Fusion.configure_time_sync(synced, [])

        [
          Fusion.update_tight(plain, source, ctx.epoch),
          Fusion.state(plain),
          Fusion.update_tight_recorded(recorded, source, ctx.epoch, history),
          Fusion.state(recorded),
          Fusion.update_tight_time_sync(synced, source, ctx.epoch),
          Fusion.state(synced)
        ]
      end

      expected = run.(ctx.sp3)
      assert Enum.all?(expected, &match?({:ok, _}, &1))
      assert {:ok, %{applied: true}} = hd(expected)
      for source <- ctx.wrapped, do: assert(run.(source) == expected)
      assert Fusion.update_tight(filter(ctx), :sp3, ctx.epoch) == {:error, :invalid_source}

      # The rounding of that step is all that parts the function from the product.
      for {{:ok, given}, {:ok, wanted}} <- Enum.zip(run.(ctx.function), expected), is_map_key(wanted, :nominal) do
        assert Enum.zip_with(given.nominal.position_ecef_m, wanted.nominal.position_ecef_m, &close?(&1, &2, 1.0e-5))
               |> Enum.all?()

        assert close_matrix?(given.covariance, wanted.covariance, 1.0e-9)
      end
    end

    test "let a function read the filter but not change it", ctx do
      filter = filter(ctx)
      {:ok, before} = Fusion.state(filter)
      {:ok, history} = FusionRtsHistoryBuilder.from_filter(filter)
      caller = self()

      source =
        function(fn satellite, t ->
          send(caller, {:inside, Fusion.state(filter), Fusion.update_tight(filter, ctx.sp3, ctx.epoch)})
          send(caller, {:history, Fusion.update_tight_recorded(filter(ctx), ctx.sp3, ctx.epoch, history)})
          read(ctx.sp3, satellite, t)
        end)

      assert {:ok, %{applied: true}} = Fusion.update_tight_recorded(filter, source, ctx.epoch, history)
      assert_received {:inside, {:ok, ^before}, {:error, :resource_in_use}}
      assert_received {:history, {:error, :resource_in_use}}
      refute Fusion.state(filter) == {:ok, before}
      # The update is over, so the refusal is that of a second update at one instant.
      assert {:error, {:invalid_input, "t_j2000_s", _}} = Fusion.update_tight(filter, ctx.sp3, ctx.epoch)
    end

    test "leave the filter and the history as they were when the function raises", ctx do
      filter = filter(ctx)
      {:ok, before} = Fusion.state(filter)
      {:ok, history} = FusionRtsHistoryBuilder.from_filter(filter)
      failing = function(fn _satellite, _t -> raise "no orbit" end)

      assert_raise RuntimeError, "no orbit", fn -> Fusion.update_tight(filter, failing, ctx.epoch) end
      assert_raise RuntimeError, "no orbit", fn -> Fusion.update_tight_recorded(filter, failing, ctx.epoch, history) end
      assert Fusion.state(filter) == {:ok, before}
      assert {:ok, %{applied: true}} = Fusion.update_tight_recorded(filter, ctx.sp3, ctx.epoch, history)
    end
  end

  describe "ekf_correct/5 and ukf_correct/5" do
    test "make the update of a filter with a position" do
      {:ok, filter} = Fusion.new(state(), Fusion.filter_config(@spec_values, filter_kind: :ekf))

      fix = %{
        t_j2000_s: 0.0,
        position_ecef_m: {@a_m + 1.0, 2.0, -3.0},
        covariance: diagonal(3, 4.0),
        satellites_used: 8
      }

      assert {:ok, %{applied: true}} = Fusion.update_loose(filter, fix)
      {:ok, expected} = Fusion.state(filter)

      assert {:ok, {corrected, %{applied: true} = report}} =
               Fusion.ekf_correct(state(), [1.0, 2.0, -3.0], design(3), diagonal(3, 4.0))

      gain = 100.0 / 104.0

      assert Enum.zip_with(Enum.take(report.dx, 3), [1.0, 2.0, -3.0], &close?(abs(&1), abs(&2) * gain, 1.0e-12))
             |> Enum.all?()

      for state <- [corrected, expected] do
        [x, y, z] = state.nominal.position_ecef_m
        assert close?(x, @a_m + gain, 1.0e-8) and close?(y, 2.0 * gain, 1.0e-9) and close?(z, -3.0 * gain, 1.0e-9)
        assert close?(state.covariance |> hd() |> hd(), 400.0 / 104.0, 1.0e-10)
      end

      assert {:ok, {unscented, %{applied: true}}} =
               Fusion.ukf_correct(state(), [1.0, 2.0, -3.0], design(3), diagonal(3, 4.0), alpha: 0.5)

      assert close_matrix?(unscented.covariance, corrected.covariance, 1.0e-8)

      # A state that an update returned is a state for the next.
      assert {:ok, {_state, _report}} = Fusion.ekf_correct(corrected, [0.1], design(1), [[4.0]])
    end

    test "leave the state alone where a gate refuses the rows" do
      for correct <- [&Fusion.ekf_correct/5, &Fusion.ukf_correct/5] do
        gate = [innovation_gate: %{threshold_sigma: 3.0, min_rows: 1}]
        assert {:ok, {same, %{applied: false}}} = correct.(state(), [1.0e4], design(1), [[4.0]], gate)
        assert same.nominal.position_ecef_m == [@a_m, 0.0, 0.0]
        assert same.covariance == diagonal(15, 100.0)
        joint = [joint_innovation_gate_probability: 1.0e-3]
        assert {:ok, {_state, %{applied: false}}} = correct.(state(), [1.0e4], design(1), [[4.0]], joint)
        assert {:error, _both} = correct.(state(), [1.0], design(1), [[4.0]], gate ++ joint)

        assert correct.(state(), [1.0], design(1), [[4.0]], innovation_gate: %{min_rows: 1}) ==
                 {:error, {:missing_field, :threshold_sigma}}

        assert correct.(state(), [1.0], design(1), [[4.0]], unheard_of: 1) == {:error, {:invalid_option, :unheard_of}}
        assert correct.(state(), [1.0, 2.0], design(1), [[4.0]], []) == {:error, {:dimension_mismatch, "design", 2, 1}}
        assert {:error, {:invalid_input, "design", _}} = correct.(state(), [1.0], [[:a]], [[4.0]], [])
        assert {:error, {:invalid_input, "innovation", _}} = correct.(state(), 1.0, design(1), [[4.0]], [])
      end

      assert Fusion.ekf_correct(state(), [1.0], design(1), [[4.0]], alpha: 0.5) == {:error, {:invalid_option, :alpha}}
    end

    test "joseph_covariance_update/4 is the covariance of the update" do
      {:ok, {corrected, report}} = Fusion.ekf_correct(state(), [1.0, 2.0, -3.0], design(3), diagonal(3, 4.0))

      assert {:ok, covariance} =
               Fusion.joseph_covariance_update(diagonal(15, 100.0), design(3), report.kalman_gain, diagonal(3, 4.0))

      assert close_matrix?(covariance, corrected.covariance, 1.0e-10)
      assert Fusion.joseph_covariance_update([[4.0]], [[1.0]], [[0.5]], [[4.0]]) == {:ok, [[2.0]]}
      assert {:error, _shape} = Fusion.joseph_covariance_update([[4.0]], [[1.0, 0.0]], [[0.5]], [[4.0]])
    end
  end

  describe "the error-state model" do
    test "has the parts that the single functions give" do
      force = {0.1, 0.2, 9.8}
      assert {:ok, model} = Fusion.linearize_error_state(nominal(), force, {0.0, 0.0, 0.01}, @spec_values, 0.5)
      assert length(model.system_matrix) == 15
      assert model.specific_force_ecef_mps2 == force
      # The error of the position grows by that of the velocity.
      assert model.system_matrix |> hd() |> Enum.at(3) == 1.0
      assert Fusion.error_state_transition_matrix(model.system_matrix, 0.5) == {:ok, model.transition_matrix}
      assert Fusion.error_state_process_noise(@spec_values, 0.5) == {:ok, model.process_noise}
      assert Fusion.covariance_positive_semidefinite(model.process_noise) == {:ok, true}

      turn = [{0.0, -1.0, 0.0}, {1.0, 0.0, 0.0}, {0.0, 0.0, 1.0}]
      options = [layout: :twenty_one, imu_to_body_dcm: turn]
      assert {:ok, large} = Fusion.linearize_error_state(nominal(), force, {0.0, 0.0, 0.01}, @spec_values, 0.5, options)
      assert length(large.system_matrix) == 21
      assert Fusion.error_state_process_noise(@spec_values, 0.5, :twenty_one) == {:ok, large.process_noise}
    end

    test "predicts the covariance and takes the errors out of a state" do
      # The error of the position grows by that of the velocity, and by half the square of
      # the time for one of the rate of the velocity.
      system = for row <- 0..14, do: for(column <- 0..14, do: if(column == row + 3 and row < 6, do: 1.0, else: 0.0))
      assert {:ok, transition} = Fusion.error_state_transition_matrix(system, 2.0)
      assert transition |> hd() |> Enum.take(7) == [1.0, 0.0, 0.0, 2.0, 0.0, 0.0, 2.0]

      assert {:ok, covariance} =
               Fusion.predict_error_state_covariance(diagonal(15, 1.0), transition, diagonal(15, 0.5))

      assert covariance |> hd() |> Enum.take(7) == [9.5, 0.0, 0.0, 6.0, 0.0, 0.0, 2.0]

      {:ok, {corrected, report}} = Fusion.ekf_correct(state(), [1.0, 2.0, -3.0], design(3), diagonal(3, 4.0))
      assert {:ok, applied} = Fusion.apply_error_state(nominal(), report.dx)
      assert applied.position_ecef_m == corrected.nominal.position_ecef_m
      zeros = List.duplicate(0.0, 21)
      assert {:ok, same} = Fusion.apply_error_state(nominal(), zeros, :twenty_one)
      assert same.position_ecef_m == [@a_m, 0.0, 0.0]
      assert {:error, _scale} = Fusion.apply_error_state(nominal(), List.replace_at(zeros, 20, 0.1), :twenty_one)
    end

    test "refuses what has another shape" do
      zero = {0.0, 0.0, 0.0}
      layout = {:error, {:invalid_option, :layout}}
      assert Fusion.linearize_error_state(nominal(), zero, zero, @spec_values, 1.0, layout: 15) == layout
      assert Fusion.error_state_process_noise(@spec_values, 1.0, 15) == layout
      assert Fusion.apply_error_state(nominal(), [0.0], :nine) == layout
      assert {:error, _length} = Fusion.apply_error_state(nominal(), [0.0])

      assert {:error, {:invalid_input, "specific_force_body_mps2", _}} =
               Fusion.linearize_error_state(nominal(), {0.0, 0.0}, zero, @spec_values, 1.0)

      assert {:error, {:invalid_input, "dt_s", _}} =
               Fusion.linearize_error_state(nominal(), zero, zero, @spec_values, :soon)

      assert {:error, _shape} = Fusion.error_state_transition_matrix([[0.0, 1.0]], 1.0)
      assert {:error, _shape} = Fusion.predict_error_state_covariance([[1.0]], [[1.0, 0.0]], [[1.0]])
    end
  end

  test "the covariance checks tell a rounding error from a wrong covariance" do
    assert Fusion.covariance_positive_semidefinite([[2.0, 1.0], [1.0, 2.0]]) == {:ok, true}
    assert Fusion.covariance_positive_semidefinite([[1.0, 2.0], [2.0, 1.0]]) == {:ok, false}
    assert Fusion.covariance_positive_semidefinite([[1.0, 0.5], [0.0, 1.0]]) == {:ok, false}
    assert {:ok, [[a, b], [b, c]]} = Fusion.reproject_covariance_psd([[1.0, 1.0 + 1.0e-15], [1.0, 1.0]])
    assert a * c - b * b >= -1.0e-15

    assert Fusion.reproject_covariance_psd([[1.0, 2.0], [2.0, 1.0]]) ==
             {:error, {:non_positive_semidefinite, "covariance"}}

    empty = {:error, {:invalid_input, "covariance", "must not be empty"}}
    assert Fusion.reproject_covariance_psd([]) == empty
    assert Fusion.covariance_positive_semidefinite([]) == empty

    for place <- 0..3 do
      matrices = List.replace_at([[[4.0]], [[1.0]], [[0.5]], [[4.0]]], place, [])
      assert {:error, _reason} = apply(Fusion, :joseph_covariance_update, matrices), "matrix #{place}"
    end

    for wrong <- [[[1.0, 0.0]], [[:a]], 1.0] do
      assert {:error, _reason} = Fusion.reproject_covariance_psd(wrong)
      assert {:error, _reason} = Fusion.covariance_positive_semidefinite(wrong)
    end
  end

  test "the matrices of the attitude" do
    half = :math.pi() / 2
    assert {:ok, [{c, s, 0.0}, {t, d, 0.0}, {_, _, 1.0}]} = Fusion.rodrigues_delta_dcm({0.0, 0.0, half})
    assert close?(c, 0.0, 1.0e-15) and close?(d, 0.0, 1.0e-15) and close?(s, -1.0, 1.0e-15) and close?(t, 1.0, 1.0e-15)
    assert Fusion.rodrigues_delta_dcm({0.0, 0.0, 0.0}) == {:ok, @identity}

    assert Fusion.reorthonormalize_dcm(@identity) == {:ok, @identity}
    bent = [{1.0, 1.0e-4, 0.0}, {0.0, 1.0, 0.0}, {0.0, 0.0, 1.001}]
    assert {:ok, rows} = Fusion.reorthonormalize_dcm(bent)

    for {a, i} <- Enum.with_index(rows), {b, j} <- Enum.with_index(rows) do
      dot = Enum.zip_with(Tuple.to_list(a), Tuple.to_list(b), &(&1 * &2)) |> Enum.sum()
      assert close?(dot, if(i == j, do: 1.0, else: 0.0), 1.0e-14)
    end

    assert {:error, _singular} = Fusion.reorthonormalize_dcm([{0.0, 0.0, 0.0}, {0.0, 0.0, 0.0}, {0.0, 0.0, 0.0}])
    assert {:error, {:invalid_input, "dcm", _}} = Fusion.reorthonormalize_dcm(:identity)
    assert {:error, {:invalid_input, "delta_theta_rad", _}} = Fusion.rodrigues_delta_dcm({0.0, 0.0})
  end
end

defmodule Sidereon.SourceLocalizationTest do
  use ExUnit.Case, async: true

  alias Sidereon.GeometryQuality
  alias Sidereon.SourceLocalization
  alias Sidereon.SourceLocalization.Options
  alias Sidereon.SourceLocalization.Solution

  defp arrivals(sensors, source, origin, speed) do
    Enum.map(sensors, fn sensor ->
      sensor_speed = sensor.propagation_speed_m_s || speed
      origin + distance(source, sensor.position_m) / sensor_speed
    end)
  end

  defp distance(a, b) do
    a
    |> Enum.zip(b)
    |> Enum.map(fn {x, y} -> (x - y) * (x - y) end)
    |> Enum.sum()
    |> :math.sqrt()
  end

  defp assert_vec_close(actual, expected, tol) do
    actual
    |> Enum.zip(expected)
    |> Enum.each(fn {a, e} -> assert_in_delta a, e, tol end)
  end

  test "closed-form seed and ToA solve recover a clean 3D source" do
    sensors = [
      SourceLocalization.sensor([0.0, 0.0, 0.0]),
      SourceLocalization.sensor([1200.0, 0.0, 0.0]),
      SourceLocalization.sensor([0.0, 900.0, 0.0]),
      SourceLocalization.sensor([0.0, 0.0, 700.0]),
      SourceLocalization.sensor([1100.0, 800.0, 600.0])
    ]

    source = [320.0, 260.0, 180.0]
    origin = 12.5
    speed = 343.0
    times = arrivals(sensors, source, origin, speed)

    assert {:ok, seed} = SourceLocalization.closed_form_initial_guess(sensors, times, speed)
    assert_vec_close(seed.position_m, source, 1.0e-8)
    assert_in_delta seed.origin_time_s, origin, 1.0e-10
    assert seed.residual_rms_s < 1.0e-11

    assert {:ok, solution} =
             SourceLocalization.locate_source(sensors, times, speed, timing_sigma_s: 0.001)

    assert_vec_close(solution.position_m, source, 1.0e-7)
    assert_in_delta solution.origin_time_s, origin, 1.0e-10
    assert solution.covariance != nil
    assert Enum.all?(solution.residuals, &(abs(&1.residual_s) < 1.0e-10))
    assert %GeometryQuality{} = solution.geometry_quality
  end

  test "closed-form seed recovers a clean 2D ToA source and the deprecated alias agrees" do
    sensors = [
      SourceLocalization.sensor([0.0, 0.0]),
      SourceLocalization.sensor([1000.0, 0.0]),
      SourceLocalization.sensor([0.0, 800.0]),
      SourceLocalization.sensor([900.0, 900.0])
    ]

    source = [300.0, 260.0]
    origin = 4.0
    speed = 340.0
    times = arrivals(sensors, source, origin, speed)

    assert {:ok, seed} = SourceLocalization.closed_form_initial_guess(sensors, times, speed)
    assert_vec_close(seed.position_m, source, 1.0e-8)
    assert_in_delta seed.origin_time_s, origin, 1.0e-10

    assert :erlang.apply(SourceLocalization, :chan_ho_initial_guess, [sensors, times, speed, :toa]) == {:ok, seed}
  end

  test "source solution surfaces nominal geometry quality for a balanced fixture" do
    sensors = [
      SourceLocalization.sensor([0.0, 0.0, 0.0]),
      SourceLocalization.sensor([2.0, 0.0, 0.0]),
      SourceLocalization.sensor([0.0, 2.0, 0.0]),
      SourceLocalization.sensor([0.0, 0.0, 2.0]),
      SourceLocalization.sensor([2.0, 2.0, 2.0])
    ]

    source = [0.4, 0.6, 0.5]
    origin = 1.25
    speed = 1.0
    times = arrivals(sensors, source, origin, speed)

    assert {:ok, solution} = SourceLocalization.locate_source(sensors, times, speed)

    assert {:ok, solution_without_influence} =
             SourceLocalization.locate_source(sensors, times, speed, include_influence: false)

    assert solution_without_influence.per_sensor_influence == []
    assert solution_without_influence.position_m === solution.position_m
    assert solution_without_influence.origin_time_s === solution.origin_time_s

    assert %GeometryQuality{
             tier: :nominal,
             redundancy: 1,
             rank: 4,
             raim_checkable: true,
             covariance_validated: true
           } = solution.geometry_quality
  end

  test "rank-deficient source DOP geometry returns a typed singular error" do
    sensors = [
      SourceLocalization.sensor([0.0, 0.0]),
      SourceLocalization.sensor([100.0, 0.0]),
      SourceLocalization.sensor([200.0, 0.0]),
      SourceLocalization.sensor([300.0, 0.0])
    ]

    assert SourceLocalization.source_dop(sensors, [50.0, 0.0], 300.0) == {:error, {:geometry, :singular}}
  end

  test "TDOA solve, source DOP, and CRLB match the analytic references" do
    sensors = [
      SourceLocalization.sensor([0.0, 0.0]),
      SourceLocalization.sensor([1000.0, 0.0]),
      SourceLocalization.sensor([0.0, 800.0]),
      SourceLocalization.sensor([900.0, 900.0])
    ]

    source = [300.0, 260.0]
    origin = 4.0
    speed = 340.0
    times = arrivals(sensors, source, origin, speed)

    assert {:ok, solution} =
             SourceLocalization.locate_source(sensors, times, speed,
               mode: {:tdoa, 0},
               timing_sigma_s: 0.001
             )

    assert_vec_close(solution.position_m, source, 1.0e-7)
    assert_in_delta solution.origin_time_s, origin, 1.0e-9
    assert length(solution.residuals) == length(sensors) - 1

    square_sensors = [
      SourceLocalization.sensor([100.0, 0.0]),
      SourceLocalization.sensor([-100.0, 0.0]),
      SourceLocalization.sensor([0.0, 100.0]),
      SourceLocalization.sensor([0.0, -100.0])
    ]

    assert {:ok, dop} = SourceLocalization.source_dop(square_sensors, [0.0, 0.0], 10.0)
    assert_in_delta dop.pdop, 10.0, 1.0e-12
    assert_in_delta dop.hdop, 10.0, 1.0e-12
    assert dop.vdop == 0.0
    assert_in_delta dop.tdop, 0.5, 1.0e-12
    assert_in_delta dop.gdop, :math.sqrt(100.25), 1.0e-12

    assert {:ok, crlb} = SourceLocalization.source_crlb(square_sensors, [0.0, 0.0], 10.0, 0.01)
    [[c00, _], [_, c11]] = crlb.covariance.position_m2
    assert_in_delta c00, 0.005, 1.0e-15
    assert_in_delta c11, 0.005, 1.0e-15
    assert_in_delta crlb.covariance.origin_time_s2, 0.000025, 1.0e-18
  end

  test "a solution outside the range of a double returns an error" do
    sensors = Enum.map([[0.0, 0.0], [1000.0, 0.0], [0.0, 800.0], [900.0, 900.0]], &SourceLocalization.sensor/1)
    times = [5.167613720075248, 180.0, 1.0e155, 6.580201435230742]

    assert {:error, {:invalid_input, "cost", "must be finite"}} =
             SourceLocalization.locate_source(sensors, times, 1.0e-160, mode: {:tdoa, 0}, timing_sigma_s: 0.001)
  end

  describe "locate_source_batch/4" do
    setup do
      sensors =
        Enum.map(
          [[0.0, 0.0], [410.0, 5.0], [395.0, 300.0], [-10.0, 320.0], [180.0, 140.0]],
          &SourceLocalization.sensor/1
        )

      events =
        for i <- 0..39, do: arrivals(sensors, [12.0 + 7.0 * i, 90.0 - 3.0 * i], 0.25 * i, 343.0)

      # Events that fail for reasons of their own between events that are solved.
      events =
        events
        |> List.update_at(3, &Enum.drop(&1, -1))
        |> List.replace_at(8, [1.0e308, -1.0e308, 1.0e308, -1.0e308, 0.0])
        |> List.replace_at(13, [])
        |> List.replace_at(21, [1.0e200, -1.0e200, 3.0e200, 0.0, 1.0])
        |> List.update_at(27, &(&1 ++ [1.0]))
        |> List.update_at(30, &List.update_at(&1, 4, fn time -> time + 0.5 end))
        |> List.replace_at(35, [0, 1, 2, 1, 1])

      %{sensors: sensors, events: events}
    end

    # The external term format has every bit of a float, also the sign of a zero.
    defp bits(rows), do: Enum.map(rows, &:erlang.term_to_binary/1)

    test "every row is the single solve bit for bit", %{sensors: sensors, events: events} do
      slow = List.update_at(sensors, 1, &%{&1 | propagation_speed_m_s: 300.0})

      for {sensors, opts} <- [
            {sensors, []},
            {sensors, [include_influence: false]},
            {sensors, [mode: {:tdoa, 2}]},
            {sensors, [mode: {:tdoa, 2}, include_influence: false]},
            {slow, [loss: :soft_l1, f_scale_s: 0.01, subproblem: :scipy, timing_sigma_s: 0.001]}
          ] do
        single = Enum.map(events, &SourceLocalization.locate_source(sensors, &1, 343.0, opts))

        for index <- [3, 13, 21, 27], do: assert({:error, _} = Enum.at(single, index))
        for index <- [0, 2, 4, 12, 14, 20, 22, 39], do: assert({:ok, %Solution{}} = Enum.at(single, index))
        assert single |> Enum.filter(&match?({:error, _}, &1)) |> Enum.uniq() |> length() >= 2

        for parallel <- [[], [parallel: nil], [parallel: true], [parallel: false]] do
          assert {:ok, rows} = SourceLocalization.locate_source_batch(sensors, events, 343.0, opts ++ parallel)
          assert length(rows) == length(events)
          assert bits(rows) == bits(single)
        end
      end
    end

    test "takes the options struct", %{sensors: sensors, events: events} do
      options = %Options{mode: {:tdoa, 1}, include_influence: false}
      single = Enum.map(events, &SourceLocalization.locate_source(sensors, &1, 343.0, options))
      assert {:ok, rows} = SourceLocalization.locate_source_batch(sensors, events, 343.0, options)
      assert bits(rows) == bits(single)
    end

    test "a result outside the range of a double is the error of its row" do
      sensors = Enum.map([[0.0, 0.0], [1000.0, 0.0], [0.0, 800.0], [900.0, 900.0]], &SourceLocalization.sensor/1)
      far = [5.167613720075248, 180.0, 1.0e155, 6.580201435230742]
      near = [0.0, 0.0, 0.0, 0.0]
      opts = [mode: {:tdoa, 0}, timing_sigma_s: 0.001]
      single = Enum.map([near, far, near], &SourceLocalization.locate_source(sensors, &1, 1.0e-160, opts))
      assert Enum.at(single, 1) == {:error, {:invalid_input, "cost", "must be finite"}}

      for parallel <- [true, false] do
        assert SourceLocalization.locate_source_batch(
                 sensors,
                 [near, far, near],
                 1.0e-160,
                 [parallel: parallel] ++ opts
               ) == {:ok, single}
      end
    end

    test "a fault of the shared arguments is in every row", %{sensors: sensors, events: events} do
      few = Enum.take(sensors, 2)

      for {sensors, events, speed, opts} <- [
            {sensors, events, 343.0, [timing_sigma_s: -1]},
            {sensors, events, 343.0, [mode: {:tdoa, 5}]},
            {sensors, events, -343.0, []},
            {few, Enum.map(events, &Enum.take(&1, 2)), 343.0, []}
          ],
          parallel <- [true, false] do
        single = Enum.map(events, &SourceLocalization.locate_source(sensors, &1, speed, opts))
        assert Enum.all?(single, &match?({:error, _}, &1))

        assert SourceLocalization.locate_source_batch(sensors, events, speed, [parallel: parallel] ++ opts) ==
                 {:ok, single}
      end
    end

    test "no events give no rows", %{sensors: sensors} do
      for parallel <- [true, false] do
        assert SourceLocalization.locate_source_batch(sensors, [], 343.0, parallel: parallel) == {:ok, []}
        assert SourceLocalization.locate_source_batch([], [], 0.0, parallel: parallel, timing_sigma_s: -1) == {:ok, []}
      end
    end

    test "a fault that the single call finds before the solve fails the call", %{sensors: sensors, events: events} do
      batch = &SourceLocalization.locate_source_batch(sensors, events, 343.0, &1)

      for opts <- [
            [no_such_option: 1],
            [mode: :other],
            [loss: :other],
            [f_scale_s: 0.1],
            [subproblem: :other],
            %{},
            :other
          ] do
        assert {:error, _} = error = SourceLocalization.locate_source(sensors, hd(events), 343.0, opts)
        assert batch.(opts) == error
      end

      for parallel <- [1, "true", :yes, [], 0.0] do
        assert batch.(parallel: parallel) == {:error, {:invalid_option, :parallel}}
      end

      assert SourceLocalization.locate_source(sensors, hd(events), 343.0, parallel: true) ==
               {:error, {:invalid_option, :parallel}}

      assert SourceLocalization.locate_source_batch([:other], events, 343.0) == {:error, :invalid_sensor}
    end

    test "an event that is no list of numbers fails the call", %{sensors: sensors, events: events} do
      bad = [0.0, 0.1, :nan, 0.2, 0.3]
      assert_raise ArithmeticError, fn -> SourceLocalization.locate_source(sensors, bad, 343.0) end

      assert_raise ArithmeticError, fn ->
        SourceLocalization.locate_source_batch(sensors, [hd(events), bad], 343.0)
      end

      for event <- [nil, 1.0, {0.0, 0.1}, %{}] do
        assert_raise FunctionClauseError, fn -> SourceLocalization.locate_source(sensors, event, 343.0) end

        assert_raise ArgumentError, "arrival_times_s has no list of times at index 1: #{inspect(event)}", fn ->
          SourceLocalization.locate_source_batch(sensors, [hd(events), event], 343.0)
        end
      end

      assert_raise FunctionClauseError, fn -> SourceLocalization.locate_source_batch(sensors, nil, 343.0) end
    end
  end
end

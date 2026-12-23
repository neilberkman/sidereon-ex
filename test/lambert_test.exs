defmodule Sidereon.LambertTest do
  @moduledoc """
  Lambert solver checks against a published Battin transfer case.
  """
  use ExUnit.Case

  alias Sidereon.Test.CoreGolden

  test "Battin short-way high-energy transfer matches published velocities" do
    earth_radius_km = 6378.1363
    r1 = {2.5 * earth_radius_km, 0.0, 0.0}
    r2 = {1.9151111 * earth_radius_km, 1.6069690 * earth_radius_km, 0.0}
    v1 = {0.0, 4.999792554221911, 0.0}

    {departure, arrival} = Sidereon.Lambert.solve(r1, r2, v1, 0, 1, 1, 92_854.234)
    [start, finish] = CoreGolden.load("benchmarks.json")["battin"]
    assert :erlang.term_to_binary(departure) === :erlang.term_to_binary(CoreGolden.tuple3(start))
    assert :erlang.term_to_binary(arrival) === :erlang.term_to_binary(CoreGolden.tuple3(finish))

    assert_relative(departure, {-0.8696153795282852, 6.3351545812502374, 0.0}, "departure")
    assert_relative(arrival, {-3.405994961791248, 5.41198791828363, 0.0}, "arrival")
  end

  test "reports typed Lambert failures instead of successful zero vectors" do
    cases = [
      {
        [{0.0, 0.0, 0.0}, {1.0, 0.0, 0.0}, {0.0, 1.0, 0.0}, 0, 0, 0, 1.0],
        :zero_vector,
        "position vector has near-zero magnitude"
      },
      {
        [{1.0, 0.0, 0.0}, {0.0, 1.0, 0.0}, {0.0, 1.0, 0.0}, 0, 0, 0, 0.0],
        :non_positive_time_of_flight,
        "time of flight must be strictly positive"
      },
      {
        [{1.0, 0.0, 0.0}, {1.0, 0.0, 0.0}, {0.0, 0.0, 0.0}, 0, 0, 0, 1.0],
        :degenerate_geometry,
        "transfer-plane geometry is degenerate or the revolution count is negative"
      }
    ]

    for {args, reason, message} <- cases do
      assert {:error, {^reason, ^message}} = apply(Sidereon.Lambert, :solve, args)
    end
  end

  test "the direction of energy needs revolutions to choose between" do
    solve = &Sidereon.Lambert.solve({10_000.0, 0.0, 0.0}, {0.0, 12_000.0, 500.0}, {0.0, 6.0, 0.0}, 0, &1, &2, &3)

    assert {{_, _, _}, {_, _, _}} = solve.(0, 0, 5_000.0)
    assert {:error, {:energy_without_revolutions, message}} = solve.(1, 0, 5_000.0)
    assert message =~ "nrev"

    refute solve.(0, 1, 60_000.0) == solve.(1, 1, 60_000.0)
  end

  defp assert_relative(actual, expected, label) do
    for axis <- 0..2 do
      got = elem(actual, axis)
      want = elem(expected, axis)
      scale = max(abs(want), 1.0)

      assert abs(got - want) <= 1.0e-12 * scale,
             "#{label}[#{axis}]: got #{got}, expected #{want}"
    end
  end
end

defmodule Sidereon.EventFinderTest do
  use ExUnit.Case, async: true

  alias Sidereon.EventFinder
  alias Sidereon.GNSS.Fusion

  doctest EventFinder

  @window [start_s: 0.0, end_s: 6.0, step_s: 0.1, tolerance_s: 1.0e-9]

  test "finds the crossings, extrema and state changes of a function" do
    assert {:ok, crossings} = EventFinder.crossings(&:math.sin/1, 0.5, @window)
    assert Enum.map(crossings, & &1.direction) == [:rising, :falling]
    [rising, falling] = Enum.map(crossings, & &1.time_s)
    assert_in_delta rising, :math.pi() / 6, 1.0e-8
    assert_in_delta falling, 5 * :math.pi() / 6, 1.0e-8
    assert Enum.all?(crossings, &(&1.threshold == 0.5 and abs(&1.value - 0.5) < 1.0e-8))

    assert {:ok, [%{kind: :maximum} = top, %{kind: :minimum} = bottom]} = EventFinder.extrema(&:math.sin/1, @window)
    assert_in_delta top.time_s, :math.pi() / 2, 1.0e-6
    assert_in_delta bottom.time_s, 3 * :math.pi() / 2, 1.0e-6
    assert_in_delta top.value, 1.0, 1.0e-12

    assert {:ok, changes} = EventFinder.state_changes(&(&1 > 1.5 and &1 < 4.5), @window)
    assert Enum.map(changes, &{&1.previous_state, &1.next_state}) == [{false, true}, {true, false}]
    assert_in_delta hd(changes).time_s, 1.5, 1.0e-8
  end

  test "requires the whole window and refuses one that has no search" do
    for key <- Keyword.keys(@window) do
      assert EventFinder.extrema(&:math.sin/1, Keyword.delete(@window, key)) == {:error, {:missing_field, key}}

      assert EventFinder.extrema(&:math.sin/1, Keyword.put(@window, key, "1")) == {:error, {:invalid_option, key}}
    end

    assert EventFinder.extrema(&:math.sin/1, [step: 1.0] ++ @window) == {:error, {:invalid_option, :step}}
    assert EventFinder.crossings(&:math.sin/1, :none, @window) == {:error, {:invalid_input, :threshold}}

    for change <- [[end_s: -1.0], [step_s: 0.0], [step_s: 1.0e-9], [tolerance_s: -1.0]] do
      assert {:error, {:invalid_input, field, reason}} =
               EventFinder.state_changes(&(&1 > 1.0), Keyword.merge(@window, change))

      assert is_binary(field) and is_binary(reason)
    end
  end

  test "a function that returns something else ends the search" do
    assert_raise ArgumentError, ~r/a finite number, got: :none/, fn ->
      EventFinder.crossings(fn _time -> :none end, 0.0, @window)
    end

    assert_raise ArgumentError, ~r/a boolean, got: 1/, fn -> EventFinder.state_changes(fn _time -> 1 end, @window) end
    assert_raise RuntimeError, "stop", fn -> EventFinder.extrema(fn _time -> raise "stop" end, @window) end
  end

  test "a refusal that a call inside the function returns stays a value of the function" do
    parent = self()
    refused = {:error, {:arithmetic_error, :fusion_apply_error_state}}
    outside = Fusion.apply_error_state(%{t_j2000_s: "x"}, List.duplicate(0.0, 15))
    assert outside == refused

    deep = fn deep, n, last -> if n == 0, do: last.(), else: [deep.(deep, n - 1, last)] end

    for depth <- [0, 40] do
      function = fn time ->
        result = deep.(deep, depth, fn -> Fusion.apply_error_state(%{t_j2000_s: "x"}, List.duplicate(0.0, 15)) end)
        send(parent, {:inside, List.flatten([result])})
        time - 3.0
      end

      assert {:ok, [_crossing]} = EventFinder.crossings(function, 0.0, @window)
      assert_received {:inside, [^refused]}
    end
  end

  test "a function inside a function of the caller fails as itself" do
    inner = fn _time -> raise "inner" end

    assert_raise RuntimeError, "inner", fn ->
      EventFinder.crossings(fn _time -> EventFinder.extrema(inner, @window) end, 0.0, @window)
    end
  end

  test "messages that wait in the mailbox do not slow the function down" do
    search = fn ->
      {microseconds, {:ok, _crossings}} =
        :timer.tc(fn -> EventFinder.crossings(&:math.sin/1, 0.5, Keyword.put(@window, :step_s, 0.01)) end)

      microseconds
    end

    alone = Enum.min(for _ <- 1..3, do: search.())
    for number <- 1..100_000, do: send(self(), {:waiting, number})
    waiting = Enum.min(for _ <- 1..3, do: search.())

    # A receive that looks at the older messages first takes some forty times as long.
    assert waiting < 10 * alone + 20_000
    assert_received {:waiting, 1}
  end

  test "halves an interval around a zero" do
    line = &(&1 - 0.3)
    assert EventFinder.bisect(line, 0.0, 1.0, iterations: 0) == {:ok, 0.5}
    assert EventFinder.bisect(line, 0.0, 1.0, iterations: 2) == {:ok, 0.375}
    assert {:ok, zero} = EventFinder.bisect(line, 0.0, 1.0, tolerance: 1.0e-9)
    assert_in_delta zero, 0.3, 1.0e-9
    # The interval between two neighboring floats ends the search.
    assert {:ok, zero} = EventFinder.bisect(line, 0.0, 1.0, tolerance: 0)
    assert_in_delta zero, 0.3, 1.0e-15

    assert EventFinder.bisect(line, 0.5, 1.0, iterations: 5) == {:error, :not_bracketed}
    assert EventFinder.bisect(line, 0.0, 1.0, []) == {:error, {:missing_field, :tolerance}}
    assert EventFinder.bisect(line, 0.0, 1.0, tolerance: -1.0) == {:error, {:invalid_option, :tolerance}}
    assert EventFinder.bisect(line, 0.0, 1.0, iterations: -1) == {:error, {:invalid_option, :iterations}}

    assert EventFinder.bisect(line, 0.0, 1.0, iterations: 1, tolerance: 1.0) ==
             {:error, {:incompatible_options, [:iterations, :tolerance]}}

    assert EventFinder.bisect(line, :low, 1.0, iterations: 1) == {:error, {:invalid_input, :low}}
    assert EventFinder.sign_change_bracketed(-1, 2.0) == {:ok, true}
    assert EventFinder.sign_change_bracketed(1, 2.0) == {:ok, false}
    assert EventFinder.sign_change_bracketed(nil, 2.0) == {:error, {:invalid_input, :first}}
  end
end

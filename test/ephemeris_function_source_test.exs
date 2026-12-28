defmodule Sidereon.EphemerisFunctionSourceTest do
  @moduledoc """
  A function of the caller and ionosphere coefficients of the caller as ephemeris
  sources: the solves give what they give over the product behind them, and a failure of
  the function ends the call and nothing else.
  """
  use ExUnit.Case, async: false

  alias Sidereon.GNSS.Broadcast
  alias Sidereon.GNSS.DGNSS
  alias Sidereon.GNSS.EphemerisSource
  alias Sidereon.GNSS.EphemerisSource.Function
  alias Sidereon.GNSS.EphemerisSource.WithIonosphere
  alias Sidereon.GNSS.Positioning
  alias Sidereon.GNSS.PreciseEphemeris.Interpolant
  alias Sidereon.GNSS.PredictionQuality
  alias Sidereon.GNSS.PredictionQuality.PredictionSpan
  alias Sidereon.GNSS.QC
  alias Sidereon.GNSS.RINEX.Observations
  alias Sidereon.GNSS.SP3
  alias Sidereon.GNSS.SPP
  alias Sidereon.GNSS.SPP.RinexSppSource
  alias Sidereon.GNSS.StaticPositioning
  alias Sidereon.GNSS.Velocity
  alias Sidereon.NIF

  @fixtures Path.join(__DIR__, "fixtures")
  @epoch ~N[2020-06-25 00:00:00]
  @c_m_s 299_792_458.0
  @plain [ionosphere: false, troposphere: false]

  setup_all do
    nav = Broadcast.load!(Path.join(@fixtures, "nav/ESBC00DNK_R_20201770000_01D_MN.rnx"))
    obs = Observations.load!(Path.join(@fixtures, "obs/ESBC00DNK_R_20201770000_01D_30S_MO_trim.rnx"))
    sp3 = SP3.load!(Path.join(@fixtures, "sp3/COD0MGXFIN_20201770000_01D_05M_ORB.SP3"))
    {:ok, [first | _] = epochs} = SPP.spp_inputs_from_rinex_obs(nav, obs, codes: %{"G" => ["C1C"]})

    {:ok,
     nav: nav,
     obs: obs,
     sp3: sp3,
     function: function(sp3),
     epochs: epochs,
     rows: Enum.filter(first.observations, &match?({"G" <> _, _}, &1)),
     guess: first.initial_guess}
  end

  # The states of `product` as a function that calls the package itself.
  defp function(product, opts \\ [time_scale: :gpst]) do
    {:ok, source} = Function.new(&state(product, &1, &2 + &3), opts)
    source
  end

  defp state(product, satellite, t) do
    with %{position_m: position, clock_s: clock} when is_float(clock) <- read(product, satellite, t),
         %{position_m: later} <- read(product, satellite, t + 1.0e-3) do
      velocity = 0..2 |> Enum.map(&((elem(later, &1) - elem(position, &1)) / 1.0e-3)) |> List.to_tuple()
      %{position_m: position, clock_s: clock, clock_relativity_s: -2.0 * dot(position, velocity) / @c_m_s ** 2}
    else
      _none -> nil
    end
  end

  defp read(product, satellite, t) do
    case EphemerisSource.try_position_optional_clock_selected_at_j2000_s(product, satellite, t, t) do
      {:ok, state} -> state
      {:error, _reason} -> nil
    end
  end

  defp dot({a, b, c}, {x, y, z}), do: a * x + b * y + c * z

  # The product is read at a time rounded to 1.2e-7 s, in which a satellite moves 0.4 mm.
  defp assert_same_place(%{x_m: x, y_m: y, z_m: z}, other) do
    assert_in_delta x, other.x_m, 2.0e-3
    assert_in_delta y, other.y_m, 2.0e-3
    assert_in_delta z, other.z_m, 2.0e-3
  end

  defp place(%{solution: %{position: position}}), do: position
  defp place(%{position: position}), do: position

  defp settle(tries \\ 200) do
    cond do
      NIF.callback_running() == 0 -> :ok
      tries == 0 -> flunk("#{NIF.callback_running()} calculations are still there")
      true -> Process.sleep(10) && settle(tries - 1)
    end
  end

  describe "a function of the caller" do
    test "gives the solves of the product behind it", ctx do
      opts = [initial_guess: ctx.guess] ++ @plain
      assert {:ok, product} = Positioning.solve(ctx.sp3, ctx.rows, @epoch, opts)
      assert {:ok, function} = Positioning.solve(ctx.function, ctx.rows, @epoch, opts)
      assert function.used_sats == product.used_sats
      assert_same_place(function.position, product.position)

      base = {product.position.x_m, product.position.y_m, product.position.z_m}

      solves = [
        &Positioning.solve_with_placement_pseudoranges(&1, ctx.rows, Map.new(ctx.rows), @epoch, opts),
        &DGNSS.position(&1, base, ctx.rows, ctx.rows, @epoch, initial_guess: ctx.guess),
        &QC.fde(&1, ctx.rows, @epoch, opts),
        &StaticPositioning.solve(&1, [%{epoch: @epoch, observations: ctx.rows}], @plain),
        &with(
          {:ok, [ok: solution]} <- Positioning.solve_batch(&1, [{ctx.rows, @epoch}], opts),
          do: {:ok, solution}
        )
      ]

      for solve <- solves do
        assert {:ok, expected} = solve.(ctx.sp3)
        assert {:ok, found} = solve.(ctx.function)
        assert_same_place(place(found), place(expected))
      end
    end

    test "gives the velocity of the product behind it", ctx do
      {:ok, fix} = Positioning.solve(ctx.sp3, ctx.rows, @epoch, [initial_guess: ctx.guess] ++ @plain)
      rates = for {satellite, _range} <- ctx.rows, do: {satellite, 100.0}
      assert {:ok, product} = Velocity.solve(ctx.sp3, rates, @epoch, fix.position)
      assert {:ok, function} = Velocity.solve(ctx.function, rates, @epoch, fix.position)
      for axis <- 0..2, do: assert_in_delta(elem(function.velocity_m_s, axis), elem(product.velocity_m_s, axis), 1.0e-3)
    end

    test "serves the solves over observation files with its time scale", ctx do
      assert SPP.rinex_spp_receive_time_scale(ctx.function) == "GPST"
      codes = [codes: %{"G" => ["C1C"]}] ++ @plain
      assert {:ok, [_ | _] = expected} = SPP.solve_spp_from_rinex_obs(ctx.sp3, ctx.obs, codes)
      assert {:ok, found} = SPP.solve_spp_from_rinex_obs(ctx.function, ctx.obs, codes)
      assert length(found) == length(expected)
    end

    test "gets the time in two parts and runs in the calling process", ctx do
      Process.put(:marker, :here)
      caller = self()

      {:ok, source} =
        Function.new(fn satellite, t, remainder ->
          send(caller, {:asked, self(), Process.get(:marker), remainder})
          state(ctx.sp3, satellite, t + remainder)
        end)

      assert {:ok, _solution} =
               Positioning.solve(source, ctx.rows, @epoch, [initial_guess: ctx.guess] ++ @plain)

      assert_received {:asked, ^caller, :here, _remainder}
      asked = asked()
      assert asked != []

      assert Enum.all?(asked, fn {:asked, pid, marker, remainder} ->
               {pid, marker} == {caller, :here} and abs(remainder) < 1.0e-6
             end)

      assert Enum.any?(asked, fn {:asked, _pid, _marker, remainder} -> remainder != 0.0 end)
      settle()
    end

    test "can make a solve with a function of its own", ctx do
      opts = [initial_guess: ctx.guess] ++ @plain

      {:ok, outer} =
        Function.new(fn satellite, t, remainder ->
          {:ok, _solution} = Positioning.solve(ctx.function, ctx.rows, @epoch, opts)
          state(ctx.sp3, satellite, t + remainder)
        end)

      assert {:ok, state} = EphemerisSource.try_position_optional_clock_selected_at_j2000_s(outer, "G01", 6.0e8, 6.0e8)
      assert is_nil(state)
      {satellite, _range} = hd(ctx.rows)
      t = 646_315_200.0

      assert {:ok, %{clock_s: _}} =
               EphemerisSource.try_position_optional_clock_selected_at_j2000_s(outer, satellite, t, t)

      for id <- ["X1", "G", :G01] do
        assert EphemerisSource.try_position_optional_clock_selected_at_j2000_s(outer, id, t, t) ==
                 {:error, {:bad_sat_id, id}}
      end
    end

    test "passes its failure on as it was and leaves nothing behind", ctx do
      opts = [initial_guess: ctx.guess] ++ @plain

      solve = fn failure ->
        {:ok, source} = Function.new(fn _satellite, _t, _remainder -> failure.() end)
        Positioning.solve(source, ctx.rows, @epoch, opts)
      end

      zero = String.to_integer("0")
      assert_raise RuntimeError, "no orbit", fn -> solve.(fn -> raise "no orbit" end) end
      assert_raise ArithmeticError, fn -> solve.(fn -> 1 / zero end) end
      assert_raise ArgumentError, fn -> solve.(fn -> :erlang.error(:badarg) end) end

      assert %ErlangError{original: :own_reason} =
               catch_error_struct(fn -> solve.(fn -> :erlang.error(:own_reason) end) end)

      assert catch_throw(solve.(fn -> throw(:over) end)) == :over
      assert catch_exit(solve.(fn -> exit(:gone) end)) == :gone

      deep = fn deep, n -> if n == 0, do: 1 / zero, else: 1 + deep.(deep, n - 1) end
      assert_raise ArithmeticError, fn -> solve.(fn -> deep.(deep, 40) end) end

      for wrong <- [
            :orbit,
            %{},
            %{position_m: {1, 2}},
            %{position_m: {1, 2, 3}, clock: 0},
            %{position_m: {1, 2, 3}, variance_m2: -1}
          ] do
        assert_raise ArgumentError, ~r/state function/, fn -> solve.(fn -> wrong end) end
      end

      # The solve over an observation file, whose own failures come back as errors.
      {:ok, source} = Function.new(fn _satellite, _t, _remainder -> raise ArgumentError, "no orbit" end)
      assert_raise ArgumentError, "no orbit", fn -> SPP.solve_spp_from_rinex_obs(source, ctx.obs, @plain) end

      settle()
      refute_received _message
    end

    test "ends with the process that made the call", ctx do
      test = self()

      {:ok, source} =
        Function.new(fn _satellite, _t, _remainder ->
          send(test, :asked)
          Process.sleep(:infinity)
        end)

      {pid, monitor} =
        spawn_monitor(fn -> Positioning.solve(source, ctx.rows, @epoch, [initial_guess: ctx.guess] ++ @plain) end)

      assert_receive :asked, 5_000
      assert NIF.callback_running() == 1
      Process.exit(pid, :kill)
      assert_receive {:DOWN, ^monitor, :process, ^pid, :killed}
      settle()
    end

    test "refuses what it cannot use" do
      assert Function.new(fn _satellite -> nil end) == {:error, {:invalid_option, :state}}
      state = fn _satellite, _t, _remainder -> nil end
      assert Function.new(state, time_scale: :local) == {:error, {:invalid_option, :time_scale}}

      assert Function.new(state, clock_includes_relativity: 1) ==
               {:error, {:invalid_option, :clock_includes_relativity}}

      assert Function.new(state, clock: true) == {:error, {:invalid_option, :clock}}
    end
  end

  describe "ionosphere coefficients of the caller" do
    @gps %{alpha: {4.6566e-9, 1.4901e-8, -5.9605e-8, -1.1921e-7}, beta: {81_920.0, 98_304.0, -65_536.0, -524_290.0}}

    test "take the place of the option, over any source", ctx do
      opts = [initial_guess: ctx.guess, ionosphere: true, troposphere: false]
      stated = [klobuchar_alpha: @gps.alpha, klobuchar_beta: @gps.beta] ++ opts

      for source <- [ctx.sp3, ctx.function, RinexSppSource.with_broadcast_context(ctx.sp3, ctx.nav)] do
        {:ok, with_sets} = WithIonosphere.new(source, gps: @gps)
        assert {:ok, expected} = Positioning.solve(source, ctx.rows, @epoch, stated)
        assert {:ok, found} = Positioning.solve(with_sets, ctx.rows, @epoch, opts)
        assert found.position == expected.position
      end
    end

    test "take the place of those of a navigation product", ctx do
      opts = [initial_guess: ctx.guess, ionosphere: true, troposphere: false]
      {:ok, own} = Broadcast.iono_corrections_at(ctx.nav, @epoch)
      {:ok, same} = WithIonosphere.new(ctx.nav, gps: own.gps)
      {:ok, other} = WithIonosphere.new(ctx.nav, gps: %{alpha: {5.0e-8, 0, 0, 0}, beta: {1.0e6, 0, 0, 0}})
      assert {:ok, plain} = Positioning.solve(ctx.nav, ctx.rows, @epoch, opts)
      assert {:ok, ^plain} = Positioning.solve(same, ctx.rows, @epoch, opts)
      assert {:ok, changed} = Positioning.solve(other, ctx.rows, @epoch, opts)
      assert changed.position != plain.position
    end

    test "leave the predicted ranges and rates as they are", ctx do
      zeros = {0.0, 0.0, 0.0, 0.0}
      {:ok, wrapped} = WithIonosphere.new(ctx.sp3, gps: %{alpha: zeros, beta: zeros})
      {:ok, base} = Positioning.solve(ctx.sp3, ctx.rows, @epoch, [initial_guess: ctx.guess] ++ @plain)

      rates =
        for {satellite, _range} <- ctx.rows, do: {satellite, 100.0 * String.to_integer(binary_part(satellite, 1, 2))}

      dopplers = for {satellite, rate} <- rates, do: {satellite, rate, 1_575_420_000.0}

      solves = [
        &Velocity.solve(&1, rates, @epoch, base.position),
        &Positioning.solve_with_doppler(&1, ctx.rows, dopplers, @epoch, [initial_guess: ctx.guess] ++ @plain),
        &DGNSS.position(&1, base.position, ctx.rows, ctx.rows, @epoch, initial_guess: ctx.guess)
      ]

      for solve <- solves do
        assert {:ok, _} = expected = solve.(ctx.sp3)
        for source <- [wrapped, RinexSppSource.new(ctx.sp3)], do: assert(solve.(source) == expected)
      end

      # The group delays of the navigation product go into the pseudoranges as in `solve/4`.
      paired = RinexSppSource.with_broadcast_context(ctx.sp3, ctx.nav)
      opts = [initial_guess: ctx.guess] ++ @plain
      assert {:ok, both} = Positioning.solve_with_doppler(paired, ctx.rows, dopplers, @epoch, opts)
      assert {:ok, position} = Positioning.solve(paired, ctx.rows, @epoch, opts)
      assert both.receiver.position == position.position
      assert both.receiver.position != base.position
    end

    test "are wrapped once", ctx do
      {:ok, first} = WithIonosphere.new(ctx.sp3, gps: @gps)
      {:ok, second} = WithIonosphere.new(first, beidou: @gps)
      assert second.source == ctx.sp3
      assert Map.keys(second.sets) == [:beidou]
      nested = %{second | source: first}
      assert EphemerisSource.to_nif_term(nested) == {:error, :invalid_source}
      assert EphemerisSource.to_nif_term(RinexSppSource.new(first)) == {:error, :invalid_source}
    end

    test "are refused when they are not usable", ctx do
      new = &WithIonosphere.new(ctx.sp3, &1)
      assert new.([]) == {:error, {:missing_field, :gps}}
      assert new.(gps: nil) == {:error, {:missing_field, :gps}}
      assert new.(klobuchar: @gps) == {:error, {:invalid_option, :klobuchar}}
      assert new.(gps: %{alpha: {1, 2, 3}, beta: @gps.beta}) == {:error, {:invalid_option, :gps}}
      assert new.(navic_l1: @gps) == {:error, {:invalid_option, :navic_l1}}
      area = %{longitude_deg: {90, 60}, latitude_deg: {0, 40}}
      assert new.(navic_l1: Map.merge(@gps, area)) == {:error, {:invalid_option, :navic_l1}}
      assert {:ok, _source} = new.(navic_l1: Map.merge(@gps, %{area | longitude_deg: {60, 90}}), galileo: {30, 0, 0})
      assert WithIonosphere.new(:sp3, gps: @gps) == {:error, :invalid_source}
    end
  end

  test "a function may use the mapped store that the call reads", ctx do
    {:ok, bytes} = Interpolant.artifact_bytes(ctx.sp3)
    {:ok, mapped} = Interpolant.open(bytes)
    parent = self()

    {:ok, later} =
      Function.new(
        fn satellite, t, _remainder ->
          read = Interpolant.observable_states_at_j2000_s_detailed(mapped, [satellite], [t], extrapolate: true)
          send(parent, {:read, elem(read, 0)})
          state(mapped, satellite, t)
        end,
        time_scale: :gpst
      )

    {:ok, span} = PredictionSpan.new(646_315_200.0, 646_316_100.0, 300.0)
    compare = fn -> PredictionQuality.prediction_continuity(mapped, later, ["G05"], span) end
    assert {:ok, {:ok, report}} = compare |> Task.async() |> Task.yield(20_000)
    assert [%{satellite: "G05", overlap_epochs: 4}] = report.per_satellite
    assert_received {:read, :ok}
  end

  defp asked do
    receive do
      {:asked, _pid, _marker, _remainder} = message -> [message | asked()]
    after
      0 -> []
    end
  end

  defp catch_error_struct(fun) do
    fun.()
  rescue
    error -> error
  end
end

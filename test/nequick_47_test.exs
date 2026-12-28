defmodule Sidereon.Nequick47Test do
  @moduledoc """
  The arithmetic of NeQuick-G: the direct calls and every kind of solve that
  evaluates it have the exact bits of the engine by default and its fast bits with
  `nequick_g_arithmetic: :fast`.
  """
  use ExUnit.Case, async: true

  alias Sidereon.GNSS.Broadcast
  alias Sidereon.GNSS.DGNSS
  alias Sidereon.GNSS.Ionosphere
  alias Sidereon.GNSS.Positioning
  alias Sidereon.GNSS.Positioning.RtklibSppError
  alias Sidereon.GNSS.QC
  alias Sidereon.GNSS.RINEX.Observations
  alias Sidereon.GNSS.SBAS
  alias Sidereon.GNSS.SP3
  alias Sidereon.GNSS.SPP
  alias Sidereon.GNSS.SSR
  alias Sidereon.GNSS.StaticPositioning
  alias Sidereon.GNSS.Time.ExactEpoch
  alias Sidereon.GNSS.Time.RtklibEpoch
  alias Sidereon.Test.CoreGolden

  @nav Path.join(__DIR__, "fixtures/nav/ESBC00DNK_R_20201770000_01D_MN.rnx")
  @obs Path.join(__DIR__, "fixtures/obs/ESBC00DNK_R_20201770000_01D_30S_MO_trim.rnx")
  @orbit Path.join(__DIR__, "fixtures/sp3/COD0MGXFIN_20201770000_01D_05M_ORB.SP3")
  @nav_ai0 "GAL    2.8250e+01"

  # Each choice of the option with the engine's arithmetic.
  @choices [
    {[], "exact"},
    {[nequick_g_arithmetic: :exact], "exact"},
    {[nequick_g_arithmetic: :fast], "fast"}
  ]

  setup_all do
    golden = CoreGolden.load("nequick_47.json")
    nav_text = File.read!(@nav)
    nav = Broadcast.load!(@nav)
    obs = Observations.load!(@obs)

    # The values were recorded with the troposphere and the record selection of RTKLIB.
    {:ok, epochs} =
      SPP.spp_inputs_from_rinex_obs(nav, obs, galileo_ionosphere: :nequick_g, satellites: golden["satellites"])

    [first, second | _] = epochs
    gps = Broadcast.iono_corrections(nav).gps

    opts = [
      ionosphere: true,
      troposphere: true,
      troposphere_model: :rtklib,
      klobuchar_alpha: gps.alpha,
      klobuchar_beta: gps.beta,
      initial_guess: first.initial_guess
    ]

    {:ok, golden: golden, nav_text: nav_text, obs: obs, first: first, second: second, opts: opts}
  end

  defp nav_with(text, %{"ai0_text" => ai0}) do
    {:ok, nav} =
      text
      |> String.replace(@nav_ai0, "GAL    " <> ai0, global: false)
      |> Broadcast.parse(selection_policy: :rtklib_nearest_reference)

    nav
  end

  # A broadcast source with the coefficients of `row`, and its options.
  defp broadcast(c, kind) do
    row = c.golden["broadcast"][kind]
    {row, nav_with(c.nav_text, row), [galileo_ionosphere: :nequick_g] ++ c.opts}
  end

  # The same for an SP3 source.
  defp sp3(c, kind) do
    row = c.golden["sp3"][kind]
    {:ok, sp3} = SP3.load(@orbit)
    coeffs = %{c.first.galileo_nequick | ai0: CoreGolden.f(row["ai0"])}
    {row, sp3, [galileo_nequick: coeffs] ++ c.opts}
  end

  defp solution_values(solution) do
    p = solution.position
    [p.x_m, p.y_m, p.z_m, solution.rx_clock_s | solution.residuals_m]
  end

  defp assert_bits(values, expected, label) do
    assert Enum.map(values, &CoreGolden.bits/1) == Enum.map(expected, &CoreGolden.bits/1), label
  end

  # The robust solves were recorded with the trust-region step of SciPy. The step of
  # MINPACK goes another way to the same minimum, up to 0.6 mm from there in the
  # measurements of sidereon-core and less than 0.4 mm in these cases, and these solves
  # have no option for the step. The fast and the exact arithmetic are closer than that,
  # so the two are told apart by their bits.
  defp assert_near([x, y, z, clock | residuals], expected, label) do
    [ex, ey, ez, expected_clock | expected_residuals] = CoreGolden.f(expected)
    metres = Enum.zip([x, y, z | residuals], [ex, ey, ez | expected_residuals])
    assert length(residuals) == length(expected_residuals), label
    for {value, golden} <- metres, do: assert_in_delta(value, golden, 4.0e-4, label)
    assert_in_delta clock, expected_clock, 4.0e-4 / 299_792_458.0, label
  end

  # Solve with each choice of the option. `solve` returns the values.
  defp assert_choices(row, label, solve, compare \\ &assert_bits/3) do
    assert row["exact"] != row["fast"]

    for {choice, arithmetic} <- @choices do
      compare.(solve.(choice), row[arithmetic], "#{label} #{inspect(choice)}")
    end
  end

  @coeffs %{ai0: 236.831641, ai1: -0.39362878, ai2: 0.00402826613}
  @ray %{
    month: 4,
    utc_hours: 0.0,
    station_lon_deg: 297.66,
    station_lat_deg: 82.49,
    station_height_m: 78.11,
    satellite_lon_deg: 8.23,
    satellite_lat_deg: 54.29,
    satellite_height_m: 20_281_546.18
  }
  @e1_hz 1_575_420_000.0

  test "slant TEC and delay", %{golden: golden} do
    assert_choices(golden["direct"], "direct", fn choice ->
      assert {:ok, stec} = Ionosphere.nequick_g_stec(@coeffs, @ray, choice)
      assert {:ok, delay} = Ionosphere.nequick_g_delay(@coeffs, @ray, @e1_hz, choice)
      [stec, delay]
    end)

    assert Ionosphere.nequick_g_stec(@coeffs, @ray) == Ionosphere.nequick_g_stec(@coeffs, @ray, [])
    assert Ionosphere.nequick_g_delay(@coeffs, @ray, @e1_hz) == Ionosphere.nequick_g_delay(@coeffs, @ray, @e1_hz, [])

    unstated = [nequick_g_arithmetic: nil]
    assert Ionosphere.nequick_g_stec(@coeffs, @ray) == Ionosphere.nequick_g_stec(@coeffs, @ray, unstated)

    for {opts, key} <- [
          {[nequick_g_arithmetic: :quick], :nequick_g_arithmetic},
          {[arithmetic: :fast], :arithmetic}
        ] do
      assert {:error, {:invalid_option, ^key}} = Ionosphere.nequick_g_stec(@coeffs, @ray, opts)
      assert {:error, {:invalid_option, ^key}} = Ionosphere.nequick_g_delay(@coeffs, @ray, @e1_hz, opts)
    end
  end

  defp exact_epoch(%{epoch: {{y, m, d}, {h, min, s}}}) do
    {:ok, exact} = ExactEpoch.from_civil(y, m, d, h, min, s)
    exact
  end

  test "single-point solves at civil and exact epochs, with fallback and in a batch", c do
    %{observations: rows, epoch: epoch} = c.first
    exact = exact_epoch(c.first)

    {row, nav, opts} = broadcast(c, "single")

    for {name, solve} <- [
          civil: &Positioning.solve_broadcast(nav, rows, epoch, &1),
          exact: &Positioning.solve_at_exact_epoch(nav, rows, epoch, exact, &1),
          fallback: fn opts ->
            with {:ok, sourced} <- Positioning.solve_with_fallback([], nav, rows, epoch, opts) do
              {:ok, sourced.solution}
            end
          end
        ] do
      assert_choices(row, "broadcast #{name}", fn choice ->
        assert {:ok, solution} = solve.(choice ++ opts)
        solution_values(solution)
      end)
    end

    {row, sp3, opts} = sp3(c, "single")

    for {name, solve} <- [
          civil: &Positioning.solve(sp3, rows, epoch, &1),
          exact: &Positioning.solve_at_exact_epoch(sp3, rows, epoch, exact, &1),
          fallback: fn opts ->
            with {:ok, sourced} <- Positioning.solve_with_fallback([sp3], nav, rows, epoch, opts) do
              assert {:precise, _} = sourced.source
              {:ok, sourced.solution}
            end
          end
        ] do
      assert_choices(row, "sp3 #{name}", fn choice ->
        assert {:ok, solution} = solve.(choice ++ opts)
        solution_values(solution)
      end)
    end

    # The epochs of a batch may differ in the arithmetic, and keep their order.
    for parallel <- [true, false] do
      fast = [nequick_g_arithmetic: :fast]
      requests = [{rows, epoch}, {rows, epoch, fast}, {[], epoch}, {rows, epoch, [nequick_g_arithmetic: :exact]}]

      assert {:ok, [first, second, {:error, _}, fourth]} =
               Positioning.solve_batch(sp3, requests, [parallel: parallel] ++ opts)

      for {{:ok, solution}, arithmetic} <- [{first, "exact"}, {second, "fast"}, {fourth, "exact"}] do
        assert_bits(solution_values(solution), row[arithmetic], "batch #{arithmetic}")
      end

      assert {:ok, [{:ok, solution}]} =
               Positioning.solve_batch(sp3, [{rows, epoch}], [parallel: parallel] ++ fast ++ opts)

      assert_bits(solution_values(solution), row["fast"], "batch-wide fast")
    end
  end

  test "Doppler, placement and fault-exclusion solves", c do
    %{observations: rows, epoch: epoch} = c.first

    for {name, side} <- [{"broadcast", &broadcast/2}, {"sp3", &sp3/2}],
        {kind, solve} <- [
          {"doppler", &Positioning.solve_with_doppler(&1, rows, [], epoch, &2)},
          {"placement", &Positioning.solve_with_placement_pseudoranges(&1, rows, rows, epoch, &2)},
          {"fde", &QC.fde(&1, rows, epoch, &2)},
          {"robust_fde", &QC.robust_fde(&1, rows, epoch, &2)}
        ] do
      {row, source, opts} = side.(c, kind)
      compare = if kind == "robust_fde", do: &assert_near/3, else: &assert_bits/3

      values = fn choice ->
        assert {:ok, result} = solve.(source, choice ++ opts)

        solution =
          case kind do
            "doppler" -> result.receiver
            "placement" -> result
            _ -> result.solution
          end

        solution_values(solution)
      end

      assert_choices(row, "#{name} #{kind}", values, compare)
      assert values.([]) == values.(nequick_g_arithmetic: :exact)
      refute values.([]) == values.(nequick_g_arithmetic: :fast)
    end
  end

  @tag timeout: 300_000
  test "static solves", c do
    epochs = for input <- [c.first, c.second], do: {input.observations, input.epoch}
    {x, y, z, _} = c.first.initial_guess

    for {name, side} <- [{"broadcast", &broadcast/2}, {"sp3", &sp3/2}] do
      {row, source, opts} = side.(c, "static")
      opts = [initial_position: {x, y, z}] ++ Keyword.delete(opts, :initial_guess)

      for {choice, arithmetic} <- [{[], "exact"}, {[nequick_g_arithmetic: :fast], "fast"}] do
        assert {:ok, solution} = StaticPositioning.solve(source, epochs, choice ++ opts)
        p = solution.position
        clocks = Enum.map(solution.per_epoch_clock, & &1.clock_s)
        assert_bits([p.x_m, p.y_m, p.z_m | clocks], row[arithmetic], "static #{name} #{arithmetic}")
      end

      # The epochs share one source and so one arithmetic.
      [{rows, epoch} | others] = epochs
      stated = [{rows, epoch, [nequick_g_arithmetic: :fast]} | others]

      assert StaticPositioning.solve(source, stated, opts) ==
               StaticPositioning.solve(source, epochs, [nequick_g_arithmetic: :fast] ++ opts)

      assert {:error, {:unsupported_option, :nequick_g_arithmetic}} =
               StaticPositioning.solve(source, stated, [nequick_g_arithmetic: :exact] ++ opts)
    end
  end

  test "solves with SSR and SBAS corrections", c do
    %{observations: rows, epoch: epoch} = c.first
    exact = exact_epoch(c.first)

    {row, nav, opts} = broadcast(c, "ssr")

    assert_choices(row, "ssr", fn choice ->
      opts = [fallback_to_broadcast: true] ++ choice ++ opts
      assert {:ok, solution} = Positioning.solve_ssr_at_exact_epoch(nav, SSR.new(), rows, epoch, exact, opts)
      solution_values(solution)
    end)

    {row, nav, opts} = broadcast(c, "sbas")

    for solve <- [
          &SBAS.solve_broadcast(nav, SBAS.new(), "S120", rows, epoch, &1),
          &SBAS.solve_broadcast_at_exact_epoch(nav, SBAS.new(), "S120", rows, epoch, exact, &1)
        ] do
      assert_choices(row, "sbas", fn choice ->
        assert {:ok, solution} = solve.(choice ++ opts)
        solution_values(solution)
      end)

      # A store without a grid has no variance to model.
      assert solve.([sbas_iono_variance_model: :do229] ++ opts) ==
               {:error, {:invalid_option, :sbas_iono_variance_model}}
    end
  end

  test "RINEX solves, whose assembled inputs do not carry the arithmetic", c do
    row = c.golden["broadcast"]["rinex"]
    nav = nav_with(c.nav_text, row)
    opts = [galileo_ionosphere: :nequick_g, troposphere_model: :rtklib, satellites: c.golden["satellites"]]

    assert_choices(row, "rinex", fn choice ->
      assert {:ok, [%{solution: {:ok, solution}} | _]} = SPP.solve_spp_from_rinex_obs(nav, c.obs, choice ++ opts)
      solution_values(solution)
    end)

    assert {:ok, exact} = SPP.spp_inputs_from_rinex_obs(nav, c.obs, opts)
    assert {:ok, fast} = SPP.spp_inputs_from_rinex_obs(nav, c.obs, [nequick_g_arithmetic: :fast] ++ opts)
    assert exact == fast
    assert hd(fast).galileo_ionosphere == :nequick_g
  end

  test "the fast arithmetic is refused without NeQuick-G", c do
    %{observations: rows, epoch: epoch} = c.first
    nav = Broadcast.load!(@nav)
    {:ok, sp3} = SP3.load(@orbit)

    gps = [galileo_ionosphere: :gps_klobuchar]

    for solve <- [
          &Positioning.solve(nav, rows, epoch, gps ++ &1),
          &Positioning.solve(nav, rows, epoch, gps ++ Keyword.take(&1, [:initial_guess, :nequick_g_arithmetic])),
          &Positioning.solve(sp3, rows, epoch, &1),
          &SPP.solve_spp_from_rinex_obs(nav, c.obs, gps ++ Keyword.take(&1, [:nequick_g_arithmetic]))
        ] do
      assert {:ok, _} = result = solve.(c.opts)
      assert solve.([nequick_g_arithmetic: :exact] ++ c.opts) == result

      # The refusal names the correction where that is off, and the setting where it is on.
      assert solve.([nequick_g_arithmetic: :fast] ++ c.opts) in [
               {:error, {:option_requires, :nequick_g_arithmetic, :ionosphere}},
               {:error, {:invalid_option, :nequick_g_arithmetic}}
             ]
    end
  end

  test "an unknown arithmetic is refused by every solve", c do
    %{observations: rows, epoch: epoch} = c.first
    exact = exact_epoch(c.first)
    nav = Broadcast.load!(@nav)
    {:ok, sp3} = SP3.load(@orbit)
    rinex = [:nequick_g_arithmetic, :ionosphere, :troposphere]

    both = [
      &Positioning.solve/4,
      &Positioning.solve_at_exact_epoch(&1, &2, &3, exact, &4),
      &Positioning.solve_with_doppler(&1, &2, [], &3, &4),
      &Positioning.solve_with_placement_pseudoranges(&1, &2, rows, &3, &4),
      &QC.fde/4,
      &QC.robust_fde/4,
      &StaticPositioning.solve(&1, [{&2, &3}], Keyword.delete(&4, :initial_guess)),
      fn source, _rows, _epoch, opts -> SPP.solve_spp_from_rinex_obs(source, c.obs, Keyword.take(opts, rinex)) end,
      fn source, _rows, _epoch, opts -> SPP.spp_inputs_from_rinex_obs(source, c.obs, Keyword.take(opts, rinex)) end
    ]

    broadcast = [
      &Positioning.solve_with_fallback([], &1, &2, &3, &4),
      &Positioning.solve_ssr_at_exact_epoch(&1, SSR.new(), &2, &3, exact, &4),
      &SBAS.solve_broadcast(&1, SBAS.new(), "S120", &2, &3, &4),
      &SBAS.solve_broadcast_at_exact_epoch(&1, SBAS.new(), "S120", &2, &3, exact, &4)
    ]

    batch = [&Positioning.solve_batch(&1, [{&2, &3}], &4)]

    for {source, solves} <- [{nav, both ++ broadcast}, {sp3, both ++ batch}],
        {solve, index} <- Enum.with_index(solves),
        value <- [:quick, "fast"] do
      result = solve.(source, rows, epoch, [nequick_g_arithmetic: value] ++ c.opts)
      assert result == {:error, {:invalid_option, :nequick_g_arithmetic}}, "#{index} #{inspect(value)}"
    end

    assert Positioning.solve(nav, rows, epoch, [nequick_g_arithmetic: nil] ++ c.opts) ==
             Positioning.solve(nav, rows, epoch, c.opts)
  end

  test "solves that do not evaluate NeQuick-G refuse the option", c do
    %{observations: rows, epoch: epoch} = c.first
    {{y, m, d}, {h, min, s}} = epoch
    {:ok, civil} = NaiveDateTime.new(y, m, d, h, min, trunc(s))
    {x, y0, z, _} = c.first.initial_guess
    {:ok, sp3} = SP3.load(@orbit)
    fast = [nequick_g_arithmetic: :fast]

    assert {:error, {:unsupported_option, :nequick_g_arithmetic}} =
             DGNSS.position(sp3, {x, y0, z}, rows, rows, civil, fast)

    {:ok, receive_epoch} = RtklibEpoch.from_civil(y, m, d, h, min, s)

    assert {:error, %RtklibSppError{kind: :invalid_input, message: message}} =
             Positioning.solve_rtklib(Broadcast.load!(@nav), rows, receive_epoch, fast)

    assert message =~ "nequick_g_arithmetic"
  end
end

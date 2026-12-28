defmodule Sidereon.GNSS.SPP.RinexTest do
  use ExUnit.Case, async: true

  alias Sidereon.GNSS.Broadcast
  alias Sidereon.GNSS.Positioning
  alias Sidereon.GNSS.Positioning.Solution
  alias Sidereon.GNSS.QC
  alias Sidereon.GNSS.RINEX.Observations
  alias Sidereon.GNSS.SBAS
  alias Sidereon.GNSS.SP3
  alias Sidereon.GNSS.SPP
  alias Sidereon.GNSS.SPP.{EpochInputs, EpochSolution, RinexSppSource}
  alias Sidereon.GNSS.StaticPositioning
  alias Sidereon.GNSS.Time.ExactEpoch
  alias Sidereon.Test.CoreGolden

  @obs_path Path.join(__DIR__, "fixtures/obs/ESBC00DNK_R_20201770000_01D_30S_MO_trim.rnx")
  @nav_path Path.join(__DIR__, "fixtures/nav/ESBC00DNK_R_20201770000_01D_MN.rnx")

  test "assembles and solves RINEX OBS epochs from broadcast NAV" do
    obs = Observations.load!(@obs_path)
    nav = Broadcast.load!(@nav_path)

    # Systems that are not named keep the codes of the file version.
    assert {:ok, [mixed | _]} = SPP.spp_inputs_from_rinex_obs(nav, obs, codes: %{"G" => ["C1C"]})
    assert mixed.observations |> Enum.map(&String.first(elem(&1, 0))) |> Enum.uniq() == ["G", "R", "E", "C"]

    opts = [
      satellites: for({"G" <> _ = sat, _} <- mixed.observations, do: sat),
      codes: %{"G" => ["C1C"]},
      ionosphere: false,
      troposphere: true,
      qzss_clock: :separate,
      troposphere_model: :saastamoinen_niell
    ]

    assert {:ok, [%EpochInputs{} = first | _] = inputs} = SPP.spp_inputs_from_rinex_obs(nav, obs, opts)
    assert length(inputs) == length(Observations.epochs(obs))
    assert first.epoch_index == 0
    assert first.epoch == {{2020, 6, 25}, {0, 0, 0.0}}
    assert length(first.observations) >= 5
    assert Enum.all?(first.observations, fn {sat, range_m} -> String.starts_with?(sat, "G") and is_float(range_m) end)
    assert first.initial_guess == {3_582_105.291, 532_589.7313, 5_232_754.8054, 0.0}
    assert first.corrections == %{ionosphere: false, troposphere: true}
    assert first.qzss_clock == :separate
    assert first.troposphere_model == :saastamoinen_niell

    assert {:ok, [%EpochSolution{} = solved | _] = solutions} = SPP.solve_spp_from_rinex_obs(nav, obs, opts)
    assert length(solutions) == length(inputs)
    assert solved.epoch_index == first.epoch_index
    assert solved.solved?
    assert {:ok, %Solution{} = solution} = solved.solution
    assert solution.geodetic != nil
    assert is_float(solution.position.x_m)
    assert is_float(solution.position.y_m)
    assert is_float(solution.position.z_m)
    assert solution.used_sats != []
  end

  # The navigation file with Klobuchar coefficients of BeiDou, unlike those of GPS.
  defp nav_with_beidou_ionosphere(
         alpha \\ "  2.7940e-08  1.4156e-07 -1.6689e-06  1.8477e-06",
         beta \\ "  1.2288e+05 -8.1920e+04  2.6214e+05  1.9661e+05"
       ) do
    label = "       IONOSPHERIC CORR    \n"
    alpha = "BDSA " <> alpha <> label
    beta = "BDSB " <> beta <> label
    [before, rest] = @nav_path |> File.read!() |> String.split("GPSA ", parts: 2)
    {:ok, nav} = Broadcast.parse(before <> alpha <> beta <> "GPSA " <> rest)
    nav
  end

  # Ranges from a receiver at `x`, `y`, `z` to the BeiDou satellites in view.
  defp beidou_rows(nav, {x, y, z, _clock}, epoch) do
    light = 299_792_458.0
    distance = &:math.sqrt((&1.x_m - x) ** 2 + (&1.y_m - y) ** 2 + (&1.z_m - z) ** 2)

    for satellite <- nav |> Broadcast.records() |> Enum.map(& &1.satellite_id) |> Enum.uniq(),
        String.starts_with?(satellite, "C"),
        {:ok, now} <- [Broadcast.position(nav, satellite, epoch)],
        range = distance.(now),
        sent = NaiveDateTime.add(epoch, -round(range / light * 1.0e6), :microsecond),
        {:ok, state} <- [Broadcast.position(nav, satellite, sent)],
        (state.x_m * x + state.y_m * y + state.z_m * z) / (x * x + y * y + z * z) > 2.0,
        turned = 7.2921151467e-5 / light * (state.x_m * y - state.y_m * x),
        do: {satellite, distance.(state) + turned - light * state.clock_s}
  end

  test "the rows of an assembled epoch solved again give the same bits" do
    obs = Observations.load!(@obs_path)
    nav = nav_with_beidou_ionosphere()
    weather = [pressure_hpa: 990.0, temperature_k: 280.0, relative_humidity: 0.7]

    cases = [
      [],
      [qzss_clock: :separate, troposphere_model: :rtklib],
      [galileo_ionosphere: :nequick_g, nequick_g_arithmetic: :fast] ++ weather,
      [huber: true, huber_k: 1.2, huber_sigma: 1.5, huber_max_iter: 4, huber_outer_tol_m: 1.0e-3],
      [ionosphere: false, troposphere: false]
    ]

    for opts <- cases do
      {:ok, inputs} = SPP.spp_inputs_from_rinex_obs(nav, obs, opts)
      {:ok, solved} = SPP.solve_spp_from_rinex_obs(nav, obs, opts)

      for {input, %{solution: expected}} <- inputs |> Enum.zip(solved) |> Enum.take(3) do
        again = Positioning.solve(nav, input.observations, input.epoch, solve_options(input, opts))
        assert {:ok, %Solution{}} = expected
        assert :erlang.term_to_binary(again) == :erlang.term_to_binary(expected), inspect(opts)
      end
    end
  end

  test "a BeiDou set of eight zeros counts as not transmitted" do
    zeros = String.duplicate("  0.0000e+00", 4)
    nav = nav_with_beidou_ionosphere(zeros, zeros)
    without = Broadcast.load!(@nav_path)
    epoch = ~N[2020-06-25 12:00:00]
    assert %{beidou: nil, gps: %{alpha: _}} = Broadcast.iono_corrections(nav)
    assert Broadcast.iono_corrections(nav) == Broadcast.iono_corrections(without)
    assert {:ok, %{beidou: nil}} = Broadcast.iono_corrections_at(nav, epoch)

    obs = Observations.load!(@obs_path)
    {:ok, [input | _] = inputs} = SPP.spp_inputs_from_rinex_obs(nav, obs)
    assert Enum.all?(inputs, &(&1.beidou_klobuchar == nil))
    assert SPP.solve_spp_from_rinex_obs(nav, obs) == SPP.solve_spp_from_rinex_obs(without, obs)

    # At noon the delay depends on the coefficients. Stated zeros are no set either.
    rows = beidou_rows(nav, input.initial_guess, epoch)
    %{gps: gps} = Broadcast.iono_corrections(nav)
    given = [ionosphere: true, klobuchar_alpha: gps.alpha, klobuchar_beta: gps.beta, initial_guess: input.initial_guess]
    solve = &Positioning.solve(&1, rows, epoch, given ++ &2)
    assert {:ok, _solution} = left_out = solve.(nav, [])
    assert left_out == solve.(without, [])
    none = {0.0, 0.0, 0.0, 0.0}
    assert solve.(nav, beidou_klobuchar: %{alpha: none, beta: none}) == left_out
  end

  test "a broadcast solve takes stated BeiDou coefficients, or those of the product" do
    nav = nav_with_beidou_ionosphere()
    %{beidou: product, gps: gps} = Broadcast.iono_corrections(nav)
    {:ok, [input | _]} = SPP.spp_inputs_from_rinex_obs(nav, Observations.load!(@obs_path))
    {x, y, z, _clock} = input.initial_guess
    guess = [initial_guess: input.initial_guess]

    # By day, when the delay depends on the coefficients.
    epoch = ~N[2020-06-25 12:00:00]
    {:ok, exact} = ExactEpoch.from_civil(2020, 6, 25, 12, 0, 0.0)
    rows = beidou_rows(nav, input.initial_guess, epoch)
    given = [ionosphere: true, klobuchar_alpha: gps.alpha, klobuchar_beta: gps.beta]

    for {name, solve} <- [
          solve: &Positioning.solve(nav, rows, epoch, &1 ++ guess),
          exact: &Positioning.solve_at_exact_epoch(nav, rows, epoch, exact, &1 ++ guess),
          fallback: &Positioning.solve_with_fallback([], nav, rows, epoch, &1 ++ guess),
          fde: &QC.fde(nav, rows, epoch, &1 ++ guess),
          sbas: &SBAS.solve_broadcast(nav, SBAS.new(), "S120", rows, epoch, &1 ++ guess),
          static: &StaticPositioning.solve(nav, [{rows, epoch}], &1 ++ [initial_position: {x, y, z}])
        ] do
      left_out = solve.(given)
      assert {:ok, _solution} = left_out, inspect(name)
      stated = &solve.(given ++ [beidou_klobuchar: Map.take(&1, [:alpha, :beta])])
      assert stated.(product) == left_out, inspect(name)
      assert {:ok, _solution} = with_gps = stated.(gps)
      refute with_gps == left_out, inspect(name)
    end
  end

  test "the rows assembled for a precise product solved again give the same bits" do
    obs = Observations.load!(@obs_path)
    sp3 = SP3.load!(Path.join(__DIR__, "fixtures/sp3/COD0MGXFIN_20201770000_01D_05M_ORB.SP3"))
    opts = [huber: true, huber_k: 1.2, pressure_hpa: 990.0, temperature_k: 280.0, relative_humidity: 0.7]

    assert {:ok, [%{solution: {:error, :missing_klobuchar_coefficients}} | _]} =
             SPP.solve_spp_from_rinex_obs(sp3, obs, opts)

    # The coefficients of the day come from a navigation product.
    nav = Broadcast.load!(@nav_path)
    source = RinexSppSource.with_broadcast_context(sp3, nav)
    {:ok, inputs} = SPP.spp_inputs_from_rinex_obs(source, obs, opts)
    {:ok, solved} = SPP.solve_spp_from_rinex_obs(source, obs, opts)
    assert {:ok, %Solution{}} = hd(solved).solution

    for {input, %{solution: expected}} <- inputs |> Enum.zip(solved) |> Enum.take(3) do
      again = Positioning.solve(source, input.observations, input.epoch, solve_options(input, opts))
      assert :erlang.term_to_binary(again) == :erlang.term_to_binary(expected)
    end
  end

  test "assembled epochs carry every input of the solve" do
    obs = Observations.load!(@obs_path)
    nav = nav_with_beidou_ionosphere()
    iono = Broadcast.iono_corrections(nav)
    assert iono.beidou

    {:ok, [plain | _]} = SPP.spp_inputs_from_rinex_obs(nav, obs)
    assert plain.klobuchar.alpha == iono.gps.alpha
    assert plain.klobuchar.beta == iono.gps.beta
    assert plain.beidou_klobuchar.alpha == iono.beidou.alpha
    assert plain.beidou_klobuchar.beta == iono.beidou.beta
    # A solve refuses these coefficients where the epoch corrects no ionosphere.
    assert {:ok, [%{beidou_klobuchar: nil} | _]} = SPP.spp_inputs_from_rinex_obs(nav, obs, ionosphere: false)
    {ai0, ai1, ai2} = iono.galileo
    assert plain.galileo_ionosphere == :broadcast
    assert plain.galileo_nequick == %{ai0: ai0, ai1: ai1, ai2: ai2}

    assert {:ok, [%{galileo_nequick: nil} | _]} =
             SPP.spp_inputs_from_rinex_obs(nav, obs, galileo_ionosphere: :gps_klobuchar)

    assert plain.met == nil
    assert plain.robust == nil
    assert plain.pseudorange_code == :single_frequency
    assert plain.sbas_iono_grid == nil

    met = %{pressure_hpa: 990.0, temperature_k: 280.0, relative_humidity: 0.7}
    robust = %{huber_k: 1.2, huber_sigma: 1.5, huber_max_iter: 4, huber_outer_tol_m: 1.0e-3}
    opts = [huber: true, galileo_ionosphere: :nequick_g] ++ Enum.to_list(met) ++ Enum.to_list(robust)
    {:ok, [stated | _]} = SPP.spp_inputs_from_rinex_obs(nav, obs, opts)
    assert stated.met == met
    assert stated.robust == robust
    assert stated.galileo_nequick == %{ai0: ai0, ai1: ai1, ai2: ai2}
  end

  # The options of a broadcast solve that say what an assembled epoch holds.
  defp solve_options(input, opts) do
    [
      initial_guess: input.initial_guess,
      ionosphere: input.corrections.ionosphere,
      troposphere: input.corrections.troposphere,
      klobuchar_alpha: input.klobuchar.alpha,
      klobuchar_beta: input.klobuchar.beta,
      beidou_klobuchar: input.beidou_klobuchar,
      glonass_channels: input.glonass_channels,
      qzss_clock: input.qzss_clock,
      troposphere_model: input.troposphere_model,
      galileo_ionosphere: input.galileo_ionosphere,
      pseudorange_code: input.pseudorange_code
    ] ++
      Keyword.take(opts, [:nequick_g_arithmetic]) ++
      Enum.to_list(input.met || %{}) ++
      if(input.robust, do: [huber: true] ++ Enum.to_list(input.robust), else: [])
  end

  test "RINEX solve forwards the GDOP ceiling" do
    obs = Observations.load!(@obs_path)
    nav = Broadcast.load!(@nav_path)
    assert {:error, {:invalid_option, :max_gdop}} = SPP.solve_spp_from_rinex_obs(nav, obs, max_gdop: 0.0)

    assert {:ok, [%EpochSolution{solution: {:error, {:degenerate_geometry_gdop, gdop}}} | _]} =
             SPP.solve_spp_from_rinex_obs(nav, obs, codes: %{"G" => ["C1C"]}, max_gdop: 0.1)

    assert gdop > 0.1
  end

  test "both broadcast FDE paths forward the GDOP ceiling" do
    obs = Observations.load!(@obs_path)
    nav = Broadcast.load!(@nav_path)
    assert {:ok, [first | _]} = SPP.spp_inputs_from_rinex_obs(nav, obs, codes: %{"G" => ["C1C"]})
    opts = [initial_guess: first.initial_guess, ionosphere: false, troposphere: false, max_gdop: 0.1]

    for fun <- [&QC.fde/4, &QC.robust_fde/4] do
      assert {:error, {:degenerate_geometry_gdop, gdop}} = fun.(nav, first.observations, ~N[2020-06-25 00:00:00], opts)
      assert gdop > 0.1
    end
  end

  test "SBAS fast and long-term corrections expire independently unless a common limit is set" do
    nav = Broadcast.load!(@nav_path)
    log = File.read!(Path.join(__DIR__, "fixtures/sbas/g02.rtklib"))
    blocks = SBAS.parse_rtklib!(log)
    messages = Enum.map(blocks, &{&1.bytes, &1.form, "S120", &1.epoch_scale, &1.week, &1.tow_s})

    ems =
      Enum.map_join(blocks, "\n", fn block ->
        hex = Base.encode16(:binary.list_to_bin(block.bytes))
        "120 20 06 25 00 00 00 #{block.declared_message_type} #{hex}"
      end)

    rows = CoreGolden.load("sbas_corrections.json")["rows"]

    for {limit, cases} <- Enum.group_by(rows, &CoreGolden.f(&1["limit_s"])) do
      opts = if limit, do: [allow_partial: true, max_staleness_s: limit], else: [allow_partial: true]

      stores = [
        SBAS.store_from_rtklib!(log, opts),
        SBAS.store_from_ems!(ems, opts),
        SBAS.store_from_messages!(messages, opts)
      ]

      for store <- stores, row <- cases do
        epoch = CoreGolden.f(row["epoch"])
        result = SBAS.corrected_position(nav, store, "S120", "G02", epoch, mode: :sbas_only)

        case CoreGolden.f(row["state"]) do
          nil ->
            assert result == {:error, :not_found}

          expected ->
            assert {:ok, %{position_ecef_m: {x, y, z}, clock_s: clock}} = result
            assert :erlang.term_to_binary([x, y, z, clock]) == :erlang.term_to_binary(expected)
        end
      end
    end
  end

  test "both SBAS broadcast solves forward the GDOP ceiling" do
    obs = Observations.load!(@obs_path)
    nav = Broadcast.load!(@nav_path)
    store = SBAS.new()
    assert {:ok, [first | _]} = SPP.spp_inputs_from_rinex_obs(nav, obs, codes: %{"G" => ["C1C"]})
    epoch = ~N[2020-06-25 00:00:00]
    assert {:ok, exact} = ExactEpoch.from_civil(2020, 6, 25, 0, 0, 0)
    opts = [initial_guess: first.initial_guess, ionosphere: false, troposphere: false, max_gdop: 0.1]

    assert {:error, {:degenerate_geometry_gdop, gdop}} =
             SBAS.solve_broadcast(nav, store, "S120", first.observations, epoch, opts)

    assert gdop > 0.1

    assert {:error, {:degenerate_geometry_gdop, gdop}} =
             SBAS.solve_broadcast_at_exact_epoch(nav, store, "S120", first.observations, epoch, exact, opts)

    assert gdop > 0.1
  end

  test "rejects unknown model selectors before calling the native assembler" do
    obs = Observations.load!(@obs_path)
    nav = Broadcast.load!(@nav_path)

    assert {:error, {:invalid_option, :qzss_clock}} =
             SPP.spp_inputs_from_rinex_obs(nav, obs, qzss_clock: :independent)

    assert {:error, {:invalid_option, :troposphere_model}} =
             SPP.solve_spp_from_rinex_obs(nav, obs, troposphere_model: :other)
  end
end

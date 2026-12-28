defmodule Sidereon.StatedSolveLimitsTest do
  @moduledoc """
  A stated limit, start search or reweighting takes effect in every pseudorange
  solve, or the solve refuses the option where the core has no way to take it.
  """
  use ExUnit.Case, async: true

  alias Sidereon.CoreDefaults
  alias Sidereon.GNSS.Broadcast
  alias Sidereon.GNSS.DGNSS
  alias Sidereon.GNSS.Positioning
  alias Sidereon.GNSS.Positioning.RtklibSppError
  alias Sidereon.GNSS.QC
  alias Sidereon.GNSS.RINEX.Observations
  alias Sidereon.GNSS.SBAS
  alias Sidereon.GNSS.SP3
  alias Sidereon.GNSS.SPP
  alias Sidereon.GNSS.StaticPositioning
  alias Sidereon.GNSS.Time.RtklibEpoch

  @fixtures Path.join(__DIR__, "fixtures")
  @epoch ~N[2020-06-25 00:00:00]
  @plain [ionosphere: false, troposphere: false]

  # Every one of them is outside of what the fixture's fix gives.
  @unmet [
    max_pdop: 0.5,
    max_gdop: 0.5,
    min_plausible_radius_m: 7.0e6,
    max_plausible_radius_m: 6.0e6,
    max_converged_residual_rms_m: 1.0e-9
  ]

  setup_all do
    nav = Broadcast.load!(Path.join(@fixtures, "nav/ESBC00DNK_R_20201770000_01D_MN.rnx"))
    obs = Observations.load!(Path.join(@fixtures, "obs/ESBC00DNK_R_20201770000_01D_30S_MO_trim.rnx"))
    {:ok, [first | _]} = SPP.spp_inputs_from_rinex_obs(nav, obs, codes: %{"G" => ["C1C"]})

    {:ok,
     nav: nav,
     obs: obs,
     sp3: SP3.load!(Path.join(@fixtures, "sp3/made_up_day_20201770000_01D_05M.sp3")),
     rows: Enum.filter(first.observations, &match?({"G" <> _, _}, &1)),
     guess: [initial_guess: first.initial_guess],
     opts: [initial_guess: first.initial_guess] ++ @plain}
  end

  test "the exclusion solves name the missing coefficients of the ionosphere", ctx do
    for fun <- [&QC.fde/4, &QC.robust_fde/4] do
      assert fun.(ctx.sp3, ctx.rows, @epoch, ctx.guess) == {:error, :missing_klobuchar_coefficients}
    end
  end

  test "the exclusion solves apply the limits and the start search", ctx do
    for source <- [ctx.nav, ctx.sp3], fun <- [&QC.fde/4, &QC.robust_fde/4] do
      assert {:ok, _} = fun.(source, ctx.rows, @epoch, ctx.opts)

      for limit <- @unmet do
        assert {:error, reason} = fun.(source, ctx.rows, @epoch, [limit | ctx.opts])
        refute match?({:invalid_option, _}, reason)
      end

      search = &fun.(source, ctx.rows, @epoch, &1)
      assert {:ok, %{solution: found}} = search.([coarse_search: 16] ++ @plain)
      assert {:ok, %{solution: fix}} = search.(ctx.opts)
      assert distance_m(found.position, fix.position) < 1.0e-2
      assert search.([coarse_search: false] ++ ctx.opts) == search.(ctx.opts)
      assert search.(coarse_search: 0) == {:error, {:invalid_option, :coarse_search}}
    end
  end

  test "the differential solve refuses what the core does not take", ctx do
    {:ok, fix} = Positioning.solve(ctx.sp3, ctx.rows, @epoch, ctx.opts)
    base = {fix.position.x_m, fix.position.y_m, fix.position.z_m}
    # Every other range is 1 m longer than at the base, so that the fix has residuals.
    rover = for {{satellite, range_m}, index} <- Enum.with_index(ctx.rows), do: {satellite, range_m + rem(index, 2)}
    solve = &DGNSS.position(ctx.sp3, base, ctx.rows, rover, @epoch, &1 ++ ctx.guess)

    assert {:ok, _} = solve.([])

    for limit <- @unmet do
      assert {:error, reason} = solve.([limit])
      refute match?({kind, _} when kind in [:invalid_option, :unsupported_option], reason)
    end

    for {key, _value} = option <- [
          robust: true,
          klobuchar_alpha: {1.0e-8, 0.0, 0.0, 0.0},
          pressure_hpa: 1013.0,
          troposphere: true
        ] do
      assert solve.([option]) == {:error, {:unsupported_option, key}}
    end

    assert solve.(max_pdop: nil, coarse_search: false, robust: false) == solve.([])
    assert {:ok, _} = solve.(huber: true)
  end

  test "the fallback solve applies the limits and the start search", ctx do
    solve = &Positioning.solve_with_fallback([ctx.sp3], ctx.nav, ctx.rows, @epoch, &1 ++ ctx.opts)
    assert {:ok, _} = solve.([])

    for limit <- @unmet do
      assert {:error, reason} = solve.([limit])
      refute match?({kind, _} when kind in [:invalid_option, :unsupported_option], reason)
    end

    assert {:ok, _} = solve.(coarse_search: 8)
    assert solve.(robust: true) == {:error, {:unsupported_option, :robust}}
  end

  test "the fallback solve reweights as the plain solve does", ctx do
    fallback = fn source, opts ->
      Positioning.solve_with_fallback(source, ctx.nav, ctx.rows, @epoch, opts ++ ctx.opts)
    end

    for opts <- [[huber: true], [huber: true, huber_k: 0.5, huber_max_iter: 3], [huber: false]] do
      assert {:ok, precise} = fallback.([ctx.sp3], opts)
      assert precise.solution == solved(ctx.sp3, ctx, opts)
      assert {:ok, broadcast} = fallback.([], opts)
      assert broadcast.solution == solved(ctx.nav, ctx, opts)
    end

    refute solved(ctx.sp3, ctx, huber: true, huber_k: 0.5) == solved(ctx.sp3, ctx, [])
    assert fallback.([ctx.sp3], huber: 1) == {:error, {:invalid_option, :huber}}
  end

  test "reweighting and exclusion settings are refused without their switch", ctx do
    solves = [
      &Positioning.solve(ctx.sp3, ctx.rows, @epoch, &1 ++ ctx.opts),
      &Positioning.solve_batch(ctx.sp3, [{ctx.rows, @epoch}], &1 ++ ctx.opts),
      &Positioning.solve_with_fallback([ctx.sp3], ctx.nav, ctx.rows, @epoch, &1 ++ ctx.opts),
      &StaticPositioning.solve(ctx.sp3, [{ctx.rows, @epoch}, {ctx.rows, @epoch}], &1 ++ @plain),
      &DGNSS.position(ctx.sp3, {3.5e6, 5.3e5, 5.2e6}, ctx.rows, ctx.rows, @epoch, &1 ++ ctx.opts)
    ]

    for solve <- solves, key <- [:huber_k, :huber_sigma, :huber_max_iter, :huber_outer_tol_m] do
      assert solve.([{key, 2}]) == {:error, {:invalid_option, key}}
    end

    for solve <- Enum.take(solves, 2), option <- [p_fa: 1.0e-2, unsafe_unit_weights: true] do
      assert solve.([option]) == {:error, {:invalid_option, elem(option, 0)}}
    end
  end

  test "NeQuick-G needs coefficients over every source", ctx do
    galileo = [{"E01", 2.4e7} | ctx.rows]
    on = [ionosphere: true, klobuchar_alpha: {1.0e-8, 0.0, 0.0, 0.0}, klobuchar_beta: {9.0e4, 0.0, 0.0, 0.0}]
    solve = &Positioning.solve(ctx.sp3, &1, @epoch, &2 ++ on ++ ctx.opts)

    assert solve.(galileo, galileo_ionosphere: :nequick_g) ==
             {:error, {:missing_galileo_nequick_coefficients, 0}}

    # An epoch without Galileo has nothing to correct with the model.
    assert {:ok, _} = plain = solve.(ctx.rows, [])
    assert solve.(ctx.rows, galileo_ionosphere: :nequick_g) == plain
  end

  test "the exclusion solve runs the robust one on request", ctx do
    fde = &QC.fde(ctx.sp3, ctx.rows, @epoch, &1 ++ ctx.opts)
    robust = [huber_k: 0.5]

    assert {:ok, _} = fde.([robust: true] ++ robust)
    assert fde.([robust: true] ++ robust) == QC.robust_fde(ctx.sp3, ctx.rows, @epoch, robust ++ ctx.opts)
    refute fde.([robust: true] ++ robust) == fde.([])
    assert fde.(robust: false) == fde.([])
    assert fde.(robust: :yes) == {:error, {:invalid_option, :robust}}
    assert fde.(huber: true) == {:error, {:unsupported_option, :huber}}
  end

  test "the static solve refuses what the core does not take, also in one epoch", ctx do
    {x, y, z, _clock} = ctx.opts[:initial_guess]
    base = [initial_position: {x, y, z}] ++ @plain

    solve = fn opts, epoch_opts ->
      requests = [{ctx.rows, @epoch, epoch_opts}, {ctx.rows, @epoch}]
      StaticPositioning.solve(ctx.sp3, requests, opts ++ base)
    end

    assert {:ok, _} = solve.([], [])

    for limit <- @unmet do
      assert {:error, reason} = solve.([limit], [])
      refute match?({kind, _} when kind in [:invalid_option, :unsupported_option], reason)
    end

    # They hold for the solve of all epochs, which takes them from an epoch too.
    for {key, _value} = option <- @unmet ++ [coarse_search: 8] do
      assert solve.([], [option]) == solve.([option], [])
      assert solve.([{key, 9.0e6}], [option]) == {:error, {:unsupported_option, key}}
    end

    assert {:ok, _} = StaticPositioning.solve(ctx.sp3, [{ctx.rows, @epoch}], [coarse_search: 8] ++ @plain)

    assert solve.([robust: true], []) == {:error, {:unsupported_option, :robust}}
    assert solve.([], robust: true) == {:error, {:unsupported_option, :robust}}

    assert {:ok, scipy} = solve.([subproblem: :scipy], [])
    assert {:ok, minpack} = solve.([subproblem: :minpack_lmpar], [])
    assert solve.([], []) == {:ok, minpack}
    assert distance_m(scipy.position, minpack.position) < 1.0e-3
    assert solve.([subproblem: :other], []) == {:error, {:invalid_option, :subproblem}}

    # Values that hold for all epochs: an epoch may state them, not change them.
    default = CoreDefaults.get(:positioning, :troposphere_model)
    [other] = [:rtklib, :saastamoinen_niell] -- [default]

    for {option, changed} <- [
          {[with_geodetic: false], [with_geodetic: true]},
          {[qzss_clock: :separate], [qzss_clock: :gps]},
          {[troposphere: true, troposphere_model: other], [troposphere_model: default]},
          {[huber: true], [huber: false]}
        ] do
      [{key, _}] = changed
      assert solve.(option, changed) == {:error, {:unsupported_option, key}}
      assert solve.(option, option) == solve.(option, [])
    end

    # The value of the solve may be its default.
    for option <- [
          with_geodetic: true,
          qzss_clock: :gps,
          troposphere_model: default,
          huber: false,
          huber_k: CoreDefaults.get(:robust, :huber_k)
        ] do
      assert solve.([], [option]) == solve.([], []), inspect(option)
      assert {:ok, _} = solve.([], [option])
    end

    assert solve.([], initial_position: {x, y, z}) == solve.([], [])
  end

  defp distance_m(a, b), do: :math.sqrt((a.x_m - b.x_m) ** 2 + (a.y_m - b.y_m) ** 2 + (a.z_m - b.z_m) ** 2)

  defp solved(source, ctx, opts) do
    assert {:ok, solution} = Positioning.solve(source, ctx.rows, @epoch, opts ++ ctx.opts)
    solution
  end

  test "the RTKLIB solve refuses the options of the other solve", ctx do
    {:ok, epoch} = RtklibEpoch.new(1_593_043_200, 0.0)

    for {key, _value} = option <- @unmet ++ [coarse_search: 8, huber: true, robust: true] do
      assert {:error, %RtklibSppError{kind: :invalid_input, message: message}} =
               Positioning.solve_rtklib(ctx.nav, ctx.rows, epoch, [option])

      assert message =~ Atom.to_string(key)
    end
  end

  test "the SBAS solves apply all limits", ctx do
    solve = &SBAS.solve_broadcast(ctx.nav, SBAS.new(), "S120", ctx.rows, @epoch, &1 ++ ctx.opts)
    assert {:ok, _} = solve.([])

    for limit <- @unmet do
      assert {:error, reason} = solve.([limit])
      refute match?({:invalid_option, _}, reason)
    end

    assert solve.(max_plausible_radius_m: :bad) == {:error, {:invalid_option, :max_plausible_radius_m}}
    assert solve.(max_pdop: Integer.pow(10, 400)) == {:error, {:invalid_option, :max_pdop}}
  end

  test "the RINEX solve takes the start search under the name of the other solves", ctx do
    solve = &SPP.solve_spp_from_rinex_obs(ctx.nav, ctx.obs, [codes: %{"G" => ["C1C"]}] ++ &1)

    assert solve.(coarse_search: 16) == solve.(coarse_search_seeds: 16)
    assert solve.(coarse_search: [seeds: 16]) == solve.(coarse_search_seeds: 16)
    assert solve.(coarse_search: false) == solve.([])
    assert solve.(coarse_search: 0) == {:error, {:invalid_option, :coarse_search}}

    assert solve.(coarse_search: 16, coarse_search_seeds: 16) ==
             {:error, {:incompatible_options, [:coarse_search, :coarse_search_seeds]}}
  end

  describe "a batch" do
    test "applies the options of each epoch as the single solve does", ctx do
      met =
        [[], [with_geodetic: false], [huber: true], [huber: true, huber_k: 0.5], [coarse_search: 8]] ++
          [[max_pdop: 50.0], []]

      # The robust solve finds a fault in these ranges, which only it looks for.
      stated = met ++ [[robust: true, unsafe_unit_weights: true]] ++ Enum.map(@unmet, &[&1])
      requests = Enum.map(stated, &{ctx.rows, @epoch, &1})
      singles = Enum.map(stated, &Positioning.solve(ctx.sp3, ctx.rows, @epoch, &1 ++ ctx.opts))

      for parallel <- [true, false] do
        assert Positioning.solve_batch(ctx.sp3, requests, [parallel: parallel] ++ ctx.opts) == {:ok, singles}
      end

      {fixes, [robust | refused]} = Enum.split(singles, length(met))
      assert Enum.all?(fixes, &match?({:ok, _}, &1))
      assert {:error, {:fault_unresolved, _}} = robust
      assert Enum.all?(refused, &match?({:error, _}, &1))
    end

    test "lets an epoch replace a batch-wide option, and keeps it where the epoch has nil", ctx do
      requests = [{ctx.rows, @epoch, [max_pdop: nil]}, {ctx.rows, @epoch, [max_pdop: 1.0e6]}]

      assert {:ok, [{:error, _}, {:ok, solution}]} =
               Positioning.solve_batch(ctx.sp3, requests, [max_pdop: 0.5] ++ ctx.opts)

      assert {:ok, solution} == Positioning.solve(ctx.sp3, ctx.rows, @epoch, ctx.opts)
    end

    test "refuses a malformed option of an epoch and the thread choice of one epoch", ctx do
      for option <- [max_gdop: 0.0, coarse_search: 0, huber: :yes, robust: :yes, max_plausible_radius_m: :far] do
        {key, _value} = option
        requests = [{ctx.rows, @epoch}, {ctx.rows, @epoch, [option]}]
        assert Positioning.solve_batch(ctx.sp3, requests, ctx.opts) == {:error, {:invalid_option, key}}
      end

      for mode <- [[], [robust: true, unsafe_unit_weights: true]] do
        assert Positioning.solve_batch(ctx.sp3, [{ctx.rows, @epoch, [parallel: false]}], mode ++ ctx.opts) ==
                 {:error, {:unsupported_option, :parallel}}
      end
    end
  end
end

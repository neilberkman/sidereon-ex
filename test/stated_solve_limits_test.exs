defmodule Sidereon.StatedSolveLimitsTest do
  @moduledoc """
  A stated limit, start search or reweighting takes effect in every pseudorange
  solve, or the solve refuses the option where the core has no way to take it.
  """
  use ExUnit.Case, async: true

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
     sp3: SP3.load!(Path.join(@fixtures, "sp3/COD0MGXFIN_20201770000_01D_05M_ORB.SP3")),
     rows: first.observations,
     opts: [initial_guess: first.initial_guess]}
  end

  test "the exclusion solves apply the limits and refuse the start search", ctx do
    for source <- [ctx.nav, ctx.sp3], fun <- [&QC.fde/4, &QC.robust_fde/4] do
      assert {:ok, _} = fun.(source, ctx.rows, @epoch, ctx.opts)

      for limit <- @unmet do
        assert {:error, reason} = fun.(source, ctx.rows, @epoch, [limit | ctx.opts])
        refute match?({:invalid_option, _}, reason)
      end

      assert fun.(source, ctx.rows, @epoch, [coarse_search: 16] ++ ctx.opts) ==
               {:error, {:unsupported_option, :coarse_search}}

      assert {:ok, _} = fun.(source, ctx.rows, @epoch, [coarse_search: false] ++ ctx.opts)
    end
  end

  test "the differential solve refuses what the core does not take", ctx do
    {:ok, fix} = Positioning.solve(ctx.sp3, ctx.rows, @epoch, ctx.opts)
    base = {fix.position.x_m, fix.position.y_m, fix.position.z_m}
    solve = &DGNSS.position(ctx.sp3, base, ctx.rows, ctx.rows, @epoch, &1 ++ ctx.opts)

    assert {:ok, _} = solve.([])

    for {key, _value} = option <- @unmet ++ [coarse_search: true, robust: true] do
      assert solve.([option]) == {:error, {:unsupported_option, key}}
    end

    assert solve.(max_pdop: nil, coarse_search: false, robust: false) == solve.([])
    assert {:ok, _} = solve.(huber: true)
  end

  test "the fallback solve refuses what the core does not take", ctx do
    solve = &Positioning.solve_with_fallback([ctx.sp3], ctx.nav, ctx.rows, @epoch, &1 ++ ctx.opts)
    assert {:ok, _} = solve.([])

    for {key, _value} = option <- @unmet ++ [coarse_search: 8, huber: true, robust: true] do
      assert solve.([option]) == {:error, {:unsupported_option, key}}
    end
  end

  test "the static solve refuses what the core does not take, also in one epoch", ctx do
    {x, y, z, _clock} = ctx.opts[:initial_guess]
    base = [initial_position: {x, y, z}]

    solve = fn opts, epoch_opts ->
      requests = [{ctx.rows, @epoch, epoch_opts}, {ctx.rows, @epoch}]
      StaticPositioning.solve(ctx.sp3, requests, opts ++ base)
    end

    assert {:ok, _} = solve.([], [])

    for {key, _value} = option <- @unmet ++ [coarse_search: 8, robust: true] do
      assert solve.([option], []) == {:error, {:unsupported_option, key}}
      assert solve.([], [option]) == {:error, {:unsupported_option, key}}
    end

    # Values that hold for all epochs: an epoch may repeat them, not change them.
    for {key, value} = option <- [with_geodetic: false, qzss_clock: :separate, troposphere_model: :rtklib, huber: true] do
      assert solve.([], [option]) == {:error, {:unsupported_option, key}}, inspect(value)
      assert solve.([option], [option]) == solve.([option], [])
    end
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

    test "lets an epoch take back a batch-wide option", ctx do
      requests = [{ctx.rows, @epoch}, {ctx.rows, @epoch, [max_pdop: nil]}]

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

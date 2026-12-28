defmodule Sidereon.EstimationStrategyTest do
  use ExUnit.Case, async: true

  alias Sidereon.GNSS.Broadcast
  alias Sidereon.GNSS.EstimationStrategy
  alias Sidereon.GNSS.Positioning
  alias Sidereon.GNSS.RINEX.Observations
  alias Sidereon.GNSS.SPP

  doctest EstimationStrategy

  @fixtures Path.join(__DIR__, "fixtures")
  @epoch ~N[2020-06-25 00:00:00]

  setup_all do
    nav = Broadcast.load!(Path.join(@fixtures, "nav/ESBC00DNK_R_20201770000_01D_MN.rnx"))
    obs = Observations.load!(Path.join(@fixtures, "obs/ESBC00DNK_R_20201770000_01D_30S_MO_trim.rnx"))
    {:ok, [first | _]} = SPP.spp_inputs_from_rinex_obs(nav, obs, codes: %{"G" => ["C1C"]})
    {:ok, nav: nav, rows: first.observations, opts: [initial_guess: first.initial_guess]}
  end

  test "each strategy names its operation order and its tests" do
    order = fn technique, strategy ->
      {:ok, %{technique: ^technique, strategy: ^strategy} = found} = EstimationStrategy.describe(technique, strategy)
      {found.recipe, found.screens}
    end

    assert {%{range: :rtklib_satposs_pseudorange, frame: :spp_skyfield_au_three_iter} = spp, screens} =
             order.(:spp, :reference)

    assert screens == [%{kind: :raim_chi_square, residual_norm: nil}]
    assert order.(:spp, :owned_deterministic) == {spp, screens}

    assert {%{
              range: :canonical_light_time_closed_form_sagnac,
              sagnac: :closed_form_z_rotation,
              frame: :canonical_wgs84,
              solver: :owned_deterministic_trf
            }, ^screens} = order.(:spp, :canonical)

    assert {%{normal: :rtk_double_difference_block_first_tie, solver: :flat_gaussian_first_tie},
            [%{kind: :rtk_fixed_residual_validation, residual_norm: :rtk_inverse_sigma_residual}]} =
             order.(:rtk, :reference)

    assert {%{normal: :ppp_dense_last_tie, solver: :dense_gaussian_last_tie},
            [%{kind: :ppp_float_leave_one_out, residual_norm: :ppp_inverse_sigma_magnitude}]} =
             order.(:ppp, :reference)

    for technique <- [:rtk, :ppp] do
      assert {%{normal: :canonical_square_root, solver: :owned_deterministic_cholesky}, _} =
               order.(technique, :canonical)

      assert EstimationStrategy.describe(technique, :owned_deterministic) == {:error, {:invalid_option, :strategy}}
    end

    assert EstimationStrategy.describe(:ppp) == EstimationStrategy.describe(:ppp, :reference)
    assert EstimationStrategy.describe(:dgnss) == {:error, {:invalid_option, :technique}}
  end

  test "the policy of the integers takes the options of the solves" do
    policy = &EstimationStrategy.ambiguity_policy/2

    assert policy.(:rtk_static, ratio_threshold: 2.5, partial_min_ambiguities: 5) ==
             {:ok,
              %{
                differencing: :double_difference_per_system_reference,
                float_only_gating: true,
                partial_min_ambiguities: 5,
                ratio_threshold: 2.5
              }}

    assert {:ok, %{partial_min_ambiguities: 4, ratio_threshold: 3.0}} = policy.(:rtk_static, [])
    assert {:ok, %{partial_min_ambiguities: nil, float_only_gating: true}} = policy.(:rtk_sequential, [])

    assert policy.(:ppp, ratio_threshold: 0) ==
             {:ok,
              %{
                differencing: :undifferenced,
                float_only_gating: false,
                partial_min_ambiguities: nil,
                ratio_threshold: 0.0
              }}

    for ratio <- [0.5, -1, :infinity, "3"] do
      assert policy.(:ppp, ratio_threshold: ratio) == {:error, {:invalid_option, :ratio_threshold}}
    end

    assert policy.(:rtk_static, partial_min_ambiguities: 0) == {:error, {:invalid_option, :partial_min_ambiguities}}
    assert policy.(:ppp, partial_min_ambiguities: 4) == {:error, {:unsupported_option, :partial_min_ambiguities}}
    assert policy.(:ppp, ratio: 3.0) == {:error, {:invalid_option, :ratio}}
    assert policy.(:rtk, []) == {:error, {:invalid_option, :solve}}
  end

  test "a position solve takes a strategy or a trust region", ctx do
    solve = fn opts ->
      {:ok, solution} = Positioning.solve(ctx.nav, ctx.rows, @epoch, opts ++ ctx.opts)
      solution
    end

    plain = solve.([])
    assert solve.(strategy: :reference) == plain
    assert Positioning.solve_broadcast(ctx.nav, ctx.rows, @epoch, [strategy: :reference] ++ ctx.opts) == {:ok, plain}

    others =
      for order <- [
            [strategy: :canonical],
            [solver: :owned_deterministic_trf],
            [solver: :nalgebra_trf_legacy],
            [solver: :scipy_host_lapack_reference],
            [solver: :minpack_lmpar]
          ] do
        found = solve.(order)
        assert found.used_sats == plain.used_sats
        assert_in_delta found.position.x_m, plain.position.x_m, 1.0e-2
        assert_in_delta found.position.y_m, plain.position.y_m, 1.0e-2
        assert_in_delta found.position.z_m, plain.position.z_m, 1.0e-2
        found.position
      end

    # Each has an operation order of its own, which the last digits show.
    refute plain.position in others
    assert length(Enum.uniq(others)) > 2
  end

  test "an order that a solve cannot take is refused", ctx do
    solve = &Positioning.solve(ctx.nav, ctx.rows, @epoch, &1 ++ ctx.opts)

    assert solve.(strategy: :fast) == {:error, {:invalid_option, :strategy}}
    assert solve.(solver: :flat_gaussian_first_tie) == {:error, {:invalid_option, :solver}}

    assert solve.(strategy: :canonical, solver: :minpack_lmpar) ==
             {:error, {:incompatible_options, [:strategy, :solver]}}

    robust = [robust: true, unsafe_unit_weights: true]
    assert {:ok, _} = solve.(robust)
    assert solve.([strategy: :canonical] ++ robust) == {:error, {:unsupported_option, :strategy}}
    assert solve.([solver: :minpack_lmpar] ++ robust) == {:error, {:unsupported_option, :solver}}

    assert Positioning.solve_batch(ctx.nav, [{ctx.rows, @epoch}], strategy: :canonical) ==
             {:error, {:invalid_option, :strategy}}
  end
end

defmodule Sidereon.LeastSquares47Test do
  use ExUnit.Case, async: true

  alias Sidereon.LeastSquares

  alias Sidereon.LeastSquares.{
    BvlsOptions,
    BvlsResult,
    DropOneReport,
    NnlsOptions,
    NnlsResult,
    QpOptions,
    QpResult,
    Result
  }

  alias Sidereon.Test.CoreGolden

  @golden CoreGolden.load("least_squares_47.json")

  defp assert_list_bits(actual, expected) do
    assert length(actual) == length(expected)

    Enum.zip(actual, expected)
    |> Enum.each(fn {a, e} ->
      assert CoreGolden.bits(a) == CoreGolden.bits(e)
    end)
  end

  describe "lsq_linear_bvls" do
    test "matches core cold, warm-started, and unconstrained fits bit-for-bit" do
      data = @golden["bvls"]
      a = CoreGolden.f(data["a"])
      b = CoreGolden.f(data["b"])
      lb = [0.0, -0.5, 1.25]
      ub = [1.0, :infinity, 1.25]

      {:ok, %BvlsResult{} = cold} = LeastSquares.lsq_linear_bvls(a, b, lb, ub)
      check_bvls(cold, data["cold"])

      {:ok, %BvlsResult{} = warm_params} =
        LeastSquares.lsq_linear_bvls(
          a,
          b,
          lb,
          ub,
          BvlsOptions.new(start: {:parameters, [0.5, 0.5, 1.25]})
        )

      check_bvls(warm_params, data["warm_params"])

      {:ok, %BvlsResult{} = warm_mask} =
        LeastSquares.lsq_linear_bvls(a, b, lb, ub, start: {:active_mask, cold.active_mask})

      check_bvls(warm_mask, data["warm_mask"])

      {:ok, %BvlsResult{} = unc} =
        LeastSquares.lsq_linear_bvls(
          a,
          b,
          [:neg_infinity, :neg_infinity, :neg_infinity],
          [:infinity, :infinity, :infinity]
        )

      check_bvls(unc, data["unconstrained"])
      assert unc.status == :unconstrained

      assert {:error, {:invalid_argument, _, _}} =
               LeastSquares.lsq_linear_bvls(a, b, [2.0, 0.0, 0.0], [1.0, 1.0, 1.0])
    end
  end

  defp check_bvls(actual, expected) do
    assert_list_bits(actual.x, expected["x"])
    assert CoreGolden.bits(actual.cost) == CoreGolden.bits(expected["cost"])
    assert_list_bits(actual.fun, expected["fun"])
    assert CoreGolden.bits(actual.optimality) == CoreGolden.bits(expected["optimality"])
    assert actual.active_mask == expected["active_mask"]
    assert actual.nit == expected["nit"]
    assert actual.factorizations == expected["factorizations"]
    assert Atom.to_string(actual.status) == expected["status"]
    assert actual.success == expected["success"]
  end

  describe "nnls and nnls_with_options" do
    test "matches core cold and warm-started non-negative fits bit-for-bit" do
      data = @golden["nnls"]
      a = CoreGolden.f(data["a"])
      b = CoreGolden.f(data["b"])

      {:ok, %NnlsResult{} = cold} = LeastSquares.nnls(a, b)
      check_nnls(cold, data["cold"])

      {:ok, %NnlsResult{} = warm_params} =
        LeastSquares.nnls_with_options(
          a,
          b,
          NnlsOptions.new(max_iter: 20, start: {:parameters, [0.5, 0.5, 0.0]})
        )

      check_nnls(warm_params, data["warm_params"])

      {:ok, %NnlsResult{} = warm_mask} =
        LeastSquares.nnls_with_options(a, b, start: {:active_mask, cold.active_mask})

      check_nnls(warm_mask, data["warm_mask"])
    end
  end

  defp check_nnls(actual, expected) do
    assert_list_bits(actual.x, expected["x"])
    assert CoreGolden.bits(actual.residual_norm) == CoreGolden.bits(expected["residual_norm"])
    assert actual.active_mask == expected["active_mask"]
    assert actual.factorizations == expected["factorizations"]
  end

  describe "solve_dense_qp" do
    test "matches core QP solution, multipliers, active set, and error variants bit-for-bit" do
      data = @golden["dense_qp"]
      defaults = QpOptions.default()
      assert CoreGolden.bits(defaults.tolerance) == CoreGolden.bits(data["default_tolerance"])
      assert defaults.max_steps == data["default_max_steps"]

      h = CoreGolden.f(data["h"])
      c = CoreGolden.f(data["c"])
      [eq_mat, eq_rhs] = data["eq"]
      [ineq_mat, ineq_rhs] = data["ineq"]
      eq = {CoreGolden.f(eq_mat), CoreGolden.f(eq_rhs)}
      ineq = {CoreGolden.f(ineq_mat), CoreGolden.f(ineq_rhs)}
      lb = [0.0, 0.0, 0.2]
      ub = [1.5, :infinity, 1.0]

      {:ok, %QpResult{} = fit} = LeastSquares.solve_dense_qp(h, c, eq, ineq, lb, ub, defaults)
      assert_list_bits(fit.x, data["x"])
      assert CoreGolden.bits(fit.objective) == CoreGolden.bits(data["objective"])
      assert_list_bits(fit.equality_multipliers, data["equality_multipliers"])
      assert_list_bits(fit.inequality_multipliers, data["inequality_multipliers"])
      assert_list_bits(fit.lower_multipliers, data["lower_multipliers"])
      assert_list_bits(fit.upper_multipliers, data["upper_multipliers"])
      assert fit.steps == data["steps"]
      assert fit.status == :optimal

      expected_active =
        Enum.map(data["active_set"], fn [kind, idx] -> {String.to_existing_atom(kind), idx} end)

      assert fit.active_set == expected_active

      # Typed error variants.
      assert {:error, :infeasible} =
               LeastSquares.solve_dense_qp([[2.0]], [0.0], nil, {[[1.0]], [2.0]}, [0.0], [1.0])

      assert {:error, :non_convex} =
               LeastSquares.solve_dense_qp([[-2.0]], [0.0], nil, nil, [:neg_infinity], [:infinity])

      assert {:error, :unbounded} =
               LeastSquares.solve_dense_qp([[0.0]], [-1.0], nil, nil, [0.0], [:infinity])

      assert {:error, :semidefinite_hessian} =
               LeastSquares.solve_dense_qp([[0.0]], [1.0], nil, nil, [0.0], [1.0])

      assert {:error, {:invalid_argument, "max_steps", _}} =
               LeastSquares.solve_dense_qp(h, c, eq, ineq, lb, ub, max_steps: 0)

      assert {:error, {:step_limit, 1}} =
               LeastSquares.solve_dense_qp(
                 [[2.0, 0.0], [0.0, 2.0]],
                 [-10.0, -10.0],
                 nil,
                 nil,
                 [0.0, 0.0],
                 [1.0, 1.0],
                 max_steps: 1
               )
    end
  end

  describe "trust-region subproblem and finite-difference options" do
    test "exposes solve_lsq_trust_region_lmpar and TRF :subproblem option bit-for-bit" do
      data = @golden["lmpar_subproblem"]

      {:ok, {step_rd, alpha_rd}} =
        LeastSquares.solve_lsq_trust_region_lmpar(2, 2, [-1.0e-3, 0.0], [1.0, 0.0], [[1.0, 0.0], [0.0, 1.0]], 1.0, 0.0)

      assert_list_bits(step_rd, data["rank_deficient_step"])
      assert CoreGolden.bits(alpha_rd) == CoreGolden.bits(data["rank_deficient_alpha"])

      delta = CoreGolden.f(data["boundary_delta"])

      {:ok, {step_bd, alpha_bd}} =
        LeastSquares.solve_lsq_trust_region_lmpar(
          2,
          2,
          [100.0, 1.0],
          [100.0, 1.0],
          [[1.0, 0.0], [0.0, 1.0]],
          delta,
          0.0
        )

      assert_list_bits(step_bd, data["boundary_step"])
      assert CoreGolden.bits(alpha_bd) == CoreGolden.bits(data["boundary_alpha"])

      spec = %{kind: :linear, a: [[1.0, 0.0], [0.0, 0.0]], b: [1.0e-3, 0.0]}
      {:ok, res_scipy} = LeastSquares.least_squares(spec, x0: [0.0, 0.0], subproblem: :scipy)
      {:ok, res_lmpar} = LeastSquares.least_squares(spec, x0: [0.0, 0.0], subproblem: :minpack_lmpar)

      assert_list_bits(res_scipy.x, data["trf_scipy_x"])
      assert CoreGolden.bits(res_scipy.cost) == CoreGolden.bits(data["trf_scipy_cost"])
      assert res_scipy.nfev == data["trf_scipy_nfev"]

      assert_list_bits(res_lmpar.x, data["trf_lmpar_x"])
      assert CoreGolden.bits(res_lmpar.cost) == CoreGolden.bits(data["trf_lmpar_cost"])
      assert res_lmpar.nfev == data["trf_lmpar_nfev"]
      assert res_scipy.nfev != res_lmpar.nfev

      assert {:error, :invalid_subproblem} = LeastSquares.least_squares(spec, subproblem: :bogus)
    end

    test "exposes compute_absolute_step_2point, :diff_step, :diff_step_scaling, and drop-one options" do
      data = @golden["diff_step"]
      x0 = [0.0, 2.0]
      f0 = [0.0, 0.0]

      {:ok, step_default} = LeastSquares.compute_absolute_step_2point(x0, f0)
      {:ok, step_scalar} = LeastSquares.compute_absolute_step_2point(x0, f0, diff_step: 1.0e-5)
      {:ok, step_per_param} = LeastSquares.compute_absolute_step_2point(x0, f0, diff_step: [1.0e-4, 1.0e-6])
      {:ok, step_scaled} = LeastSquares.compute_absolute_step_2point(x0, f0, x_scale: [1.0e-9, 100.0])

      assert_list_bits(step_default, data["step_default"])
      assert_list_bits(step_scalar, data["step_scalar"])
      assert_list_bits(step_per_param, data["step_per_param"])
      assert_list_bits(step_scaled, data["step_scaled"])
      assert hd(step_default) != hd(step_scaled)

      spec = %{kind: :exponential, t: CoreGolden.f(data["exp_t"]), y: CoreGolden.f(data["exp_y"])}
      base_opts = [x0: [2.0, 0.0, 0.5], x_scale: [1.0, 1.0e-4, 1.0]]

      {:ok, fit_unscaled} =
        LeastSquares.least_squares(
          spec,
          base_opts ++ [diff_step: 1.0e-5, diff_step_scaling: :unscaled]
        )

      {:ok, fit_scaled} =
        LeastSquares.least_squares(
          spec,
          base_opts ++
            [
              subproblem: :minpack_lmpar,
              diff_step: [1.0e-6, 1.0e-5, 1.0e-6],
              diff_step_scaling: :from_x_scale
            ]
        )

      assert_list_bits(fit_unscaled.x, data["exp_unscaled_x"])
      assert CoreGolden.bits(fit_unscaled.cost) == CoreGolden.bits(data["exp_unscaled_cost"])
      assert fit_unscaled.nfev == data["exp_unscaled_nfev"]

      assert_list_bits(fit_scaled.x, data["exp_scaled_x"])
      assert CoreGolden.bits(fit_scaled.cost) == CoreGolden.bits(data["exp_scaled_cost"])
      assert fit_scaled.nfev == data["exp_scaled_nfev"]

      # Drop-one also forwards :subproblem, :diff_step, and :diff_step_scaling cleanly.
      {:ok, drop_report} =
        LeastSquares.least_squares_drop_one(
          spec,
          base_opts ++
            [
              subproblem: :minpack_lmpar,
              diff_step: [1.0e-6, 1.0e-5, 1.0e-6],
              diff_step_scaling: :from_x_scale
            ]
        )

      assert_list_bits(drop_report.base.x, data["exp_scaled_x"])
      drop_ref = data["exp_scaled_drop_one"]
      assert length(drop_report.drops) == length(drop_ref["drops"])
      assert_list_bits(drop_report.cost_delta, drop_ref["cost_delta"])

      Enum.zip(drop_report.drops, drop_ref["drops"])
      |> Enum.each(fn {drop_actual, drop_expected} ->
        assert_list_bits(drop_actual.x, drop_expected["x"])
        assert CoreGolden.bits(drop_actual.cost) == CoreGolden.bits(drop_expected["cost"])
        assert drop_actual.nfev == drop_expected["nfev"]
      end)

      assert {:error, :invalid_diff_step} = LeastSquares.least_squares(spec, diff_step: :bogus)
      assert {:error, :invalid_diff_step_scaling} = LeastSquares.least_squares(spec, diff_step_scaling: :bogus)
    end

    test "encodes infinite cost and cost_delta safely on binary64 cost overflow" do
      for opts <- [[x0: [0.0], max_nfev: 1], [x0: [0.0], max_nfev: 1, subproblem: :minpack_lmpar]] do
        assert {:ok, %Result{cost: :infinity} = fit} =
                 LeastSquares.least_squares(%{kind: :linear, a: [[1.0]], b: [1.0e200]}, opts)

        assert Enum.all?(fit.x, &is_float/1)
        assert Enum.all?(fit.residuals, &is_float/1)
        assert Enum.all?(fit.grad, &is_float/1)
        assert is_float(fit.optimality)

        assert {:ok,
                %DropOneReport{
                  base: %Result{cost: :infinity},
                  drops: [%Result{cost: drop0_cost}, %Result{cost: drop1_cost}],
                  cost_delta: [:neg_infinity, :neg_infinity]
                }} =
                 LeastSquares.least_squares_drop_one(
                   %{kind: :linear, a: [[1.0], [1.0]], b: [1.4e154, 1.4e154]},
                   opts
                 )

        assert is_float(drop0_cost)
        assert is_float(drop1_cost)

        # Undefined infinity - infinity cost difference returns a typed error.
        assert {:error, :svd_backend_error} =
                 LeastSquares.least_squares_drop_one(
                   %{kind: :linear, a: [[1.0], [1.0]], b: [1.0e200, 1.0e200]},
                   opts
                 )
      end
    end
  end
end

defmodule Sidereon.LeastSquares do
  @moduledoc """
  Generic data-driven trust-region least squares.

  Pick a built-in residual kind (`:linear`, `:polynomial`, or `:exponential`),
  hand over the data arrays, and the whole trust-region iteration runs in Rust:
  the residual and Jacobian for every step are evaluated inside the
  `trust-region-least-squares` engine, so a fit pays one boundary crossing in and
  one out, never one per function evaluation. This mirrors SciPy's
  `least_squares(method="trf")` on its unbounded path.

  ## Residual kinds

    * `%{kind: :linear, a: rows, b: rhs}` - dense linear least squares, with `a`
      the `m`-by-`n` design matrix (a list of `m` rows of `n` numbers) and `b`
      the length-`m` right-hand side. Solves `min ||a x - b||`, including
      underdetermined systems with fewer rows than columns.
    * `%{kind: :polynomial, degree: d, t: ts, y: ys}` - polynomial fit of degree
      `d` (so `n = d + 1` coefficients, lowest-order first) over the `t`/`y`
      sample pairs.
    * `%{kind: :exponential, t: ts, y: ys}` - the three-parameter model
      `y = amp * exp(rate * t) + offset`, i.e. `x = [amp, rate, offset]`.

  ## Options

    * `:x0` - starting parameter vector. Defaults to zeros for `:linear` and
      `:polynomial`, and `[1.0, 0.0, 0.0]` for `:exponential`.
    * `:loss` - `:linear` (default), `:soft_l1`, `:huber`, `:cauchy`, `:arctan`.
    * `:f_scale` - robust-loss soft-margin scale (default `1.0`; only consulted
      for a robust loss).
    * `:x_scale` - `:unit` (default), `:jac`, or a list of positive per-parameter
      scales.
    * `:max_nfev` - residual-evaluation budget (default SciPy's `100 * n`). With
      `:subproblem`, `:diff_step` or `:diff_step_scaling` a solve can start once more
      with residuals in a larger unit, and each of the two can take this many.
    * `:ftol`, `:xtol`, `:gtol` - convergence tolerances (SciPy defaults
      `1.0e-8`, `1.0e-8`, `1.0e-10`).
    * `:subproblem` - trust-region subproblem solver: `:minpack_lmpar`
      (default, safeguarded Moré / MINPACK `lmpar`) or `:scipy` (the steps of
      SciPy's `solve_lsq_trust_region`).
    * `:diff_step` - relative two-point finite-difference step: `:default`
      (SciPy `diff_step = None`), a scalar number, or a per-parameter list of
      numbers.
    * `:diff_step_scaling` - `:unscaled` (default) or `:from_x_scale` (takes
      the characteristic coordinate floor from `:x_scale`).
    * `:backend` - `:native` (default, in-crate nalgebra SVD; works everywhere)
      or `:lapack` (host LAPACK/numpy BLAS, requires
      the `TRUST_REGION_LEAST_SQUARES_LAPACK_PATH` environment variable).

  Linear constrained and quadratic solvers are also provided:
  `lsq_linear_bvls/5` (bounded-variable linear least squares), `nnls/3` and
  `nnls_with_options/3` (non-negative least squares), and `solve_dense_qp/7`
  (Goldfarb–Idnani dense convex quadratic programming).

  ## Result

  `least_squares/2` returns `{:ok, %Sidereon.LeastSquares.Result{}}` or
  `{:error, reason}` where `reason` is a typed atom from the solver
  (`:empty_residual`, `:non_finite_parameters`, ...), or
  `{:out_of_range, number}` for a solve that ended because `number` is beyond the
  range of a double:

    * `:initial_cost` - the cost at `:x0`
    * `:step_cost` - the cost at a step from there
    * `:gradient` - the gradient `J' * r`
    * `:parameter_norm` - the sum of the squares of the parameters or of a step, as
      they are or divided by `:x_scale`
    * `:step` - another number that a step is computed from

  Squares of residuals or parameters leave the range from about `1.0e154` on. Higher
  powers in a step leave it for much smaller numbers, for instance for a residual of
  `1.0e6` with a start at `1.0e-100`. Such a solve can be refused although its minimum is in
  range. Scale the residuals and the parameters of such a problem. A Jacobian beyond
  the range returns `{:error, :svd_backend_error}`.

  `least_squares_drop_one/2` returns `{:ok,
  %Sidereon.LeastSquares.DropOneReport{}}`: the base solve over all rows plus one
  re-solve per masked residual row, with the per-row cost deltas (leave-one-out
  RAIM/FDE).
  """

  alias Sidereon.CoreDefaults
  alias Sidereon.NIF
  alias Sidereon.Validation.{Numbers, Options, Terms}
  alias Sidereon.Validation.OptionKeys

  defmodule Result do
    @moduledoc """
    A single converged trust-region solve.

    `jacobian` is the `m`-by-`n` Jacobian at the solution (a list of rows);
    `cost` is a finite float or `:infinity` when `0.5 * ||r||^2` overflows
    binary64. With `:subproblem`, `:diff_step` or `:diff_step_scaling` other than
    their defaults, all numbers are finite, and such a solve returns
    `{:error, {:out_of_range, number}}`. `status` is the SciPy-compatible
    termination code (`1` gtol, `2` ftol, `3` xtol, `4` ftol and xtol, `0` max
    evaluations).
    """
    @enforce_keys [
      :x,
      :cost,
      :residuals,
      :jacobian,
      :grad,
      :optimality,
      :nfev,
      :njev,
      :status,
      :success
    ]
    defstruct [
      :x,
      :cost,
      :residuals,
      :jacobian,
      :grad,
      :optimality,
      :nfev,
      :njev,
      :status,
      :success
    ]

    @type t :: %__MODULE__{
            x: [float()],
            cost: float() | :infinity,
            residuals: [float()],
            jacobian: [[float()]],
            grad: [float()],
            optimality: float(),
            nfev: non_neg_integer(),
            njev: non_neg_integer(),
            status: integer(),
            success: boolean()
          }
  end

  defmodule DropOneReport do
    @moduledoc """
    A leave-one-out sweep: the `base` solve over all rows, one `drops` solve per
    masked residual row (in row order), and `cost_delta` giving how much the
    optimum cost moves when each row is removed. Entries of `cost_delta` are
    `:infinity` or `:neg_infinity` when one of the two costs overflows binary64
    and the other is finite.
    """
    alias Sidereon.LeastSquares.Result

    @enforce_keys [:base, :drops, :cost_delta]
    defstruct [:base, :drops, :cost_delta]

    @type t :: %__MODULE__{
            base: Result.t(),
            drops: [Result.t()],
            cost_delta: [float() | :infinity | :neg_infinity]
          }
  end

  defmodule BvlsOptions do
    @moduledoc """
    Stopping criteria and optional warm start for `Sidereon.LeastSquares.lsq_linear_bvls/5`.

    `start` may be `nil`, `{:parameters, [number()]}`, or `{:active_mask, [-1 | 0 | 1]}`.
    `tol` applies to the steps in double precision. Neither changes the minimum;
    a start changes the work, and whether `max_iter` or the limit of work is reached.
    """

    use Sidereon.Validation.OptionKeys

    defstruct tol: 1.0e-10, max_iter: nil, start: nil

    @type start :: {:parameters, [number()]} | {:active_mask, [integer()]} | nil
    @type t :: %__MODULE__{
            tol: float(),
            max_iter: non_neg_integer() | nil,
            start: start()
          }

    @doc "Return the default BVLS options."
    @spec default() :: t()
    def default, do: %__MODULE__{}

    @doc "Build BVLS options from keyword overrides."
    @spec new(keyword()) :: t()
    @option_keys {[:max_iter, :start, :tol], raise: true}
    def new(opts \\ []) when is_list(opts) do
      opts = Keyword.validate!(opts, tol: 1.0e-10, max_iter: nil, start: nil)

      tol =
        case Numbers.finite_float(Keyword.fetch!(opts, :tol)) do
          {:ok, f} -> f
          {:error, _} -> raise ArgumentError, "tol must be a finite number"
        end

      %__MODULE__{
        tol: tol,
        max_iter: Keyword.fetch!(opts, :max_iter),
        start: Keyword.fetch!(opts, :start)
      }
    end
  end

  defmodule BvlsResult do
    @moduledoc """
    Solution and diagnostics returned by `Sidereon.LeastSquares.lsq_linear_bvls/5`.
    """

    @enforce_keys [:x, :cost, :fun, :optimality, :active_mask, :nit, :factorizations, :status, :success]
    defstruct @enforce_keys

    @type status :: :iteration_limit | :optimality | :cost_change | :unconstrained
    @type t :: %__MODULE__{
            x: [float()],
            cost: float(),
            fun: [float()],
            optimality: float(),
            active_mask: [integer()],
            nit: non_neg_integer(),
            factorizations: non_neg_integer(),
            status: status(),
            success: boolean()
          }
  end

  defmodule NnlsOptions do
    @moduledoc """
    Optional iteration limit and warm start for `Sidereon.LeastSquares.nnls_with_options/3`.

    `start` may be `nil`, `{:parameters, [number()]}`, or `{:active_mask, [-1 | 0 | 1]}`.
    It changes the work, and whether a given `max_iter` or the limit of work is
    reached, but not the minimum.
    """

    use Sidereon.Validation.OptionKeys

    defstruct max_iter: nil, start: nil

    @type t :: %__MODULE__{
            max_iter: non_neg_integer() | nil,
            start: BvlsOptions.start()
          }

    @doc "Return the default NNLS options."
    @spec default() :: t()
    def default, do: %__MODULE__{}

    @doc "Build NNLS options from keyword overrides."
    @spec new(keyword()) :: t()
    @option_keys {[:max_iter, :start], raise: true}
    def new(opts \\ []) when is_list(opts) do
      opts = Keyword.validate!(opts, max_iter: nil, start: nil)

      %__MODULE__{
        max_iter: Keyword.fetch!(opts, :max_iter),
        start: Keyword.fetch!(opts, :start)
      }
    end
  end

  defmodule NnlsResult do
    @moduledoc """
    Solution and diagnostics returned by `Sidereon.LeastSquares.nnls/3` and
    `Sidereon.LeastSquares.nnls_with_options/3`.
    """

    @enforce_keys [:x, :residual_norm, :active_mask, :factorizations]
    defstruct @enforce_keys

    @type t :: %__MODULE__{
            x: [float()],
            residual_norm: float(),
            active_mask: [integer()],
            factorizations: non_neg_integer()
          }
  end

  defmodule QpOptions do
    @moduledoc """
    Relaxation tolerance and active-set step budget for
    `Sidereon.LeastSquares.solve_dense_qp/7`.

    `tolerance`, at least 0 and below 1, relaxes all equalities and inequalities if
    they, with the bounds, have no common point. It is relative to the size of their
    numbers. `0.0` refuses every contradiction. It changes no result of a feasible
    problem.
    """

    use Sidereon.Validation.OptionKeys

    alias Sidereon.NIF

    @enforce_keys [:tolerance, :max_steps]
    defstruct [:tolerance, :max_steps]

    @type t :: %__MODULE__{
            tolerance: float(),
            max_steps: non_neg_integer()
          }

    @doc "Return the core default QP options."
    @spec default() :: t()
    def default do
      {tolerance, max_steps} = NIF.trls_qp_default_options()
      %__MODULE__{tolerance: tolerance, max_steps: max_steps}
    end

    @doc "Build QP options from keyword overrides over `default/0`."
    @spec new(keyword()) :: t()
    @option_keys {[:max_steps, :tolerance], raise: true}
    def new(opts \\ []) when is_list(opts) do
      defaults = default()
      opts = Keyword.validate!(opts, tolerance: defaults.tolerance, max_steps: defaults.max_steps)

      tolerance =
        case Numbers.finite_float(Keyword.fetch!(opts, :tolerance)) do
          {:ok, f} -> f
          {:error, _} -> raise ArgumentError, "tolerance must be a finite number"
        end

      %__MODULE__{
        tolerance: tolerance,
        max_steps: Keyword.fetch!(opts, :max_steps)
      }
    end
  end

  defmodule QpResult do
    @moduledoc """
    Optimal point, multipliers, and active working set returned by
    `Sidereon.LeastSquares.solve_dense_qp/7`.

    `status` is `:optimal` for the given problem, or `:relaxed` if its constraints
    contradict each other and the result is optimal for the constraints relaxed by
    the `tolerance` option. `:unknown` stands for a status of a later engine.
    """

    @enforce_keys [
      :x,
      :objective,
      :equality_multipliers,
      :inequality_multipliers,
      :lower_multipliers,
      :upper_multipliers,
      :active_set,
      :steps,
      :status
    ]
    defstruct @enforce_keys

    @type constraint ::
            {:equality, non_neg_integer()}
            | {:inequality, non_neg_integer()}
            | {:lower_bound, non_neg_integer()}
            | {:upper_bound, non_neg_integer()}
            | {:fixed_bound, non_neg_integer()}

    @type t :: %__MODULE__{
            x: [float()],
            objective: float(),
            equality_multipliers: [float()],
            inequality_multipliers: [float()],
            lower_multipliers: [float()],
            upper_multipliers: [float()],
            active_set: [constraint()],
            steps: non_neg_integer(),
            status: :optimal | :relaxed | :unknown
          }
  end

  @type bound_value :: number() | :infinity | :neg_infinity

  @typedoc "The number beyond the range of a double that ended a solve. See the module doc."
  @type out_of_range :: :initial_cost | :step_cost | :gradient | :parameter_norm | :step

  @typedoc "Reason of a failed trust-region solve."
  @type solve_error :: atom() | {:out_of_range, out_of_range()}

  @type subproblem :: :scipy | :minpack_lmpar
  @type diff_step :: :default | number() | [number()]
  @type diff_step_scaling :: :unscaled | :from_x_scale

  @type spec ::
          %{required(:kind) => :linear, required(:a) => [[number()]], required(:b) => [number()]}
          | %{
              required(:kind) => :polynomial,
              required(:degree) => non_neg_integer(),
              required(:t) => [number()],
              required(:y) => [number()]
            }
          | %{required(:kind) => :exponential, required(:t) => [number()], required(:y) => [number()]}

  @doc """
  Solve a data-driven least-squares problem. See the module doc for the `spec`
  shapes and options.
  """
  @spec least_squares(spec(), keyword()) :: {:ok, Result.t()} | {:error, solve_error()}
  def least_squares(spec, opts \\ []) do
    with {:ok, base_args, ext_args} <- build_args(spec, opts) do
      result =
        case ext_args do
          :default -> apply(NIF, :trls_solve, base_args)
          extra -> apply(NIF, :trls_solve_with_options, base_args ++ extra)
        end

      decode_solve(result)
    end
  end

  @doc """
  Leave-one-out (drop-one) sweep over the residual rows for RAIM/FDE. Same
  `spec`/options as `least_squares/2`.
  """
  @spec least_squares_drop_one(spec(), keyword()) :: {:ok, DropOneReport.t()} | {:error, solve_error()}
  def least_squares_drop_one(spec, opts \\ []) do
    with {:ok, base_args, ext_args} <- build_args(spec, opts) do
      result =
        case ext_args do
          :default -> apply(NIF, :trls_solve_drop_one, base_args)
          extra -> apply(NIF, :trls_solve_drop_one_with_options, base_args ++ extra)
        end

      decode_drop_one(result)
    end
  end

  @doc """
  Solve the dense trust-region least-squares subproblem using the safeguarded
  Moré (1977) / MINPACK `lmpar` algorithm.

  `vt` is the row-major `k`-by-`n` matrix `Vᵀ` (a list of `k` rows of length
  `n`, or a flat list of `k * n` numbers), where `k = min(m, n)`.
  Returns `{:ok, {step, alpha}}` or `{:error, reason}`.
  """
  @spec solve_lsq_trust_region_lmpar(
          non_neg_integer(),
          non_neg_integer(),
          [number()],
          [number()],
          [[number()]] | [number()],
          number(),
          number()
        ) :: {:ok, {[float()], float()}} | {:error, atom()}
  @allowed_trf_option_keys [
    :x0,
    :x_scale,
    :loss,
    :f_scale,
    :ftol,
    :xtol,
    :gtol,
    :max_nfev,
    :backend,
    :subproblem,
    :diff_step,
    :diff_step_scaling
  ]
  @unsupported_trf_option_keys [:tol, :tolerance, :max_iter, :max_steps, :start, :n]
  @allowed_step_option_keys [:diff_step, :x_scale]
  @unsupported_step_option_keys [:loss, :subproblem, :tol, :tolerance, :max_iter, :max_steps, :start, :n]
  @allowed_bvls_option_keys [:tol, :max_iter, :start]
  @unsupported_bvls_option_keys [:tolerance, :max_steps, :n, :subproblem, :diff_step, :diff_step_scaling]
  @allowed_nnls_option_keys [:max_iter, :start, :n]
  @unsupported_nnls_option_keys [:tol, :tolerance, :max_steps, :subproblem, :diff_step, :diff_step_scaling]
  @allowed_qp_option_keys [:tolerance, :max_steps]
  @unsupported_qp_option_keys [:tol, :max_iter, :start, :n, :subproblem, :diff_step, :diff_step_scaling]

  def solve_lsq_trust_region_lmpar(n, m, uf, s, vt, delta, initial_alpha \\ 0.0) do
    with :ok <- validate_usize(n, "n"),
         :ok <- validate_usize(m, "m"),
         {:ok, uf_f} <- safe_floats(uf, "uf"),
         {:ok, s_f} <- safe_floats(s, "s"),
         {:ok, vt_flat} <- normalize_vt_flat(vt, m, n),
         {:ok, delta_f} <- safe_float(delta, "delta"),
         {:ok, alpha_f} <- safe_float(initial_alpha, "initial_alpha") do
      NIF.trls_solve_lsq_trust_region_lmpar(n, m, uf_f, s_f, vt_flat, delta_f, alpha_f)
    end
  end

  defp normalize_vt_flat([first | _] = vt, m, n) when is_list(first) do
    k = min(m, n)

    cond do
      length(vt) != k ->
        {:error, {:invalid_argument, "vt", "row count mismatch"}}

      Enum.all?(vt, fn row -> is_list(row) and length(row) == n end) ->
        case safe_floats(Enum.concat(vt), "vt") do
          {:ok, flat} -> {:ok, flat}
          {:error, _} -> {:error, {:invalid_argument, "vt", "inconsistent row lengths or non-numeric entries"}}
        end

      true ->
        {:error, {:invalid_argument, "vt", "inconsistent row lengths or non-numeric entries"}}
    end
  end

  defp normalize_vt_flat(vt, _m, _n) when is_list(vt), do: safe_floats(vt, "vt")
  defp normalize_vt_flat(_other, _m, _n), do: {:error, {:invalid_argument, "vt", "expected flat list or list of rows"}}

  @doc """
  Compute two-point finite-difference absolute step sizes at `x0` and `f0`.

  ## Options

    * `:diff_step` - `:default` (SciPy `diff_step = None`), scalar number, or
      per-parameter list of numbers.
    * `:x_scale` - optional list of positive parameter scales; when given, the
      step floor is taken from `max(x_scale[j], |x0[j]|)`.
  """
  @spec compute_absolute_step_2point([number()], [number()], keyword()) ::
          {:ok, [float()]} | {:error, term()}
  def compute_absolute_step_2point(x0, f0, opts \\ []) do
    with {:ok, opts} <- validate_keyword_opts(opts, @allowed_step_option_keys, @unsupported_step_option_keys),
         {:ok, x0_f} <- safe_floats(x0, "x0"),
         {:ok, f0_f} <- safe_floats(f0, "f0"),
         {:ok, diff_kind, diff_vals} <- diff_step(Keyword.get(opts, :diff_step, :default)),
         {:ok, scale} <- optional_float_list(Keyword.get(opts, :x_scale), :invalid_x_scale) do
      NIF.trls_compute_absolute_step_2point(x0_f, f0_f, diff_kind, diff_vals, scale)
    end
  end

  @doc """
  Minimize `0.5 * ||A x - b||₂²` subject to componentwise bounds `lb <= x <= ub`
  using bounded-variable least squares (BVLS).

  `a` is an `m`-by-`n` design matrix (list of `m` rows of length `n`), `b` has
  length `m`, and `lb`/`ub` have length `n` with `:neg_infinity` / `:infinity`
  marking unbounded sides. `options` accepts a `%BvlsOptions{}` or keyword list
  (`:tol`, `:max_iter`, `:start`).

  Parameters, residuals and cost are those of the exact minimizer for the given
  numbers, each rounded once. Dependent columns give the minimizer of least norm. A
  start changes the work and not the result, except where `:max_iter` or the limit of
  work ends a solve. `{:error, {:numerical_failure, reason}}` is returned where a
  result exceeds the range of a double, and where the exact solve exceeds a fixed limit
  of work.
  """
  @spec lsq_linear_bvls(
          [[number()]],
          [number()],
          [bound_value()],
          [bound_value()],
          BvlsOptions.t() | keyword()
        ) :: {:ok, BvlsResult.t()} | {:error, term()}
  def lsq_linear_bvls(a, b, lb, ub, options \\ BvlsOptions.default()) do
    with {:ok, a} <- Terms.list(a, fn _ -> {:invalid_argument, "a", "expected list of rows"} end),
         {:ok, b} <- Terms.list(b, fn _ -> {:invalid_argument, "b", "expected list of numbers"} end),
         {:ok, lb} <- Terms.list(lb, fn _ -> {:invalid_argument, "lb", "expected list of bounds"} end),
         {:ok, ub} <- Terms.list(ub, fn _ -> {:invalid_argument, "ub", "expected list of bounds"} end),
         {:ok, tol, max_iter, start_kind, start_params, start_mask} <- normalize_bvls_options(options),
         {:ok, flat_a, flat_b, m, n} <- flatten_design(a, b, length(lb), false),
         {:ok, lb_terms} <- normalize_bounds(lb),
         {:ok, ub_terms} <- normalize_bounds(ub) do
      case NIF.trls_lsq_linear_bvls(
             flat_a,
             flat_b,
             m,
             n,
             lb_terms,
             ub_terms,
             tol,
             max_iter,
             start_kind,
             start_params,
             start_mask
           ) do
        {:ok, fields} -> {:ok, struct!(BvlsResult, fields)}
        {:error, _} = err -> err
      end
    end
  end

  @doc """
  Minimize `||A x - b||₂` subject to `x >= 0` using the Lawson–Hanson method.

  `a` is an `m`-by-`n` design matrix (list of `m` rows of length `n`) and `b` has
  length `m`. Pass `max_iter` (`nil` for the default `3 * n`) or use
  `nnls_with_options/3` to supply warm-start parameters or an active mask.

  Parameters and residual norm are those of the exact minimizer for the given
  numbers, each rounded once. Dependent columns give the minimizer of least norm.
  `{:error, {:numerical_failure, reason}}` is returned where a result exceeds the range
  of a double, and where the exact solve exceeds a fixed limit of work.
  """
  @spec nnls([[number()]], [number()], non_neg_integer() | nil) ::
          {:ok, NnlsResult.t()} | {:error, term()}
  def nnls(a, b, max_iter \\ nil) do
    nnls_with_options(a, b, %NnlsOptions{max_iter: max_iter, start: nil})
  end

  @doc """
  Minimize `||A x - b||₂` subject to `x >= 0` with optional iteration limit and
  warm start (`%NnlsOptions{}` or keyword list `:max_iter`, `:start`, `:n`).
  """
  @spec nnls_with_options([[number()]], [number()], NnlsOptions.t() | keyword()) ::
          {:ok, NnlsResult.t()} | {:error, term()}
  def nnls_with_options(a, b, options \\ NnlsOptions.default()) do
    with {:ok, a} <- Terms.list(a, fn _ -> {:invalid_argument, "a", "expected list of rows"} end),
         {:ok, b} <- Terms.list(b, fn _ -> {:invalid_argument, "b", "expected list of numbers"} end),
         {:ok, max_iter, start_kind, start_params, start_mask, explicit_n} <- normalize_nnls_options(options, a),
         {:ok, flat_a, flat_b, m, n} <- flatten_design(a, b, explicit_n, true) do
      case NIF.trls_nnls(flat_a, flat_b, m, n, max_iter, start_kind, start_params, start_mask) do
        {:ok, fields} -> {:ok, struct!(NnlsResult, fields)}
        {:error, _} = err -> err
      end
    end
  end

  @doc """
  Minimize `0.5 * xᵀ H x + cᵀ x` subject to linear equalities `E x = e`,
  linear inequalities `G x >= g`, and box bounds `lb <= x <= ub` using the
  Goldfarb–Idnani active-set method.

  `h` is the symmetric `n`-by-`n` Hessian (list of `n` rows), `c` has length
  `n`, `eq` and `ineq` are `nil` or `{matrix_rows, rhs}`, and `lb`/`ub` have
  length `n` (using `:neg_infinity` / `:infinity` for absent sides).
  `options` accepts a `%QpOptions{}` or keyword list (`:tolerance`, `:max_steps`).

  Solution, objective and multipliers are those of the exact minimizer for the given
  numbers, each rounded once, and multipliers that are not unique have the least
  norm. `:infeasible`, `:unbounded`, `:non_convex` and `:semidefinite_hessian` are
  decisions on the exact problem, or on the relaxed one if the constraints contradict
  each other.

  Equalities and inequalities can contradict each other or the bounds because their
  numbers are rounded: `x = 0.1`, `y = 0.2` and `x + y = 0.3` have no common point. If
  the problem is infeasible and `:tolerance` is not zero, the right-hand side `b` of every row `a`
  is relaxed by `tolerance * (|b| + max |a_j| + sum(|a_j| * m_j))`, where `m_j` is the
  least size that the bounds of `x_j` admit, and the result has the status `:relaxed`.
  Bounds stay as they are. Constraints that still contradict each other
  return `{:error, :infeasible}`.

  `{:error, :numerical_failure}` is returned where a result exceeds the range of a
  double, and where the exact solve exceeds a fixed limit of work: for numbers that
  differ in size by hundreds of orders of magnitude, for hundreds of active constraints
  that nearly depend on each other, for nearly singular matrices, and for programs with
  hundreds of variables and thousands of rows whose equalities depend on each other or
  whose constraints are relaxed. The limit ends a solve after one to two minutes.
  """
  @spec solve_dense_qp(
          [[number()]],
          [number()],
          {[[number()]], [number()]} | nil,
          {[[number()]], [number()]} | nil,
          [bound_value()],
          [bound_value()],
          QpOptions.t() | keyword()
        ) :: {:ok, QpResult.t()} | {:error, term()}
  def solve_dense_qp(h, c, eq, ineq, lb, ub, options \\ QpOptions.default()) do
    with {:ok, h} <- Terms.list(h, fn _ -> {:invalid_argument, "h", "expected list of rows"} end),
         {:ok, c} <- Terms.list(c, fn _ -> {:invalid_argument, "c", "expected list of numbers"} end),
         {:ok, lb} <- Terms.list(lb, fn _ -> {:invalid_argument, "lb", "expected list of bounds"} end),
         {:ok, ub} <- Terms.list(ub, fn _ -> {:invalid_argument, "ub", "expected list of bounds"} end),
         {:ok, tolerance, max_steps} <- normalize_qp_options(options),
         n = length(c),
         {:ok, c_floats} <- safe_floats(c, "c"),
         {:ok, flat_h} <- flatten_matrix(h, n, n, "h"),
         {:ok, flat_eq} <- normalize_constraint_block(eq, n, "eq"),
         {:ok, flat_ineq} <- normalize_constraint_block(ineq, n, "ineq"),
         {:ok, lb_terms} <- normalize_bounds(lb),
         {:ok, ub_terms} <- normalize_bounds(ub) do
      case NIF.trls_solve_dense_qp(flat_h, c_floats, flat_eq, flat_ineq, lb_terms, ub_terms, tolerance, max_steps) do
        {:ok, fields} -> {:ok, struct!(QpResult, fields)}
        {:error, _} = err -> err
      end
    end
  end

  # --- argument assembly ----------------------------------------------------

  defp build_args(spec, opts) do
    with {:ok, opts} <- validate_keyword_opts(opts, @allowed_trf_option_keys, @unsupported_trf_option_keys),
         opts = OptionKeys.stated(opts),
         {:ok, kind, a, b, m, n, t, y, degree, default_x0} <- residual_args(spec),
         {:ok, x_scale_kind, x_scale_values} <- x_scale(Keyword.get(opts, :x_scale, :unit)),
         {:ok, loss} <- loss(Keyword.get(opts, :loss, :linear)),
         :ok <- if(loss == "linear", do: OptionKeys.idle(opts, f_scale: 1.0), else: :ok),
         {:ok, backend} <- backend(Keyword.get(opts, :backend, :native)),
         {:ok, subproblem} <- subproblem(Keyword.get(opts, :subproblem, CoreDefaults.get(:least_squares, :subproblem))),
         {:ok, diff_kind, diff_vals} <- diff_step(Keyword.get(opts, :diff_step, :default)),
         {:ok, diff_scaling} <- diff_step_scaling(Keyword.get(opts, :diff_step_scaling, :unscaled)),
         {:ok, x0} <- safe_floats(Keyword.get(opts, :x0, default_x0), "x0"),
         {:ok, f_scale} <- safe_float(Keyword.get(opts, :f_scale, 1.0), "f_scale"),
         {:ok, ftol} <- safe_float(Keyword.get(opts, :ftol, CoreDefaults.get(:solver, :ftol)), "ftol"),
         {:ok, xtol} <- safe_float(Keyword.get(opts, :xtol, CoreDefaults.get(:solver, :xtol)), "xtol"),
         {:ok, gtol} <- safe_float(Keyword.get(opts, :gtol, CoreDefaults.get(:solver, :gtol)), "gtol"),
         {:ok, max_nfev} <- max_nfev(Keyword.get(opts, :max_nfev)) do
      base = [
        kind,
        a,
        b,
        m,
        n,
        t,
        y,
        degree,
        x0,
        loss,
        f_scale,
        x_scale_kind,
        x_scale_values,
        max_nfev,
        ftol,
        xtol,
        gtol,
        backend
      ]

      ext =
        if subproblem == "scipy" and diff_kind == "default" and diff_scaling == "unscaled" do
          :default
        else
          [subproblem, diff_kind, diff_vals, diff_scaling]
        end

      {:ok, base, ext}
    end
  end

  defp residual_args(%{kind: :linear, a: a, b: b}) when is_list(a) and is_list(b) do
    with {:ok, flat_a, flat_b, m, n} <- flatten_design(a, b, 0, false) do
      {:ok, "linear", flat_a, flat_b, m, n, [], [], 0, List.duplicate(0.0, n)}
    end
  end

  defp residual_args(%{kind: :polynomial, degree: degree, t: t, y: y}) when is_list(t) and is_list(y) do
    with {:ok, degree} <- Numbers.integer(degree, :usize, on_error: fn _ -> :invalid_spec end),
         {:ok, t_f} <- safe_floats(t, "t"),
         {:ok, y_f} <- safe_floats(y, "y") do
      {:ok, "polynomial", [], [], 0, 0, t_f, y_f, degree, List.duplicate(0.0, degree + 1)}
    end
  end

  defp residual_args(%{kind: :exponential, t: t, y: y}) when is_list(t) and is_list(y) do
    with {:ok, t_f} <- safe_floats(t, "t"),
         {:ok, y_f} <- safe_floats(y, "y") do
      {:ok, "exponential", [], [], 0, 0, t_f, y_f, 0, [1.0, 0.0, 0.0]}
    end
  end

  defp residual_args(_spec), do: {:error, :invalid_spec}

  defp x_scale(:unit), do: {:ok, "unit", []}
  defp x_scale(:jac), do: {:ok, "jac", []}

  defp x_scale(values) when is_list(values) do
    case safe_floats(values, "x_scale") do
      {:ok, floats} -> {:ok, "values", floats}
      {:error, _} -> {:error, :invalid_x_scale}
    end
  end

  defp x_scale(_other), do: {:error, :invalid_x_scale}

  @losses [:linear, :soft_l1, :huber, :cauchy, :arctan]
  defp loss(loss) when loss in @losses, do: {:ok, Atom.to_string(loss)}
  defp loss(_other), do: {:error, :invalid_loss}

  defp backend(:native), do: {:ok, "native"}
  defp backend(:lapack), do: {:ok, "lapack"}
  defp backend(_other), do: {:error, :invalid_backend}

  defp subproblem(:scipy), do: {:ok, "scipy"}
  defp subproblem(:minpack_lmpar), do: {:ok, "minpack_lmpar"}
  defp subproblem(_other), do: {:error, :invalid_subproblem}

  defp diff_step(:default), do: {:ok, "default", []}

  defp diff_step(value) when is_number(value) do
    case safe_float(value, "diff_step") do
      {:ok, f} -> {:ok, "scalar", [f]}
      {:error, _} -> {:error, :invalid_diff_step}
    end
  end

  defp diff_step(values) when is_list(values) do
    case safe_floats(values, "diff_step") do
      {:ok, floats} -> {:ok, "per_parameter", floats}
      {:error, _} -> {:error, :invalid_diff_step}
    end
  end

  defp diff_step(_other), do: {:error, :invalid_diff_step}

  defp diff_step_scaling(:unscaled), do: {:ok, "unscaled"}
  defp diff_step_scaling(:from_x_scale), do: {:ok, "from_x_scale"}
  defp diff_step_scaling(_other), do: {:error, :invalid_diff_step_scaling}

  defp optional_float_list(nil, _err), do: {:ok, nil}

  defp optional_float_list(values, err) when is_list(values) do
    case safe_floats(values, "x_scale") do
      {:ok, floats} -> {:ok, floats}
      {:error, _} -> {:error, err}
    end
  end

  defp optional_float_list(_other, err), do: {:error, err}

  defp flatten_design(a, b, fallback_n, check_explicit_n?) do
    m = length(b)

    with {:ok, flat_b} <- safe_floats(b, "b") do
      cond do
        length(a) != m ->
          {:error, {:invalid_argument, "a", "row count mismatch"}}

        a == [] ->
          n = fallback_n || 0

          if Numbers.fits_usize?(n) do
            {:ok, [], flat_b, 0, n}
          else
            {:error, {:invalid_argument, "a", "invalid column count"}}
          end

        not Enum.all?(a, &is_list/1) ->
          {:error, {:invalid_argument, "a", "expected list of rows"}}

        true ->
          n = length(hd(a))

          cond do
            check_explicit_n? and fallback_n != nil and n != fallback_n ->
              {:error, {:invalid_argument, "n", "column count mismatch"}}

            Enum.all?(a, fn row -> length(row) == n end) ->
              case safe_floats(Enum.concat(a), "a") do
                {:ok, flat_a} -> {:ok, flat_a, flat_b, m, n}
                {:error, _} -> {:error, {:invalid_argument, "a", "inconsistent row lengths or non-numeric entries"}}
              end

            true ->
              {:error, {:invalid_argument, "a", "inconsistent row lengths or non-numeric entries"}}
          end
      end
    end
  end

  defp flatten_matrix(rows, expected_m, expected_n, name) do
    cond do
      length(rows) != expected_m ->
        {:error, {:invalid_argument, name, "row count mismatch"}}

      Enum.all?(rows, fn row -> is_list(row) and length(row) == expected_n end) ->
        case safe_floats(Enum.concat(rows), name) do
          {:ok, flat} -> {:ok, flat}
          {:error, _} -> {:error, {:invalid_argument, name, "inconsistent row lengths or non-numeric entries"}}
        end

      true ->
        {:error, {:invalid_argument, name, "inconsistent row lengths or non-numeric entries"}}
    end
  end

  defp normalize_constraint_block(nil, _n, _name), do: {:ok, nil}

  defp normalize_constraint_block({rows, rhs}, n, name) when is_list(rows) and is_list(rhs) do
    with {:ok, flat} <- flatten_matrix(rows, length(rhs), n, name),
         {:ok, rhs_floats} <- safe_floats(rhs, name) do
      {:ok, {flat, rhs_floats}}
    end
  end

  defp normalize_constraint_block(_other, _n, name),
    do: {:error, {:invalid_argument, name, "expected nil or {rows, rhs}"}}

  defp normalize_bounds(bounds) do
    bounds
    |> Enum.reduce_while({:ok, []}, fn
      v, {:ok, acc} when is_number(v) ->
        case safe_float(v, "bounds") do
          {:ok, f} -> {:cont, {:ok, [f | acc]}}
          {:error, _} = err -> {:halt, err}
        end

      v, {:ok, acc} when v in [:infinity, :neg_infinity, :nan] ->
        {:cont, {:ok, [v | acc]}}

      _other, _acc ->
        {:halt, {:error, {:invalid_argument, "bounds", "expected number or :infinity/:neg_infinity"}}}
    end)
    |> case do
      {:ok, list} -> {:ok, Enum.reverse(list)}
      {:error, _} = err -> err
    end
  end

  defp normalize_start(nil), do: {:ok, "none", [], []}

  defp normalize_start({:parameters, values}) when is_list(values) do
    case safe_floats(values, "start") do
      {:ok, floats} -> {:ok, "parameters", floats, []}
      {:error, _} -> {:error, {:invalid_argument, "start", "parameters must be finite numbers"}}
    end
  end

  defp normalize_start({:active_mask, mask}) when is_list(mask) do
    if Enum.all?(mask, fn v -> is_integer(v) and v in [-1, 0, 1] end) do
      {:ok, "active_mask", [], mask}
    else
      {:error, {:invalid_argument, "start", "active_mask entries must be -1, 0, or 1"}}
    end
  end

  defp normalize_start(_other), do: {:error, {:invalid_argument, "start", "invalid warm start"}}

  defp normalize_max_iter(max_iter) do
    Numbers.optional_integer(max_iter, :usize,
      on_error: fn _ -> {:invalid_argument, "max_iter", "must be non-negative integer within usize range"} end
    )
  end

  defp normalize_bvls_options(options) do
    with {:ok, validated} <-
           Options.validate(options,
             struct: BvlsOptions,
             allowed: @allowed_bvls_option_keys,
             unsupported: @unsupported_bvls_option_keys,
             on_error: &format_linear_option_error(&1, "BvlsOptions")
           ) do
      opts =
        case validated do
          %BvlsOptions{} = s ->
            s

          kw ->
            %BvlsOptions{
              tol: Keyword.get(kw, :tol, 1.0e-10),
              max_iter: Keyword.get(kw, :max_iter),
              start: Keyword.get(kw, :start)
            }
        end

      with {:ok, tol_f} <- safe_float(opts.tol, "tol"),
           {:ok, max_iter} <- normalize_max_iter(opts.max_iter),
           {:ok, start_kind, start_params, start_mask} <- normalize_start(opts.start) do
        {:ok, tol_f, max_iter, start_kind, start_params, start_mask}
      end
    end
  end

  defp normalize_nnls_options(options, a) do
    check_n_matches_a = fn
      %NnlsOptions{} ->
        :ok

      kw ->
        case {Keyword.get(kw, :n), a} do
          {n, [first | _]} when is_integer(n) and is_list(first) and n != length(first) ->
            {:error, {:n, "column count mismatch"}}

          _ ->
            :ok
        end
    end

    with {:ok, validated} <-
           Options.validate(options,
             struct: NnlsOptions,
             allowed: @allowed_nnls_option_keys,
             unsupported: @unsupported_nnls_option_keys,
             check_data: check_n_matches_a,
             on_error: fn
               {:contradicts_data, :n, reason} -> {:invalid_argument, "n", reason}
               other -> format_linear_option_error(other, "NnlsOptions")
             end
           ) do
      case validated do
        %NnlsOptions{max_iter: max_iter, start: start} ->
          with {:ok, max_iter} <- normalize_max_iter(max_iter),
               {:ok, start_kind, start_params, start_mask} <- normalize_start(start) do
            {:ok, max_iter, start_kind, start_params, start_mask, nil}
          end

        kw ->
          explicit_n = Keyword.get(kw, :n)

          with :ok <- validate_optional_usize(explicit_n, "n"),
               {:ok, max_iter} <- normalize_max_iter(Keyword.get(kw, :max_iter)),
               {:ok, start_kind, start_params, start_mask} <- normalize_start(Keyword.get(kw, :start)) do
            {:ok, max_iter, start_kind, start_params, start_mask, explicit_n}
          end
      end
    end
  end

  defp normalize_qp_options(options) do
    with {:ok, validated} <-
           Options.validate(options,
             struct: QpOptions,
             allowed: @allowed_qp_option_keys,
             unsupported: @unsupported_qp_option_keys,
             on_error: &format_linear_option_error(&1, "QpOptions")
           ) do
      opts =
        case validated do
          %QpOptions{} = s ->
            s

          kw ->
            defaults = QpOptions.default()

            %QpOptions{
              tolerance: Keyword.get(kw, :tolerance, defaults.tolerance),
              max_steps: Keyword.get(kw, :max_steps, defaults.max_steps)
            }
        end

      with {:ok, tol_f} <- safe_float(opts.tolerance, "tolerance"),
           :ok <- validate_usize(opts.max_steps, "max_steps") do
        {:ok, tol_f, opts.max_steps}
      end
    end
  end

  defp format_linear_option_error({:unsupported, key}, _struct_name),
    do: {:invalid_argument, "options", "unsupported option #{inspect(key)}"}

  defp format_linear_option_error({:unknown, key}, _struct_name),
    do: {:invalid_argument, "options", "unknown option #{inspect(key)}"}

  defp format_linear_option_error({:wrong_struct, mod}, struct_name),
    do: {:invalid_argument, "options", "expected #{struct_name} or keyword list, got #{inspect(mod)}"}

  defp format_linear_option_error(_other, struct_name),
    do: {:invalid_argument, "options", "expected #{struct_name} or keyword list"}

  defp validate_keyword_opts(opts, allowed, unsupported) do
    Options.validate(opts,
      allowed: allowed,
      unsupported: unsupported,
      on_error: fn
        {:unsupported, key} -> {:invalid_option, key}
        {:unknown, key} -> {:invalid_option, key}
        _ -> {:invalid_option, :opts}
      end
    )
  end

  defp validate_usize(n, field) do
    case Numbers.integer(n, :usize) do
      {:ok, _} -> :ok
      {:error, _} -> {:error, {:invalid_argument, field, "must be non-negative integer within usize range"}}
    end
  end

  defp validate_optional_usize(nil, _field), do: :ok
  defp validate_optional_usize(n, field), do: validate_usize(n, field)

  # A negative budget tells the core to use the SciPy default (100 * n).
  defp max_nfev(nil), do: {:ok, -1}

  defp max_nfev(n) do
    Numbers.integer(n, :i64, min: 0, on_error: fn _ -> :invalid_max_nfev end)
  end

  defp safe_float(value, field) do
    Numbers.finite_float(value,
      on_error: fn
        :overflow -> {:invalid_argument, field, "numeric overflow"}
        _ -> {:invalid_argument, field, "expected finite number"}
      end
    )
  end

  defp safe_floats(values, field) do
    Numbers.finite_float_list(values,
      on_error: fn
        :overflow -> {:invalid_argument, field, "numeric overflow"}
        _ -> {:invalid_argument, field, "expected list of finite numbers"}
      end
    )
  end

  # --- result decoding ------------------------------------------------------

  defp decode_solve({:ok, result_tuple}), do: {:ok, to_result(result_tuple)}
  defp decode_solve({:error, _reason} = err), do: err

  defp decode_drop_one({:ok, {base, drops, cost_delta}}) do
    {:ok,
     %DropOneReport{
       base: to_result(base),
       drops: Enum.map(drops, &to_result/1),
       cost_delta: cost_delta
     }}
  end

  defp decode_drop_one({:error, _reason} = err), do: err

  defp to_result({{x, cost, fun, jac_flat, m, n}, {grad, optimality, nfev, njev, status, success}}) do
    %Result{
      x: x,
      cost: cost,
      residuals: fun,
      jacobian: reshape(jac_flat, m, n),
      grad: grad,
      optimality: optimality,
      nfev: nfev,
      njev: njev,
      status: status,
      success: success
    }
  end

  defp reshape(_flat, 0, _n), do: []
  defp reshape(_flat, _m, 0), do: []
  defp reshape(flat, _m, n), do: Enum.chunk_every(flat, n)
end

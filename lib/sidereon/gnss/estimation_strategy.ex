defmodule Sidereon.GNSS.EstimationStrategy do
  @moduledoc """
  The named ways in which a position, a baseline or a precise point position is solved.

  A strategy fixes the order of the operations of a solve. State one as `:strategy` of
  `Sidereon.GNSS.Positioning.solve/4`, of `Sidereon.GNSS.RTK.solve_rtk_float/1` and
  `Sidereon.GNSS.RTK.solve_rtk_fixed/1`, or of the static solves of
  `Sidereon.GNSS.PrecisePositioning`:

    * `:reference` - what a solve does without a strategy. It has the operation order of the
      reference implementation of its technique, such as RTKLIB for baselines.
    * `:canonical` - a position with the light time iterated until it converges, the rotation
      of the earth in closed form and the geodetic frame of WGS 84; a baseline or a precise
      point position with square-root factorizations.
    * `:owned_deterministic` - a position whose trust region has a fixed order of scalar
      operations. The baselines and the precise point positions do not have it.

  The results of two strategies differ in their last digits, or by the difference of the
  models. `describe/2` names the choice of each stage.
  """

  use Sidereon.Validation.OptionKeys

  alias Sidereon.CoreDefaults
  alias Sidereon.NIF
  alias Sidereon.Validation.Numbers
  alias Sidereon.Validation.Terms

  @typedoc "What a strategy estimates: a position from pseudoranges, a baseline or a precise point position."
  @type technique :: :spp | :rtk | :ppp

  @type t :: :reference | :canonical | :owned_deterministic

  @typedoc """
  The operation order of a strategy.

    * `:range` - how the transmission time is placed and the range formed
    * `:sagnac` - the correction for the rotation of the earth during the flight of the signal
    * `:frame` - the local frame
    * `:normal` - how the normal equations are formed and reduced
    * `:solver` - the linear solve. The reference position takes the least-squares steps of
      RTKLIB and does not use it.
  """
  @type recipe :: %{
          range:
            :rtklib_satposs_pseudorange
            | :spp_measured_pseudorange_fixed_iter
            | :observable_rounded_microsecond_fixed_iter
            | :rtk_provided_tx_first_order_sagnac
            | :canonical_light_time_closed_form_sagnac,
          sagnac: :closed_form_z_rotation | :rtklib_first_order_scalar | :off,
          frame: :spp_skyfield_au_three_iter | :dop_enu_rotation | :canonical_wgs84,
          normal:
            :spp_weighted_residual_finite_difference
            | :rtk_double_difference_block_first_tie
            | :ppp_dense_last_tie
            | :canonical_square_root,
          solver:
            :nalgebra_trf_legacy
            | :flat_gaussian_first_tie
            | :dense_gaussian_last_tie
            | :scipy_host_lapack_reference
            | :owned_deterministic_cholesky
            | :owned_deterministic_trf
        }

  @typedoc """
  A test of the residuals that belongs to a technique, and how it normalizes a single
  residual. `:residual_norm` is `nil` for a test of the weighted sum.
  """
  @type screen :: %{
          kind: :raim_chi_square | :rtk_fixed_residual_validation | :ppp_float_leave_one_out,
          residual_norm: :rtk_inverse_sigma_residual | :ppp_inverse_sigma_magnitude | nil
        }

  @type description :: %{technique: technique(), strategy: t(), recipe: recipe(), screens: [screen()]}

  @typedoc """
  How the integers of a fixed solve are formed and accepted.

  `:partial_min_ambiguities` is the least number of ambiguities of a subset, `nil` where only
  the whole set counts. `:float_only_gating` tells whether the search leaves out the
  constellations whose ambiguities stay float. A `:ratio_threshold` of `0.0` is no ratio test.
  """
  @type ambiguity_policy :: %{
          differencing: :double_difference_per_system_reference | :undifferenced,
          float_only_gating: boolean(),
          partial_min_ambiguities: pos_integer() | nil,
          ratio_threshold: float()
        }

  @doc """
  Describe the operation order of a strategy.

      iex> {:ok, description} = Sidereon.GNSS.EstimationStrategy.describe(:rtk, :canonical)
      iex> {description.recipe.normal, description.recipe.solver}
      {:canonical_square_root, :owned_deterministic_cholesky}

  A strategy that the technique does not have is `{:error, {:invalid_option, :strategy}}`.
  """
  @spec describe(technique(), t()) :: {:ok, description()} | {:error, term()}
  def describe(technique, strategy \\ :reference)

  def describe(technique, strategy) when technique in [:spp, :rtk, :ppp] do
    with {:ok, strategy} <- check(strategy, technique), do: {:ok, NIF.estimation_strategy_describe(technique, strategy)}
  end

  def describe(_technique, _strategy), do: {:error, {:invalid_option, :technique}}

  @doc """
  The policy of the integers of a fixed solve.

  `solve` is `:rtk_static` for a static baseline with a search over subsets,
  `:rtk_sequential` for the epochs of the baseline filter, or `:ppp` for a precise point
  position.

  Options:

    * `:ratio_threshold` - the least ratio of the scores of the second best and the best
      integers, at least 1, or `0` for no test. The default is that of the solve.
    * `:partial_min_ambiguities` - the least number of ambiguities of a subset, for
      `:rtk_static` alone. The default is that of `Sidereon.GNSS.RTK.solve_rtk_fixed/1`.
  """
  @spec ambiguity_policy(:rtk_static | :rtk_sequential | :ppp, keyword()) ::
          {:ok, ambiguity_policy()} | {:error, term()}
  @option_keys [:ratio_threshold, :partial_min_ambiguities]
  def ambiguity_policy(solve, opts \\ [])

  def ambiguity_policy(solve, opts) when solve in [:rtk_static, :rtk_sequential, :ppp] do
    with {:ok, ratio} <- ratio_threshold(Keyword.get(opts, :ratio_threshold, default_ratio(solve))),
         {:ok, least} <- partial_min_ambiguities(solve, opts[:partial_min_ambiguities]) do
      {:ok, NIF.estimation_ambiguity_policy(solve, ratio, least)}
    end
  end

  def ambiguity_policy(_solve, _opts), do: {:error, {:invalid_option, :solve}}

  defp default_ratio(:rtk_static), do: CoreDefaults.get(:rtk_fixed, :ratio_threshold)
  defp default_ratio(:rtk_sequential), do: CoreDefaults.get(:rtk_update, :ratio_threshold)
  defp default_ratio(:ppp), do: CoreDefaults.get(:ppp, :integer_ratio_threshold)

  defp ratio_threshold(value) do
    case Numbers.finite_float(value, []) do
      {:ok, ratio} when ratio == 0.0 or ratio >= 1.0 -> {:ok, ratio}
      _refused -> {:error, {:invalid_option, :ratio_threshold}}
    end
  end

  defp partial_min_ambiguities(:rtk_static, nil), do: {:ok, CoreDefaults.get(:rtk_fixed, :partial_min_ambiguities)}

  defp partial_min_ambiguities(:rtk_static, least) when is_integer(least) and least > 0 and least <= 0xFFFFFFFF,
    do: {:ok, least}

  defp partial_min_ambiguities(:rtk_static, _least), do: {:error, {:invalid_option, :partial_min_ambiguities}}
  defp partial_min_ambiguities(_solve, nil), do: {:ok, 0}
  defp partial_min_ambiguities(_solve, _least), do: {:error, {:unsupported_option, :partial_min_ambiguities}}

  @doc false
  # The `:strategy` of a solve, `:reference` where none is stated.
  @spec option(keyword() | map(), technique()) :: {:ok, t()} | {:error, {:invalid_option, :strategy}}
  def option(opts, technique), do: check(opts[:strategy] || :reference, technique)

  defp check(strategy, technique) do
    Terms.member(strategy, strategies(technique), fn _ -> {:invalid_option, :strategy} end)
  end

  defp strategies(:spp), do: [:reference, :canonical, :owned_deterministic]
  defp strategies(_technique), do: [:reference, :canonical]
end

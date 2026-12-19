defmodule Sidereon.GeometryQuality do
  @moduledoc """
  Geometry observability and covariance-validation diagnostics.

  The `tier` field classifies the solve design as:

    * `:rank_deficient` - at least one parameter is not observable.
    * `:zero_redundancy` - full rank, but no residual degrees of freedom.
    * `:weak` - full rank with residual degrees of freedom, but above a condition-number or GDOP cutoff.
    * `:nominal` - full rank and within the configured cutoffs.

  `:zero_redundancy` bounds are not validated unless `covariance_validated` is
  true. `:weak` bounds are reported without clamping.
  """

  alias Sidereon.NIF

  @typedoc "Observability tier returned by the core geometry classifier."
  @type observability_tier :: :rank_deficient | :zero_redundancy | :weak | :nominal

  @typedoc "Float or symbolic non-finite value accepted by the geometry classifier."
  @type maybe_non_finite :: number() | :infinity | :neg_infinity | :nan

  defmodule Thresholds do
    @moduledoc """
    Configurable condition-number and GDOP cutoffs for `Sidereon.GeometryQuality.classify/7`.

    Matches `sidereon::GeometryQualityThresholds`. Default values come from the core
    (`cond_cutoff = 1.0e8`, `gdop_cutoff = 10.0`).
    """

    alias Sidereon.NIF

    @enforce_keys [:cond_cutoff, :gdop_cutoff]
    defstruct [:cond_cutoff, :gdop_cutoff]

    @type t :: %__MODULE__{
            cond_cutoff: Sidereon.GeometryQuality.maybe_non_finite(),
            gdop_cutoff: Sidereon.GeometryQuality.maybe_non_finite()
          }

    @doc "Return the core default geometry quality thresholds."
    @spec default() :: t()
    def default do
      {cond_cutoff, gdop_cutoff} = NIF.geometry_quality_default_thresholds()
      %__MODULE__{cond_cutoff: cond_cutoff, gdop_cutoff: gdop_cutoff}
    end

    @doc "Construct geometry quality thresholds from explicit condition-number and GDOP cutoffs."
    @spec new(Sidereon.GeometryQuality.maybe_non_finite(), Sidereon.GeometryQuality.maybe_non_finite()) :: t()
    def new(cond_cutoff, gdop_cutoff) do
      %__MODULE__{
        cond_cutoff: normalize_cutoff(cond_cutoff),
        gdop_cutoff: normalize_cutoff(gdop_cutoff)
      }
    end

    defp normalize_cutoff(value) when value in [:infinity, :neg_infinity, :nan], do: value
    defp normalize_cutoff(value) when is_number(value), do: value / 1.0
  end

  @typedoc "Geometry observability and covariance-validation diagnostics."
  @type t :: %__MODULE__{
          tier: observability_tier(),
          redundancy: integer(),
          rank: non_neg_integer(),
          condition_number: maybe_non_finite(),
          gdop: maybe_non_finite(),
          raim_checkable: boolean(),
          covariance_validated: boolean()
        }

  @enforce_keys [
    :tier,
    :redundancy,
    :rank,
    :condition_number,
    :gdop,
    :raim_checkable,
    :covariance_validated
  ]
  defstruct [
    :tier,
    :redundancy,
    :rank,
    :condition_number,
    :gdop,
    :raim_checkable,
    :covariance_validated
  ]

  @doc """
  Classify geometry observability and covariance validation from scalar
  diagnostics using `sidereon_core::geometry_quality::classify`.

  `thresholds` may be a `%Sidereon.GeometryQuality.Thresholds{}` struct or a map
  containing `:cond_cutoff` and `:gdop_cutoff` (defaults to `Thresholds.default/0`).
  Non-finite values may be passed as `:infinity`, `:neg_infinity`, or `:nan`.
  """
  @spec classify(
          non_neg_integer(),
          non_neg_integer(),
          integer(),
          maybe_non_finite(),
          maybe_non_finite(),
          boolean(),
          Thresholds.t() | %{cond_cutoff: maybe_non_finite(), gdop_cutoff: maybe_non_finite()}
        ) :: t()
  def classify(rank, n_params, redundancy, condition_number, gdop, has_valid_prior, thresholds \\ Thresholds.default())
      when is_integer(rank) and rank >= 0 and is_integer(n_params) and n_params >= 0 and is_integer(redundancy) and
             is_boolean(has_valid_prior) do
    if redundancy < -2_147_483_648 or redundancy > 2_147_483_647 do
      raise ArgumentError, "redundancy exceeds 32-bit signed integer range, got: #{redundancy}"
    end

    {cond_cutoff, gdop_cutoff} = extract_thresholds(thresholds)

    NIF.geometry_quality_classify(
      rank,
      n_params,
      redundancy,
      encode_float(condition_number),
      encode_float(gdop),
      has_valid_prior,
      encode_float(cond_cutoff),
      encode_float(gdop_cutoff)
    )
    |> from_nif()
  end

  @doc """
  Return the canonical snake_case label for an observability tier.
  """
  @spec observability_tier_label(observability_tier()) :: String.t()
  def observability_tier_label(:rank_deficient), do: "rank_deficient"
  def observability_tier_label(:zero_redundancy), do: "zero_redundancy"
  def observability_tier_label(:weak), do: "weak"
  def observability_tier_label(:nominal), do: "nominal"

  @doc """
  Decode the NIF tuple representation into a geometry diagnostics struct.
  """
  @spec from_nif({atom(), integer(), non_neg_integer(), maybe_non_finite(), maybe_non_finite(), boolean(), boolean()}) ::
          t()
  def from_nif({tier, redundancy, rank, condition_number, gdop, raim_checkable, covariance_validated}) do
    %__MODULE__{
      tier: tier,
      redundancy: redundancy,
      rank: rank,
      condition_number: condition_number,
      gdop: gdop,
      raim_checkable: raim_checkable,
      covariance_validated: covariance_validated
    }
  end

  @doc """
  Encode a geometry diagnostics struct into the tuple representation used by the NIF.
  """
  @spec to_nif(t()) ::
          {atom(), integer(), non_neg_integer(), maybe_non_finite(), maybe_non_finite(), boolean(), boolean()}
  def to_nif(%__MODULE__{} = quality) do
    {
      quality.tier,
      quality.redundancy,
      quality.rank,
      quality.condition_number,
      quality.gdop,
      quality.raim_checkable,
      quality.covariance_validated
    }
  end

  defp extract_thresholds(%Thresholds{cond_cutoff: cond_cutoff, gdop_cutoff: gdop_cutoff}) do
    {cond_cutoff, gdop_cutoff}
  end

  defp extract_thresholds(%{cond_cutoff: cond_cutoff, gdop_cutoff: gdop_cutoff}) do
    {cond_cutoff, gdop_cutoff}
  end

  defp encode_float(value) when value in [:infinity, :neg_infinity, :nan], do: value
  defp encode_float(value) when is_number(value), do: value / 1.0
end

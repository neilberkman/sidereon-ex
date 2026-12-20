defmodule Sidereon.ILS do
  @moduledoc """
  Integer least-squares search helpers.
  """

  alias Sidereon.NIF
  alias Sidereon.NifCall

  defmodule LambdaSearchOptions do
    @moduledoc """
    Options for bounded-iteration LAMBDA integer least-squares search.

    `iteration_limit` defaults to `1_000_000` and may be set up to
    `Sidereon.ILS.max_lambda_search_iterations/0`.
    """

    @default_iteration_limit 1_000_000

    defstruct iteration_limit: @default_iteration_limit

    @type t :: %__MODULE__{iteration_limit: pos_integer()}

    @doc "Return the default LAMBDA search options."
    @spec default() :: t()
    def default, do: %__MODULE__{iteration_limit: @default_iteration_limit}

    @doc "Build LAMBDA search options from keyword overrides."
    @spec new(keyword()) :: t()
    def new(opts \\ []) when is_list(opts) do
      opts = Keyword.validate!(opts, iteration_limit: @default_iteration_limit)
      %__MODULE__{iteration_limit: Keyword.fetch!(opts, :iteration_limit)}
    end
  end

  @type result :: %{
          fixed: [integer()],
          fixed_status: boolean(),
          ratio: float() | :infinity,
          best_score: float(),
          second_best_score: float() | nil,
          candidates_evaluated: non_neg_integer(),
          covariance: [[float()]],
          covariance_inverse: [[float()]]
        }

  @doc """
  Maximum allowed `iteration_limit` accepted by `lambda_ils_search_with_options/4`.
  """
  @spec max_lambda_search_iterations() :: pos_integer()
  def max_lambda_search_iterations do
    NIF.ils_max_lambda_search_iterations()
  end

  @doc """
  Run LAMBDA integer least-squares search.
  """
  @spec lambda_ils_search([number()], [[number()]], number()) ::
          {:ok, result()} | {:error, term()}
  def lambda_ils_search(float_cycles, covariance, ratio_threshold \\ 3.0)
      when is_list(float_cycles) and is_list(covariance) and is_number(ratio_threshold) do
    with :ok <- validate_inputs(float_cycles, covariance) do
      NIF.ils_lambda_search(float_list(float_cycles), matrix(covariance), ratio_threshold / 1.0)
      |> decode_result()
    end
  rescue
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, :ils_lambda_search)
  end

  @doc """
  Run LAMBDA integer least-squares search with explicit search options.

  Returns `{:error, {:iteration_limit_exceeded, limit}}` if the enumeration
  reaches `options.iteration_limit` before finishing.
  """
  @spec lambda_ils_search_with_options(
          [number()],
          [[number()]],
          number(),
          LambdaSearchOptions.t() | keyword()
        ) :: {:ok, result()} | {:error, term()}
  def lambda_ils_search_with_options(
        float_cycles,
        covariance,
        ratio_threshold \\ 3.0,
        options \\ LambdaSearchOptions.default()
      )
      when is_list(float_cycles) and is_list(covariance) and is_number(ratio_threshold) do
    with :ok <- validate_inputs(float_cycles, covariance),
         {:ok, iteration_limit} <- extract_iteration_limit(options) do
      NIF.ils_lambda_search_with_options(
        float_list(float_cycles),
        matrix(covariance),
        ratio_threshold / 1.0,
        iteration_limit
      )
      |> decode_result()
    end
  rescue
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, :ils_lambda_search_with_options)
  end

  @doc """
  Run bounded integer least-squares search.
  """
  @spec bounded_ils_search([number()], [[number()]], integer(), pos_integer(), number()) ::
          {:ok, result()} | {:error, term()}
  def bounded_ils_search(float_cycles, covariance, radius \\ 1, candidate_limit \\ 200_000, ratio_threshold \\ 3.0)
      when is_list(float_cycles) and is_list(covariance) and is_integer(radius) and is_integer(candidate_limit) and
             is_number(ratio_threshold) do
    with :ok <- validate_inputs(float_cycles, covariance) do
      NIF.ils_search(
        float_list(float_cycles),
        matrix(covariance),
        radius,
        candidate_limit,
        ratio_threshold / 1.0
      )
      |> decode_result()
    end
  rescue
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, :ils_search)
  end

  defp validate_inputs(float_cycles, covariance) do
    n = length(float_cycles)
    bad_row = Enum.find(covariance, fn row -> not is_list(row) or length(row) != n end)
    bad_width = if is_list(bad_row), do: length(bad_row), else: :non_list

    cond do
      n == 0 -> {:error, {:invalid_dimensions, 0, 0}}
      length(covariance) != n -> {:error, {:invalid_dimensions, n, length(covariance)}}
      bad_row -> {:error, {:invalid_dimensions, n, bad_width}}
      not Enum.all?(float_cycles, &is_number/1) -> {:error, :non_finite_input}
      not Enum.all?(covariance, fn row -> Enum.all?(row, &is_number/1) end) -> {:error, :non_finite_input}
      true -> :ok
    end
  end

  defp float_list(values), do: Enum.map(values, &(&1 / 1.0))
  defp matrix(rows), do: Enum.map(rows, &float_list/1)

  defp decode_result({:ok, {fixed, status, ratio, best, second, evaluated, {covariance, covariance_inverse}}}) do
    {:ok,
     %{
       fixed: fixed,
       fixed_status: status,
       ratio: ratio,
       best_score: best,
       second_best_score: second,
       candidates_evaluated: evaluated,
       covariance: covariance,
       covariance_inverse: covariance_inverse
     }}
  end

  defp decode_result({:error, reason}), do: {:error, reason}

  @max_usize 18_446_744_073_709_551_615

  defp extract_iteration_limit(%LambdaSearchOptions{iteration_limit: limit})
       when is_integer(limit) and limit >= 0 and limit <= @max_usize,
       do: {:ok, limit}

  defp extract_iteration_limit(opts) when is_list(opts) do
    if Keyword.keyword?(opts) do
      case Enum.find(Keyword.keys(opts), &(&1 != :iteration_limit)) do
        nil ->
          case Keyword.get(opts, :iteration_limit, 1_000_000) do
            limit when is_integer(limit) and limit >= 0 and limit <= @max_usize -> {:ok, limit}
            _ -> {:error, :invalid_input}
          end

        unknown ->
          {:error, {:invalid_option, unknown}}
      end
    else
      {:error, :invalid_input}
    end
  end

  defp extract_iteration_limit(_other), do: {:error, :invalid_input}
end

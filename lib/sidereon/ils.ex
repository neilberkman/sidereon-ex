defmodule Sidereon.ILS do
  @moduledoc """
  Integer least-squares search helpers.
  """

  alias Sidereon.CoreDefaults
  alias Sidereon.NIF
  alias Sidereon.NifCall
  alias Sidereon.Validation.{Numbers, Options, Terms}

  defmodule LambdaSearchOptions do
    @moduledoc """
    Options for bounded-iteration LAMBDA integer least-squares search.

    `iteration_limit` defaults to `1_000_000` and may be set up to
    `Sidereon.ILS.max_lambda_search_iterations/0`.
    """

    use Sidereon.Validation.OptionKeys

    defstruct [:iteration_limit]

    @type t :: %__MODULE__{iteration_limit: pos_integer() | nil}

    @doc "Return the default LAMBDA search options."
    @spec default() :: t()
    def default, do: %__MODULE__{iteration_limit: CoreDefaults.get(:lambda_search, :iteration_limit)}

    @doc "Build LAMBDA search options from keyword overrides."
    @spec new(keyword()) :: t()
    @option_keys {[:iteration_limit], raise: true}
    def new(opts \\ []) when is_list(opts) do
      opts = Keyword.validate!(opts, iteration_limit: CoreDefaults.get(:lambda_search, :iteration_limit))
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
  def lambda_ils_search(float_cycles, covariance, ratio_threshold \\ 3.0) do
    with {:ok, cycles_f, cov_f} <- validate_and_encode_inputs(float_cycles, covariance),
         {:ok, ratio_f} <- Numbers.finite_float(ratio_threshold, on_error: &ils_num_error/1) do
      NIF.ils_lambda_search(cycles_f, cov_f, ratio_f)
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
      ) do
    with {:ok, cycles_f, cov_f} <- validate_and_encode_inputs(float_cycles, covariance),
         {:ok, ratio_f} <- Numbers.finite_float(ratio_threshold, on_error: &ils_num_error/1),
         {:ok, iteration_limit} <- extract_iteration_limit(options) do
      NIF.ils_lambda_search_with_options(cycles_f, cov_f, ratio_f, iteration_limit)
      |> decode_result()
    end
  rescue
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, :ils_lambda_search_with_options)
  end

  @doc """
  Run bounded integer least-squares search. The default candidate limit is that of
  `sidereon-core`, `200_000`.
  """
  @spec bounded_ils_search([number()], [[number()]], integer(), pos_integer(), number()) ::
          {:ok, result()} | {:error, term()}
  def bounded_ils_search(
        float_cycles,
        covariance,
        radius \\ 1,
        candidate_limit \\ CoreDefaults.get(:bounded_search, :candidate_limit),
        ratio_threshold \\ 3.0
      )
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

  defp validate_and_encode_inputs(float_cycles, covariance) do
    with {:ok, float_cycles} <- Terms.list(float_cycles, fn _ -> :invalid_input end),
         {:ok, covariance} <- Terms.list(covariance, fn _ -> :invalid_input end),
         :ok <- validate_inputs(float_cycles, covariance),
         {:ok, cycles_f} <- Numbers.finite_float_list(float_cycles, on_error: &ils_num_error/1),
         {:ok, cov_f} <- encode_matrix(covariance) do
      {:ok, cycles_f, cov_f}
    end
  end

  defp encode_matrix(rows) do
    rows
    |> Enum.reduce_while({:ok, []}, fn row, {:ok, acc} ->
      case Numbers.finite_float_list(row, on_error: &ils_num_error/1) do
        {:ok, row_f} -> {:cont, {:ok, [row_f | acc]}}
        {:error, _} = err -> {:halt, err}
      end
    end)
    |> case do
      {:ok, rev} -> {:ok, Enum.reverse(rev)}
      {:error, _} = err -> err
    end
  end

  defp ils_num_error(:non_finite), do: :non_finite_input
  defp ils_num_error(:overflow), do: :non_finite_input
  defp ils_num_error(_), do: :invalid_input

  defp extract_iteration_limit(options) do
    with {:ok, validated} <-
           Options.validate(options,
             struct: LambdaSearchOptions,
             allowed: [:iteration_limit],
             unsupported: [:radius, :candidate_limit],
             on_error: fn
               {:unsupported, key} -> {:invalid_option, key}
               {:unknown, key} -> {:invalid_option, key}
               _ -> {:invalid_option, :options}
             end
           ) do
      raw =
        case validated do
          %LambdaSearchOptions{iteration_limit: limit} -> limit || CoreDefaults.get(:lambda_search, :iteration_limit)
          kw -> Keyword.get(kw, :iteration_limit, CoreDefaults.get(:lambda_search, :iteration_limit))
        end

      Numbers.integer(raw, :usize, on_error: fn _ -> :invalid_input end)
    end
  end
end

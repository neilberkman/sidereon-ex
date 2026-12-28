defmodule Sidereon.EventFinder do
  @moduledoc """
  Crossings, extrema and state changes of a function of time.

  The function takes a time in seconds as a float and returns a finite number, or a boolean
  for `state_changes/2`; another value raises `ArgumentError` out of the call. The search
  evaluates it on a grid and refines every event it finds there. It runs in the calling
  process and may call Sidereon itself.

  The options state the search. All four are required, without one of them a function
  returns `{:error, {:missing_field, key}}`:

    * `:start_s` and `:end_s` - the first and the last time of the search
    * `:step_s` - the step of the grid. Two events within one step can stay unseen
    * `:tolerance_s` - how close to an event the refinement ends

  A search that the engine refuses, such as one with too many steps, returns
  `{:error, {:invalid_input, field, reason}}`.

      iex> Sidereon.EventFinder.crossings(&:math.sin/1, 0.5, start_s: 0.0, end_s: 3.0, step_s: 0.1, tolerance_s: 1.0e-9)
      ...> |> elem(1)
      ...> |> Enum.map(&{&1.direction, Float.round(&1.time_s, 6)})
      [rising: 0.523599, falling: 2.617994]
  """

  use Sidereon.Validation.OptionKeys

  alias Sidereon.NIF
  alias Sidereon.NifCall
  alias Sidereon.NifCallback
  alias Sidereon.Validation.Numbers

  require NifCallback

  @window_keys [:start_s, :end_s, :step_s, :tolerance_s]

  @type window :: [start_s: number(), end_s: number(), step_s: number(), tolerance_s: number()]
  @type crossing :: %{time_s: float(), value: float(), threshold: float(), direction: :rising | :falling}
  @type extremum :: %{time_s: float(), value: float(), kind: :maximum | :minimum}
  @type state_change :: %{time_s: float(), previous_state: boolean(), next_state: boolean()}

  @doc "The times at which the function passes through `threshold`, by time."
  @spec crossings((float() -> number()), number(), window()) :: {:ok, [crossing()]} | {:error, term()}
  @option_keys @window_keys
  def crossings(function, threshold, opts) when is_function(function, 1) do
    with {:ok, window} <- window(opts),
         {:ok, threshold} <- number(threshold, :threshold),
         {:ok, events} <- NifCallback.call(NIF.event_crossings(&number_of(function, &1), window, threshold)) do
      {:ok,
       Enum.map(events, fn {time, value, threshold, direction} ->
         %{time_s: time, value: value, threshold: threshold, direction: direction}
       end)}
    end
  rescue
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, :event_crossings)
  end

  @doc "The local maxima and minima of the function, by time."
  @spec extrema((float() -> number()), window()) :: {:ok, [extremum()]} | {:error, term()}
  @option_keys @window_keys
  def extrema(function, opts) when is_function(function, 1) do
    with {:ok, window} <- window(opts),
         {:ok, events} <- NifCallback.call(NIF.event_extrema(&number_of(function, &1), window)) do
      {:ok, Enum.map(events, fn {time, value, kind} -> %{time_s: time, value: value, kind: kind} end)}
    end
  rescue
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, :event_extrema)
  end

  @doc "The times at which a function that returns a boolean changes its value, by time."
  @spec state_changes((float() -> boolean()), window()) :: {:ok, [state_change()]} | {:error, term()}
  @option_keys @window_keys
  def state_changes(function, opts) when is_function(function, 1) do
    with {:ok, window} <- window(opts),
         {:ok, events} <- NifCallback.call(NIF.event_state_changes(&boolean_of(function, &1), window)) do
      {:ok,
       Enum.map(events, fn {time, previous, next} ->
         %{time_s: time, previous_state: previous, next_state: next}
       end)}
    end
  rescue
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, :event_state_changes)
  end

  @doc """
  Halve an interval around a zero of the function.

  State either `:iterations`, the number of halvings, or `:tolerance`, the length of the
  interval at which the search ends; both or none of them return an error. The result is the
  middle of the last interval. A function with the same sign at both ends returns
  `{:error, :not_bracketed}`.
  """
  @spec bisect((float() -> number()), number(), number(), iterations: non_neg_integer(), tolerance: number()) ::
          {:ok, float()} | {:error, term()}
  @option_keys [:iterations, :tolerance]
  def bisect(function, low, high, opts) when is_function(function, 1) do
    with {:ok, low} <- number(low, :low),
         {:ok, high} <- number(high, :high),
         {:ok, refinement} <- refinement(opts[:iterations], opts[:tolerance]) do
      NifCallback.call(NIF.event_bisect(&number_of(function, &1), low, high, refinement))
    end
  rescue
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, :event_bisect)
  end

  @doc "Whether two values of a function have a zero between them."
  @spec sign_change_bracketed(number(), number()) :: {:ok, boolean()} | {:error, term()}
  def sign_change_bracketed(first, second) do
    with {:ok, first} <- number(first, :first),
         {:ok, second} <- number(second, :second),
         do: NIF.event_sign_change_bracketed(first, second)
  end

  defp refinement(nil, nil), do: {:error, {:missing_field, :tolerance}}

  defp refinement(iterations, nil) do
    with {:ok, count} <- Numbers.integer(iterations, :u32, on_error: fn _ -> {:invalid_option, :iterations} end),
         do: {:ok, {:iterations, count}}
  end

  defp refinement(nil, tolerance) do
    case Numbers.finite_float(tolerance) do
      {:ok, tolerance} when tolerance >= 0.0 -> {:ok, {:tolerance, tolerance}}
      _refused -> {:error, {:invalid_option, :tolerance}}
    end
  end

  defp refinement(_iterations, _tolerance), do: {:error, {:incompatible_options, [:iterations, :tolerance]}}

  defp window(opts) do
    @window_keys
    |> Enum.reduce_while({:ok, []}, fn key, {:ok, values} ->
      case window_value(opts[key], key) do
        {:ok, value} -> {:cont, {:ok, [value | values]}}
        error -> {:halt, error}
      end
    end)
    |> then(fn result -> with {:ok, values} <- result, do: {:ok, values |> Enum.reverse() |> List.to_tuple()} end)
  end

  defp window_value(nil, key), do: {:error, {:missing_field, key}}
  defp window_value(value, key), do: Numbers.finite_float(value, on_error: fn _ -> {:invalid_option, key} end)

  defp number(value, field), do: Numbers.finite_float(value, on_error: fn _ -> {:invalid_input, field} end)

  defp number_of(function, time) do
    value = function.(time)

    case Numbers.finite_float(value) do
      {:ok, number} -> number
      _refused -> raise ArgumentError, "expected the function to return a finite number, got: #{inspect(value)}"
    end
  end

  defp boolean_of(function, time) do
    case function.(time) do
      value when is_boolean(value) -> value
      other -> raise ArgumentError, "expected the function to return a boolean, got: #{inspect(other)}"
    end
  end
end

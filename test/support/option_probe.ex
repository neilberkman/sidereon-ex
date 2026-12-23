defmodule Sidereon.OptionProbe do
  @moduledoc false

  # Runs calls with options and watches the checks of the option names, to find
  # the names a function takes without a list of them in the test.

  alias Sidereon.Validation.OptionKeys
  alias Sidereon.Validation.Options

  @marker :no_such_option

  # The names of the options that `fun` takes, `nil` if it checks none.
  @spec keys((keyword() -> term())) :: [atom()] | nil
  def keys(fun) do
    {_outcome, calls} =
      watch(fn -> fun.([{@marker, 1}]) end, [{OptionKeys, :check, 4}, {OptionKeys, :only, 3}, {Options, :validate, 2}])

    Enum.find_value(calls, fn
      {OptionKeys, _name, [opts, keys | _]} ->
        if marked?(opts), do: keys

      {Options, :validate, [opts, settings]} ->
        if marked?(opts), do: settings[:allowed] ++ Keyword.get(settings, :unsupported, [])
    end)
  end

  # What `fun` gives, and the calls of `functions` it makes, with their arguments.
  @spec watch((-> term()), [mfa()]) :: {term(), [{module(), atom(), [term()]}]}
  def watch(fun, functions) do
    for {module, _name, _arity} = function <- functions do
      Code.ensure_loaded!(module)
      :erlang.trace_pattern(function, true, [:local])
    end

    parent = self()

    pid =
      spawn(fn ->
        # A call may start a process that fails before the outcome is sent.
        Process.flag(:trap_exit, true)

        receive do
          :start -> send(parent, {:outcome, self(), outcome(fun)})
        end
      end)

    :erlang.trace(pid, true, [:call])
    send(pid, :start)

    outcome =
      receive do
        {:outcome, ^pid, outcome} -> outcome
      end

    delivered = :erlang.trace_delivered(pid)

    receive do
      {:trace_delivered, ^pid, ^delivered} -> :ok
    end

    # Another test may watch other functions, and the patterns hold for all.
    {outcome, for({module, name, args} = call <- calls(pid, []), {module, name, length(args)} in functions, do: call)}
  end

  # The result of a call, or the error it raises. Two resources are never the same
  # term, so their references do not count.
  @spec outcome((-> term())) :: {:returned, term()} | {:raised, term()}
  def outcome(fun) do
    {:returned, comparable(fun.())}
  rescue
    error -> {:raised, error}
  end

  defp calls(pid, found) do
    receive do
      {:trace, ^pid, :call, call} -> calls(pid, [call | found])
    after
      0 -> Enum.reverse(found)
    end
  end

  defp marked?(opts) when is_list(opts), do: List.keymember?(opts, @marker, 0)
  defp marked?(opts) when is_map(opts), do: is_map_key(opts, @marker)
  defp marked?(_opts), do: false

  defp comparable(term) when is_reference(term) or is_pid(term) or is_function(term), do: :opaque
  defp comparable(term) when is_list(term), do: improper(term)
  defp comparable(term) when is_tuple(term), do: term |> Tuple.to_list() |> comparable() |> List.to_tuple()
  defp comparable(%_{} = term), do: term |> Map.from_struct() |> comparable() |> Map.put(:__struct__, term.__struct__)
  defp comparable(term) when is_map(term), do: Map.new(term, fn {key, value} -> {key, comparable(value)} end)
  defp comparable(term), do: term

  defp improper([head | tail]) when is_list(tail), do: [comparable(head) | improper(tail)]
  defp improper([head | tail]), do: [comparable(head) | comparable(tail)]
  defp improper([]), do: []
end

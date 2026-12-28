defmodule Sidereon.NifCallback do
  @moduledoc false

  # Functions of the caller in a native calculation.
  #
  # A NIF cannot call Elixir. A native call whose arguments hold a function runs on a thread
  # of its own instead of a scheduler, and the calling process waits here for the messages
  # of that thread. Each value that the calculation needs is asked for by a message, and the
  # calling process calls the function. So a function of the caller
  #
  #   * runs in the process that made the call, with its process dictionary, one call after
  #     the other,
  #   * may call Sidereon itself, also with functions of its own, as no scheduler and no lock
  #     waits for it, and
  #   * ends the calculation when it raises, throws or exits. The thread is over before the
  #     failure goes on in the calling process as it was.
  #
  # When the calling process ends, a process monitor of the calculation ends the thread.
  #
  # `call/1` is the one way to such a call. The Rust function of the NIF is registered with
  # `nif_with_functions!`. A function sits in the arguments themselves or in a tuple that
  # starts with an atom, such as `{:function, fun, options}`.

  alias Sidereon.NIF

  @doc false
  # `call(NIF.name(arguments))`: the NIF itself, or the calculation on its own thread when
  # the arguments hold functions.
  defmacro call({{:., _, [module, name]}, _, args}) do
    vars = Macro.generate_arguments(length(args), __MODULE__)

    quote do
      {unquote_splicing(vars)} = {unquote_splicing(args)}

      case unquote(__MODULE__).number([unquote_splicing(vars)]) do
        {_args, []} -> unquote(module).unquote(name)(unquote_splicing(vars))
        {args, functions} -> unquote(__MODULE__).run(unquote(name), args, functions)
      end
    end
  end

  @doc false
  # The arguments with a number in the place of each function, and the functions.
  @spec number([term()]) :: {[term()], [fun()]}
  def number(args) do
    {args, functions} = Enum.map_reduce(args, [], &number/2)
    {args, Enum.reverse(functions)}
  end

  defp number(function, functions) when is_function(function), do: {length(functions), [function | functions]}

  defp number(tuple, functions) when is_tuple(tuple) and tuple_size(tuple) > 1 and is_atom(elem(tuple, 0)) do
    {elements, functions} = tuple |> Tuple.to_list() |> Enum.map_reduce(functions, &number/2)
    {List.to_tuple(elements), functions}
  end

  defp number(other, functions), do: {other, functions}

  # A receive of a reference that was made in the same function looks at no message that
  # came before it. So each question comes with a reference that was handed over just before,
  # and a mailbox full of other messages costs nothing.

  @doc false
  @spec run(atom(), [term()], [fun()]) :: term()
  def run(name, args, functions) do
    reply = make_ref()
    calculation = NIF.callback_start(reply, name, args)

    receive do
      {^reply, kind, value} -> serve(kind, value, calculation, List.to_tuple(functions))
    end
  end

  defp serve(:ask, {index, args}, calculation, functions) do
    case answer(elem(functions, index), Tuple.to_list(args)) do
      {:ok, value} -> hand_over(value, calculation, functions)
      {kind, reason, stacktrace} -> give_up(calculation, kind, reason, stacktrace)
    end
  end

  defp serve(:returned, value, _calculation, _functions), do: value
  defp serve(:raised, reason, _calculation, _functions), do: :erlang.error(reason)

  defp hand_over(value, calculation, functions) do
    reply = make_ref()
    NIF.callback_answer(calculation, reply, value)

    receive do
      {^reply, kind, value} -> serve(kind, value, calculation, functions)
    end
  end

  defp give_up(calculation, kind, reason, stacktrace) do
    reply = make_ref()
    NIF.callback_end(calculation, reply)

    receive do
      {^reply, _returned_or_raised, _value} -> :ok
    end

    :erlang.raise(kind, reason, marked(stacktrace))
  end

  defp answer(function, args) do
    {:ok, apply(function, args)}
  catch
    kind, reason -> {kind, reason, __STACKTRACE__}
  end

  @failure_of_caller {__MODULE__, :failure_of_caller, 0, []}

  # The stacktrace with a frame that no call has. The frame of `answer/2` does not tell a
  # failure of the function from one that a call inside of it refuses its input with, as both
  # have it. The mark takes the place of that frame, or of the last one where the stacktrace
  # was cut before it, since the system keeps a limited number of frames.
  defp marked(stacktrace) do
    case Enum.split_while(stacktrace, &(not answer_frame?(&1))) do
      {all, []} -> Enum.drop(all, -1) ++ [@failure_of_caller]
      {of_function, [_answer | outside]} -> of_function ++ [@failure_of_caller | outside]
    end
  end

  defp answer_frame?({__MODULE__, :answer, 2, _location}), do: true
  defp answer_frame?(_frame), do: false

  @doc false
  # Whether a failure with this stacktrace came out of a function of the caller.
  @spec of_caller?(Exception.stacktrace()) :: boolean()
  def of_caller?(stacktrace), do: @failure_of_caller in stacktrace
end

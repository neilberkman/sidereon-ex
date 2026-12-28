defmodule Sidereon.NifCall do
  @moduledoc false

  alias Sidereon.NifCallback

  # How a failure raised out of a native call becomes an error tuple.
  #
  # Two of a native call's failures arrive as exceptions rather than as return
  # values, and they are not the same exception:
  #
  #   * a decoder that names the field it could not read raises `ErlangError`
  #     carrying that name (rustler's `Error::RaiseTerm`; `Error::Term` instead
  #     returns `{:error, term}`), as a panic raises `ErlangError` carrying
  #     `:nif_panicked`, and
  #   * an argument the call could not decode at all - a value of another type,
  #     a map without a key the call reads, an integer outside the range the
  #     call accepts, a reference to another kind of resource, or an optional
  #     argument whose value fails to decode (rustler's `Option` decoder drops
  #     the field's name) - becomes rustler's `Error::BadArg`, which is
  #     `enif_make_badarg` and so the atom `:badarg`, which Elixir normalizes to
  #     `ArgumentError` - a different struct, with no `:original` field.
  #
  # Every caller rescues `e in ErlangError`. That clause matches every error
  # raised from Erlang that is not already an Elixir exception, `:badarg`
  # included, and binds it normalized; an `ArgumentError` this binding raises
  # itself is already an Elixir exception and does not reach it. So an
  # `ArgumentError` bound there came from the atom `:badarg`, and reading
  # `e.original` from it raised `KeyError`. `reason/3` reads `:original` only
  # from an `ErlangError`.
  #
  # The rescued body prepares the call's arguments as well as making the call.
  # `:badarg` comes from the call, or from a built-in function given an argument
  # of the wrong type while it is prepared. `:badarith`, which Elixir normalizes
  # to `ArithmeticError`, is never raised by a native call; it comes from
  # arithmetic in the rescued body, which on a caller's value is `value / 1.0`
  # on a value that is not a number. Both are named after the native call the
  # body was written for. Any other exception the clause binds, such as the
  # `FunctionClauseError` normalized from `:function_clause`, is a failure of
  # this binding's own code, not a refusal of the caller's input, and is raised
  # again as itself, with its stacktrace.

  @doc false
  # The error tuple for an exception bound by `rescue e in ErlangError` around a
  # call to `native_call`.
  @spec error(Exception.t(), Exception.stacktrace(), atom()) :: {:error, term()}
  def error(exception, stacktrace, native_call) do
    {:error, reason(exception, stacktrace, native_call)}
  end

  @doc false
  # As `error/3`, for a caller whose contract tags every reason: `{:error, {tag, reason}}`.
  @spec error(Exception.t(), Exception.stacktrace(), atom(), atom()) :: {:error, {atom(), term()}}
  def error(exception, stacktrace, native_call, tag) do
    {:error, {tag, reason(exception, stacktrace, native_call)}}
  end

  @doc false
  # The reason alone, for a caller that builds its own error shape. A failure of a function
  # of the caller that the native call asked for (`Sidereon.NifCallback`) goes on as it was.
  @spec reason(Exception.t(), Exception.stacktrace(), atom()) :: term()
  def reason(exception, stacktrace, native_call) do
    pass_on(exception, stacktrace)
    reason_of(exception, stacktrace, native_call)
  end

  @doc false
  # Raise a failure of a function of the caller again as it was, for a rescue clause that
  # does not use `reason/3`. Any other failure is left to that clause.
  @spec pass_on(Exception.t(), Exception.stacktrace()) :: nil
  def pass_on(exception, stacktrace) do
    if NifCallback.of_caller?(stacktrace), do: again(exception, stacktrace)
  end

  defp reason_of(%ErlangError{original: original}, _stacktrace, _native_call), do: original
  defp reason_of(%ArgumentError{}, _stacktrace, native_call), do: {:invalid_argument, native_call}
  defp reason_of(%ArithmeticError{}, _stacktrace, native_call), do: {:arithmetic_error, native_call}
  defp reason_of(exception, stacktrace, _native_call), do: reraise(exception, stacktrace)

  defp again(%ErlangError{original: original}, stacktrace), do: :erlang.raise(:error, original, stacktrace)
  defp again(exception, stacktrace), do: reraise(exception, stacktrace)

  @doc false
  # The text of an exception bound by `rescue e in ErlangError`, for a function
  # whose contract is to raise `ArgumentError` with it rather than return an
  # error: the original term of an `ErlangError`, the message of anything else.
  @spec describe(Exception.t()) :: String.t()
  def describe(%ErlangError{original: original}), do: inspect(original)
  def describe(exception), do: Exception.message(exception)

  @doc false
  @spec decode(term(), module()) :: term()
  def decode({:ok, _} = result, _module), do: result

  def decode({:error, %{kind: kind, detail: detail, message: message}}, module) do
    {:error, struct!(module, kind: kind, detail: detail, message: message)}
  end

  def decode({:error, reason}, module) do
    kind =
      case reason do
        {kind, _} when is_atom(kind) -> kind
        kind when is_atom(kind) -> kind
        _ -> :invalid_input
      end

    message = if is_binary(reason), do: reason, else: inspect(reason)
    {:error, struct!(module, kind: kind, detail: %{reason: reason}, message: message)}
  end
end

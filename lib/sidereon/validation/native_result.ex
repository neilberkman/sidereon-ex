defmodule Sidereon.Validation.NativeResult do
  @moduledoc false

  @doc """
  Wrap a native call return value in `{:ok, value}` while forwarding any
  `{:error, _}` tuple (such as a Rustler `Error::Term` refusal) unchanged at
  the top level.
  """
  @spec wrap_value(term()) :: {:ok, term()} | {:error, term()}
  def wrap_value({:error, _} = err), do: err
  def wrap_value(value), do: {:ok, value}

  @doc """
  Transform a native call return value and wrap it in `{:ok, transformed}`,
  while forwarding any `{:error, _}` tuple unchanged at the top level.
  """
  @spec map_value(term(), (term() -> term())) :: {:ok, term()} | {:error, term()}
  def map_value({:error, _} = err, _fun), do: err
  def map_value(value, fun) when is_function(fun, 1), do: {:ok, fun.(value)}
end

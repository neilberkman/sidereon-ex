defmodule Sidereon.Validation.Fields do
  @moduledoc false

  # The fields of a struct as a native call takes them.
  #
  # `read(struct, spec)` gives `{:ok, map}` with the fields of `spec`, each in the form of
  # its type, or `{:error, {:invalid_field, name}}` for the first field of another form, the
  # name being that of the innermost field. An integer is taken where a type is `:float`.
  #
  # A type is one of
  #
  #   * `:float`, `:text`, `:boolean`, or an integer type of `Sidereon.Validation.Numbers`;
  #   * `{:optional, type}` - `nil` too;
  #   * `{:list, type}` - a list of any length;
  #   * `{:tuple, type, count}` - a tuple, or a list, of `count` values, given as a tuple;
  #   * `{:struct, module, spec}` - a struct with fields of its own;
  #   * `{:map, spec}` - a map with fields of its own;
  #   * `{:one_of, values}` - one of these terms, as it is;
  #   * a function of one argument that gives `{:ok, value}` or an error. An error with an
  #     `{:invalid_field, name}` of its own is passed on.

  alias Sidereon.Validation.Numbers

  @integers [:u8, :u16, :u32, :u64, :i8, :i16, :i32, :i64]

  @type type :: term()

  @spec read(map(), keyword(type())) :: {:ok, map()} | {:error, {:invalid_field, atom()}}
  def read(fields, spec) when is_map(fields) do
    Enum.reduce_while(spec, {:ok, %{}}, fn {name, type}, {:ok, read} ->
      with {:ok, value} <- Map.fetch(fields, name),
           {:ok, value} <- value(value, type) do
        {:cont, {:ok, Map.put(read, name, value)}}
      else
        {:error, {:invalid_field, _inner}} = refused -> {:halt, refused}
        _refused -> {:halt, {:error, {:invalid_field, name}}}
      end
    end)
  end

  @doc false
  @spec value(term(), type()) :: {:ok, term()} | {:error, term()} | :error
  def value(value, :float), do: Numbers.finite_float(value)
  def value(value, type) when type in @integers, do: Numbers.integer(value, type)
  def value(value, :boolean) when is_boolean(value), do: {:ok, value}
  def value(value, :text), do: if(is_binary(value) and String.valid?(value), do: {:ok, value}, else: :error)
  def value(nil, {:optional, _type}), do: {:ok, nil}
  def value(value, {:optional, type}), do: value(value, type)
  def value(value, {:one_of, values}), do: if(value in values, do: {:ok, value}, else: :error)

  def value(value, {:list, type}) when is_list(value) do
    if List.improper?(value), do: :error, else: each(value, type)
  end

  def value(value, {:tuple, type, count}) when is_tuple(value) do
    value(Tuple.to_list(value), {:tuple, type, count})
  end

  def value(value, {:tuple, type, count}) when is_list(value) do
    case value(value, {:list, type}) do
      {:ok, values} when length(values) == count -> {:ok, List.to_tuple(values)}
      {:ok, _values} -> :error
      refused -> refused
    end
  end

  def value(value, {:struct, module, spec}), do: if(is_struct(value, module), do: read(value, spec), else: :error)
  def value(value, {:map, spec}) when is_map(value), do: read(value, spec)
  def value(value, type) when is_function(type, 1), do: type.(value)
  def value(_value, _type), do: :error

  defp each(values, type) do
    values
    |> Enum.reduce_while({:ok, []}, fn value, {:ok, read} ->
      case value(value, type) do
        {:ok, value} -> {:cont, {:ok, [value | read]}}
        refused -> {:halt, refused}
      end
    end)
    |> case do
      {:ok, read} -> {:ok, Enum.reverse(read)}
      refused -> refused
    end
  end
end

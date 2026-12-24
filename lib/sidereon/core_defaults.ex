defmodule Sidereon.CoreDefaults do
  @moduledoc false

  # The default of an option the caller leaves out is the core's. The values are
  # read once from `Sidereon.NIF.core_option_defaults/0`, one map per option set.

  alias Sidereon.NIF

  @doc "The defaults of one option set."
  @spec group(atom()) :: map()
  def group(name), do: Map.fetch!(all(), name)

  @doc "One option set as a keyword list, in the order of the names."
  @spec settings(atom()) :: keyword()
  def settings(name), do: name |> group() |> Enum.sort()

  @doc "The default of one option."
  @spec get(atom(), atom()) :: term()
  def get(group, key), do: group |> group() |> Map.fetch!(key)

  @doc """
  The value of an option in a keyword list, a map or an options struct, or its default if it is
  absent or `nil`. `keys` is the name of the option, or its names in the order in
  which they are read.
  """
  @spec option(keyword() | map(), atom() | [atom()], atom(), atom()) :: term()
  def option(options, keys, group, key) do
    keys
    |> List.wrap()
    |> Enum.find_value(&present(options, &1))
    |> case do
      {:ok, value} -> value
      nil -> get(group, key)
    end
  end

  @surface_met [:pressure_hpa, :temperature_k, :relative_humidity]

  @doc """
  One of the three surface values of a receiver solve: the stated one where all three
  are, otherwise that of the core's default, which means weather that is not stated.
  A stated value that is no number is given back, for the caller to refuse.
  """
  @spec surface_met(keyword(), atom()) :: term()
  def surface_met(opts, key) do
    value = opts[key]

    if value != nil and (not is_number(value) or Enum.all?(@surface_met, &(opts[&1] != nil))),
      do: value,
      else: get(:surface_met, key)
  end

  @doc """
  Whether a keyword list or a map states all three surface values. One or two of
  them are refused with the name of the first that is missing. A value that is no
  number is left to the check of the values.
  """
  @spec stated_weather(keyword() | map()) :: {:ok, boolean()} | {:error, {:missing_field, atom()}}
  def stated_weather(opts) do
    {missing, stated} = Enum.split_with(@surface_met, &(opts[&1] == nil))

    cond do
      stated == [] -> {:ok, false}
      missing == [] or not Enum.all?(stated, &is_number(opts[&1])) -> {:ok, true}
      true -> {:error, {:missing_field, hd(missing)}}
    end
  end

  @doc """
  `stated_weather/1` for a receiver solve. Three zeros mean to the core that no weather
  is stated, so three stated zeros are refused here, with the name of the pressure.
  """
  @spec solve_weather(keyword() | map()) ::
          {:ok, boolean()} | {:error, {:missing_field | :invalid_option, atom()}}
  def solve_weather(opts) do
    with {:ok, true} <- stated_weather(opts) do
      if Enum.all?(@surface_met, &(opts[&1] == 0)),
        do: {:error, {:invalid_option, :pressure_hpa}},
        else: {:ok, true}
    end
  end

  @doc "The stated `:extrapolate`, or its default. Another value than a boolean is refused."
  @spec extrapolate(keyword()) :: {:ok, boolean()} | {:error, {:invalid_option, :extrapolate}}
  def extrapolate(opts) do
    case Keyword.get(opts, :extrapolate, get(:predict, :extrapolate)) do
      value when is_boolean(value) -> {:ok, value}
      _other -> {:error, {:invalid_option, :extrapolate}}
    end
  end

  @doc """
  The stated `:subproblem` of a fit in a keyword list, a map or a struct, or its
  default. Another value than the names of the core is refused.
  """
  @spec subproblem(keyword() | map()) :: {:ok, atom()} | {:error, {:invalid_option, :subproblem}}
  def subproblem(options) do
    case option(options, :subproblem, :least_squares, :subproblem) do
      value when value in [:scipy, :minpack_lmpar] -> {:ok, value}
      _other -> {:error, {:invalid_option, :subproblem}}
    end
  end

  defp present(options, key) do
    case options do
      %{^key => value} when not is_nil(value) -> {:ok, value}
      [_ | _] -> present(Map.new(options), key)
      _ -> nil
    end
  end

  @doc "Replace the `nil` fields of an options struct that have a core default."
  @spec fill(options, atom()) :: options when options: struct()
  def fill(%_{} = options, group) do
    Enum.reduce(group(group), options, fn {key, value}, acc ->
      case acc do
        %{^key => nil} -> Map.replace!(acc, key, value)
        _ -> acc
      end
    end)
  end

  defp all do
    case :persistent_term.get(__MODULE__, nil) do
      nil ->
        defaults = NIF.core_option_defaults()
        :persistent_term.put(__MODULE__, defaults)
        defaults

      defaults ->
        defaults
    end
  end
end

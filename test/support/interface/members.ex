defmodule Sidereon.Interface.Members do
  @moduledoc """
  An object of a shared case that notes which of its members are read, with
  `members["name"]`. Objects in it are of this kind too. The notes belong to the
  process that reads.
  """

  @behaviour Access

  @enforce_keys [:path, :values]
  defstruct [:path, :values]

  @doc "The object `values`, whose members are named from `path` on."
  def new(values, path), do: wrap(values, path)

  defp wrap(values, path) when is_map(values), do: %__MODULE__{path: path, values: values}

  defp wrap([first | _] = rows, path) when is_map(first),
    do: rows |> Enum.with_index() |> Enum.map(fn {row, index} -> wrap(row, "#{path}[#{index}]") end)

  defp wrap(value, _path), do: value

  @impl Access
  def fetch(%__MODULE__{values: values} = members, name) do
    with {:ok, value} <- Map.fetch(values, name) do
      Process.put({__MODULE__, path(members, name)}, true)
      {:ok, wrap(value, path(members, name))}
    end
  end

  @impl Access
  def get_and_update(_members, _name, _function), do: raise("a case is not changed")

  @impl Access
  def pop(_members, _name), do: raise("a case is not changed")

  @doc "The names of the stated members."
  def names(%__MODULE__{values: values}), do: values |> Map.keys() |> Enum.sort()

  @doc "Whether the case states the member. This does not count as reading it."
  def stated?(%__MODULE__{values: values}, name), do: is_map_key(values, name)

  @doc "The paths of the stated members that this process has not read."
  def unread(%__MODULE__{} = members) do
    Enum.flat_map(names(members), fn name ->
      path = path(members, name)

      if Process.get({__MODULE__, path}),
        do: members.values |> Map.fetch!(name) |> wrap(path) |> List.wrap() |> Enum.flat_map(&unread/1),
        else: [path]
    end)
  end

  def unread(_value), do: []

  defp path(%__MODULE__{path: path}, name), do: "#{path}.#{name}"
end

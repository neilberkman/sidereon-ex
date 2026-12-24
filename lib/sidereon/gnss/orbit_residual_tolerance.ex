defmodule Sidereon.GNSS.OrbitResidualTolerance do
  @moduledoc false

  # The `:orbit_residual_tolerance` option of the SP3 continuity checks, with every
  # field filled from the core's defaults. A persisted merge policy records this map
  # and is read through `normalize/1` again, so the names may be strings.

  alias Sidereon.CoreDefaults
  alias Sidereon.GNSS.Core.Types
  alias Sidereon.GNSS.System
  alias Sidereon.Validation.Numbers

  @numbers [:base_m, :bound_factor, :maximum_m]
  @fields @numbers ++ [:built_in_limits, :satellites, :systems]
  @limits [:max_eccentricity, :min_semi_major_axis_m]

  @type limits :: %{min_semi_major_axis_m: float(), max_eccentricity: float()}
  @type t :: %{
          base_m: float(),
          bound_factor: float(),
          maximum_m: float(),
          built_in_limits: boolean(),
          systems: %{String.t() => limits()},
          satellites: %{String.t() => limits()}
        }

  @doc "The core's default tolerance."
  @spec default() :: t()
  def default, do: Map.merge(CoreDefaults.group(:orbit_residual_tolerance), %{systems: %{}, satellites: %{}})

  @doc "The tolerance `options` state, or the field that is refused."
  @spec normalize(keyword() | map()) :: {:ok, t()} | {:error, atom()}
  def normalize(options) do
    with {:ok, stated} <- fields(options, @fields, :orbit_residual_tolerance),
         {:ok, numbers} <- numbers(stated, @numbers),
         {:ok, built_in} <- built_in(stated),
         {:ok, systems} <- limits(stated, :systems, &system/1),
         {:ok, satellites} <- limits(stated, :satellites, &satellite/1) do
      {:ok,
       default() |> Map.merge(numbers) |> Map.merge(built_in) |> Map.merge(%{systems: systems, satellites: satellites})}
    end
  end

  # The stated fields under their atoms, without those stated as `nil`.
  defp fields(options, names, context) when is_list(options) do
    if Keyword.keyword?(options) and Enum.uniq(Keyword.keys(options)) == Keyword.keys(options),
      do: fields(Map.new(options), names, context),
      else: {:error, context}
  end

  defp fields(%{} = options, names, context) when not is_struct(options) do
    by_name = Map.new(names, &{Atom.to_string(&1), &1})

    Enum.reduce_while(options, {:ok, %{}}, fn {key, value}, {:ok, stated} ->
      name = if is_atom(key), do: Atom.to_string(key), else: key

      case by_name do
        %{^name => field} when not is_map_key(stated, field) -> {:cont, {:ok, put_stated(stated, field, value)}}
        _ -> {:halt, {:error, if(is_atom(key), do: key, else: context)}}
      end
    end)
  end

  defp fields(_options, _names, context), do: {:error, context}

  defp put_stated(stated, _field, nil), do: stated
  defp put_stated(stated, field, value), do: Map.put(stated, field, value)

  defp numbers(stated, names) do
    Enum.reduce_while(names, {:ok, %{}}, fn name, {:ok, values} ->
      case stated do
        %{^name => value} ->
          case Numbers.finite_float(value, on_error: fn _ -> name end) do
            {:ok, number} -> {:cont, {:ok, Map.put(values, name, number)}}
            {:error, _} = error -> {:halt, error}
          end

        _ ->
          {:cont, {:ok, values}}
      end
    end)
  end

  defp built_in(%{built_in_limits: value}) when is_boolean(value), do: {:ok, %{built_in_limits: value}}
  defp built_in(%{built_in_limits: _value}), do: {:error, :built_in_limits}
  defp built_in(_stated), do: {:ok, %{}}

  defp limits(stated, field, name) do
    case Map.get(stated, field, %{}) do
      %{} = entries when not is_struct(entries) ->
        Enum.reduce_while(entries, {:ok, %{}}, fn {key, entry}, {:ok, limits} ->
          with {:ok, id} <- name.(key),
               false <- is_map_key(limits, id),
               {:ok, entry} <- fields(entry, @limits, field),
               {:ok, %{min_semi_major_axis_m: _, max_eccentricity: _} = values} <- numbers(entry, @limits) do
            {:cont, {:ok, Map.put(limits, id, values)}}
          else
            _ -> {:halt, {:error, field}}
          end
        end)

      _ ->
        {:error, field}
    end
  end

  defp system(key) do
    case System.letter(key) do
      {:ok, letter} -> {:ok, letter}
      _ -> :error
    end
  end

  defp satellite(key) when is_binary(key) do
    with {:ok, letter, prn} <- Types.parse_sat_id(key),
         do: {:ok, letter <> String.pad_leading(Integer.to_string(prn), 2, "0")}
  end

  defp satellite(_key), do: :error
end

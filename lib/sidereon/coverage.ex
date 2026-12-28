defmodule Sidereon.Coverage do
  @moduledoc """
  Batch single-epoch coverage helpers backed by the Rust core.
  """

  use Sidereon.Validation.OptionKeys

  alias Sidereon.CoreDefaults
  alias Sidereon.Elements
  alias Sidereon.NIF
  alias Sidereon.SGP4
  alias Sidereon.UtcDateTime

  @type station :: {number(), number(), number()} | %{latitude: number(), longitude: number(), altitude_m: number()}
  @type datetime ::
          DateTime.t()
          | NaiveDateTime.t()
          | {{integer(), integer(), integer()}, {integer(), integer(), integer()}}
          | {{integer(), integer(), integer()}, {integer(), integer(), integer(), integer()}}
  @type look_cell :: {:ok, {float(), float(), float()}} | :error
  @type sgp4_error ::
          {:invalid_input, atom(), atom()}
          | {:non_finite_output, atom()}
          | {:invalid_tle, String.t()}
          | {:sgp4, integer()}
          | {:resonance_step_budget, non_neg_integer()}
  @type frame_transform_error ::
          {:invalid_input, String.t(), String.t()}
          | {:ut1_outside_coverage, :before_coverage | :after_coverage}
  @type look_angle_error ::
          {:invalid_input, String.t(), String.t()}
          | {:init, sgp4_error()}
          | {:propagate, sgp4_error()}
          | {:frame_transform, frame_transform_error()}
  @type station_coverage :: %{
          visible: non_neg_integer(),
          max_elevation_deg: float() | nil,
          failed: [{non_neg_integer(), look_angle_error() | nil}]
        }
  @type detailed_look_cell :: {:ok, {float(), float(), float()}} | {:error, look_angle_error()}

  @doc """
  Compute `{azimuth_deg, elevation_deg, range_km}` for every satellite/station pair.

  If SGP4 initialization fails, this legacy API raises `ErlangError` with the
  typed, unindexed `sgp4_error()` in `error.original`. Use `look_angles_detailed/3`
  to retain one row per input satellite when stations are present.
  """
  @spec look_angles([Elements.t()], [station()], datetime()) :: [[look_cell()]]
  def look_angles(elements, stations, datetime) when is_list(elements) and is_list(stations) do
    NIF.coverage_look_angles(tle_maps(elements), station_terms(stations), UtcDateTime.to_nif_tuple(datetime))
  end

  @doc """
  Compute detailed per-cell results while retaining input satellite row positions.

  With stations present, a satellite initialization failure fills that satellite's
  row with `{:error, {:init, sgp4_error()}}`. If there are no stations and an
  initialization fails, no cell can carry the failure, so this function raises
  `ErlangError` whose `original` is
  `{:satellite_initialization, input_index, sgp4_error()}`.
  """
  @spec look_angles_detailed([Elements.t()], [station()], datetime()) :: [[detailed_look_cell()]]
  def look_angles_detailed(elements, stations, datetime) when is_list(elements) and is_list(stations) do
    {rows, _degraded} = detailed(elements, stations, datetime, SGP4.opsmode_option([]), "strict")
    rows
  end

  @doc """
  The grid of `look_angles_detailed/3` with a stated rule for a time outside the UT1 table.

  ## Options

    * `:validity` - `:strict` (default) puts `{:ut1_outside_coverage, side}` in every cell
      for such a time. `:permissive` uses the long-term UT1 there, and `:degraded` of the
      result has the side, `:before_coverage` or `:after_coverage`.
    * `:opsmode` - SGP4 operation mode, `:improved` (default) or `:afspc`.

  Returns `{:ok, %{look_angles: grid, degraded: side}}`.
  """
  @spec look_angles_with_validity([Elements.t()], [station()], datetime(), keyword()) ::
          {:ok, %{look_angles: [[detailed_look_cell()]], degraded: nil | :before_coverage | :after_coverage}}
          | {:error, term()}
  @option_keys [:opsmode, :validity]
  def look_angles_with_validity(elements, stations, datetime, opts \\ [])
      when is_list(elements) and is_list(stations) do
    opsmode = SGP4.opsmode_option(opts)
    validity = Keyword.get(opts, :validity, CoreDefaults.get(:time_tables, :validity))

    cond do
      opsmode not in [:improved, :afspc] ->
        {:error, {:invalid_option, :opsmode}}

      validity not in [:strict, :permissive] ->
        {:error, {:invalid_option, :validity}}

      true ->
        {rows, degraded} = detailed(elements, stations, datetime, opsmode, Atom.to_string(validity))
        {:ok, %{look_angles: rows, degraded: degraded}}
    end
  end

  defp detailed(elements, stations, datetime, opsmode, validity) do
    NIF.coverage_look_angles_detailed(
      tle_maps(elements),
      station_terms(stations),
      UtcDateTime.to_nif_tuple(datetime),
      opsmode,
      validity
    )
  end

  @doc """
  Mark the cells whose elevation is at or above `min_elevation_deg`.

  A cell with an error returns the error of the first such cell, since it does not
  tell whether the satellite is visible. `station_coverage/2` keeps the others.
  """
  @spec try_visible_mask([[look_cell() | detailed_look_cell()]], number()) ::
          {:ok, [[boolean()]]} | {:error, look_angle_error()}
  def try_visible_mask(grid, min_elevation_deg) when is_list(grid) and is_number(min_elevation_deg) do
    NIF.coverage_try_visible_mask(grid, min_elevation_deg / 1.0)
  end

  @doc """
  Count the satellites of each station whose elevation is at or above
  `min_elevation_deg`.

  Rows of unequal length are refused, and a cell with an error returns the error of
  the first such cell. `station_coverage/2` counts the others.
  """
  @spec try_access_counts([[look_cell() | detailed_look_cell()]], number()) ::
          {:ok, [non_neg_integer()]} | {:error, look_angle_error()}
  def try_access_counts(grid, min_elevation_deg) when is_list(grid) and is_number(min_elevation_deg) do
    NIF.coverage_try_access_counts(grid, min_elevation_deg / 1.0)
  end

  @doc """
  Tell what each station sees of the satellites of a grid.

  Returns one map for each station: `:visible`, the number of satellites at or above
  `min_elevation_deg`; `:max_elevation_deg`, the highest elevation, or `nil` without a
  satellite that has one; and `:failed`, a list of `{satellite_index, reason}` for the
  cells with an error, whose satellites are in none of the other two. The reason is that
  of `look_angles_detailed/3`, or `nil` for a plain `:error`.

  Rows of unequal length are refused. A grid without rows has no stations.
  """
  @spec station_coverage([[look_cell() | detailed_look_cell()]], number()) ::
          {:ok, [station_coverage()]} | {:error, look_angle_error()}
  def station_coverage(grid, min_elevation_deg) when is_list(grid) and is_number(min_elevation_deg) do
    with {:ok, stations} <- NIF.coverage_station_coverage(grid, min_elevation_deg / 1.0) do
      {:ok,
       Enum.with_index(stations, fn {visible, max_elevation_deg, failed}, column ->
         %{
           visible: visible,
           max_elevation_deg: max_elevation_deg,
           failed: Enum.map(failed, &{&1, grid |> Enum.at(&1) |> Enum.at(column) |> cell_error()})
         }
       end)}
    end
  end

  defp cell_error({:error, reason}), do: reason
  defp cell_error(:error), do: nil

  defp tle_maps(elements) do
    Enum.map(elements, fn
      %Elements{} = elements ->
        case SGP4.to_nif_elements_map(elements) do
          {:ok, map} -> map
          {:error, reason} -> raise ArgumentError, "invalid elements: #{inspect(reason)}"
        end

      other ->
        raise ArgumentError, "expected Sidereon.Elements, got: #{inspect(other)}"
    end)
  end

  defp station_terms(stations), do: Enum.map(stations, &station_term/1)

  defp station_term({lat_deg, lon_deg, alt_m}) do
    {lat_deg / 1.0, lon_deg / 1.0, alt_m / 1.0}
  end

  defp station_term(%{latitude: lat_deg, longitude: lon_deg, altitude_m: alt_m}) do
    {lat_deg / 1.0, lon_deg / 1.0, alt_m / 1.0}
  end
end

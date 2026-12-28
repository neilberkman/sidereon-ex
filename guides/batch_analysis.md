# Batch Analysis: Coverage, Visibility, and Link Budgets

Use `Sidereon.Coverage` for single-epoch constellation/station coverage grids
and `Sidereon.RF` for scalar or list-based link-budget helpers. The Elixir layer
marshals element structs and station coordinates, while propagation, look-angle
evaluation, and RF calculations run in the Rust core.

## Which Satellites Can a Ground Station See?

```elixir
{:ok, iss} = Sidereon.Format.TLE.parse(line1, line2)

stations = [
  %{latitude: 40.7128, longitude: -74.0060, altitude_m: 10.0},
  {51.5074, -0.1278, 11.0}
]

datetime = ~U[2024-01-01 12:00:00Z]

look = Sidereon.Coverage.look_angles([iss], stations, datetime)
# [[{:ok, {azimuth_deg, elevation_deg, range_km}}, ...]]

{:ok, visible} = Sidereon.Coverage.try_visible_mask(look, 10.0)
# [[true | false, ...]]
```

## Access Counts

`try_access_counts/2` takes the grid of `look_angles/3` and returns one count per
station: the number of satellites at or above the elevation threshold. A cell with an
error returns that error.

```elixir
grid = Sidereon.Coverage.look_angles_detailed(tles, stations, datetime)
{:ok, counts} = Sidereon.Coverage.try_access_counts(grid, 10.0)
```

## Maximum Elevation

`station_coverage/2` returns one map per station: the count of visible satellites, the
highest elevation, which is `nil` if no satellite has a look angle there, and the
satellites whose look angle failed, with the reason.

```elixir
{:ok, coverage} = Sidereon.Coverage.station_coverage(grid, 10.0)
Enum.map(coverage, & &1.max_elevation_deg)
```

## Batch Link Budget

```elixir
ranges_km =
  look
  |> List.first()
  |> Enum.flat_map(fn
    {:ok, {_az, _el, range_km}} -> [range_km]
    :error -> []
  end)

path_loss_db = Sidereon.RF.fspl_batch(ranges_km, 1616.0)

budgets =
  Enum.map(path_loss_db, fn fspl_db ->
    %{
      eirp_dbw: 0.0,
      fspl_db: fspl_db,
      receiver_gt_dbk: -12.0,
      other_losses_db: 3.0,
      required_cn0_dbhz: 35.0
    }
  end)

margins_db = Sidereon.RF.link_margin_batch(budgets)
```

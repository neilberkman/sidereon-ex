defmodule Sidereon.TerrainHorizonTest do
  use ExUnit.Case, async: true

  alias Sidereon.Frame.{ItrfPositionM, Wgs84Geodetic}
  alias Sidereon.Geoid
  alias Sidereon.Geoid.GeoidGridSpec
  alias Sidereon.Terrain
  alias Sidereon.Terrain.MmapTerrain
  alias Sidereon.TerrainHorizon

  alias Sidereon.TerrainHorizon.{
    HorizonLimitingPoint,
    HorizonMaskError,
    HorizonMaskOptions,
    HorizonSector,
    HorizonStation
  }

  alias Sidereon.Test.CoreGolden

  @fixtures Path.expand("fixtures", __DIR__)

  setup_all do
    golden = CoreGolden.load("geodesy_47.json")["terrain_horizon"]

    t1 = Path.join(@fixtures, "dted/tiles/n36_w107_1arc_v3.dt2")
    t2 = Path.join(@fixtures, "dted/tiles/n36_w106_1arc_v3.dt2")

    {:ok, bytes} =
      MmapTerrain.dted_tile_list_to_mmap_store([
        MmapTerrain.DtedTileListEntry.from_indices(36, -107, t1),
        MmapTerrain.DtedTileListEntry.from_indices(36, -106, t2)
      ])

    {:ok, mmap} = MmapTerrain.from_vec(bytes)
    {:ok, dted} = Terrain.dted(Path.join(@fixtures, "dted/tiles"))

    {:ok, golden: golden, mmap: mmap, dted: dted}
  end

  defp assert_sector_bits(%HorizonSector{} = actual, expected) do
    assert actual.azimuth_rad === CoreGolden.f(expected["azimuth_rad"])
    assert actual.azimuth_deg === CoreGolden.f(expected["azimuth_deg"])

    case expected["status"] do
      %{"kind" => "known"} = st ->
        assert HorizonSector.known?(actual)
        assert {:known, %HorizonLimitingPoint{} = pt} = actual.status
        assert pt.elevation_rad === CoreGolden.f(st["elevation_rad"])
        assert pt.elevation_deg === CoreGolden.f(st["elevation_deg"])
        assert pt.range_m === CoreGolden.f(st["range_m"])
        assert pt.horizontal_range_m === CoreGolden.f(st["horizontal_range_m"])
        assert HorizonSector.elevation_rad(actual) === pt.elevation_rad
        assert HorizonSector.elevation_deg(actual) === pt.elevation_deg
        assert HorizonSector.range_m(actual) === pt.range_m
        assert is_nil(HorizonSector.unknown_reason(actual))

      %{"kind" => "unknown", "reason" => "missing_tile", "lat_index" => lat_i, "lon_index" => lon_i} ->
        refute HorizonSector.known?(actual)
        assert {:unknown, {:missing_tile, %{lat_index: ^lat_i, lon_index: ^lon_i}}} = actual.status
        assert is_nil(HorizonSector.limiting_point(actual))

      %{"kind" => "unknown", "reason" => "geoid_no_data"} ->
        refute HorizonSector.known?(actual)
        assert {:unknown, :geoid_no_data} = actual.status
        assert HorizonSector.unknown_reason(actual) == :geoid_no_data

      %{"kind" => "unknown", "reason" => "all_samples_void"} ->
        refute HorizonSector.known?(actual)
        assert {:unknown, :all_samples_void} = actual.status
    end
  end

  test "all four station forms, DtedTerrain, and NearestPosting match engine goldens bit for bit", %{
    golden: g,
    mmap: mmap,
    dted: dted
  } do
    defaults = HorizonMaskOptions.default()
    assert defaults.azimuth_step_deg === 1.0
    assert defaults.coverage == :require_complete

    opts = %HorizonMaskOptions{
      azimuth_step_deg: 45.0,
      min_range_m: 500.0,
      max_range_m: 5_000.0,
      range_step_m: 500.0,
      antenna_height_m: 10.0
    }

    assert {:ok, mask_deg} = TerrainHorizon.compute(mmap, HorizonStation.terrain_surface_deg(36.5, -106.0), opts)
    assert {:ok, mask_dted} = TerrainHorizon.horizon_mask(dted, HorizonStation.terrain_surface_deg(36.5, -106.0), opts)

    assert TerrainHorizon.len(mask_deg) == 8
    refute TerrainHorizon.empty?(mask_deg)
    assert TerrainHorizon.azimuth_step_deg(mask_deg) === 45.0
    assert TerrainHorizon.min_range_m(mask_deg) === 500.0
    assert TerrainHorizon.max_range_m(mask_deg) === 5_000.0
    assert TerrainHorizon.range_step_m(mask_deg) === 500.0
    assert TerrainHorizon.antenna_height_m(mask_deg) === 10.0

    obs_ecef = TerrainHorizon.observer_ecef_m(mask_deg)
    obs_geo = TerrainHorizon.observer_geodetic(mask_deg)
    assert {obs_ecef.x_m, obs_ecef.y_m, obs_ecef.z_m} === CoreGolden.tuple3(g["observer_ecef_m"])
    assert {obs_geo.lat_rad, obs_geo.lon_rad, obs_geo.height_m} === CoreGolden.tuple3(g["observer_geodetic"])

    sectors_deg = TerrainHorizon.sectors(mask_deg)
    sectors_dted = TerrainHorizon.sectors(mask_dted)
    assert sectors_dted === sectors_deg
    Enum.zip(sectors_deg, g["sectors_deg"]) |> Enum.each(fn {a, e} -> assert_sector_bits(a, e) end)

    # TerrainSurface in radians
    rad_station = HorizonStation.terrain_surface_rad(36.5 * :math.pi() / 180.0, -106.0 * :math.pi() / 180.0)
    assert {:ok, mask_rad} = TerrainHorizon.compute(mmap, rad_station, opts)
    Enum.zip(TerrainHorizon.sectors(mask_rad), g["sectors_rad"]) |> Enum.each(fn {a, e} -> assert_sector_bits(a, e) end)

    # ITRF and Geodetic station forms (antenna height 0 because obs_ecef already includes it)
    opts_zero = %{opts | antenna_height_m: 0.0}
    assert {:ok, mask_itrf} = TerrainHorizon.compute(mmap, HorizonStation.itrf(obs_ecef), opts_zero)
    assert {:ok, mask_geo} = TerrainHorizon.compute(mmap, HorizonStation.geodetic(obs_geo), opts_zero)

    Enum.zip(TerrainHorizon.sectors(mask_itrf), g["sectors_itrf"])
    |> Enum.each(fn {a, e} -> assert_sector_bits(a, e) end)

    Enum.zip(TerrainHorizon.sectors(mask_geo), g["sectors_geo"])
    |> Enum.each(fn {a, e} -> assert_sector_bits(a, e) end)

    # NearestPosting interpolation
    assert {:ok, mask_nearest} =
             TerrainHorizon.compute(mmap, HorizonStation.terrain_surface_deg(36.5, -106.0), %{
               opts
               | interpolation: :nearest_posting
             })

    Enum.zip(TerrainHorizon.sectors(mask_nearest), g["sectors_nearest"])
    |> Enum.each(fn {a, e} -> assert_sector_bits(a, e) end)

    # Azimuth sector lookup and verdicts
    {:ok, sec0} = TerrainHorizon.sector_at_azimuth_deg(mask_deg, 360.0)
    assert sec0 === hd(sectors_deg)
    {:ok, sec_rad} = TerrainHorizon.sector_at_azimuth_rad(mask_deg, :math.pi() / 2.0)
    assert sec_rad === Enum.at(sectors_deg, 2)

    assert {:ok, :clear} = TerrainHorizon.verdict_deg(mask_deg, 0.0, 45.0)
    assert {:ok, :blocked} = TerrainHorizon.verdict_deg(mask_deg, 0.0, -45.0)
    assert {:ok, :clear} = TerrainHorizon.verdict_rad(mask_deg, 0.0, 0.8)
    assert {:ok, :blocked} = TerrainHorizon.verdict_rad(mask_deg, 0.0, -0.8)

    {hx, hy, hz} = CoreGolden.tuple3(g["target_high"])
    {lx, ly, lz} = CoreGolden.tuple3(g["target_low"])

    assert {:ok, :clear} = TerrainHorizon.verdict_for_target(mask_deg, %ItrfPositionM{x_m: hx, y_m: hy, z_m: hz})
    assert {:ok, :blocked} = TerrainHorizon.verdict_for_target(mask_deg, {lx, ly, lz})
  end

  test "partial coverage, missing tiles, and geoid no-data cells match engine goldens and errors", %{
    golden: g,
    mmap: mmap
  } do
    opts_require = [
      azimuth_step_deg: 45.0,
      min_range_m: 500.0,
      max_range_m: 6_000.0,
      range_step_m: 500.0,
      antenna_height_m: 10.0,
      coverage: :require_complete
    ]

    assert {:error, %HorizonMaskError{kind: :missing_tile, detail: %{lat_index: 35}}} =
             TerrainHorizon.compute(mmap, HorizonStation.terrain_surface_deg(36.02, -106.0), opts_require)

    opts_partial = Keyword.put(opts_require, :coverage, :allow_partial)

    assert {:ok, mask_partial} =
             TerrainHorizon.compute(mmap, HorizonStation.terrain_surface_deg(36.02, -106.0), opts_partial)

    Enum.zip(TerrainHorizon.sectors(mask_partial), g["sectors_partial"])
    |> Enum.each(fn {a, e} -> assert_sector_bits(a, e) end)

    # South sector (180 deg) is missing_tile => verdict must be :unknown
    assert {:ok, :unknown} = TerrainHorizon.verdict_deg(mask_partial, 180.0, 10.0)

    # Geoid grid with no-data node at (37.0, -106.0)
    spec = GeoidGridSpec.new(36.0, -107.0, 0.5, 0.5, 3, 3)
    geoid_vals = [-20.0, -20.0, -20.0, -20.0, -20.0, -20.0, -20.0, -20.0, 999.0]
    {:ok, geoid_nodata} = Geoid.from_samples(spec, geoid_vals, 999.0)

    geoid_station =
      HorizonStation.geodetic(%Wgs84Geodetic{
        lat_rad: 36.48 * (:math.pi() / 180.0),
        lon_rad: -106.2 * (:math.pi() / 180.0),
        height_m: 2500.0
      })

    geoid_opts_req = [
      azimuth_step_deg: 45.0,
      min_range_m: 500.0,
      max_range_m: 5_000.0,
      range_step_m: 500.0,
      antenna_height_m: 10.0,
      earth_model: {:wgs84_geoid_grid, geoid_nodata},
      coverage: :require_complete
    ]

    assert {:error, %HorizonMaskError{kind: :geoid_no_data, detail: %{lat_deg: _, lon_deg: _}}} =
             TerrainHorizon.compute(mmap, geoid_station, geoid_opts_req)

    geoid_opts_partial = Keyword.put(geoid_opts_req, :coverage, :allow_partial)
    assert {:ok, mask_geoid_partial} = TerrainHorizon.compute(mmap, geoid_station, geoid_opts_partial)

    Enum.zip(TerrainHorizon.sectors(mask_geoid_partial), g["sectors_geoid_partial"])
    |> Enum.each(fn {a, e} -> assert_sector_bits(a, e) end)

    # Station over geoid no-data cell fails with :station_geoid_no_data
    assert {:error, %HorizonMaskError{kind: :station_geoid_no_data, detail: %{lat_deg: _, lon_deg: _}}} =
             TerrainHorizon.compute(mmap, HorizonStation.terrain_surface_deg(36.75, -106.25), geoid_opts_partial)
  end

  test "invalid inputs, non-finite values, and unknown options return typed HorizonMaskError", %{mmap: mmap} do
    assert {:error, %HorizonMaskError{kind: :invalid_input, detail: %{field: "options"}}} =
             TerrainHorizon.compute(mmap, HorizonStation.terrain_surface_deg(36.5, -106.0), bogus: 1)

    assert {:error, %HorizonMaskError{kind: :undefined_local_frame}} =
             TerrainHorizon.compute(mmap, HorizonStation.itrf({0.0, 0.0, 0.0}))

    assert {:error, %HorizonMaskError{kind: :invalid_input}} =
             TerrainHorizon.compute(mmap, HorizonStation.terrain_surface_deg(:nan, -106.0))

    assert {:error, %HorizonMaskError{kind: :invalid_input}} =
             TerrainHorizon.compute(:not_a_terrain, HorizonStation.terrain_surface_deg(36.5, -106.0))

    {:ok, mask} =
      TerrainHorizon.compute(mmap, HorizonStation.terrain_surface_deg(36.5, -106.0),
        azimuth_step_deg: 90.0,
        min_range_m: 500.0,
        max_range_m: 1_000.0,
        range_step_m: 500.0
      )

    assert {:error, %HorizonMaskError{kind: :invalid_input}} = TerrainHorizon.sector_at_azimuth_deg(mask, :nan)
    assert {:error, %HorizonMaskError{kind: :invalid_input}} = TerrainHorizon.verdict_deg(mask, 0.0, :infinity)
  end
end

defmodule Sidereon.Geodesic47Test do
  use ExUnit.Case, async: true

  alias Sidereon.Geodesic

  alias Sidereon.Geodesic.{
    GeodesicEllipsoid,
    GeodesicError,
    GeodesicPolygon,
    GeodesicPolygonOptions,
    GeodesicPolygonResult,
    GeodesicPolygonWithHolesResult
  }

  alias Sidereon.Test.CoreGolden

  setup_all do
    {:ok, golden: CoreGolden.load("geodesy_47.json")["geodesic"]}
  end

  defp assert_poly_res(%GeodesicPolygonResult{} = actual, expected) do
    assert actual.vertices == expected["vertices"]
    assert actual.perimeter_m === CoreGolden.f(expected["perimeter_m"])
    assert actual.area_m2 === CoreGolden.f(expected["area_m2"])
  end

  test "general ellipsoids (GRS80, sphere, prolate) direct and inverse match engine goldens bit for bit", %{
    golden: g
  } do
    grs80 = GeodesicEllipsoid.grs80()
    {:ok, sphere} = GeodesicEllipsoid.sphere(6_371_000.0)
    {:ok, prolate} = GeodesicEllipsoid.new(6_378_137.0, -0.01)

    assert GeodesicEllipsoid.total_area_m2(grs80) === CoreGolden.f(g["grs80_total_area_m2"])
    assert GeodesicEllipsoid.polar_radius_m(grs80) === CoreGolden.f(g["grs80_polar_radius_m"])
    assert GeodesicEllipsoid.total_area_m2(sphere) === CoreGolden.f(g["sphere_total_area_m2"])
    assert GeodesicEllipsoid.polar_radius_m(prolate) === CoreGolden.f(g["prolate_polar_radius_m"])
    assert GeodesicEllipsoid.flattening(sphere) === 0.0
    assert GeodesicEllipsoid.equatorial_radius_m(prolate) === 6_378_137.0

    {:ok, inv} = GeodesicEllipsoid.inverse(grs80, 40.64, -73.78, 1.36, 103.99)

    for {k, hex} <- g["grs80_inv"] do
      assert Map.fetch!(inv, String.to_existing_atom(k)) === CoreGolden.f(hex)
    end

    {:ok, dir} = GeodesicEllipsoid.direct(grs80, 40.64, -73.78, 35.0, 5_000_000.0)

    for {k, hex} <- g["grs80_dir"] do
      assert Map.fetch!(dir, String.to_existing_atom(k)) === CoreGolden.f(hex)
    end

    {:ok, sphere_inv} = GeodesicEllipsoid.inverse(sphere, 10.0, 20.0, -30.0, 140.0)
    assert sphere_inv.s12_m === CoreGolden.f(g["sphere_inv_s12_m"])

    {:ok, prolate_dir} = GeodesicEllipsoid.direct(prolate, -15.0, 170.0, 80.0, 2_500_000.0)
    assert [prolate_dir.lat2_deg, prolate_dir.lon2_deg] === CoreGolden.f(g["prolate_dir_lat2_lon2"])

    assert {:error, %GeodesicError{field: "equatorial_radius_m"}} = GeodesicEllipsoid.new(0.0, 0.0)
    assert {:error, %GeodesicError{field: "flattening"}} = GeodesicEllipsoid.new(6_378_137.0, 1.0)
    assert {:error, %GeodesicError{field: "flattening"}} = GeodesicEllipsoid.new(6_378_137.0, :nan)
  end

  test "polygons, polylines, holes, and incremental test_point/test_edge match engine goldens bit for bit", %{
    golden: g
  } do
    grs80 = GeodesicEllipsoid.grs80()
    {:ok, sphere} = GeodesicEllipsoid.sphere(6_371_000.0)

    octant = [{0.0, 0.0}, {0.0, 90.0}, {90.0, 0.0}]
    {:ok, res_wgs84} = Geodesic.polygon_area_perimeter(octant)
    assert_poly_res(res_wgs84, g["octant_wgs84"])

    opts_rev_unsigned = GeodesicPolygonOptions.new(true, false)
    {:ok, res_opts} = Geodesic.polygon_area_perimeter_with(octant, opts_rev_unsigned)
    assert_poly_res(res_opts, g["octant_rev_unsigned"])

    {:ok, res_kw} = Geodesic.polygon_area_perimeter_with(octant, reverse: true, signed: false)
    assert res_kw === res_opts

    {:ok, res_grs80} = GeodesicEllipsoid.polygon_area_perimeter(grs80, octant)
    assert_poly_res(res_grs80, g["octant_grs80"])

    antimeridian = [{-10.0, 175.0}, {-10.0, -175.0}, {10.0, -175.0}, {10.0, 175.0}]
    {:ok, res_anti} = Geodesic.polygon_area_perimeter(antimeridian)
    assert_poly_res(res_anti, g["antimeridian"])

    polyline_pts = [{0.0, 0.0}, {0.0, 1.0}, {1.0, 1.0}, {2.0, -1.0}]
    {:ok, line_wgs84} = Geodesic.polyline_length(polyline_pts)
    assert_poly_res(line_wgs84, g["polyline_wgs84"])
    assert is_nil(line_wgs84.area_m2)

    {:ok, line_sphere} = GeodesicEllipsoid.polyline_length(sphere, polyline_pts)
    assert_poly_res(line_sphere, g["polyline_sphere"])

    outer = [{0.0, 0.0}, {0.0, 2.0}, {2.0, 2.0}, {2.0, 0.0}]
    hole = [{0.5, 0.5}, {1.5, 0.5}, {1.5, 1.5}, {0.5, 1.5}]

    {:ok, %GeodesicPolygonWithHolesResult{} = wh} = Geodesic.polygon_with_holes_area_perimeter(outer, [hole])
    assert wh.exterior_area_m2 === CoreGolden.f(g["with_holes"]["exterior_area_m2"])
    assert wh.holes_area_m2 === CoreGolden.f(g["with_holes"]["holes_area_m2"])
    assert wh.area_m2 === CoreGolden.f(g["with_holes"]["area_m2"])
    assert wh.perimeter_m === CoreGolden.f(g["with_holes"]["perimeter_m"])
    assert wh.hole_count == g["with_holes"]["hole_count"]

    {:ok, wh_opts} = Geodesic.polygon_with_holes_area_perimeter_with(outer, [hole], opts_rev_unsigned)
    assert wh_opts.exterior_area_m2 === CoreGolden.f(g["with_holes_opts"]["exterior_area_m2"])
    assert wh_opts.area_m2 === CoreGolden.f(g["with_holes_opts"]["area_m2"])

    # Incremental polygon with test_point / test_edge / clear / immutability
    poly0 = GeodesicPolygon.wgs84()
    assert GeodesicPolygon.count(poly0) == 0
    refute GeodesicPolygon.is_polyline?(poly0)
    assert is_nil(GeodesicPolygon.current_point_deg(poly0))
    assert {:error, %GeodesicError{field: "polygon"}} = GeodesicPolygon.test_edge(poly0, 0.0, 1000.0)
    assert {:error, %GeodesicError{field: "polygon"}} = GeodesicPolygon.add_edge(poly0, 0.0, 1000.0)

    {:ok, poly1} = GeodesicPolygon.add_point(poly0, 0.0, 0.0)
    {:ok, poly2} = GeodesicPolygon.add_point(poly1, 0.0, 90.0)
    assert GeodesicPolygon.count(poly0) == 0
    assert GeodesicPolygon.count(poly2) == 2

    {:ok, preview_pt} = GeodesicPolygon.test_point(poly2, 90.0, 0.0)
    assert_poly_res(preview_pt, g["preview_pt"])

    {:ok, preview_pt_opts} = GeodesicPolygon.test_point_with(poly2, 90.0, 0.0, opts_rev_unsigned)
    assert_poly_res(preview_pt_opts, g["preview_pt_opts"])

    {:ok, preview_edge} = GeodesicPolygon.test_edge(poly2, 0.0, 10_001_965.729)
    assert_poly_res(preview_edge, g["preview_edge"])

    {:ok, preview_edge_opts} =
      GeodesicPolygon.test_edge_with(poly2, 0.0, 10_001_965.729, GeodesicPolygonOptions.new(false, false))

    assert_poly_res(preview_edge_opts, g["preview_edge_opts"])

    {:ok, poly3} = GeodesicPolygon.add_edge(poly2, 0.0, 10_001_965.729)
    {:ok, computed} = GeodesicPolygon.compute(poly3)
    assert_poly_res(computed, g["inc_after_edge"])
    {clat, clon} = GeodesicPolygon.current_point_deg(poly3)
    assert [clat, clon] === CoreGolden.f(g["inc_cur_pt"])

    cleared = GeodesicPolygon.clear(poly3)
    assert GeodesicPolygon.count(cleared) == 0
    assert GeodesicPolygon.count(poly3) == 3

    # Unknown option and invalid coordinate refusal
    assert {:error, %GeodesicError{field: "options"}} = Geodesic.polygon_area_perimeter_with(octant, bogus: true)
    assert {:error, %GeodesicError{field: "lat_deg"}} = GeodesicPolygon.add_point(poly0, 95.0, 0.0)
  end
end

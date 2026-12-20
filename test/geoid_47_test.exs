defmodule Sidereon.Geoid47Test do
  use ExUnit.Case, async: true

  alias Sidereon.Geoid

  alias Sidereon.Geoid.{
    GeoidGridSpec,
    GeoidInterpolation,
    GeoidLengthUnit,
    GeoidLookupError,
    GeoidReference,
    GeoidReferenceFrame,
    GridError,
    VerticalDatum
  }

  alias Sidereon.Test.CoreGolden

  @geoid_dir Path.expand("fixtures/geoid", __DIR__)

  setup_all do
    {:ok, golden: CoreGolden.load("geodesy_47.json")["geoid"]}
  end

  test "constants, reference frames, vertical datums, length units, and presets" do
    assert Geoid.proj_gtx_nodata() < -88.88
    assert Geoid.ngs_bin_nodata() === 999.0
    assert Geoid.ngs_bin_nodata_neg() === -999.0

    assert GeoidReferenceFrame.parse_label("NAD 83(2011)") == :nad83_2011
    assert GeoidReferenceFrame.parse_label("WGS 84") == :wgs84
    assert GeoidReferenceFrame.parse_label("---") == :unspecified
    assert GeoidReferenceFrame.parse_label("CUSTOM_2025") == {:named, "CUSTOM_2025"}
    assert GeoidReferenceFrame.matches?({:named, "Custom"}, {:named, "custom"})
    refute GeoidReferenceFrame.matches?(:nad83_2011, :wgs84)
    assert GeoidReferenceFrame.to_string(:nad83_2011) == "NAD 83(2011)"

    assert VerticalDatum.parse_label("NAVD 88") == :navd88
    assert VerticalDatum.parse_label("N2000") == {:named, "N2000"}
    assert VerticalDatum.to_string(:navd88) == "NAVD 88"

    assert GeoidLengthUnit.to_meters_factor(:meters) === 1.0
    assert GeoidLengthUnit.to_meters_factor(:feet) === 0.3048
    assert GeoidLengthUnit.to_meters_factor(:us_survey_feet) === 1200.0 / 3937.0
    assert is_binary(GeoidInterpolation.to_string(:ngs_intg_spline))

    assert GeoidReference.egm96().reference_frame == :wgs84
    assert GeoidReference.egm2008().vertical_datum == :egm2008
    assert GeoidReference.geoid18_conus().reference_frame == :nad83_2011
    assert GeoidReference.geoid12b_hawaii().reference_frame == :nad83_pa11
    assert GeoidReference.geoid12b_guam().reference_frame == :nad83_ma11
    assert GeoidReference.geoid12b_samoa().vertical_datum == :asvd02

    egm96 = Geoid.egm96_grid()
    assert Geoid.grid_reference(egm96) == GeoidReference.egm96()
  end

  test "national-agency .gtx, NOAA .bin (LE and BE), and ISG 2.0 grids match engine goldens bit for bit", %{
    golden: g
  } do
    {:ok, prvi_gtx_raw} = Geoid.from_proj_gtx(File.read!(Path.join(@geoid_dir, "geoid18_prvi_window.gtx")))
    assert Geoid.grid_reference(prvi_gtx_raw).reference_frame == :unspecified

    {:ok, prvi_gtx_feet} =
      Geoid.from_proj_gtx_with_unit(File.read!(Path.join(@geoid_dir, "geoid18_prvi_window.gtx")), :feet)

    {:ok, prvi_gtx} = Geoid.grid_with_reference(prvi_gtx_raw, GeoidReference.geoid18_prvi())
    assert Geoid.grid_reference(prvi_gtx) == GeoidReference.geoid18_prvi()

    {:ok, prvi_bin_raw} = Geoid.from_ngs_bin(File.read!(Path.join(@geoid_dir, "geoid18_prvi_window_le.bin")))
    assert Geoid.grid_reference(prvi_bin_raw).reference_frame == :unspecified

    {:ok, prvi_bin_le} =
      Geoid.from_ngs_bin_with_reference(
        File.read!(Path.join(@geoid_dir, "geoid18_prvi_window_le.bin")),
        GeoidReference.geoid18_prvi()
      )

    {:ok, prvi_bin_be} =
      Geoid.from_ngs_bin_with_reference(
        File.read!(Path.join(@geoid_dir, "geoid18_prvi_window_be.bin")),
        GeoidReference.geoid18_prvi()
      )

    {:ok, alaska_bin} =
      Geoid.from_ngs_bin_with_reference(
        File.read!(Path.join(@geoid_dir, "geoid12b_alaska_antimeridian_le.bin")),
        GeoidReference.geoid12b_alaska()
      )

    {:ok, nrcan_gtx} = Geoid.from_proj_gtx(File.read!(Path.join(@geoid_dir, "nrcan_ht2_nodata_window.gtx")))
    {:ok, raf18_gtx} = Geoid.from_proj_gtx(File.read!(Path.join(@geoid_dir, "raf18_greenwich_window.gtx")))
    {:ok, isg_dms} = Geoid.from_isg(File.read!(Path.join(@geoid_dir, "colfftwg2020_dms_window.isg")))
    {:ok, isg_deg} = Geoid.from_isg(File.read!(Path.join(@geoid_dir, "qgeoidcol2023_deg_window.isg")))

    [prvi_lat, prvi_lon] = CoreGolden.f(g["prvi_pt"])
    [prvi_lat_rad, prvi_lon_rad] = CoreGolden.f(g["prvi_pt_rad"])

    assert Geoid.grid_undulation_checked_deg(prvi_gtx, prvi_lat, prvi_lon, :bilinear) ===
             {:ok, CoreGolden.f(g["prvi_gtx_bilinear"])}

    assert Geoid.grid_undulation_checked_rad(prvi_gtx, prvi_lat_rad, prvi_lon_rad, :bilinear) ===
             {:ok, CoreGolden.f(g["prvi_gtx_bilinear_rad"])}

    assert Geoid.grid_undulation_checked_deg(prvi_gtx, prvi_lat, prvi_lon, :bilinear_proj_fused) ===
             {:ok, CoreGolden.f(g["prvi_gtx_bilinear_fused"])}

    assert Geoid.grid_undulation_checked_rad(prvi_gtx, prvi_lat_rad, prvi_lon_rad, :bilinear_proj_fused) ===
             {:ok, CoreGolden.f(g["prvi_gtx_bilinear_fused_rad"])}

    assert Geoid.grid_undulation_checked_deg(prvi_gtx_feet, prvi_lat, prvi_lon, :bilinear) ===
             {:ok, CoreGolden.f(g["prvi_gtx_feet_bilinear"])}

    assert Geoid.grid_undulation_biquadratic_deg(prvi_gtx, prvi_lat, prvi_lon) ===
             {:ok, CoreGolden.f(g["prvi_gtx_biquadratic"])}

    assert Geoid.grid_undulation_biquadratic_rad(prvi_gtx, prvi_lat_rad, prvi_lon_rad) ===
             {:ok, CoreGolden.f(g["prvi_gtx_biquadratic_rad"])}

    assert Geoid.grid_undulation_ngs_intg_deg(prvi_bin_raw, prvi_lat, prvi_lon) ===
             {:ok, CoreGolden.f(g["prvi_bin_raw_intg"])}

    assert Geoid.grid_undulation_ngs_intg_deg(prvi_bin_le, prvi_lat, prvi_lon) ===
             {:ok, CoreGolden.f(g["prvi_bin_le_intg"])}

    assert Geoid.grid_undulation_ngs_intg_deg(prvi_bin_be, prvi_lat, prvi_lon) ===
             {:ok, CoreGolden.f(g["prvi_bin_be_intg"])}

    assert Geoid.grid_undulation_ngs_intg_rad(prvi_bin_le, prvi_lat_rad, prvi_lon_rad) ===
             {:ok, CoreGolden.f(g["prvi_bin_le_intg_rad"])}

    # Frame-checked height conversions (matching NAD 83(2011) succeeds; WGS 84 refused; unspecified grid refused)
    assert Geoid.grid_orthometric_height_checked_deg(
             prvi_bin_le,
             123.45,
             prvi_lat,
             prvi_lon,
             :nad83_2011,
             :ngs_intg_spline
           ) ===
             {:ok, CoreGolden.f(g["prvi_ortho_checked_deg"])}

    assert Geoid.grid_ellipsoidal_height_checked_deg(
             prvi_bin_le,
             123.45,
             prvi_lat,
             prvi_lon,
             :nad83_2011,
             :ngs_intg_spline
           ) ===
             {:ok, CoreGolden.f(g["prvi_ellip_checked_deg"])}

    assert Geoid.grid_orthometric_height_checked_rad(
             prvi_bin_le,
             123.45,
             prvi_lat_rad,
             prvi_lon_rad,
             :nad83_2011,
             :ngs_biquadratic
           ) === {:ok, CoreGolden.f(g["prvi_ortho_checked_rad"])}

    assert Geoid.grid_ellipsoidal_height_checked_rad(
             prvi_bin_le,
             123.45,
             prvi_lat_rad,
             prvi_lon_rad,
             :nad83_2011,
             :ngs_biquadratic
           ) === {:ok, CoreGolden.f(g["prvi_ellip_checked_rad"])}

    assert :ok = Geoid.grid_check_frame_compatibility(prvi_bin_le, :nad83_2011)

    assert {:error,
            %GeoidLookupError{kind: :reference_frame_mismatch, grid_frame: :nad83_2011, coordinate_frame: :wgs84}} =
             Geoid.grid_orthometric_height_checked_deg(
               prvi_bin_le,
               123.45,
               prvi_lat,
               prvi_lon,
               :wgs84,
               :ngs_intg_spline
             )

    assert {:error, %GeoidLookupError{kind: :unspecified_grid_frame, coordinate_frame: :wgs84}} =
             Geoid.grid_orthometric_height_checked_deg(prvi_gtx_raw, 123.45, prvi_lat, prvi_lon, :wgs84, :bilinear)

    # Alaska antimeridian, NRCan no-data, RAF18 Greenwich, ISG 2.0 DMS & deg
    [alaska_lat, alaska_lon] = CoreGolden.f(g["alaska_pt"])

    assert Geoid.grid_undulation_ngs_intg_deg(alaska_bin, alaska_lat, alaska_lon) ===
             {:ok, CoreGolden.f(g["alaska_bin_intg"])}

    assert Geoid.grid_undulation_biquadratic_deg(alaska_bin, alaska_lat, alaska_lon) ===
             {:ok, CoreGolden.f(g["alaska_bin_biquadratic"])}

    assert Geoid.grid_has_nodata?(nrcan_gtx)
    assert Geoid.grid_nodata_count(nrcan_gtx) == g["nrcan_nodata_count"]

    [raf_lat, raf_lon] = CoreGolden.f(g["raf18_pt"])

    assert Geoid.grid_undulation_checked_deg(raf18_gtx, raf_lat, raf_lon, :bilinear) ===
             {:ok, CoreGolden.f(g["raf18_bilinear"])}

    [dms_lat, dms_lon] = CoreGolden.f(g["isg_dms_pt"])
    assert Geoid.grid_reference(isg_dms).model_name == g["isg_dms_model_name"]

    assert Geoid.grid_undulation_biquadratic_deg(isg_dms, dms_lat, dms_lon) ===
             {:ok, CoreGolden.f(g["isg_dms_biquadratic"])}

    [deg_lat, deg_lon] = CoreGolden.f(g["isg_deg_pt"])

    assert Geoid.grid_undulation_biquadratic_deg(isg_deg, deg_lat, deg_lon) ===
             {:ok, CoreGolden.f(g["isg_deg_biquadratic"])}
  end

  test "from_samples, cell-centered grids, no-data gaps, and lookup errors", %{golden: g} do
    spec = %{
      GeoidGridSpec.new(40.0, -105.0, 0.5, 0.5, 3, 3)
      | registration: :cell_centered,
        row_order: :north_to_south,
        unit: :feet,
        reference: GeoidReference.geoid18_conus()
    }

    vals = [10.0, 20.0, 30.0, 40.0, 50.0, 60.0, 70.0, 80.0, -9999.0]
    {:ok, custom} = Geoid.from_samples(spec, vals, -9999.0)

    assert Geoid.grid_registration(custom) == :cell_centered
    assert Geoid.grid_n_lat(custom) == 3
    assert Geoid.grid_n_lon(custom) == 3
    assert Geoid.grid_nodata_count(custom) == g["custom_nodata_count"]
    assert Geoid.grid_is_nodata?(custom, 0, 2)
    assert is_nil(Geoid.grid_sample_m(custom, 0, 2))
    refute Geoid.grid_is_nodata?(custom, -1, 0)
    assert is_nil(Geoid.grid_sample_m(custom, 99, 0))

    assert Geoid.grid_undulation_checked_deg(custom, 41.0, -104.5, :bilinear) ===
             {:ok, CoreGolden.f(g["custom_cell_centered_bilinear"])}

    [valid_lat_rad, valid_lon_rad] = CoreGolden.f(g["custom_valid_pt_rad"])
    gap_lat_rad = 40.3 * (:math.pi() / 180.0)
    gap_lon_rad = -103.8 * (:math.pi() / 180.0)

    assert Geoid.grid_undulation_or_gap_deg(custom, 41.0, -104.5, :bilinear) ===
             {:ok, CoreGolden.f(g["custom_or_gap_valid_deg"])}

    assert Geoid.grid_undulation_or_gap_rad(custom, valid_lat_rad, valid_lon_rad, :bilinear) ===
             {:ok, CoreGolden.f(g["custom_or_gap_valid_rad"])}

    assert Geoid.grid_orthometric_height_or_gap_deg(custom, 100.0, 41.0, -104.5, :nad83_2011, :bilinear) ===
             {:ok, CoreGolden.f(g["custom_ortho_or_gap_valid_deg"])}

    assert Geoid.grid_ellipsoidal_height_or_gap_deg(custom, 100.0, 41.0, -104.5, :nad83_2011, :bilinear) ===
             {:ok, CoreGolden.f(g["custom_ellip_or_gap_valid_deg"])}

    assert Geoid.grid_orthometric_height_or_gap_rad(
             custom,
             100.0,
             valid_lat_rad,
             valid_lon_rad,
             :nad83_2011,
             :bilinear
           ) === {:ok, CoreGolden.f(g["custom_ortho_or_gap_valid_rad"])}

    assert Geoid.grid_ellipsoidal_height_or_gap_rad(
             custom,
             100.0,
             valid_lat_rad,
             valid_lon_rad,
             :nad83_2011,
             :bilinear
           ) === {:ok, CoreGolden.f(g["custom_ellip_or_gap_valid_rad"])}

    # Touching the no-data node at row 0, col 2 (lat ~40.25, lon ~-103.75)
    assert {:error, %GeoidLookupError{kind: :no_data}} =
             Geoid.grid_undulation_checked_deg(custom, 40.3, -103.8, :bilinear)

    assert {:ok, nil} = Geoid.grid_undulation_or_gap_deg(custom, 40.3, -103.8, :bilinear)
    assert {:ok, nil} = Geoid.grid_undulation_or_gap_rad(custom, gap_lat_rad, gap_lon_rad, :bilinear)

    assert {:ok, nil} =
             Geoid.grid_orthometric_height_or_gap_deg(custom, 100.0, 40.3, -103.8, :nad83_2011, :bilinear)

    assert {:ok, nil} =
             Geoid.grid_ellipsoidal_height_or_gap_deg(custom, 100.0, 40.3, -103.8, :nad83_2011, :bilinear)

    assert {:ok, nil} =
             Geoid.grid_orthometric_height_or_gap_rad(custom, 100.0, gap_lat_rad, gap_lon_rad, :nad83_2011, :bilinear)

    assert {:ok, nil} =
             Geoid.grid_ellipsoidal_height_or_gap_rad(custom, 100.0, gap_lat_rad, gap_lon_rad, :nad83_2011, :bilinear)

    # Non-finite and out-of-bounds lookup errors
    assert {:error, %GeoidLookupError{kind: :non_finite_coordinate, field: :latitude}} =
             Geoid.grid_undulation_checked_deg(custom, :nan, -104.5, :bilinear)

    assert {:error, %GeoidLookupError{kind: :coordinate_outside_grid, field: :latitude}} =
             Geoid.grid_undulation_checked_deg(custom, 50.0, -104.5, :bilinear)

    # new_cell_centered and small grid insufficient_grid_size for biquadratic
    {:ok, small} = Geoid.new_cell_centered(40.0, -105.0, 1.0, 1.0, 2, 2, [10.0, 20.0, 30.0, 40.0])
    assert Geoid.grid_node_lat_min_deg(small) === 40.5
    assert Geoid.grid_node_lon_max_deg(small) === -103.5

    assert {:error, %GeoidLookupError{kind: :insufficient_grid_size, min_rows: 3, min_cols: 3, rows: 2, cols: 2}} =
             Geoid.grid_undulation_biquadratic_deg(small, 41.0, -104.0)

    # Non-finite sample refused by from_samples
    assert {:error, %GridError{kind: :non_finite_value, index: 1}} =
             Geoid.from_samples(GeoidGridSpec.new(0.0, 0.0, 1.0, 1.0, 2, 2), [1.0, :nan, 3.0, 4.0])
  end

  test "rejects overflowing grid node extents in constructors and guards metadata" do
    samples6 = List.duplicate(1.0, 6)

    assert {:error, %GridError{kind: :invalid_spacing, field: "dlat"}} =
             Geoid.from_samples(GeoidGridSpec.new(0.0, 0.0, 1.0e308, 1.0, 3, 2), samples6)

    assert {:error, %GridError{kind: :invalid_spacing, field: "dlon"}} =
             Geoid.from_samples(GeoidGridSpec.new(0.0, 0.0, 1.0, 1.0e308, 2, 3), samples6)

    assert {:error, %GridError{kind: :invalid_spacing, field: "dlat"}} =
             Geoid.new_cell_centered(0.0, 0.0, 1.0e308, 1.0, 3, 2, samples6)

    assert {:error, %GridError{kind: :invalid_spacing, field: "dlon"}} =
             Geoid.new_cell_centered(0.0, 0.0, 1.0, 1.0e308, 2, 3, samples6)

    assert {:error, %GridError{kind: :invalid_spacing, field: "dlat"}} =
             Geoid.new_cell_centered(1.5e308, 0.0, 1.0e308, 1.0, 1, 1, [1.0])

    assert {:error, %GridError{kind: :invalid_spacing, field: "dlon"}} =
             Geoid.new_cell_centered(0.0, 1.5e308, 1.0, 1.0e308, 1, 1, [1.0])

    # Finite extreme node extents remain accepted and inspectable.
    assert {:ok, extreme} =
             Geoid.from_samples(GeoidGridSpec.new(-1.0e308, 0.0, 1.0e308, 1.0, 3, 2), samples6)

    assert {:ok, %{node_lat_min_deg: -1.0e308, node_lat_max_deg: 1.0e308}} = Geoid.grid_metadata(extreme)

    # Grids with overflowing node extents constructed via Geoid.grid/7 fail
    # cleanly in grid_metadata/1 rather than crashing in enif_make_double.
    assert {:ok, legacy_overflow} = Geoid.grid(0.0, 0.0, 1.0e308, 1.0, 3, 2, samples6)
    assert {:error, msg} = Geoid.grid_metadata(legacy_overflow)
    assert is_binary(msg)
  end
end

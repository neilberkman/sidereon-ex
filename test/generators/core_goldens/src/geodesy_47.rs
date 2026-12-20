use serde_json::{json, Value};
use sidereon_core::frame::{ItrfPositionM, Wgs84Geodetic};
use sidereon_core::frame_catalog::{
    plate_displacement, plate_motion_origin_rate_bias, plate_motion_poles, plate_rotation_pole,
    plate_velocity, plate_velocity_enu, propagate_position_on_plate, transform_between_epochs,
    PlateMotionModel, TectonicPlate, TerrestrialFrame, TerrestrialPositionM,
};
use sidereon_core::geodesic::{
    geodesic_polygon_area_perimeter, geodesic_polygon_area_perimeter_with,
    geodesic_polygon_with_holes_area_perimeter, geodesic_polygon_with_holes_area_perimeter_with,
    geodesic_polyline_length, GeodesicEllipsoid, GeodesicPolygon, GeodesicPolygonOptions,
};
use sidereon_core::geoid::{
    GeoidGrid, GeoidGridSpec, GeoidInterpolation, GeoidLengthUnit, GeoidReference,
    GeoidReferenceFrame, GridRegistration, GridRowOrder,
};
use sidereon_core::terrain::DtedInterpolation;
use sidereon_core::terrain_horizon::{
    horizon_mask, HorizonCoveragePolicy, HorizonEarthModel, HorizonMaskOptions,
    HorizonSectorStatus, HorizonStation, UnknownHorizonReason,
};
use sidereon_core::terrain_store::{
    dted_tile_list_to_mmap_store, DtedTileListEntry, MmapTerrain, TerrainTileId,
};

use super::{goldens_dir, h, hv, source, write, Context};

pub(super) fn write_goldens(ctx: &Context) {
    let output = goldens_dir(ctx);
    write(&output, "geodesy_47.json", &build(ctx));
}

fn build(ctx: &Context) -> Value {
    json!({
        "source": source(ctx, "terrain_horizon, geoid, geodesic, and frame_catalog plate motion"),
        "terrain_horizon": terrain_horizon_golden(ctx),
        "geoid": geoid_golden(ctx),
        "geodesic": geodesic_golden(),
        "plate_motion": plate_motion_golden(),
    })
}

fn sector_json(s: &sidereon_core::terrain_horizon::HorizonSector) -> Value {
    let status = match s.status {
        HorizonSectorStatus::Known(pt) => json!({
            "kind": "known",
            "elevation_rad": h(pt.elevation_rad),
            "elevation_deg": h(pt.elevation_deg()),
            "range_m": h(pt.range_m),
            "horizontal_range_m": h(pt.horizontal_range_m),
        }),
        HorizonSectorStatus::Unknown(UnknownHorizonReason::AllSamplesVoid) => {
            json!({"kind": "unknown", "reason": "all_samples_void"})
        }
        HorizonSectorStatus::Unknown(UnknownHorizonReason::MissingTile {
            lat_index,
            lon_index,
        }) => json!({
            "kind": "unknown",
            "reason": "missing_tile",
            "lat_index": lat_index,
            "lon_index": lon_index,
        }),
        HorizonSectorStatus::Unknown(UnknownHorizonReason::GeoidNoData) => {
            json!({"kind": "unknown", "reason": "geoid_no_data"})
        }
        other => panic!("unexpected sector status: {other:?}"),
    };
    json!({
        "azimuth_rad": h(s.azimuth_rad),
        "azimuth_deg": h(s.azimuth_deg),
        "status": status,
    })
}

fn terrain_horizon_golden(ctx: &Context) -> Value {
    let t1 = ctx.fixtures.join("dted/tiles/n36_w107_1arc_v3.dt2");
    let t2 = ctx.fixtures.join("dted/tiles/n36_w106_1arc_v3.dt2");
    let entries = vec![
        DtedTileListEntry::new(TerrainTileId::new(36, -107), t1),
        DtedTileListEntry::new(TerrainTileId::new(36, -106), t2),
    ];
    let bytes = dted_tile_list_to_mmap_store(&entries).unwrap();
    let terrain = MmapTerrain::from_vec(bytes).unwrap();

    let mut opts = HorizonMaskOptions::default();
    opts.azimuth_step_deg = 45.0;
    opts.min_range_m = 500.0;
    opts.max_range_m = 5_000.0;
    opts.range_step_m = 500.0;
    opts.antenna_height_m = 10.0;

    let station_deg = HorizonStation::terrain_surface_deg(36.5, -106.0).unwrap();
    let mask_deg = horizon_mask(&terrain, station_deg, &opts).unwrap();

    let station_rad =
        HorizonStation::terrain_surface_rad(36.5_f64.to_radians(), (-106.0_f64).to_radians())
            .unwrap();
    let mask_rad = horizon_mask(&terrain, station_rad, &opts).unwrap();

    let obs_ecef = mask_deg.observer_ecef_m();
    let obs_geo = mask_deg.observer_geodetic();

    let mut opts_itrf = opts;
    opts_itrf.antenna_height_m = 0.0;
    let mask_itrf = horizon_mask(&terrain, HorizonStation::from(obs_ecef), &opts_itrf).unwrap();
    let mask_geo = horizon_mask(&terrain, HorizonStation::from(obs_geo), &opts_itrf).unwrap();

    let mut opts_nearest = opts;
    opts_nearest.interpolation = DtedInterpolation::NearestPosting;
    let mask_nearest = horizon_mask(&terrain, station_deg, &opts_nearest).unwrap();

    let target_high =
        ItrfPositionM::new(obs_ecef.x_m * 1.1, obs_ecef.y_m * 1.1, obs_ecef.z_m * 1.1).unwrap();
    let target_low = ItrfPositionM::new(
        obs_ecef.x_m * 0.99,
        obs_ecef.y_m * 0.99,
        obs_ecef.z_m * 0.99,
    )
    .unwrap();

    // Partial coverage near tile edge (south of 36.02 goes into missing lat=35 tile)
    let mut opts_partial = opts;
    opts_partial.max_range_m = 6_000.0;
    opts_partial.coverage = HorizonCoveragePolicy::AllowPartial;
    let edge_station = HorizonStation::terrain_surface_deg(36.02, -106.0).unwrap();
    let mask_partial = horizon_mask(&terrain, edge_station, &opts_partial).unwrap();

    // Geoid grid with a no-data node north of the station
    let spec = GeoidGridSpec::new(36.0, -107.0, 0.5, 0.5, 3, 3);
    // rows: lat 36.0, 36.5, 37.0; cols: lon -107.0, -106.5, -106.0
    // Put nodata at (row=2, col=2) => (37.0, -106.0)
    let geoid_vals = vec![
        -20.0, -20.0, -20.0, -20.0, -20.0, -20.0, -20.0, -20.0, 999.0,
    ];
    let geoid_nodata = GeoidGrid::from_samples(&spec, &geoid_vals, Some(999.0)).unwrap();
    let mut opts_geoid_partial = opts;
    opts_geoid_partial.earth_model = HorizonEarthModel::Wgs84GeoidGrid(&geoid_nodata);
    opts_geoid_partial.coverage = HorizonCoveragePolicy::AllowPartial;
    let geoid_station = HorizonStation::from(
        Wgs84Geodetic::new(36.48_f64.to_radians(), (-106.2_f64).to_radians(), 2500.0).unwrap(),
    );
    let mask_geoid_partial = horizon_mask(&terrain, geoid_station, &opts_geoid_partial).unwrap();

    json!({
        "observer_ecef_m": hv(&obs_ecef.as_array()),
        "observer_geodetic": [h(obs_geo.lat_rad), h(obs_geo.lon_rad), h(obs_geo.height_m)],
        "sectors_deg": mask_deg.sectors().iter().map(sector_json).collect::<Vec<_>>(),
        "sectors_rad": mask_rad.sectors().iter().map(sector_json).collect::<Vec<_>>(),
        "sectors_itrf": mask_itrf.sectors().iter().map(sector_json).collect::<Vec<_>>(),
        "sectors_geo": mask_geo.sectors().iter().map(sector_json).collect::<Vec<_>>(),
        "sectors_nearest": mask_nearest.sectors().iter().map(sector_json).collect::<Vec<_>>(),
        "sectors_partial": mask_partial.sectors().iter().map(sector_json).collect::<Vec<_>>(),
        "sectors_geoid_partial": mask_geoid_partial.sectors().iter().map(sector_json).collect::<Vec<_>>(),
        "target_high": hv(&target_high.as_array()),
        "target_low": hv(&target_low.as_array()),
        "verdict_high": format!("{:?}", mask_deg.verdict_for_target(target_high).unwrap()),
        "verdict_low": format!("{:?}", mask_deg.verdict_for_target(target_low).unwrap()),
    })
}

fn geoid_golden(ctx: &Context) -> Value {
    let dir = ctx.fixtures.join("geoid");
    let prvi_gtx_bytes = std::fs::read(dir.join("geoid18_prvi_window.gtx")).unwrap();
    let prvi_gtx = GeoidGrid::from_proj_gtx(&prvi_gtx_bytes)
        .unwrap()
        .with_reference(GeoidReference::geoid18_prvi());
    let prvi_gtx_feet =
        GeoidGrid::from_proj_gtx_with_unit(&prvi_gtx_bytes, GeoidLengthUnit::Feet).unwrap();
    let prvi_bin_le_bytes = std::fs::read(dir.join("geoid18_prvi_window_le.bin")).unwrap();
    let prvi_bin_raw = GeoidGrid::from_ngs_bin(&prvi_bin_le_bytes).unwrap();
    let prvi_bin_le =
        GeoidGrid::from_ngs_bin_with_reference(&prvi_bin_le_bytes, GeoidReference::geoid18_prvi())
            .unwrap();
    let prvi_bin_be = GeoidGrid::from_ngs_bin_with_reference(
        &std::fs::read(dir.join("geoid18_prvi_window_be.bin")).unwrap(),
        GeoidReference::geoid18_prvi(),
    )
    .unwrap();
    let alaska_bin = GeoidGrid::from_ngs_bin_with_reference(
        &std::fs::read(dir.join("geoid12b_alaska_antimeridian_le.bin")).unwrap(),
        GeoidReference::geoid12b_alaska(),
    )
    .unwrap();
    let nrcan_gtx =
        GeoidGrid::from_proj_gtx(&std::fs::read(dir.join("nrcan_ht2_nodata_window.gtx")).unwrap())
            .unwrap();
    let raf18_gtx =
        GeoidGrid::from_proj_gtx(&std::fs::read(dir.join("raf18_greenwich_window.gtx")).unwrap())
            .unwrap();
    let isg_dms =
        GeoidGrid::from_isg(&std::fs::read(dir.join("colfftwg2020_dms_window.isg")).unwrap())
            .unwrap();
    let isg_deg =
        GeoidGrid::from_isg(&std::fs::read(dir.join("qgeoidcol2023_deg_window.isg")).unwrap())
            .unwrap();

    // Cell-centered + North-to-South + Feet + NoData via from_samples
    let mut spec = GeoidGridSpec::new(40.0, -105.0, 0.5, 0.5, 3, 3);
    spec.registration = GridRegistration::CellCentered;
    spec.row_order = GridRowOrder::NorthToSouth;
    spec.unit = GeoidLengthUnit::Feet;
    spec.reference = GeoidReference::geoid18_conus();
    let sample_vals = vec![10.0, 20.0, 30.0, 40.0, 50.0, 60.0, 70.0, 80.0, -9999.0];
    let custom = GeoidGrid::from_samples(&spec, &sample_vals, Some(-9999.0)).unwrap();

    let pt_prvi = (
        prvi_gtx.node_lat_min_deg() + 2.35 * prvi_gtx.dlat_deg(),
        prvi_gtx.node_lon_min_deg() + 2.65 * prvi_gtx.dlon_deg(),
    );
    let pt_alaska = (
        alaska_bin.node_lat_min_deg() + 2.4 * alaska_bin.dlat_deg(),
        alaska_bin.node_lon_min_deg() + 2.3 * alaska_bin.dlon_deg(),
    );
    let pt_raf18 = (
        raf18_gtx.node_lat_min_deg() + 1.25 * raf18_gtx.dlat_deg(),
        raf18_gtx.node_lon_min_deg() + 1.75 * raf18_gtx.dlon_deg(),
    );
    let pt_isg_dms = (
        isg_dms.node_lat_min_deg() + 2.3 * isg_dms.dlat_deg(),
        isg_dms.node_lon_min_deg() + 2.7 * isg_dms.dlon_deg(),
    );
    let pt_isg_deg = (
        isg_deg.node_lat_min_deg() + 2.3 * isg_deg.dlat_deg(),
        isg_deg.node_lon_min_deg() + 2.7 * isg_deg.dlon_deg(),
    );

    assert_eq!(
        custom
            .undulation_or_gap_rad(
                40.3_f64.to_radians(),
                (-103.8_f64).to_radians(),
                GeoidInterpolation::Bilinear,
            )
            .unwrap(),
        None
    );
    assert_eq!(
        custom
            .orthometric_height_or_gap_rad(
                100.0,
                40.3_f64.to_radians(),
                (-103.8_f64).to_radians(),
                &GeoidReferenceFrame::Nad83_2011,
                GeoidInterpolation::Bilinear,
            )
            .unwrap(),
        None
    );
    assert_eq!(
        custom
            .ellipsoidal_height_or_gap_rad(
                100.0,
                40.3_f64.to_radians(),
                (-103.8_f64).to_radians(),
                &GeoidReferenceFrame::Nad83_2011,
                GeoidInterpolation::Bilinear,
            )
            .unwrap(),
        None
    );

    json!({
        "prvi_pt": [h(pt_prvi.0), h(pt_prvi.1)],
        "prvi_pt_rad": [h(pt_prvi.0.to_radians()), h(pt_prvi.1.to_radians())],
        "prvi_gtx_bilinear": h(prvi_gtx.undulation_checked_deg(pt_prvi.0, pt_prvi.1, GeoidInterpolation::Bilinear).unwrap()),
        "prvi_gtx_bilinear_rad": h(prvi_gtx.undulation_checked_rad(pt_prvi.0.to_radians(), pt_prvi.1.to_radians(), GeoidInterpolation::Bilinear).unwrap()),
        "prvi_gtx_bilinear_fused": h(prvi_gtx.undulation_checked_deg(pt_prvi.0, pt_prvi.1, GeoidInterpolation::BilinearProjFused).unwrap()),
        "prvi_gtx_bilinear_fused_rad": h(prvi_gtx.undulation_checked_rad(pt_prvi.0.to_radians(), pt_prvi.1.to_radians(), GeoidInterpolation::BilinearProjFused).unwrap()),
        "prvi_gtx_feet_bilinear": h(prvi_gtx_feet.undulation_checked_deg(pt_prvi.0, pt_prvi.1, GeoidInterpolation::Bilinear).unwrap()),
        "prvi_gtx_biquadratic": h(prvi_gtx.undulation_biquadratic_deg(pt_prvi.0, pt_prvi.1).unwrap()),
        "prvi_gtx_biquadratic_rad": h(prvi_gtx.undulation_biquadratic_rad(pt_prvi.0.to_radians(), pt_prvi.1.to_radians()).unwrap()),
        "prvi_bin_raw_intg": h(prvi_bin_raw.undulation_ngs_intg_deg(pt_prvi.0, pt_prvi.1).unwrap()),
        "prvi_bin_le_intg": h(prvi_bin_le.undulation_ngs_intg_deg(pt_prvi.0, pt_prvi.1).unwrap()),
        "prvi_bin_be_intg": h(prvi_bin_be.undulation_ngs_intg_deg(pt_prvi.0, pt_prvi.1).unwrap()),
        "prvi_bin_le_intg_rad": h(prvi_bin_le.undulation_ngs_intg_rad(pt_prvi.0.to_radians(), pt_prvi.1.to_radians()).unwrap()),
        "prvi_ortho_checked_deg": h(prvi_bin_le.orthometric_height_checked_deg(123.45, pt_prvi.0, pt_prvi.1, &GeoidReferenceFrame::Nad83_2011, GeoidInterpolation::NgsIntgSpline).unwrap()),
        "prvi_ellip_checked_deg": h(prvi_bin_le.ellipsoidal_height_checked_deg(123.45, pt_prvi.0, pt_prvi.1, &GeoidReferenceFrame::Nad83_2011, GeoidInterpolation::NgsIntgSpline).unwrap()),
        "prvi_ortho_checked_rad": h(prvi_bin_le.orthometric_height_checked_rad(123.45, pt_prvi.0.to_radians(), pt_prvi.1.to_radians(), &GeoidReferenceFrame::Nad83_2011, GeoidInterpolation::NgsBiquadratic).unwrap()),
        "prvi_ellip_checked_rad": h(prvi_bin_le.ellipsoidal_height_checked_rad(123.45, pt_prvi.0.to_radians(), pt_prvi.1.to_radians(), &GeoidReferenceFrame::Nad83_2011, GeoidInterpolation::NgsBiquadratic).unwrap()),
        "alaska_pt": [h(pt_alaska.0), h(pt_alaska.1)],
        "alaska_bin_intg": h(alaska_bin.undulation_ngs_intg_deg(pt_alaska.0, pt_alaska.1).unwrap()),
        "alaska_bin_biquadratic": h(alaska_bin.undulation_biquadratic_deg(pt_alaska.0, pt_alaska.1).unwrap()),
        "nrcan_nodata_count": nrcan_gtx.nodata_count(),
        "raf18_pt": [h(pt_raf18.0), h(pt_raf18.1)],
        "raf18_bilinear": h(raf18_gtx.undulation_checked_deg(pt_raf18.0, pt_raf18.1, GeoidInterpolation::Bilinear).unwrap()),
        "isg_dms_pt": [h(pt_isg_dms.0), h(pt_isg_dms.1)],
        "isg_dms_biquadratic": h(isg_dms.undulation_biquadratic_deg(pt_isg_dms.0, pt_isg_dms.1).unwrap()),
        "isg_dms_model_name": isg_dms.reference().model_name,
        "isg_deg_pt": [h(pt_isg_deg.0), h(pt_isg_deg.1)],
        "isg_deg_biquadratic": h(isg_deg.undulation_biquadratic_deg(pt_isg_deg.0, pt_isg_deg.1).unwrap()),
        "custom_cell_centered_bilinear": h(custom.undulation_checked_deg(41.0, -104.5, GeoidInterpolation::Bilinear).unwrap()),
        "custom_valid_pt_rad": [h(41.0_f64.to_radians()), h((-104.5_f64).to_radians())],
        "custom_or_gap_valid_deg": h(custom.undulation_or_gap_deg(41.0, -104.5, GeoidInterpolation::Bilinear).unwrap().unwrap()),
        "custom_or_gap_valid_rad": h(custom.undulation_or_gap_rad(41.0_f64.to_radians(), (-104.5_f64).to_radians(), GeoidInterpolation::Bilinear).unwrap().unwrap()),
        "custom_ortho_or_gap_valid_deg": h(custom.orthometric_height_or_gap_deg(100.0, 41.0, -104.5, &GeoidReferenceFrame::Nad83_2011, GeoidInterpolation::Bilinear).unwrap().unwrap()),
        "custom_ellip_or_gap_valid_deg": h(custom.ellipsoidal_height_or_gap_deg(100.0, 41.0, -104.5, &GeoidReferenceFrame::Nad83_2011, GeoidInterpolation::Bilinear).unwrap().unwrap()),
        "custom_ortho_or_gap_valid_rad": h(custom.orthometric_height_or_gap_rad(100.0, 41.0_f64.to_radians(), (-104.5_f64).to_radians(), &GeoidReferenceFrame::Nad83_2011, GeoidInterpolation::Bilinear).unwrap().unwrap()),
        "custom_ellip_or_gap_valid_rad": h(custom.ellipsoidal_height_or_gap_rad(100.0, 41.0_f64.to_radians(), (-104.5_f64).to_radians(), &GeoidReferenceFrame::Nad83_2011, GeoidInterpolation::Bilinear).unwrap().unwrap()),
        "custom_nodata_count": custom.nodata_count(),
    })
}

fn geodesic_golden() -> Value {
    let grs80 = GeodesicEllipsoid::grs80();
    let sphere = GeodesicEllipsoid::sphere(6_371_000.0).unwrap();
    let prolate = GeodesicEllipsoid::new(6_378_137.0, -0.01).unwrap();

    let grs80_inv = grs80.inverse(40.64, -73.78, 1.36, 103.99).unwrap();
    let grs80_dir = grs80.direct(40.64, -73.78, 35.0, 5_000_000.0).unwrap();
    let sphere_inv = sphere.inverse(10.0, 20.0, -30.0, 140.0).unwrap();
    let prolate_dir = prolate.direct(-15.0, 170.0, 80.0, 2_500_000.0).unwrap();

    let octant = [(0.0, 0.0), (0.0, 90.0), (90.0, 0.0)];
    let octant_wgs84 = geodesic_polygon_area_perimeter(&octant).unwrap();
    let octant_rev_unsigned =
        geodesic_polygon_area_perimeter_with(&octant, GeodesicPolygonOptions::new(true, false))
            .unwrap();
    let octant_grs80 = grs80.polygon_area_perimeter(&octant).unwrap();

    let antimeridian = [
        (-10.0, 175.0),
        (-10.0, -175.0),
        (10.0, -175.0),
        (10.0, 175.0),
    ];
    let anti_res = geodesic_polygon_area_perimeter(&antimeridian).unwrap();

    let polyline_pts = [(0.0, 0.0), (0.0, 1.0), (1.0, 1.0), (2.0, -1.0)];
    let polyline_wgs84 = geodesic_polyline_length(&polyline_pts).unwrap();
    let polyline_sphere = sphere.polyline_length(&polyline_pts).unwrap();

    let outer = [(0.0, 0.0), (0.0, 2.0), (2.0, 2.0), (2.0, 0.0)];
    let hole = [(0.5, 0.5), (1.5, 0.5), (1.5, 1.5), (0.5, 1.5)];
    let with_holes = geodesic_polygon_with_holes_area_perimeter(&outer, &[&hole]).unwrap();
    let with_holes_opts = geodesic_polygon_with_holes_area_perimeter_with(
        &outer,
        &[&hole],
        GeodesicPolygonOptions::new(true, false),
    )
    .unwrap();

    let mut inc = GeodesicPolygon::wgs84();
    inc.add_point(0.0, 0.0).unwrap();
    inc.add_point(0.0, 90.0).unwrap();
    let preview_pt = inc.test_point(90.0, 0.0).unwrap();
    let preview_pt_opts = inc
        .test_point_with(90.0, 0.0, GeodesicPolygonOptions::new(true, false))
        .unwrap();
    let preview_edge = inc.test_edge(0.0, 10_001_965.729).unwrap();
    let preview_edge_opts = inc
        .test_edge_with(
            0.0,
            10_001_965.729,
            GeodesicPolygonOptions::new(false, false),
        )
        .unwrap();
    inc.add_edge(0.0, 10_001_965.729).unwrap();
    let inc_after_edge = inc.compute().unwrap();
    let cur_pt = inc.current_point_deg().unwrap();

    let poly_res = |r: sidereon_core::geodesic::GeodesicPolygonResult| {
        json!({
            "vertices": r.vertices,
            "perimeter_m": h(r.perimeter_m),
            "area_m2": r.area_m2.map(h),
        })
    };

    json!({
        "grs80_total_area_m2": h(grs80.total_area_m2()),
        "grs80_polar_radius_m": h(grs80.polar_radius_m()),
        "sphere_total_area_m2": h(sphere.total_area_m2()),
        "prolate_polar_radius_m": h(prolate.polar_radius_m()),
        "grs80_inv": {
            "s12_m": h(grs80_inv.s12_m),
            "azi1_deg": h(grs80_inv.azi1_deg),
            "azi2_deg": h(grs80_inv.azi2_deg),
            "a12_deg": h(grs80_inv.a12_deg),
            "m12_m": h(grs80_inv.m12_m),
            "scale12": h(grs80_inv.scale12),
            "scale21": h(grs80_inv.scale21),
        },
        "grs80_dir": {
            "lat2_deg": h(grs80_dir.lat2_deg),
            "lon2_deg": h(grs80_dir.lon2_deg),
            "azi2_deg": h(grs80_dir.azi2_deg),
            "s12_m": h(grs80_dir.s12_m),
            "a12_deg": h(grs80_dir.a12_deg),
            "m12_m": h(grs80_dir.m12_m),
            "scale12": h(grs80_dir.scale12),
            "scale21": h(grs80_dir.scale21),
        },
        "sphere_inv_s12_m": h(sphere_inv.s12_m),
        "prolate_dir_lat2_lon2": [h(prolate_dir.lat2_deg), h(prolate_dir.lon2_deg)],
        "octant_wgs84": poly_res(octant_wgs84),
        "octant_rev_unsigned": poly_res(octant_rev_unsigned),
        "octant_grs80": poly_res(octant_grs80),
        "antimeridian": poly_res(anti_res),
        "polyline_wgs84": poly_res(polyline_wgs84),
        "polyline_sphere": poly_res(polyline_sphere),
        "with_holes": {
            "exterior_area_m2": h(with_holes.exterior_area_m2),
            "holes_area_m2": h(with_holes.holes_area_m2),
            "area_m2": h(with_holes.area_m2),
            "perimeter_m": h(with_holes.perimeter_m),
            "hole_count": with_holes.hole_count,
        },
        "with_holes_opts": {
            "exterior_area_m2": h(with_holes_opts.exterior_area_m2),
            "holes_area_m2": h(with_holes_opts.holes_area_m2),
            "area_m2": h(with_holes_opts.area_m2),
            "perimeter_m": h(with_holes_opts.perimeter_m),
            "hole_count": with_holes_opts.hole_count,
        },
        "preview_pt": poly_res(preview_pt),
        "preview_pt_opts": poly_res(preview_pt_opts),
        "preview_edge": poly_res(preview_edge),
        "preview_edge_opts": poly_res(preview_edge_opts),
        "inc_after_edge": poly_res(inc_after_edge),
        "inc_cur_pt": [h(cur_pt.0), h(cur_pt.1)],
    })
}

fn plate_motion_golden() -> Value {
    let wtzr = TerrestrialPositionM::new(4_075_580.685, 931_853.662, 4_801_568.046).unwrap();
    let alic = TerrestrialPositionM::new(-4_052_052.735, 4_212_835.980, -2_545_104.589).unwrap();

    let v_wtzr_2014 =
        plate_velocity(wtzr, TectonicPlate::Eurasia, PlateMotionModel::Itrf2014Pmm).unwrap();
    let v_wtzr_2020 =
        plate_velocity(wtzr, TectonicPlate::Eurasia, PlateMotionModel::Itrf2020Pmm).unwrap();
    let v_wtzr_2020_rot = plate_velocity(
        wtzr,
        TectonicPlate::Eurasia,
        PlateMotionModel::Itrf2020PmmRotationOnly,
    )
    .unwrap();
    let enu_alic_2020 = plate_velocity_enu(
        alic,
        TectonicPlate::Australia,
        PlateMotionModel::Itrf2020Pmm,
    )
    .unwrap();
    let disp_wtzr = plate_displacement(
        wtzr,
        TectonicPlate::Eurasia,
        PlateMotionModel::Itrf2020Pmm,
        2010.0,
        2025.0,
    )
    .unwrap();
    let prop_wtzr = propagate_position_on_plate(
        wtzr,
        TectonicPlate::Eurasia,
        PlateMotionModel::Itrf2014Pmm,
        2015.0,
        2025.0,
    )
    .unwrap();
    let xform_14_to_20 = transform_between_epochs(
        wtzr,
        TerrestrialFrame::Itrf2014,
        2010.0,
        TerrestrialFrame::Itrf2020,
        2025.0,
        TectonicPlate::Eurasia,
        PlateMotionModel::Itrf2020Pmm,
    )
    .unwrap();
    let xform_20_to_etrf = transform_between_epochs(
        wtzr,
        TerrestrialFrame::Itrf2020,
        2020.0,
        TerrestrialFrame::Etrf2020,
        2026.0,
        TectonicPlate::Eurasia,
        PlateMotionModel::Itrf2020PmmRotationOnly,
    )
    .unwrap();
    let pole_eura =
        plate_rotation_pole(TectonicPlate::Eurasia, PlateMotionModel::Itrf2020Pmm).unwrap();
    let orb = plate_motion_origin_rate_bias(PlateMotionModel::Itrf2020Pmm).unwrap();

    json!({
        "itrf2014_pole_count": plate_motion_poles(PlateMotionModel::Itrf2014Pmm).len(),
        "itrf2020_pole_count": plate_motion_poles(PlateMotionModel::Itrf2020Pmm).len(),
        "orb_m_per_year": hv(&orb.translation_m_per_year()),
        "orb_mm_per_year": hv(&orb.translation_mm_per_year),
        "pole_eura_omega_rad_per_year": hv(&pole_eura.omega_rad_per_year()),
        "v_wtzr_2014": hv(&v_wtzr_2014.as_array()),
        "v_wtzr_2020": hv(&v_wtzr_2020.as_array()),
        "v_wtzr_2020_rot": hv(&v_wtzr_2020_rot.as_array()),
        "enu_alic_2020": hv(&enu_alic_2020.as_array()),
        "disp_wtzr": hv(&disp_wtzr.as_array()),
        "prop_wtzr": hv(&prop_wtzr.as_array()),
        "xform_14_to_20_pos": hv(&xform_14_to_20.position.as_array()),
        "xform_14_to_20_vel": hv(&xform_14_to_20.velocity.unwrap().as_array()),
        "xform_20_to_etrf_pos": hv(&xform_20_to_etrf.position.as_array()),
        "xform_20_to_etrf_vel": hv(&xform_20_to_etrf.velocity.unwrap().as_array()),
    })
}

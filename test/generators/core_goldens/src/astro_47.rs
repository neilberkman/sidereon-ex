//! Core-reference goldens for 4.7 astrodynamics additions:
//! split-JD almanac (TT/TDB including BCE), all-against-all TCA catalog
//! screening, and Eckstein-Hechler coefficient variants.

use serde_json::json;
use sidereon_core::astro::almanac::{
    lunar_solar_eclipses_jd, moon_phase_deg_jd, moon_phases_jd, seasons_jd, AlmanacTimeScale,
    EphemerisSource,
};
use sidereon_core::astro::propagator::analytic::{
    eckstein_hechler_mean_elements_with_terms, eckstein_hechler_osculating_elements_with_terms,
    EcksteinHechlerPropagator, EcksteinHechlerTerms, MeanConversionOptions, ZonalHarmonics,
};
use sidereon_core::astro::sgp4::{OpsMode, Satellite};
use sidereon_core::astro::state::CartesianState;
use sidereon_core::astro::tca::{
    screen_tca_catalog_parallel, screen_tca_catalog_serial, TcaCatalogEntry,
    TcaCatalogScreeningOptions, TcaWindow, DEFAULT_CATALOG_GRID_MEMORY_BYTES,
};
use sidereon_core::astro::time::JulianDateSplit;

use super::{goldens_dir, h, hv, source, write, Context};

pub(crate) fn write_goldens(ctx: &Context) {
    // 1. Almanac split-JD (modern TT, modern TDB, and the ends of the analytic span)
    let j2025_start = JulianDateSplit::new(2_460_676.5, 0.0).unwrap();
    let j2025_end = JulianDateSplit::new(2_461_041.5, 0.0).unwrap();
    let seasons_tt = seasons_jd(
        EphemerisSource::Analytic,
        AlmanacTimeScale::Tt,
        j2025_start,
        j2025_end,
        86_400.0,
        1.0,
    )
    .expect("seasons_jd TT");
    let seasons_tdb = seasons_jd(
        EphemerisSource::Analytic,
        AlmanacTimeScale::Tdb,
        j2025_start,
        j2025_end,
        86_400.0,
        1.0,
    )
    .expect("seasons_jd TDB");

    // The first year of the span of the analytic series
    let first_start = JulianDateSplit::new(2_378_495.0, 0.0).unwrap();
    let first_end = JulianDateSplit::new(2_378_860.0, 0.0).unwrap();
    let seasons_first = seasons_jd(
        EphemerisSource::Analytic,
        AlmanacTimeScale::Tt,
        first_start,
        first_end,
        86_400.0,
        1.0,
    )
    .expect("seasons_jd first year");

    let mp_start = JulianDateSplit::new(2_460_676.5, 0.0).unwrap();
    let mp_end = JulianDateSplit::new(2_460_706.5, 0.0).unwrap();
    let phases_tt = moon_phases_jd(
        EphemerisSource::Analytic,
        AlmanacTimeScale::Tt,
        mp_start,
        mp_end,
        86_400.0,
        1.0,
    )
    .expect("moon_phases_jd TT");
    let phase_deg_at = moon_phase_deg_jd(
        EphemerisSource::Analytic,
        AlmanacTimeScale::Tdb,
        JulianDateSplit::new(2_460_690.5, 0.25).unwrap(),
    )
    .expect("moon_phase_deg_jd TDB");
    let eclipses_tt = lunar_solar_eclipses_jd(
        EphemerisSource::Analytic,
        AlmanacTimeScale::Tt,
        j2025_start,
        j2025_end,
        86_400.0,
        1.0,
    )
    .expect("lunar_solar_eclipses_jd TT");

    // 2. TCA catalog screening (serial == parallel bit-for-bit)
    let l1_a = "1 25544U 98067A   18184.80969102  .00001614  00000-0  31745-4 0  9993";
    let l2_a = "2 25544  51.6414 295.8524 0003435 262.6267 204.2868 15.54005638121106";
    let l1_b = "1 25544U 98067A   18184.80969102  .00001614  00000-0  31745-4 0  9993";
    let l2_b = "2 25544  51.6414 295.8524 0003435 262.6267 202.7868 15.64005638121100";
    let l1_c = "1 25544U 98067A   18184.80969102  .00001614  00000-0  31745-4 0  9993";
    let l2_c = "2 25544  51.6414 295.8524 0003435 262.6267  24.2868 15.54005638121106";

    let sat_a = Satellite::from_tle(l1_a, l2_a).expect("sat_a");
    let sat_b = Satellite::from_tle(l1_b, l2_b).expect("sat_b");
    let sat_c = Satellite::from_tle(l1_c, l2_c).expect("sat_c");

    let catalog = [
        TcaCatalogEntry::new("ISS", sat_a.elements().clone()),
        TcaCatalogEntry::new("CHASER", sat_b.elements().clone()),
        TcaCatalogEntry::new("OPPOSITE", sat_c.elements().clone()),
    ];
    let window = TcaWindow::from_start_and_duration_seconds(sat_a.epoch_jd(), 12_000.0).unwrap();
    let serial = screen_tca_catalog_serial(
        &catalog,
        window,
        30.0,
        TcaCatalogScreeningOptions::default(),
    )
    .expect("tca catalog serial");
    let parallel = screen_tca_catalog_parallel(
        &catalog,
        window,
        30.0,
        TcaCatalogScreeningOptions::default(),
    )
    .expect("tca catalog parallel");
    assert_eq!(serial, parallel);

    // Time-tiled screening forcing multiple time tiles
    let tiled_opts = TcaCatalogScreeningOptions::default().with_max_grid_memory_bytes(256);
    let tiled_serial =
        screen_tca_catalog_serial(&catalog, window, 30.0, tiled_opts).expect("tca catalog tiled");
    let tiled_parallel = screen_tca_catalog_parallel(&catalog, window, 30.0, tiled_opts)
        .expect("tca catalog tiled parallel");
    assert_eq!(tiled_serial, tiled_parallel);
    assert!(tiled_serial.stats.time_tiles > 1);
    assert_eq!(tiled_serial.hits, serial.hits);

    // AFSPC vs Improved opsmode on a near-GEO low-inclination pair where Lyddane/AFSPC diverges
    // (nodep wraps negative from RAAN=0, triggering AFSPC's 2*pi branch in dpper).
    let mut ds_a = sat_a.elements().clone();
    ds_a.inclination_deg = 0.1;
    ds_a.right_ascension_deg = 0.0;
    ds_a.argument_of_perigee_deg = 0.0;
    ds_a.mean_motion_rev_per_day = 1.0027;
    ds_a.eccentricity = 0.0001;
    let mut ds_b = ds_a.clone();
    ds_b.mean_motion_rev_per_day = 1.0127;
    ds_b.mean_anomaly_deg = ds_a.mean_anomaly_deg - 0.5;
    let ds_improved_catalog = [
        TcaCatalogEntry::new("GEO_A", ds_a.clone()).with_opsmode(OpsMode::Improved),
        TcaCatalogEntry::new("GEO_B", ds_b.clone()).with_opsmode(OpsMode::Improved),
    ];
    let ds_afspc_catalog = [
        TcaCatalogEntry::new("GEO_A", ds_a).with_opsmode(OpsMode::Afspc),
        TcaCatalogEntry::new("GEO_B", ds_b).with_opsmode(OpsMode::Afspc),
    ];
    let ds_window = TcaWindow::from_start_and_duration_seconds(sat_a.epoch_jd(), 86_400.0).unwrap();
    let ds_improved = screen_tca_catalog_serial(
        &ds_improved_catalog,
        ds_window,
        500.0,
        TcaCatalogScreeningOptions::default(),
    )
    .expect("tca catalog ds improved");
    let afspc_serial = screen_tca_catalog_serial(
        &ds_afspc_catalog,
        ds_window,
        500.0,
        TcaCatalogScreeningOptions::default(),
    )
    .expect("tca catalog afspc");
    assert!(!afspc_serial.hits.is_empty());
    assert_ne!(afspc_serial.hits, ds_improved.hits);

    // Catalog with a per-satellite decaying entry reported in report.errors alongside valid hits
    let mut decaying_el = sat_a.elements().clone();
    decaying_el.eccentricity = 0.4;
    decaying_el.mean_motion_rev_per_day = 12.0;
    let err_catalog = [
        TcaCatalogEntry::new("ISS", sat_a.elements().clone()),
        TcaCatalogEntry::new("DECAYING", decaying_el),
        TcaCatalogEntry::new("CHASER", sat_b.elements().clone()),
        TcaCatalogEntry::new("OPPOSITE", sat_c.elements().clone()),
    ];
    let err_report = screen_tca_catalog_serial(
        &err_catalog,
        window,
        30.0,
        TcaCatalogScreeningOptions::default(),
    )
    .expect("tca catalog with error");
    assert_eq!(err_report.errors.len(), 1);
    assert_eq!(err_report.hits.len(), serial.hits.len());

    // Empty and single-satellite catalogs
    let empty_report =
        screen_tca_catalog_serial(&[], window, 30.0, TcaCatalogScreeningOptions::default())
            .expect("empty catalog");
    let single_report = screen_tca_catalog_serial(
        &catalog[0..1],
        window,
        30.0,
        TcaCatalogScreeningOptions::default(),
    )
    .expect("single catalog");

    // 3. Eckstein-Hechler terms (Orekit vs Published)
    let gravity = ZonalHarmonics::earth();
    let eh_opts = MeanConversionOptions::ECKSTEIN_HECHLER_DEFAULT;
    let init_state = CartesianState::new(0.0, [6_978.0, 120.0, 50.0], [-0.2, 5.1, 5.6]);
    let mean_orekit = eckstein_hechler_mean_elements_with_terms(
        &init_state,
        &gravity,
        eh_opts,
        EcksteinHechlerTerms::Orekit,
    )
    .expect("eh mean orekit");
    let mean_published = eckstein_hechler_mean_elements_with_terms(
        &init_state,
        &gravity,
        eh_opts,
        EcksteinHechlerTerms::Published,
    )
    .expect("eh mean published");
    let osc_orekit = eckstein_hechler_osculating_elements_with_terms(
        &mean_published.elements,
        &gravity,
        EcksteinHechlerTerms::Orekit,
    )
    .expect("eh osc orekit");
    let osc_published = eckstein_hechler_osculating_elements_with_terms(
        &mean_published.elements,
        &gravity,
        EcksteinHechlerTerms::Published,
    )
    .expect("eh osc published");

    let prop_orekit = EcksteinHechlerPropagator::new_with_terms(
        &init_state,
        &gravity,
        eh_opts,
        EcksteinHechlerTerms::Orekit,
    )
    .expect("eh prop orekit");
    let prop_published = EcksteinHechlerPropagator::new_with_terms(
        &init_state,
        &gravity,
        eh_opts,
        EcksteinHechlerTerms::Published,
    )
    .expect("eh prop published");
    let prop_from_mean_pub = EcksteinHechlerPropagator::from_mean_elements_with_terms(
        0.0,
        mean_published.elements,
        &gravity,
        EcksteinHechlerTerms::Published,
    )
    .expect("eh prop from mean pub");
    let st_orekit = prop_orekit.propagate(5_400.0).expect("prop orekit");
    let st_published = prop_published.propagate(5_400.0).expect("prop published");
    let st_from_mean_pub = prop_from_mean_pub
        .propagate(5_400.0)
        .expect("prop from mean pub");

    let payload = json!({
        "source": source(ctx, "almanac split-JD, TCA catalog screening, and Eckstein-Hechler terms"),
        "almanac_jd": {
            "seasons_tt_count": seasons_tt.len(),
            "seasons_tt_0": {
                "jd_whole": h(seasons_tt[0].time.jd_whole),
                "fraction": h(seasons_tt[0].time.fraction),
                "kind": format!("{:?}", seasons_tt[0].kind),
            },
            "seasons_tdb_0": {
                "jd_whole": h(seasons_tdb[0].time.jd_whole),
                "fraction": h(seasons_tdb[0].time.fraction),
            },
            "seasons_first_count": seasons_first.len(),
            "seasons_first_0": {
                "jd_whole": h(seasons_first[0].time.jd_whole),
                "fraction": h(seasons_first[0].time.fraction),
            },
            "phases_tt_count": phases_tt.len(),
            "phases_tt_0": {
                "jd_whole": h(phases_tt[0].time.jd_whole),
                "fraction": h(phases_tt[0].time.fraction),
            },
            "phase_deg_tdb": h(phase_deg_at),
            "eclipses_tt_count": eclipses_tt.len(),
            "eclipses_tt_0": {
                "jd_whole": h(eclipses_tt[0].time_maximum.jd_whole),
                "fraction": h(eclipses_tt[0].time_maximum.fraction),
                "magnitude": h(eclipses_tt[0].magnitude),
                "gamma": h(eclipses_tt[0].gamma),
            },
        },
        "tca_catalog": {
            "default_grid_memory_bytes": DEFAULT_CATALOG_GRID_MEMORY_BYTES,
            "window_start": [h(window.start.0), h(window.start.1)],
            "window_end": [h(window.end.0), h(window.end.1)],
            "hit_count": serial.hits.len(),
            "error_count": serial.errors.len(),
            "hit0": {
                "primary_index": serial.hits[0].primary_index,
                "primary_name": serial.hits[0].primary_name,
                "secondary_index": serial.hits[0].secondary_index,
                "secondary_name": serial.hits[0].secondary_name,
                "tca_whole": h(serial.hits[0].candidate.tca_time.0),
                "tca_fraction": h(serial.hits[0].candidate.tca_time.1),
                "miss_distance_km": h(serial.hits[0].candidate.miss_distance_km),
                "rel_pos_km": hv(&serial.hits[0].candidate.relative_position_km),
                "rel_vel_km_s": hv(&serial.hits[0].candidate.relative_velocity_km_s),
            },
            "stats": {
                "pairs_total": serial.stats.pairs_total,
                "discarded_radial": serial.stats.discarded_radial,
                "discarded_orbit_geometry": serial.stats.discarded_orbit_geometry,
                "discarded_time_window": serial.stats.discarded_time_window,
                "discarded_grid": serial.stats.discarded_grid,
                "searched_pairs": serial.stats.searched_pairs,
                "unbounded_satellites": serial.stats.unbounded_satellites,
                "time_tiles": serial.stats.time_tiles,
            },
            "tiled": {
                "max_grid_memory_bytes": 256,
                "time_tiles": tiled_serial.stats.time_tiles,
                "hit_count": tiled_serial.hits.len(),
                "hit0_miss_distance_km": h(tiled_serial.hits[0].candidate.miss_distance_km),
                "hit0_tca_whole": h(tiled_serial.hits[0].candidate.tca_time.0),
                "hit0_tca_fraction": h(tiled_serial.hits[0].candidate.tca_time.1),
            },
            "afspc": {
                "window_start": [h(ds_window.start.0), h(ds_window.start.1)],
                "window_end": [h(ds_window.end.0), h(ds_window.end.1)],
                "improved_hit0_miss_distance_km": h(ds_improved.hits[0].candidate.miss_distance_km),
                "hit_count": afspc_serial.hits.len(),
                "hit0_miss_distance_km": h(afspc_serial.hits[0].candidate.miss_distance_km),
                "hit0_tca_whole": h(afspc_serial.hits[0].candidate.tca_time.0),
                "hit0_tca_fraction": h(afspc_serial.hits[0].candidate.tca_time.1),
                "hit0_rel_pos_km": hv(&afspc_serial.hits[0].candidate.relative_position_km),
            },
            "with_error": {
                "hit_count": err_report.hits.len(),
                "hit0_primary_index": err_report.hits[0].primary_index,
                "hit0_secondary_index": err_report.hits[0].secondary_index,
                "hit0_miss_distance_km": h(err_report.hits[0].candidate.miss_distance_km),
                "error_count": err_report.errors.len(),
                "error0_index": err_report.errors[0].index,
                "error0_name": err_report.errors[0].name,
                "error0_message": err_report.errors[0].error.to_string(),
                "pairs_total": err_report.stats.pairs_total,
            },
            "empty": {
                "hit_count": empty_report.hits.len(),
                "error_count": empty_report.errors.len(),
                "pairs_total": empty_report.stats.pairs_total,
                "time_tiles": empty_report.stats.time_tiles,
            },
            "single": {
                "hit_count": single_report.hits.len(),
                "error_count": single_report.errors.len(),
                "pairs_total": single_report.stats.pairs_total,
                "time_tiles": single_report.stats.time_tiles,
            }
        },
        "eckstein_hechler": {
            "mean_orekit_mlat": h(mean_orekit.elements.mean_latitude_argument_rad),
            "mean_published_mlat": h(mean_published.elements.mean_latitude_argument_rad),
            "osc_orekit_mlat": h(osc_orekit.mean_latitude_argument_rad),
            "osc_published_mlat": h(osc_published.mean_latitude_argument_rad),
            "prop_orekit_pos": hv(&st_orekit.position_array()),
            "prop_orekit_vel": hv(&st_orekit.velocity_array()),
            "prop_published_pos": hv(&st_published.position_array()),
            "prop_published_vel": hv(&st_published.velocity_array()),
            "prop_from_mean_pub_pos": hv(&st_from_mean_pub.position_array()),
        }
    });

    let output = goldens_dir(ctx);
    write(&output, "astro_47.json", &payload);
}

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
use sidereon_core::astro::sgp4::Satellite;
use sidereon_core::astro::state::CartesianState;
use sidereon_core::astro::tca::{
    screen_tca_catalog_parallel, screen_tca_catalog_serial, TcaCatalogEntry,
    TcaCatalogScreeningOptions, TcaWindow, DEFAULT_CATALOG_GRID_MEMORY_BYTES,
};
use sidereon_core::astro::time::JulianDateSplit;

use super::{goldens_dir, h, hv, source, write, Context};

pub(crate) fn write_goldens(ctx: &Context) {
    // 1. Almanac split-JD (modern TT, modern TDB, and BCE / negative JD)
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

    // Pre-epoch / negative JD window (~-5000 BCE)
    let neg_start = JulianDateSplit::new(-100_000.5, 0.0).unwrap();
    let neg_end = JulianDateSplit::new(-99_635.5, 0.0).unwrap();
    let seasons_neg = seasons_jd(
        EphemerisSource::Analytic,
        AlmanacTimeScale::Tt,
        neg_start,
        neg_end,
        86_400.0,
        1.0,
    )
    .expect("seasons_jd negative JD");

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

    // 3. Eckstein-Hechler terms (Orekit vs Published)
    let gravity = ZonalHarmonics::earth();
    let eh_opts = MeanConversionOptions::ECKSTEIN_HECHLER_DEFAULT;
    let init_state = CartesianState::new(
        0.0,
        [6_978.0, 120.0, 50.0],
        [-0.2, 5.1, 5.6],
    );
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
    let st_from_mean_pub = prop_from_mean_pub.propagate(5_400.0).expect("prop from mean pub");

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
            "seasons_neg_count": seasons_neg.len(),
            "seasons_neg_0": {
                "jd_whole": h(seasons_neg[0].time.jd_whole),
                "fraction": h(seasons_neg[0].time.fraction),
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

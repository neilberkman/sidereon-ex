//! Core-reference goldens for exact passes, media at RtklibEpoch, and
//! TEME-to-GCRS rotation / covariance transforms.

use serde_json::{json, Value};
use sidereon_core::astro::frames::transforms::teme_to_gcrs_matrix;
use sidereon_core::astro::passes::{
    find_exact_passes, find_exact_passes_batch_parallel, find_exact_passes_batch_serial,
    find_exact_passes_with_opsmode, find_exact_passes_with_validity, look_angle_arc_at_instants,
    look_angle_at_instant, look_angle_at_instant_with_validity,
    look_angle_batch_at_instants_parallel, look_angle_batch_at_instants_serial,
    pass_instant_to_utc_epoch, ExactSatellitePass, GroundStation, PassFinderOptions, UtcInstant,
};
use sidereon_core::astro::sgp4::{JulianDate, OpsMode, Satellite};
use sidereon_core::astro::tca::teme_to_gcrs_position_covariance;
use sidereon_core::astro::time::{
    Instant, InstantRepr, JulianDateSplit, RtklibEpoch, TimeScale, TimeScales, ValidityMode,
};
use sidereon_core::astro::tle;
use sidereon_core::atmosphere::ionosphere::{
    ionex_slant_delay_at_rtklib_epoch, ionex_slant_delay_with_policy_at_rtklib_epoch, Ionex,
    IonexCoveragePolicy, IonexSlantPolicy,
};
use sidereon_core::atmosphere::troposphere::{
    tropo_mapping_at_rtklib_epoch, tropo_slant_at_rtklib_epoch, MappingModel, Met,
};
use sidereon_core::constants::DEG_TO_RAD;
use sidereon_core::Wgs84Geodetic;

use super::{goldens_dir, h, hm3, source, write, Context};

const ISS_L1: &str = "1 25544U 98067A   24354.52609954  .00020888  00000-0  37042-3 0  9993";
const ISS_L2: &str = "2 25544  51.6393 213.2584 0006955  37.7614  87.9783 15.49970085000007";

const NOAA_L1: &str = "1 33591U 09005A   24354.48204123  .00000182  00000-0  12345-3 0  9996";
const NOAA_L2: &str = "2 33591  99.0451 352.1234 0014210 121.4567 238.7890 14.12512345812348";

fn encode_instant_json(instant: Instant) -> Value {
    match instant.repr {
        InstantRepr::JulianDate(split) => json!({
            "kind": "julian_date",
            "scale": instant.scale.abbrev(),
            "jd_whole": h(split.jd_whole),
            "fraction": h(split.fraction)
        }),
        InstantRepr::Nanos(nanos) => json!({
            "kind": "nanos",
            "scale": instant.scale.abbrev(),
            "nanos": nanos.to_string()
        }),
    }
}

fn encode_exact_pass_json(pass: ExactSatellitePass) -> Value {
    let utc = pass.to_utc_pass().map(|p| {
        json!({
            "aos_us": p.aos.unix_microseconds(),
            "los_us": p.los.unix_microseconds(),
            "culmination_us": p.culmination.unix_microseconds(),
            "max_elevation_deg": h(p.max_elevation_deg)
        })
    });
    json!({
        "aos": encode_instant_json(pass.aos),
        "los": encode_instant_json(pass.los),
        "culmination": encode_instant_json(pass.culmination),
        "max_elevation_deg": h(pass.max_elevation_deg),
        "utc_pass": utc
    })
}

pub(crate) fn write_goldens(ctx: &Context) {
    write_exact_passes_and_media(ctx);
    write_covariance_frame(ctx);
}

fn write_exact_passes_and_media(ctx: &Context) {
    let iss_el = tle::parse(ISS_L1, ISS_L2)
        .expect("ISS TLE")
        .elements
        .to_element_set()
        .expect("ISS elements");
    let noaa_el = tle::parse(NOAA_L1, NOAA_L2)
        .expect("NOAA TLE")
        .elements
        .to_element_set()
        .expect("NOAA elements");
    let station = GroundStation {
        latitude_deg: 51.5074,
        longitude_deg: -0.1278,
        altitude_m: 11.0,
    };
    let start = UtcInstant::from_utc(2024, 12, 19, 10, 0, 0, 0).unwrap();
    let end = UtcInstant::from_utc(2024, 12, 19, 16, 0, 0, 0).unwrap();

    let default_opts = PassFinderOptions::default();
    let mut masked_opts = PassFinderOptions::default();
    masked_opts.elevation_mask_deg = 10.0;
    masked_opts.coarse_step_seconds = 60.0;
    masked_opts.time_tolerance_seconds = 0.05;

    let passes_improved = find_exact_passes(&iss_el, station, start, end, default_opts)
        .expect("exact passes improved");
    let passes_afspc =
        find_exact_passes_with_opsmode(&iss_el, station, start, end, default_opts, OpsMode::Afspc)
            .expect("exact passes afspc");
    let passes_masked =
        find_exact_passes(&iss_el, station, start, end, masked_opts).expect("exact passes masked");

    // Window-clipped pass: open right inside the first pass
    let first = passes_improved[0];
    let first_utc = first.to_utc_pass().expect("utc pass");
    let mid_us =
        (first_utc.aos.unix_microseconds() + first_utc.culmination.unix_microseconds()) / 2;
    let clipped_start = UtcInstant::from_unix_microseconds(mid_us);
    let clipped_end =
        UtcInstant::from_unix_microseconds(first_utc.los.unix_microseconds() + 60_000_000);
    let passes_clipped =
        find_exact_passes(&iss_el, station, clipped_start, clipped_end, default_opts)
            .expect("clipped exact passes");

    // Out-of-coverage permissive window (2030, past embedded UT1 coverage, with low-drag NOAA)
    let future_start = UtcInstant::from_utc(2030, 1, 1, 0, 0, 0, 0).unwrap();
    let future_end = UtcInstant::from_utc(2030, 1, 1, 4, 0, 0, 0).unwrap();
    let permissive_res = find_exact_passes_with_validity(
        &noaa_el,
        station,
        future_start,
        future_end,
        default_opts,
        OpsMode::Improved,
        ValidityMode::Permissive,
    )
    .expect("permissive passes");

    // Batch serial vs parallel exact passes
    let fleet = [iss_el.clone(), noaa_el.clone()];
    let batch_serial = find_exact_passes_batch_serial(&fleet, station, start, end, default_opts);
    let batch_parallel =
        find_exact_passes_batch_parallel(&fleet, station, start, end, default_opts);
    assert_eq!(batch_serial, batch_parallel);

    // Look angles at exact pass instants (single, arc, batch)
    let instants = [first.aos, first.culmination, first.los];
    let single_look =
        look_angle_at_instant(&iss_el, station, first.culmination).expect("look at instant");
    let sat_improved = Satellite::from_elements_with_opsmode(&iss_el, OpsMode::Improved).unwrap();
    let sat_noaa = Satellite::from_elements_with_opsmode(&noaa_el, OpsMode::Improved).unwrap();
    let arc_looks =
        look_angle_arc_at_instants(&sat_improved, station, &instants).expect("arc looks");
    let batch_looks_s = look_angle_batch_at_instants_serial(
        &[sat_improved.clone(), sat_noaa.clone()],
        station,
        &instants,
    );
    let batch_looks_p =
        look_angle_batch_at_instants_parallel(&[sat_improved, sat_noaa], station, &instants);
    assert_eq!(batch_looks_s, batch_looks_p);

    let future_instant = Instant::from_utc_civil(2030, 1, 1, 1, 0, 0.0).unwrap();
    let look_perm = look_angle_at_instant_with_validity(
        &noaa_el,
        station,
        future_instant,
        ValidityMode::Permissive,
    )
    .expect("permissive look");

    // pass_instant_to_utc_epoch across scales
    let culm_epoch = pass_instant_to_utc_epoch(first.culmination).expect("culm utc epoch");
    let gpst_instant = Instant::from_julian_date(
        TimeScale::Gpst,
        JulianDateSplit::new(2_459_025.0, 0.54321).unwrap(),
    );
    let gpst_epoch = pass_instant_to_utc_epoch(gpst_instant).expect("gpst epoch");
    // Stored UTC :60 leap-second label (2016-12-31T23:59:60.0Z) and TAI nanos inside the leap second
    let leap_instant = Instant::from_julian_date(
        TimeScale::Utc,
        JulianDateSplit::new(2_457_753.5, 1.0).unwrap(),
    );
    assert!(pass_instant_to_utc_epoch(leap_instant).is_none());

    // Troposphere at RtklibEpoch (Niell, VMF1, slant, sub-horizon slant)
    let receiver = Wgs84Geodetic::new(49.144 * DEG_TO_RAD, 12.879 * DEG_TO_RAD, 666.0).unwrap();
    let met = Met::new(1013.25, 288.15, 0.7).unwrap();
    let rtk_epoch = RtklibEpoch::from_civil(2020, 6, 24, 1, 15, 12.345_678_901_234).unwrap();
    let tropo_niell =
        tropo_mapping_at_rtklib_epoch(MappingModel::Niell, 25.0 * DEG_TO_RAD, receiver, rtk_epoch)
            .unwrap();
    let tropo_vmf1 = tropo_mapping_at_rtklib_epoch(
        MappingModel::Vmf1 {
            ah: 0.00123,
            aw: 0.00056,
        },
        25.0 * DEG_TO_RAD,
        receiver,
        rtk_epoch,
    )
    .unwrap();
    let tropo_slant_val =
        tropo_slant_at_rtklib_epoch(25.0 * DEG_TO_RAD, receiver, met, rtk_epoch).unwrap();
    let tropo_slant_culm = tropo_slant_at_rtklib_epoch(
        single_look.elevation_deg * DEG_TO_RAD,
        Wgs84Geodetic::new(
            station.latitude_deg * DEG_TO_RAD,
            station.longitude_deg * DEG_TO_RAD,
            station.altitude_m,
        )
        .unwrap(),
        met,
        culm_epoch,
    )
    .unwrap();

    // IONEX at RtklibEpoch
    let ionex_bytes =
        std::fs::read(ctx.fixtures.join("synthetic_2map_7x7.20i")).expect("ionex fixture");
    let ionex = Ionex::parse(&ionex_bytes).expect("parse ionex");
    let iono_receiver = Wgs84Geodetic::new(35.0 * DEG_TO_RAD, -15.0 * DEG_TO_RAD, 120.0).unwrap();
    let f_l1_hz = 1_575_420_000.0;
    let ionex_delay = ionex_slant_delay_at_rtklib_epoch(
        &ionex,
        iono_receiver,
        35.0 * DEG_TO_RAD,
        140.0 * DEG_TO_RAD,
        rtk_epoch,
        f_l1_hz,
    )
    .expect("ionex slant at rtklib epoch");
    let hold_epoch = RtklibEpoch::from_civil(2020, 6, 24, 3, 0, 0.125).unwrap();
    let mut hold_policy = IonexSlantPolicy::default();
    hold_policy.coverage = IonexCoveragePolicy::Hold;
    let ionex_hold_eval = ionex_slant_delay_with_policy_at_rtklib_epoch(
        &ionex,
        iono_receiver,
        35.0 * DEG_TO_RAD,
        140.0 * DEG_TO_RAD,
        hold_epoch,
        f_l1_hz,
        hold_policy,
    )
    .expect("ionex hold at rtklib epoch");

    let doc = json!({
        "source": source(ctx, "exact_passes_and_media_47"),
        "iss_tle": [ISS_L1, ISS_L2],
        "noaa_tle": [NOAA_L1, NOAA_L2],
        "station": {
            "latitude": h(station.latitude_deg),
            "longitude": h(station.longitude_deg),
            "altitude_m": h(station.altitude_m)
        },
        "window": {
            "start_us": start.unix_microseconds(),
            "end_us": end.unix_microseconds()
        },
        "clipped_window": {
            "start_us": clipped_start.unix_microseconds(),
            "end_us": clipped_end.unix_microseconds()
        },
        "passes_improved": passes_improved.into_iter().map(encode_exact_pass_json).collect::<Vec<_>>(),
        "passes_afspc": passes_afspc.into_iter().map(encode_exact_pass_json).collect::<Vec<_>>(),
        "passes_masked": passes_masked.into_iter().map(encode_exact_pass_json).collect::<Vec<_>>(),
        "passes_clipped": passes_clipped.into_iter().map(encode_exact_pass_json).collect::<Vec<_>>(),
        "permissive_window": {
            "start_us": future_start.unix_microseconds(),
            "end_us": future_end.unix_microseconds(),
            "degraded": permissive_res.degraded.map(|d| format!("{d:?}")),
            "pass_count": permissive_res.value.len()
        },
        "batch_counts": batch_serial.iter().map(|r| r.as_ref().unwrap().len()).collect::<Vec<_>>(),
        "single_look_culmination": [
            h(single_look.azimuth_deg),
            h(single_look.elevation_deg),
            h(single_look.range_km)
        ],
        "arc_looks": arc_looks.iter().map(|l| [h(l.azimuth_deg), h(l.elevation_deg), h(l.range_km)]).collect::<Vec<_>>(),
        "batch_looks": batch_looks_s.iter().map(|r| {
            r.as_ref().unwrap().iter().map(|l| [h(l.azimuth_deg), h(l.elevation_deg), h(l.range_km)]).collect::<Vec<_>>()
        }).collect::<Vec<_>>(),
        "permissive_look": {
            "look": [h(look_perm.value.azimuth_deg), h(look_perm.value.elevation_deg), h(look_perm.value.range_km)],
            "degraded": look_perm.degraded.map(|d| format!("{d:?}"))
        },
        "pass_instant_to_utc_epoch": {
            "culm_parts": [culm_epoch.parts().0, h(culm_epoch.parts().1)],
            "gpst_parts": [gpst_epoch.parts().0, h(gpst_epoch.parts().1)]
        },
        "tropo": {
            "rtk_epoch_parts": [rtk_epoch.parts().0, h(rtk_epoch.parts().1)],
            "niell": [h(tropo_niell.dry), h(tropo_niell.wet)],
            "vmf1": [h(tropo_vmf1.dry), h(tropo_vmf1.wet)],
            "slant_m": h(tropo_slant_val),
            "slant_culm_m": h(tropo_slant_culm)
        },
        "ionex": {
            "delay_m": h(ionex_delay),
            "hold_delay_m": h(ionex_hold_eval.delay_m),
            "hold_held": ionex_hold_eval.status.held.as_ref().map(|h| format!("{h:?}"))
        }
    });

    write(&goldens_dir(ctx), "exact_passes_and_media_47.json", &doc);
}

fn write_covariance_frame(ctx: &Context) {
    let ts_utc = TimeScales::from_utc(2020, 7, 2, 17, 28, 42.0).expect("ts_utc");
    let r_utc = teme_to_gcrs_matrix(&ts_utc).expect("teme_to_gcrs_matrix utc");

    let ts_tt = TimeScales::from_tt_split(2_459_033.0, 0.228_272_370_692_795_07).expect("ts_tt");
    let r_tt = teme_to_gcrs_matrix(&ts_tt).expect("teme_to_gcrs_matrix tt");

    let cov_teme = [
        [1.0e-2, 2.0e-3, -1.0e-3],
        [2.0e-3, 4.0e-2, 5.0e-4],
        [-1.0e-3, 5.0e-4, 5.0e-3],
    ];
    let jd_whole = 2_459_033.0;
    let jd_fraction = 0.228_272_370_692_795_07;
    let cov_gcrs = teme_to_gcrs_position_covariance(cov_teme, JulianDate(jd_whole, jd_fraction))
        .expect("teme_to_gcrs_position_covariance");

    let doc = json!({
        "source": source(ctx, "covariance_frame_47"),
        "teme_to_gcrs_matrix_utc": hm3(r_utc),
        "teme_to_gcrs_matrix_tt": hm3(r_tt),
        "ts_tt": {
            "jd_whole": h(ts_tt.jd_whole),
            "ut1_fraction": h(ts_tt.ut1_fraction),
            "tt_fraction": h(ts_tt.tt_fraction),
            "tdb_fraction": h(ts_tt.tdb_fraction),
            "jd_ut1": h(ts_tt.jd_ut1),
            "jd_tt": h(ts_tt.jd_tt),
            "jd_tdb": h(ts_tt.jd_tdb)
        },
        "cov_teme": hm3(cov_teme),
        "tca_jd": [h(jd_whole), h(jd_fraction)],
        "cov_gcrs": hm3(cov_gcrs)
    });

    write(&goldens_dir(ctx), "covariance_frame_47.json", &doc);
}

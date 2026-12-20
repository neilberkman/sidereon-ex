use std::collections::BTreeMap;

use serde_json::{json, Value};
use sidereon_core::astro::time::model::{GnssWeekTow, Instant, TimeScale};
use sidereon_core::astro::time::{civil, ExactEpoch, RtklibEpoch};
use sidereon_core::atmosphere::ionosphere::{
    ionex_slant_delay_results, ionex_slant_delay_with_policy, Ionex, IonexSlantPolicy,
    IonexSlantRequest,
};
use sidereon_core::ephemeris::{BroadcastEphemeris, EphemerisSource, Sp3};
use sidereon_core::ils::{
    lambda_ils_search_with_options, LambdaSearchError, LambdaSearchOptions,
    MAX_LAMBDA_SEARCH_ITERATIONS,
};
use sidereon_core::observables::{predict, PredictOptions};
use sidereon_core::positioning::{
    solve_with_doppler_velocity_with_options, solve_with_exact_epoch_and_policy,
    solve_with_placement_pseudoranges, solve_with_policy, spp_inputs_from_rinex_obs, Corrections,
    DopplerEarthRotation, DopplerObservation, DopplerVelocityOptions, ExactSolveInputs,
    KlobucharCoeffs, Observation, PseudorangeCode, QzssClock, RejectionReason, RinexSppOptions,
    SolveInputs, SolvePolicy, SppPlacementOptions, SurfaceMet, TroposphereModel,
};
use sidereon_core::rinex::nav::{
    parse_glonass_lenient, parse_nav_lenient, BeidouSppSignal, BroadcastGroupDelays,
    BroadcastSelectionPolicy,
};
use sidereon_core::rinex::observations::ObservationFile;
use sidereon_core::rtk_filter::{
    RelposAmbiguityMode, RelposEpoch, RelposMode, RelposObservation, RelposOptions, RelposReceiver,
    RelposRoverFix, RtklibRelpos,
};
use sidereon_core::sbas::{
    give_variance_m2_for_givei, sbas_prn_to_sat, udre_variance_m2_for_udrei, SbasBlock,
    SbasCorrectedEphemeris, SbasCorrectionStore, SbasIgp, SbasIgpDelay, SbasIgpMask,
    SbasIonoDelays, SbasIonoGrid, SbasIonoVarianceModel, SbasMessage, SbasSolveMode, SbasWireForm,
    SpareBits,
};
use sidereon_core::velocity::range_rate_to_doppler;
use sidereon_core::{GnssSatelliteId, GnssSystem, Wgs84Geodetic};

use super::{goldens_dir, h, hv, source, write, Context, F_L1_HZ};

fn bytes_to_hex(bytes: &[u8]) -> String {
    bytes.iter().map(|b| format!("{b:02x}")).collect()
}

pub(super) fn write_goldens(ctx: &Context) {
    let out = json!({
        "source": source(ctx, "4.7 positioning, broadcast, SBAS, ILS, RTK, and IONEX height additions"),
        "broadcast_selection_policy": broadcast_selection_policy(ctx),
        "broadcast_unknown_ttr": broadcast_unknown_ttr(),
        "beidou_spp": beidou_spp(ctx),
        "spp_placement_and_doppler": spp_placement_and_doppler(ctx),
        "sbas_iono": sbas_iono(ctx),
        "ils_options": ils_options(),
        "relpos_hydrostatic_troposphere": relpos_hydrostatic_troposphere(),
        "iono_batch_height": iono_batch_height(ctx),
    });
    write(&goldens_dir(ctx), "positioning_47.json", &out);
}

fn broadcast_selection_policy(ctx: &Context) -> Value {
    let nav_text =
        std::fs::read_to_string(ctx.fixtures.join("nav/ESBC00DNK_R_20201770000_01D_MN.rnx"))
            .unwrap();
    let nearest = BroadcastEphemeris::from_nav(&nav_text).unwrap();
    let mut latest = BroadcastEphemeris::from_nav(&nav_text).unwrap();
    latest.set_selection_policy(BroadcastSelectionPolicy::LatestUsable);

    // Search for a satellite and epoch inside the file where the two selection
    // policies choose different ephemeris records (e.g. midway between an
    // earlier toe with known t_tm <= t and a later toe whose t_tm > t).
    let mut chosen: Option<(GnssSatelliteId, f64, [f64; 3], f64, [f64; 3], f64)> = None;
    'outer: for prn in 1..=32u8 {
        let sat = GnssSatelliteId::new(GnssSystem::Gps, prn).unwrap();
        // 2020-06-25 00:00:00 GPST is 646_315_200.0 J2000 s.
        for minute in (30..=18 * 60).step_by(15) {
            let t = 646_315_200.0 + (minute as f64) * 60.0;
            if let (Some((p1, c1)), Some((p2, c2))) = (
                nearest.position_clock_at_j2000_s(sat, t),
                latest.position_clock_at_j2000_s(sat, t),
            ) {
                if p1 != p2 || c1 != c2 {
                    chosen = Some((sat, t, p1, c1, p2, c2));
                    break 'outer;
                }
            }
        }
    }
    let (sat, t_j2000_s, p_nearest, c_nearest, p_latest, c_latest) =
        chosen.expect("expected satellite/epoch where selection policies differ");
    assert_ne!(p_nearest, p_latest);

    json!({
        "nav_fixture": "nav/ESBC00DNK_R_20201770000_01D_MN.rnx",
        "satellite_id": sat.to_string(),
        "t_j2000_s": h(t_j2000_s),
        "nearest_position_m": hv(&p_nearest),
        "nearest_clock_s": h(c_nearest),
        "latest_position_m": hv(&p_latest),
        "latest_clock_s": h(c_latest),
    })
}

fn broadcast_unknown_ttr() -> Value {
    let gps_nav = [
        "     3.04           N: GNSS NAV DATA    G: GPS              RINEX VERSION / TYPE",
        "                                                            END OF HEADER",
        "G01 2020 06 25 02 00 00-1.000000000000E-04 0.000000000000E+00 0.000000000000E+00",
        "     1.000000000000E+01 0.000000000000E+00 4.000000000000E-09 1.000000000000E+00",
        "     0.000000000000E+00 1.000000000000E-03 0.000000000000E+00 5.153600000000E+03",
        "     3.528000000000E+05 0.000000000000E+00 1.000000000000E+00 0.000000000000E+00",
        "     9.600000000000E-01 0.000000000000E+00 5.000000000000E-01-8.000000000000E-09",
        "     0.000000000000E+00 1.000000000000E+00 2.111000000000E+03 0.000000000000E+00",
        "     2.000000000000E+00 0.000000000000E+00 0.000000000000E+00 1.000000000000E+01",
        "     9.999000000000E+08 4.000000000000E+00                                      ",
        "G01 2020 06 25 04 00 00-1.000000000000E-04 0.000000000000E+00 0.000000000000E+00",
        "     1.100000000000E+01 0.000000000000E+00 4.000000000000E-09 1.100000000000E+00",
        "     0.000000000000E+00 1.000000000000E-03 0.000000000000E+00 5.153600000000E+03",
        "     3.600000000000E+05 0.000000000000E+00 1.000000000000E+00 0.000000000000E+00",
        "     9.600000000000E-01 0.000000000000E+00 5.000000000000E-01-8.000000000000E-09",
        "     0.000000000000E+00 1.000000000000E+00 2.111000000000E+03 0.000000000000E+00",
        "     2.000000000000E+00 0.000000000000E+00 0.000000000000E+00 1.100000000000E+01",
        "     3.528000000000E+05 4.000000000000E+00                                      ",
        "",
    ]
    .join("\n");

    let glo_nav = [
        "     3.04           N: GNSS NAV DATA    R: GLONASS          RINEX VERSION / TYPE",
        "                                                            END OF HEADER",
        "R01 2020 06 25 00 15 00-1.000000000000E-04 0.000000000000E+00 9.999000000000E+08",
        "     1.200000000000E+04 1.000000000000E+00 0.000000000000E+00 0.000000000000E+00",
        "     1.300000000000E+04-1.000000000000E+00 0.000000000000E+00 1.000000000000E+00",
        "     1.800000000000E+04 2.000000000000E+00 0.000000000000E+00 0.000000000000E+00",
        "R01 2020 06 25 00 45 00-1.000000000000E-04 0.000000000000E+00 3.420000000000E+05",
        "     1.200000000000E+04 1.000000000000E+00 0.000000000000E+00 0.000000000000E+00",
        "     1.300000000000E+04-1.000000000000E+00 0.000000000000E+00 1.000000000000E+00",
        "     1.800000000000E+04 2.000000000000E+00 0.000000000000E+00 0.000000000000E+00",
        "",
    ]
    .join("\n");

    let gps_parsed = parse_nav_lenient(&gps_nav).unwrap();
    assert_eq!(gps_parsed.records.len(), 2);
    assert_eq!(gps_parsed.records[0].transmission_time_sow(), None);
    assert_eq!(
        gps_parsed.records[0].stated.transmission_time_sow,
        Some(999_900_000.0)
    );
    assert_eq!(
        gps_parsed.records[1].transmission_time_sow(),
        Some(352_800.0)
    );

    let glo_parsed = parse_glonass_lenient(&glo_nav).unwrap();
    assert_eq!(glo_parsed.records.len(), 2);
    assert_eq!(glo_parsed.records[0].known_message_frame_time_s(), None);
    assert_eq!(
        glo_parsed.records[0].message_frame_time_s,
        Some(999_900_000.0)
    );
    assert_eq!(
        glo_parsed.records[1].known_message_frame_time_s(),
        Some(342_000.0)
    );

    json!({
        "gps_nav": gps_nav,
        "glo_nav": glo_nav,
        "gps_stated_ttr_0": h(gps_parsed.records[0].stated.transmission_time_sow.unwrap()),
        "gps_known_ttr_1": h(gps_parsed.records[1].transmission_time_sow().unwrap()),
        "glo_stated_frame_0": h(glo_parsed.records[0].message_frame_time_s.unwrap()),
        "glo_known_frame_1": h(glo_parsed.records[1].known_message_frame_time_s().unwrap()),
    })
}

fn beidou_spp(ctx: &Context) -> Value {
    let delays = BroadcastGroupDelays {
        beidou_tgd1_s: Some(1.25e-8),
        beidou_tgd2_s: Some(-0.75e-8),
        ..Default::default()
    };
    let p1 = 21_500_000.125;
    let p2 = 21_500_004.875;

    let nav_text = std::fs::read_to_string(
        ctx.fixtures
            .join("nav/BRDC00WRD_R_20201770000_01D_GREC.rnx"),
    )
    .unwrap();
    let store_b1i_b3i = BroadcastEphemeris::from_nav(&nav_text).unwrap();
    let mut store_b1i_b2i = BroadcastEphemeris::from_nav(&nav_text).unwrap();
    store_b1i_b2i
        .set_beidou_spp_signals(BeidouSppSignal::B1i, BeidouSppSignal::B2i)
        .unwrap();

    // Find a BeiDou satellite in BRDC00WRD with non-zero TGD1/TGD2 so B1i/B3i and B1i/B2i differ.
    let epoch = RtklibEpoch::from_civil(2020, 6, 25, 0, 0, 0.0).unwrap();
    let mut chosen_sat = None;
    for rec in store_b1i_b3i.records() {
        if rec.satellite_id.system == GnssSystem::BeiDou
            && rec.group_delays.beidou_tgd1_s.unwrap_or(0.0) != 0.0
            && rec.group_delays.beidou_tgd2_s.unwrap_or(0.0) != 0.0
        {
            if let (Some(c1), Some(c2)) = (
                store_b1i_b3i.beidou_ionosphere_free_code_at(rec.satellite_id, epoch, p1, p2),
                store_b1i_b2i.beidou_ionosphere_free_code_at(rec.satellite_id, epoch, p1, p2),
            ) {
                if c1 != c2 {
                    chosen_sat = Some((rec.satellite_id, c1, c2));
                    break;
                }
            }
        }
    }
    let (sat, if_b1i_b3i, if_b1i_b2i) =
        chosen_sat.expect("expected BeiDou satellite with non-zero TGD1 & TGD2");

    json!({
        "frequencies_hz": {
            "b1i": h(BeidouSppSignal::B1i.frequency_hz()),
            "b2i": h(BeidouSppSignal::B2i.frequency_hz()),
            "b3i": h(BeidouSppSignal::B3i.frequency_hz()),
            "b1c": h(BeidouSppSignal::B1c.frequency_hz()),
        },
        "tgd1_s": h(1.25e-8),
        "tgd2_s": h(-0.75e-8),
        "p1_m": h(p1),
        "p2_m": h(p2),
        "code_delay_m": {
            "b1i": h(delays.beidou_code_delay_m(BeidouSppSignal::B1i)),
            "b2i": h(delays.beidou_code_delay_m(BeidouSppSignal::B2i)),
            "b3i": h(delays.beidou_code_delay_m(BeidouSppSignal::B3i)),
            "b1c": h(delays.beidou_code_delay_m(BeidouSppSignal::B1c)),
        },
        "if_delay_m": {
            "b1i_b3i": h(delays.beidou_ionosphere_free_delay_m(BeidouSppSignal::B1i, BeidouSppSignal::B3i).unwrap()),
            "b1i_b2i": h(delays.beidou_ionosphere_free_delay_m(BeidouSppSignal::B1i, BeidouSppSignal::B2i).unwrap()),
            "b2i_b3i": h(delays.beidou_ionosphere_free_delay_m(BeidouSppSignal::B2i, BeidouSppSignal::B3i).unwrap()),
        },
        "if_code_m": {
            "b1i_b3i": h(delays.beidou_ionosphere_free_code_m(BeidouSppSignal::B1i, BeidouSppSignal::B3i, p1, p2).unwrap()),
            "b1i_b2i": h(delays.beidou_ionosphere_free_code_m(BeidouSppSignal::B1i, BeidouSppSignal::B2i, p1, p2).unwrap()),
        },
        "nav_fixture": "nav/BRDC00WRD_R_20201770000_01D_GREC.rnx",
        "satellite_id": sat.to_string(),
        "if_code_at_b1i_b3i_m": h(if_b1i_b3i),
        "if_code_at_b1i_b2i_m": h(if_b1i_b2i),
    })
}

fn spp_placement_and_doppler(ctx: &Context) -> Value {
    let obs_text = std::fs::read_to_string(
        ctx.fixtures
            .join("obs/ESBC00DNK_R_20201770000_01D_30S_MO_trim.rnx"),
    )
    .unwrap();
    let nav_text =
        std::fs::read_to_string(ctx.fixtures.join("nav/ESBC00DNK_R_20201770000_01D_MN.rnx"))
            .unwrap();
    let obs = ObservationFile::parse(&obs_text).unwrap();
    let nav = BroadcastEphemeris::from_nav(&nav_text).unwrap();
    let rinex_opts = RinexSppOptions::default_for(&obs).unwrap();
    let assembled = spp_inputs_from_rinex_obs(&obs, &nav, &rinex_opts).unwrap();
    let mut inputs = assembled[0].inputs.clone();
    // Filter to GPS only for clean deterministic placement and Doppler testing.
    inputs
        .observations
        .retain(|o| o.satellite_id.system == GnssSystem::Gps);
    inputs.corrections.ionosphere = false;
    inputs.corrections.troposphere = false;
    inputs.initial_guess = [0.0; 4];

    let base_sol = solve_with_policy(&nav, &inputs, true, SolvePolicy::default()).unwrap();

    // Shift placement pseudoranges by +150 km so transmit epochs differ measurably.
    let mut placement_map: BTreeMap<GnssSatelliteId, f64> = BTreeMap::new();
    for obs_row in &inputs.observations {
        placement_map.insert(obs_row.satellite_id, obs_row.pseudorange_m + 150_000.0);
    }
    let placement = SppPlacementOptions::new(&placement_map);
    let placed_sol = solve_with_placement_pseudoranges(&nav, &inputs, placement, true).unwrap();
    assert_ne!(base_sol.position.as_array(), placed_sol.position.as_array());

    // Build synthetic Doppler observations from predicted range rates around the solved receiver.
    let rx_pos = base_sol.position.as_array();
    let rx_clock_drift = 2.5e-9;
    let mut doppler_obs = Vec::new();
    let mut doppler_json = Vec::new();
    for obs_row in &inputs.observations {
        let pred = predict(
            &nav,
            obs_row.satellite_id,
            rx_pos,
            inputs.t_rx_j2000_s,
            PredictOptions::default(),
        )
        .unwrap();
        let rr = pred.range_rate_m_s + 299_792_458.0 * rx_clock_drift;
        let doppler_hz = range_rate_to_doppler(rr, F_L1_HZ).unwrap();
        doppler_obs.push(DopplerObservation {
            satellite_id: obs_row.satellite_id,
            doppler_hz,
            carrier_hz: F_L1_HZ,
            sat_clock_drift_s_s: 0.0,
        });
        doppler_json.push(json!([
            obs_row.satellite_id.to_string(),
            h(doppler_hz),
            h(F_L1_HZ),
            h(0.0)
        ]));
    }

    let doppler_rtklib = solve_with_doppler_velocity_with_options(
        &nav,
        &inputs,
        &doppler_obs,
        true,
        DopplerVelocityOptions::default().with_earth_rotation(DopplerEarthRotation::RtklibResdop),
    )
    .unwrap();
    let doppler_exact = solve_with_doppler_velocity_with_options(
        &nav,
        &inputs,
        &doppler_obs,
        true,
        DopplerVelocityOptions::default()
            .with_earth_rotation(DopplerEarthRotation::RangeDerivative),
    )
    .unwrap();
    let v_rtklib = doppler_rtklib.velocity.as_ref().unwrap();
    let v_exact = doppler_exact.velocity.as_ref().unwrap();
    assert_ne!(v_rtklib.velocity_m_s, v_exact.velocity_m_s);

    // SP3 placement solve on the same ESBC GPS observations.
    let sp3_bytes = std::fs::read(
        ctx.fixtures
            .join("sp3/COD0MGXFIN_20201770000_01D_05M_ORB.SP3"),
    )
    .unwrap();
    let sp3 = Sp3::parse(&sp3_bytes).unwrap();
    let sp3_base = solve_with_policy(&sp3, &inputs, true, SolvePolicy::default()).unwrap();
    let sp3_placed = solve_with_placement_pseudoranges(&sp3, &inputs, placement, true).unwrap();
    assert_ne!(sp3_base.position.as_array(), sp3_placed.position.as_array());

    // BeiDou ionosphere-free placement solve comparing beidou_if_bias_corrected: false vs true.
    let bds_nav_text = std::fs::read_to_string(
        ctx.fixtures
            .join("nav/BRDC00WRD_R_20201770000_01D_GREC.rnx"),
    )
    .unwrap();
    let bds_nav = BroadcastEphemeris::from_nav(&bds_nav_text).unwrap();
    let bds_rx = [-2_172_871.0_f64, 4_388_566.0, 4_070_192.0];
    let bds_t_rx = civil::j2000_seconds(2020, 6, 25, 6, 0, 0.0);
    let bds_rtk_epoch = RtklibEpoch::from_civil(2020, 6, 25, 6, 0, 0.0).unwrap();
    let mut bds_obs = Vec::new();
    let mut bds_placement_map: BTreeMap<GnssSatelliteId, f64> = BTreeMap::new();
    let rx_norm = (bds_rx[0] * bds_rx[0] + bds_rx[1] * bds_rx[1] + bds_rx[2] * bds_rx[2]).sqrt();
    let rx_unit = [
        bds_rx[0] / rx_norm,
        bds_rx[1] / rx_norm,
        bds_rx[2] / rx_norm,
    ];
    for prn in 1..=63u8 {
        let Ok(sat) = GnssSatelliteId::new(GnssSystem::BeiDou, prn) else {
            continue;
        };
        let Ok(pred) = predict(&bds_nav, sat, bds_rx, bds_t_rx, PredictOptions::default()) else {
            continue;
        };
        let Some(sat_clk) = pred.sat_clock_s else {
            continue;
        };
        let sin_el = pred.los_unit[0] * rx_unit[0]
            + pred.los_unit[1] * rx_unit[1]
            + pred.los_unit[2] * rx_unit[2];
        if sin_el < 0.25 {
            continue;
        }
        let p_geom = pred.geometric_range_m - 299_792_458.0 * sat_clk;
        let p1 = p_geom + 2.5;
        let p2 = p_geom + 3.0;
        let Some(p_if_corr) = bds_nav.beidou_ionosphere_free_code_at(sat, bds_rtk_epoch, p1, p2)
        else {
            continue;
        };
        bds_obs.push(Observation {
            satellite_id: sat,
            pseudorange_m: p_if_corr,
        });
        bds_placement_map.insert(sat, p1);
    }
    assert!(
        bds_obs.len() >= 5,
        "expected >= 5 visible BeiDou satellites, found {}",
        bds_obs.len()
    );
    let bds_inputs = SolveInputs {
        observations: bds_obs.clone(),
        t_rx_j2000_s: bds_t_rx,
        t_rx_second_of_day_s: civil::second_of_day(6, 0, 0.0),
        day_of_year: civil::day_of_year(2020, 6, 25, 6, 0, 0.0),
        initial_guess: [bds_rx[0], bds_rx[1], bds_rx[2], 0.0],
        corrections: Corrections {
            ionosphere: false,
            troposphere: false,
        },
        klobuchar: KlobucharCoeffs {
            alpha: [0.0; 4],
            beta: [0.0; 4],
        },
        beidou_klobuchar: None,
        galileo_nequick: None,
        sbas_iono: None,
        glonass_channels: BTreeMap::new(),
        met: SurfaceMet {
            pressure_hpa: 1013.25,
            temperature_k: 288.15,
            relative_humidity: 0.5,
        },
        robust: None,
        pseudorange_code: PseudorangeCode::IonosphereFree,
        qzss_clock: QzssClock::Gps,
        troposphere_model: TroposphereModel::Rtklib,
    };
    let bds_pl_false = SppPlacementOptions::new(&bds_placement_map);
    let mut bds_pl_true = SppPlacementOptions::new(&bds_placement_map);
    bds_pl_true.beidou_if_bias_corrected = true;
    let bds_sol_false =
        solve_with_placement_pseudoranges(&bds_nav, &bds_inputs, bds_pl_false, true).unwrap();
    let bds_sol_true =
        solve_with_placement_pseudoranges(&bds_nav, &bds_inputs, bds_pl_true, true).unwrap();
    assert_ne!(
        bds_sol_false.position.as_array(),
        bds_sol_true.position.as_array()
    );

    json!({
        "nav_fixture": "nav/ESBC00DNK_R_20201770000_01D_MN.rnx",
        "sp3_fixture": "sp3/COD0MGXFIN_20201770000_01D_05M_ORB.SP3",
        "epoch": [2020, 6, 25, 0, 0, 0],
        "observations": inputs.observations.iter().map(|o| json!([o.satellite_id.to_string(), h(o.pseudorange_m)])).collect::<Vec<_>>(),
        "placement_pseudoranges": placement_map.iter().map(|(s, pr)| json!([s.to_string(), h(*pr)])).collect::<Vec<_>>(),
        "base_position_m": hv(&base_sol.position.as_array()),
        "placed_position_m": hv(&placed_sol.position.as_array()),
        "placed_clock_s": h(placed_sol.rx_clock_s),
        "sp3_base_position_m": hv(&sp3_base.position.as_array()),
        "sp3_placed_position_m": hv(&sp3_placed.position.as_array()),
        "sp3_placed_clock_s": h(sp3_placed.rx_clock_s),
        "beidou_if_placement": {
            "nav_fixture": "nav/BRDC00WRD_R_20201770000_01D_GREC.rnx",
            "epoch": [2020, 6, 25, 6, 0, 0],
            "initial_guess": hv(&[bds_rx[0], bds_rx[1], bds_rx[2], 0.0]),
            "observations": bds_obs.iter().map(|o| json!([o.satellite_id.to_string(), h(o.pseudorange_m)])).collect::<Vec<_>>(),
            "placement_pseudoranges": bds_placement_map.iter().map(|(s, pr)| json!([s.to_string(), h(*pr)])).collect::<Vec<_>>(),
            "bias_corrected_false_position_m": hv(&bds_sol_false.position.as_array()),
            "bias_corrected_false_clock_s": h(bds_sol_false.rx_clock_s),
            "bias_corrected_true_position_m": hv(&bds_sol_true.position.as_array()),
            "bias_corrected_true_clock_s": h(bds_sol_true.rx_clock_s),
        },
        "doppler_observations": doppler_json,
        "doppler_rtklib_velocity_m_s": hv(&v_rtklib.velocity_m_s),
        "doppler_rtklib_clock_drift_s_s": h(v_rtklib.clock_drift_s_s),
        "doppler_range_deriv_velocity_m_s": hv(&v_exact.velocity_m_s),
        "doppler_range_deriv_clock_drift_s_s": h(v_exact.clock_drift_s_s),
    })
}

fn sbas_iono(ctx: &Context) -> Value {
    let t0 = 646_315_200.0;
    let t_eval = t0 + 60.0;
    let give_5 = give_variance_m2_for_givei(5).unwrap();
    let give_7 = give_variance_m2_for_givei(7).unwrap();
    let udre_3 = udre_variance_m2_for_udrei(3).unwrap();

    // 4-corner cell covering 50..55 N, 5..10 E with non-zero t0_j2000_s.
    let igps = vec![
        SbasIgp {
            lat_deg: 50.0,
            lon_deg: 5.0,
            vertical_delay_m: 1.5,
            give_variance_m2: Some(give_5),
            t0_j2000_s: t0,
        },
        SbasIgp {
            lat_deg: 50.0,
            lon_deg: 10.0,
            vertical_delay_m: 1.75,
            give_variance_m2: Some(give_5),
            t0_j2000_s: t0,
        },
        SbasIgp {
            lat_deg: 55.0,
            lon_deg: 5.0,
            vertical_delay_m: 2.0,
            give_variance_m2: Some(give_7),
            t0_j2000_s: t0,
        },
        SbasIgp {
            lat_deg: 55.0,
            lon_deg: 10.0,
            vertical_delay_m: 2.25,
            give_variance_m2: Some(give_7),
            t0_j2000_s: t0,
        },
    ];
    let grid_rtklib = SbasIonoGrid::new(igps.clone(), 2);
    let grid_do229 = grid_rtklib
        .clone()
        .with_variance_model(SbasIonoVarianceModel::Do229);

    let receiver = Wgs84Geodetic::new(52.5_f64.to_radians(), 7.5_f64.to_radians(), 100.0).unwrap();
    let el_deg = 70.0_f64;
    let az_deg = 45.0_f64;
    let slant_delay = grid_rtklib
        .slant_delay_m(receiver, el_deg.to_radians(), az_deg.to_radians(), F_L1_HZ)
        .unwrap();
    let var_rtklib = grid_rtklib
        .slant_variance_m2(
            receiver,
            el_deg.to_radians(),
            az_deg.to_radians(),
            F_L1_HZ,
            t_eval,
        )
        .unwrap();
    let var_do229 = grid_do229
        .slant_variance_m2(
            receiver,
            el_deg.to_radians(),
            az_deg.to_radians(),
            F_L1_HZ,
            t_eval,
        )
        .unwrap();
    let var_do229_direct = grid_rtklib
        .slant_variance_do229_m2(receiver, el_deg.to_radians(), az_deg.to_radians(), F_L1_HZ)
        .unwrap();
    assert_eq!(var_do229.to_bits(), var_do229_direct.to_bits());
    assert_ne!(var_rtklib.to_bits(), var_do229.to_bits());

    // Wide grid covering ESBC (~55.5N, 8.5E) pierce points for SBAS SPP weighting comparison.
    let mut wide_igps = Vec::new();
    for lat in (35..=75).step_by(5) {
        let lon_step = if lat <= 55 { 5 } else { 10 };
        for lon in (-30..=50).step_by(lon_step) {
            wide_igps.push(SbasIgp {
                lat_deg: lat as f64,
                lon_deg: lon as f64,
                vertical_delay_m: 1.5,
                give_variance_m2: Some(give_5),
                t0_j2000_s: t0 - 60.0,
            });
        }
    }
    let wide_grid = SbasIonoGrid::new(wide_igps.clone(), 1);

    let obs_text = std::fs::read_to_string(
        ctx.fixtures
            .join("obs/ESBC00DNK_R_20201770000_01D_30S_MO_trim.rnx"),
    )
    .unwrap();
    let nav_text =
        std::fs::read_to_string(ctx.fixtures.join("nav/ESBC00DNK_R_20201770000_01D_MN.rnx"))
            .unwrap();
    let obs = ObservationFile::parse(&obs_text).unwrap();
    let nav = BroadcastEphemeris::from_nav(&nav_text).unwrap();
    let rinex_opts = RinexSppOptions::default_for(&obs).unwrap();
    let mut inputs = spp_inputs_from_rinex_obs(&obs, &nav, &rinex_opts).unwrap()[0]
        .inputs
        .clone();
    inputs
        .observations
        .retain(|o| o.satellite_id.system == GnssSystem::Gps);
    inputs.corrections.ionosphere = true;
    inputs.corrections.troposphere = false;
    inputs.initial_guess = [0.0; 4];

    let store = SbasCorrectionStore::new();
    let source = SbasCorrectedEphemeris::new(&nav, &store, sbas_prn_to_sat(120).unwrap())
        .with_mode(SbasSolveMode::MixedAugmentation);

    let mut inputs_rtklib = inputs.clone();
    inputs_rtklib.sbas_iono = Some(wide_grid.clone());
    let sol_rtklib =
        solve_with_policy(&source, &inputs_rtklib, true, SolvePolicy::default()).unwrap();

    let mut inputs_do229 = inputs.clone();
    inputs_do229.sbas_iono = Some(
        wide_grid
            .clone()
            .with_variance_model(SbasIonoVarianceModel::Do229),
    );
    let sol_do229 =
        solve_with_policy(&source, &inputs_do229, true, SolvePolicy::default()).unwrap();

    assert_ne!(
        sol_rtklib.pseudorange_variances_m2,
        sol_do229.pseudorange_variances_m2
    );

    // Exact-epoch SBAS SPP with :sbas_iono_grid and both variance models.
    let exact_epoch = ExactEpoch::from_civil(2020, 6, 25, 0, 0, 0.0).unwrap();
    let sol_exact_rtklib = solve_with_exact_epoch_and_policy(
        &source,
        &ExactSolveInputs {
            inputs: inputs_rtklib.clone(),
            receive_epoch: exact_epoch,
        },
        true,
        SolvePolicy::default(),
    )
    .unwrap();
    let sol_exact_do229 = solve_with_exact_epoch_and_policy(
        &source,
        &ExactSolveInputs {
            inputs: inputs_do229.clone(),
            receive_epoch: exact_epoch,
        },
        true,
        SolvePolicy::default(),
    )
    .unwrap();

    // RejectionReason::SbasIonoUncovered under DO-229 when a subset of IGPs lack GIVE variance.
    let mut partial_give_igps = wide_igps.clone();
    for igp in &mut partial_give_igps {
        if igp.lat_deg >= 60.0 && igp.lon_deg >= 10.0 {
            igp.give_variance_m2 = None;
        }
    }
    let partial_grid_do229 = SbasIonoGrid::new(partial_give_igps.clone(), 1)
        .with_variance_model(SbasIonoVarianceModel::Do229);
    let mut inputs_uncovered = inputs.clone();
    inputs_uncovered.sbas_iono = Some(partial_grid_do229);
    let sol_uncovered =
        solve_with_policy(&source, &inputs_uncovered, true, SolvePolicy::default()).unwrap();
    assert!(
        sol_uncovered
            .rejected_sats
            .iter()
            .any(|r| r.reason == RejectionReason::SbasIonoUncovered),
        "expected at least one SbasIonoUncovered rejection, got {:?}",
        sol_uncovered.rejected_sats
    );

    // SbasIonoGrid::from_store via encoded MT18 (IgpMask) + MT26 (IonoDelays) Body226 frames.
    let geo120 = sbas_prn_to_sat(120).unwrap();
    let mut igp_mask_bits = [false; 201];
    // Band 0 positions 13=(0,-180), 14=(5,-180), 39=(0,-175), 40=(5,-175).
    for pos in [13usize, 14, 39, 40] {
        igp_mask_bits[pos] = true;
    }
    let mt18 = SbasMessage::IgpMask(SbasIgpMask {
        preamble: 0x53,
        band_number: 0,
        iodi: 2,
        mask: igp_mask_bits,
        reserved: SpareBits(vec![(0, 4), (0, 1)]),
    });
    let mut delay_entries: [SbasIgpDelay; 15] = core::array::from_fn(|_| SbasIgpDelay::default());
    delay_entries[0] = SbasIgpDelay {
        vertical_delay: 12,
        givei: 5,
    };
    delay_entries[1] = SbasIgpDelay {
        vertical_delay: 14,
        givei: 5,
    };
    delay_entries[2] = SbasIgpDelay {
        vertical_delay: 16,
        givei: 7,
    };
    delay_entries[3] = SbasIgpDelay {
        vertical_delay: 18,
        givei: 7,
    };
    let mt26 = SbasMessage::IonoDelays(SbasIonoDelays {
        preamble: 0x53,
        band_number: 0,
        block_id: 0,
        iodi: 2,
        entries: delay_entries,
        reserved: SpareBits(vec![(0, 7)]),
    });
    let mt18_bytes = SbasBlock {
        form: SbasWireForm::Body226,
        message: mt18.clone(),
        pad_bits: 0,
    }
    .encode()
    .unwrap();
    let mt26_bytes = SbasBlock {
        form: SbasWireForm::Body226,
        message: mt26.clone(),
        pad_bits: 0,
    }
    .encode()
    .unwrap();
    let mut iono_store = SbasCorrectionStore::new();
    let ep_mt18 = GnssWeekTow::new(TimeScale::Gpst, 2111, 345_600.0).unwrap();
    let ep_mt26 = GnssWeekTow::new(TimeScale::Gpst, 2111, 345_606.0).unwrap();
    iono_store.ingest(&mt18, geo120, ep_mt18).unwrap();
    iono_store.ingest(&mt26, geo120, ep_mt26).unwrap();
    let store_grid = iono_store.iono_grid(geo120).unwrap().clone();
    let store_rx =
        Wgs84Geodetic::new(2.5_f64.to_radians(), (-177.5_f64).to_radians(), 100.0).unwrap();
    let store_t_eval = store_grid.igps()[0].t0_j2000_s + 60.0;
    let store_slant_delay = store_grid
        .slant_delay_m(
            store_rx,
            75.0_f64.to_radians(),
            45.0_f64.to_radians(),
            F_L1_HZ,
        )
        .unwrap();
    let store_var_rtklib = store_grid
        .slant_variance_m2(
            store_rx,
            75.0_f64.to_radians(),
            45.0_f64.to_radians(),
            F_L1_HZ,
            store_t_eval,
        )
        .unwrap();
    let store_var_do229 = store_grid
        .slant_variance_do229_m2(
            store_rx,
            75.0_f64.to_radians(),
            45.0_f64.to_radians(),
            F_L1_HZ,
        )
        .unwrap();

    json!({
        "give_variance_5": h(give_5),
        "udre_variance_3": h(udre_3),
        "t0_j2000_s": h(t0),
        "t_eval_j2000_s": h(t_eval),
        "receiver_deg": hv(&[52.5, 7.5, 100.0]),
        "elevation_deg": h(el_deg),
        "azimuth_deg": h(az_deg),
        "frequency_hz": h(F_L1_HZ),
        "igps": igps.iter().map(|p| json!({
            "latitude_deg": h(p.lat_deg),
            "longitude_deg": h(p.lon_deg),
            "vertical_delay_m": h(p.vertical_delay_m),
            "give_variance_m2": p.give_variance_m2.map(h),
            "t0_j2000_s": h(p.t0_j2000_s),
        })).collect::<Vec<_>>(),
        "slant_delay_m": h(slant_delay),
        "slant_variance_rtklib_m2": h(var_rtklib),
        "slant_variance_do229_m2": h(var_do229),
        "spp_observations": inputs.observations.iter().map(|o| json!([o.satellite_id.to_string(), h(o.pseudorange_m)])).collect::<Vec<_>>(),
        "spp_rtklib_position_m": hv(&sol_rtklib.position.as_array()),
        "spp_rtklib_variances_m2": hv(&sol_rtklib.pseudorange_variances_m2),
        "spp_do229_position_m": hv(&sol_do229.position.as_array()),
        "spp_do229_variances_m2": hv(&sol_do229.pseudorange_variances_m2),
        "spp_exact_rtklib_position_m": hv(&sol_exact_rtklib.position.as_array()),
        "spp_exact_rtklib_variances_m2": hv(&sol_exact_rtklib.pseudorange_variances_m2),
        "spp_exact_do229_position_m": hv(&sol_exact_do229.position.as_array()),
        "spp_exact_do229_variances_m2": hv(&sol_exact_do229.pseudorange_variances_m2),
        "uncovered_do229": {
            "used_sats": sol_uncovered.used_sats.iter().map(|s| s.to_string()).collect::<Vec<_>>(),
            "rejected_sats": sol_uncovered.rejected_sats.iter().map(|r| json!([r.satellite_id.to_string(), format!("{:?}", r.reason)])).collect::<Vec<_>>(),
            "position_m": hv(&sol_uncovered.position.as_array()),
        },
        "from_store": {
            "mt18_hex": bytes_to_hex(&mt18_bytes),
            "mt26_hex": bytes_to_hex(&mt26_bytes),
            "week": 2111,
            "mt18_tow_s": h(345_600.0),
            "mt26_tow_s": h(345_606.0),
            "iodi": store_grid.iodi,
            "igps": store_grid.igps().iter().map(|p| json!({
                "latitude_deg": h(p.lat_deg),
                "longitude_deg": h(p.lon_deg),
                "vertical_delay_m": h(p.vertical_delay_m),
                "give_variance_m2": p.give_variance_m2.map(h),
                "t0_j2000_s": h(p.t0_j2000_s),
            })).collect::<Vec<_>>(),
            "receiver_deg": hv(&[2.5, -177.5, 100.0]),
            "elevation_deg": h(75.0),
            "azimuth_deg": h(45.0),
            "t_eval_j2000_s": h(store_t_eval),
            "slant_delay_m": h(store_slant_delay),
            "slant_variance_rtklib_m2": h(store_var_rtklib),
            "slant_variance_do229_m2": h(store_var_do229),
        },
    })
}

fn ils_options() -> Value {
    let float_cycles = vec![1.2, -2.7, 3.4, -0.6];
    let covariance = vec![
        vec![4.0, 3.5, 2.8, 1.9],
        vec![3.5, 3.6, 2.7, 1.8],
        vec![2.8, 2.7, 2.5, 1.6],
        vec![1.9, 1.8, 1.6, 1.4],
    ];
    let ok = lambda_ils_search_with_options(
        &float_cycles,
        &covariance,
        3.0,
        LambdaSearchOptions::default(),
    )
    .unwrap();
    let mut tight = LambdaSearchOptions::default();
    tight.iteration_limit = 1;
    let err = lambda_ils_search_with_options(&float_cycles, &covariance, 3.0, tight).unwrap_err();
    assert!(matches!(
        err,
        LambdaSearchError::IterationLimitExceeded { limit: 1 }
    ));

    json!({
        "max_iterations": MAX_LAMBDA_SEARCH_ITERATIONS,
        "float_cycles": hv(&float_cycles),
        "covariance": covariance.iter().map(|r| hv(r)).collect::<Vec<_>>(),
        "fixed": ok.fixed,
        "fixed_status": ok.fixed_status,
        "ratio": h(ok.ratio),
        "best_score": h(ok.best_score),
        "second_best_score": ok.second_best_score.map(h),
        "candidates_evaluated": ok.candidates_evaluated,
    })
}

fn relpos_hydrostatic_troposphere() -> Value {
    let base = [6_378_137.0, 0.0, 0.0];
    let rover = [6_378_637.4, -0.1, 0.25];
    let positions = [
        [26_560_000.0, 0.0, 0.0],
        [20_200_000.0, 17_000_000.0, 0.0],
        [20_200_000.0, -17_000_000.0, 0.0],
        [20_200_000.0, 0.0, 17_000_000.0],
        [20_200_000.0, 0.0, -17_000_000.0],
        [16_000_000.0, 15_000_000.0, 15_000_000.0],
    ];
    let dist = |a: [f64; 3], b: [f64; 3]| -> f64 {
        let dx = a[0] - b[0];
        let dy = a[1] - b[1];
        let dz = a[2] - b[2];
        (dx * dx + dy * dy + dz * dz).sqrt()
    };
    let wavelength_m = 299_792_458.0 / F_L1_HZ;
    let run = |hydrostatic_troposphere: bool| {
        let mut options = RelposOptions::default();
        assert!(options.hydrostatic_troposphere);
        options.dynamics = false;
        options.mode = RelposMode::Static;
        options.systems = vec![GnssSystem::Gps];
        options.frequencies = 1;
        options.ambiguity_mode = RelposAmbiguityMode::Off;
        options.base_ecef_m = base;
        options.hydrostatic_troposphere = hydrostatic_troposphere;

        let mut filter = RtklibRelpos::new(options).unwrap();
        for seconds in [10, 40] {
            let time = RtklibEpoch::new(seconds, 0.25).unwrap();
            let mut fix = RelposRoverFix::new(true, time, rover);
            fix.azimuth_elevation_rad = vec![[1.0, 0.9]; positions.len()];
            let mut observations = Vec::new();
            for (receiver, rx) in [(RelposReceiver::Rover, rover), (RelposReceiver::Base, base)] {
                for (i, position) in positions.iter().enumerate() {
                    let rho = dist(rx, *position);
                    let mut row =
                        RelposObservation::new(GnssSystem::Gps, (i + 1) as u16, receiver, time);
                    row.codes[0] = 1;
                    row.frequency_hz[0] = F_L1_HZ;
                    row.carrier_phase_cycles[0] = rho / wavelength_m;
                    row.pseudorange_m[0] = rho;
                    row.satellite_position_m = *position;
                    row.satellite_health = 0;
                    observations.push(row);
                }
            }
            let solved = filter.update(&RelposEpoch::new(observations, fix)).unwrap();
            assert!(solved);
        }
        filter.position_ecef_m()
    };

    let pos_on = run(true);
    let pos_off = run(false);
    assert_ne!(pos_on, pos_off);

    json!({
        "base_ecef_m": hv(&base),
        "rover_ecef_m": hv(&rover),
        "positions": positions.iter().map(|v| hv(v)).collect::<Vec<_>>(),
        "position_hydrostatic_on_m": hv(&pos_on),
        "position_hydrostatic_off_m": hv(&pos_off),
    })
}

fn iono_batch_height(ctx: &Context) -> Value {
    let bytes = std::fs::read(ctx.fixtures.join("synthetic_2map_7x7.20i")).unwrap();
    let ionex = Ionex::parse(&bytes).unwrap();
    let lat_deg = 40.0_f64;
    let lon_deg = -105.0_f64;
    let azimuth_deg = 45.0_f64;
    let elevation_deg = 6.5_f64;
    let epoch_j2000_s = civil::j2000_seconds(2020, 6, 24, 1, 0, 0.0) as i64;
    let epoch = Instant::from_nanos(TimeScale::Utc, i128::from(epoch_j2000_s) * 1_000_000_000);
    let policy = IonexSlantPolicy::default();

    let rx_0 = Wgs84Geodetic::new(lat_deg.to_radians(), lon_deg.to_radians(), 0.0).unwrap();
    let rx_424 = Wgs84Geodetic::new(lat_deg.to_radians(), lon_deg.to_radians(), 424.0).unwrap();

    let req_0 = IonexSlantRequest::new(
        rx_0,
        elevation_deg.to_radians(),
        azimuth_deg.to_radians(),
        epoch,
        F_L1_HZ,
    );
    let req_424 = IonexSlantRequest::new(
        rx_424,
        elevation_deg.to_radians(),
        azimuth_deg.to_radians(),
        epoch,
        F_L1_HZ,
    );
    let batch = ionex_slant_delay_results(&ionex, &[req_0, req_424], policy);
    let delay_0 = batch[0].as_ref().unwrap().delay_m;
    let delay_424 = batch[1].as_ref().unwrap().delay_m;
    let scalar_424 = ionex_slant_delay_with_policy(
        &ionex,
        rx_424,
        elevation_deg.to_radians(),
        azimuth_deg.to_radians(),
        epoch,
        F_L1_HZ,
        policy,
    )
    .unwrap()
    .delay_m;
    assert_eq!(delay_424.to_bits(), scalar_424.to_bits());
    assert_ne!(delay_0.to_bits(), delay_424.to_bits());

    json!({
        "fixture": "synthetic_2map_7x7.20i",
        "lat_deg": h(lat_deg),
        "lon_deg": h(lon_deg),
        "azimuth_deg": h(azimuth_deg),
        "elevation_deg": h(elevation_deg),
        "epoch": [2020, 6, 24, 1, 0, 0],
        "frequency_hz": h(F_L1_HZ),
        "height_zero_m": h(0.0),
        "height_elevated_m": h(424.0),
        "delay_height_0_m": h(delay_0),
        "delay_height_424_m": h(delay_424),
    })
}

//! Core-reference goldens for 4.7 BeiDou-3 CNAV (CNV1/CNV2/CNV3) and
//! NavIC L1 (L1NV) records, message preference, issue matching, and code-specific
//! broadcast group delays in positioning.

use serde_json::{json, Value};
use sidereon_core::astro::time::{civil, RtklibEpoch};
use sidereon_core::combinations::ionosphere_free;
use sidereon_core::ephemeris::{BroadcastEphemeris, EphemerisSource};
use sidereon_core::observables::{predict, PredictOptions};
use sidereon_core::positioning::{
    solve_broadcast, solve_rtklib, Corrections, Observation, PseudorangeCode, RtklibSppOptions,
    SolveInputs,
};
use sidereon_core::rinex::nav::{
    encode_nav_file, parse_nav_file, BeidouSppSignal, BroadcastGroupDelays, ModernBroadcastRecord,
    ModernNavMessage, ModernNavParameters, NavEntry, NavFile, NavHeader, NavMessagePreference,
    NavVersion,
};
use sidereon_core::GnssSatelliteId;

use super::{goldens_dir, h, hv, source, write, Context};

fn signal_label(sig: BeidouSppSignal) -> &'static str {
    match sig {
        BeidouSppSignal::B1i => "b1i",
        BeidouSppSignal::B2i => "b2i",
        BeidouSppSignal::B3i => "b3i",
        BeidouSppSignal::B1c => "b1c",
        BeidouSppSignal::B1cData => "b1c_data",
        BeidouSppSignal::B1cPilot => "b1c_pilot",
        BeidouSppSignal::B2aData => "b2a_data",
        BeidouSppSignal::B2aPilot => "b2a_pilot",
        BeidouSppSignal::B2bI => "b2b_i",
        _ => "b1i",
    }
}

fn message_label(msg: ModernNavMessage) -> &'static str {
    match msg {
        ModernNavMessage::BeidouCnav1 => "beidou_cnav1",
        ModernNavMessage::BeidouCnav2 => "beidou_cnav2",
        ModernNavMessage::BeidouCnav3 => "beidou_cnav3",
        ModernNavMessage::NavicL1 => "navic_l1",
        _ => "beidou_cnav1",
    }
}

fn eval_json(record: &ModernBroadcastRecord, offset: f64) -> Value {
    let (state, vel) = record.evaluate(offset, offset).expect("evaluate modern");
    let pos = state.orbit.position().expect("position").as_array();
    json!({
        "offset_s": h(offset),
        "position_m": hv(&pos),
        "velocity_m_s": hv(&vel),
        "clock_poly_s": h(state.clock.dt_clock_poly_s),
        "clock_rel_s": h(state.clock.dt_rel_s),
        "clock_total_s": h(state.clock.dt_clock_total_s),
    })
}

fn record_summary_json(record: &ModernBroadcastRecord) -> Value {
    let evals: Vec<Value> = [-600.0, 0.0, 600.0]
        .into_iter()
        .map(|off| eval_json(record, off))
        .collect();
    let params = match record.parameters {
        ModernNavParameters::Beidou(f) => json!({
            "kind": "beidou",
            "satellite_type": f.satellite_type.map(|t| format!("{t:?}").to_lowercase()),
            "top_sow": f.top_sow.map(h),
            "sisai": f.sisai,
            "sismai": f.sismai,
            "integrity": f.integrity,
            "isc_b1cd_s": f.isc_b1cd_s.map(h),
            "isc_b2ad_s": f.isc_b2ad_s.map(h),
            "tgd_b1cp_s": f.tgd_b1cp_s.map(h),
            "tgd_b2ap_s": f.tgd_b2ap_s.map(h),
            "tgd_b2bi_s": f.tgd_b2bi_s.map(h),
            "iode": f.iode,
            "iodc": f.iodc,
        }),
        ModernNavParameters::Navic(f) => json!({
            "kind": "navic",
            "iodec": f.iodec,
            "urai": f.urai,
            "rsf": f.rsf,
            "tgd_l1p_l5_s": f.tgd_l1p_l5_s.map(h),
            "tgd_s_l5_s": f.tgd_s_l5_s.map(h),
            "isc_s_l1p_s": f.isc_s_l1p_s.map(h),
            "isc_l1d_l1p_s": f.isc_l1d_l1p_s.map(h),
            "isc_l1p_s_s": f.isc_l1p_s_s.map(h),
            "isc_l1d_s_s": f.isc_l1d_s_s.map(h),
        }),
        _ => Value::Null,
    };

    json!({
        "satellite_id": record.satellite_id.to_string(),
        "message": message_label(record.message),
        "issue": record.issue(),
        "validity_limit_s": record.validity_limit_s().map(h),
        "usable": record.is_usable(),
        "delta_a_m": record.delta_a_m().map(h),
        "transmission_time_sow": record.transmission_time_sow().map(h),
        "adot_m_s": record.adot_m_s.map(h),
        "delta_n_dot_rad_s2": record.delta_n_dot_rad_s2.map(h),
        "health": record.health,
        "parameters": params,
        "evaluations": evals,
    })
}

pub(crate) fn write_goldens(ctx: &Context) {
    let dir = ctx.fixtures.join("rinex_nav_modern");
    let beidou_text = std::fs::read_to_string(dir.join("beidou.rnx")).expect("read beidou.rnx");
    let navic_text = std::fs::read_to_string(dir.join("navic.rnx")).expect("read navic.rnx");
    let station_text = std::fs::read_to_string(dir.join("station.rnx")).expect("read station.rnx");
    let station_tsv = std::fs::read_to_string(dir.join("station.tsv")).expect("read station.tsv");

    // 1. All 9 BeiDou SPP signal frequencies and legacy try_beidou_code_delay_m
    let all_signals = [
        BeidouSppSignal::B1i,
        BeidouSppSignal::B2i,
        BeidouSppSignal::B3i,
        BeidouSppSignal::B1c,
        BeidouSppSignal::B1cData,
        BeidouSppSignal::B1cPilot,
        BeidouSppSignal::B2aData,
        BeidouSppSignal::B2aPilot,
        BeidouSppSignal::B2bI,
    ];
    let signal_freqs: Vec<Value> = all_signals
        .iter()
        .map(|&s| json!({"signal": signal_label(s), "frequency_hz": h(s.frequency_hz())}))
        .collect();

    let legacy_delays = BroadcastGroupDelays {
        beidou_tgd1_s: Some(1.25e-8),
        beidou_tgd2_s: Some(-7.5e-9),
        ..Default::default()
    };
    let legacy_try = json!({
        "b1i_m": h(legacy_delays.try_beidou_code_delay_m(BeidouSppSignal::B1i).unwrap()),
        "b2i_m": h(legacy_delays.try_beidou_code_delay_m(BeidouSppSignal::B2i).unwrap()),
        "b3i_m": h(legacy_delays.try_beidou_code_delay_m(BeidouSppSignal::B3i).unwrap()),
    });

    // 2. Parse beidou.rnx and navic.rnx modern records
    let bds_file = parse_nav_file(&beidou_text).expect("parse beidou.rnx");
    let bds_records: Vec<_> = bds_file
        .modern_ephemerides()
        .collect::<Result<_, _>>()
        .expect("beidou modern records");
    let navic_file = parse_nav_file(&navic_text).expect("parse navic.rnx");
    let navic_records: Vec<_> = navic_file
        .modern_ephemerides()
        .collect::<Result<_, _>>()
        .expect("navic modern records");

    let c19_cnv1 = bds_records
        .iter()
        .find(|r| r.satellite_id.to_string() == "C19" && r.message == ModernNavMessage::BeidouCnav1)
        .unwrap();
    let c19_cnv2 = bds_records
        .iter()
        .find(|r| r.satellite_id.to_string() == "C19" && r.message == ModernNavMessage::BeidouCnav2)
        .unwrap();
    let c19_cnv3 = bds_records
        .iter()
        .find(|r| r.satellite_id.to_string() == "C19" && r.message == ModernNavMessage::BeidouCnav3)
        .unwrap();
    let navic_rec = &navic_records[0];

    // RSF=0 NavIC L1 variant for full coverage of both RSF modes
    let mut navic_rsf0 = navic_rec.clone();
    if let ModernNavParameters::Navic(ref mut f) = navic_rsf0.parameters {
        f.rsf = Some(0);
        f.tgd_s_l5_s = None;
        f.isc_l1p_s_s = None;
        f.isc_l1d_s_s = None;
        f.tgd_l1p_l5_s = Some(-2.5e-9);
        f.isc_s_l1p_s = Some(1.25e-9);
        f.isc_l1d_l1p_s = Some(0.75e-9);
    }

    let code_delays = json!({
        "cnv1_b1c_data_s": h(c19_cnv1.beidou_code_delay_s(BeidouSppSignal::B1cData).unwrap()),
        "cnv1_b1c_pilot_s": h(c19_cnv1.beidou_code_delay_s(BeidouSppSignal::B1cPilot).unwrap()),
        "cnv1_b2a_pilot_s": h(c19_cnv1.beidou_code_delay_s(BeidouSppSignal::B2aPilot).unwrap()),
        "cnv1_b3i_s": h(c19_cnv1.beidou_code_delay_s(BeidouSppSignal::B3i).unwrap()),
        "cnv1_if_b1c_data_b3i_s": h(c19_cnv1.beidou_ionosphere_free_delay_s(BeidouSppSignal::B1cData, BeidouSppSignal::B3i).unwrap()),
        "cnv1_if_b1c_pilot_b2a_pilot_s": h(c19_cnv1.beidou_ionosphere_free_delay_s(BeidouSppSignal::B1cPilot, BeidouSppSignal::B2aPilot).unwrap()),
        "cnv2_b2a_data_s": h(c19_cnv2.beidou_code_delay_s(BeidouSppSignal::B2aData).unwrap()),
        "cnv2_b2a_pilot_s": h(c19_cnv2.beidou_code_delay_s(BeidouSppSignal::B2aPilot).unwrap()),
        "cnv2_if_b2a_data_b3i_s": h(c19_cnv2.beidou_ionosphere_free_delay_s(BeidouSppSignal::B2aData, BeidouSppSignal::B3i).unwrap()),
        "cnv3_b2b_i_s": h(c19_cnv3.beidou_code_delay_s(BeidouSppSignal::B2bI).unwrap()),
        "cnv3_if_b2b_i_b3i_s": h(c19_cnv3.beidou_ionosphere_free_delay_s(BeidouSppSignal::B2bI, BeidouSppSignal::B3i).unwrap()),
        "navic_rsf1_l1_pilot_s": h(navic_rec.navic_l1_code_delay_s(false).unwrap()),
        "navic_rsf1_l1_data_s": h(navic_rec.navic_l1_code_delay_s(true).unwrap()),
        "navic_rsf1_l5_s": h(navic_rec.navic_l5_code_delay_s().unwrap()),
        "navic_rsf0_l1_pilot_s": h(navic_rsf0.navic_l1_code_delay_s(false).unwrap()),
        "navic_rsf0_l1_data_s": h(navic_rsf0.navic_l1_code_delay_s(true).unwrap()),
        "navic_rsf0_l5_s": h(navic_rsf0.navic_l5_code_delay_s().unwrap()),
    });

    // Encoded RINEX 4.02 modern file
    let mut header = NavHeader::new(NavVersion::new(4, 2));
    header.program = Some(sidereon_core::rinex::observations::PgmRunByDate {
        program: "sidereon".to_string(),
        run_by: String::new(),
        date: String::new(),
    });
    let mut out_file = NavFile::new(header);
    out_file
        .entries
        .push(NavEntry::from_modern_ephemeris(c19_cnv1).unwrap());
    out_file
        .entries
        .push(NavEntry::from_modern_ephemeris(navic_rec).unwrap());
    let encoded_modern_file = encode_nav_file(&out_file).unwrap();

    // 3. Store selection, legacy vs modern preference, and beidou_ionosphere_free_code_at
    let sat_c19: GnssSatelliteId = "C19".parse().unwrap();
    let ce = c19_cnv1.clock_epoch;
    let bds_epoch = civil::j2000_seconds(
        ce.year,
        i32::from(ce.month),
        i32::from(ce.day),
        i32::from(ce.hour),
        i32::from(ce.minute),
        ce.second,
    ) + 14.0;
    let rtk_epoch = RtklibEpoch::new(bds_epoch as i64, 0.0).unwrap();

    let mut bds_store_legacy = BroadcastEphemeris::from_nav(&beidou_text).unwrap();
    let legacy_pos_clk = bds_store_legacy
        .position_clock_at_j2000_s(sat_c19, bds_epoch)
        .unwrap();

    let mut bds_store_modern = BroadcastEphemeris::from_nav(&beidou_text).unwrap();
    bds_store_modern.set_message_preference(NavMessagePreference::PreferModern);
    let modern_pos_clk = bds_store_modern
        .position_clock_at_j2000_s(sat_c19, bds_epoch)
        .unwrap();

    bds_store_legacy
        .set_beidou_spp_signals(BeidouSppSignal::B1cData, BeidouSppSignal::B3i)
        .unwrap();
    let if_code_b1c_data_b3i = bds_store_legacy
        .beidou_ionosphere_free_code_at(sat_c19, rtk_epoch, 23_100_000.0, 23_100_004.5)
        .unwrap();

    // 4. Station NICO positioning solves & observables prediction with station.rnx
    let mut station_store = BroadcastEphemeris::from_nav(&station_text).unwrap();
    let mut lines = station_tsv.lines();
    lines.next();
    let nominal: Vec<f64> = lines
        .next()
        .unwrap()
        .split_whitespace()
        .map(|v| v.parse().unwrap())
        .collect();
    let raw_obs: Vec<(GnssSatelliteId, f64, f64)> = lines
        .map(|line| {
            let cols: Vec<_> = line.split_whitespace().collect();
            (
                cols[0].parse().unwrap(),
                cols[1].parse().unwrap(),
                cols[2].parse().unwrap(),
            )
        })
        .collect();
    let se = station_store.modern_records()[0].clock_epoch;
    let station_epoch = civil::j2000_seconds(
        se.year,
        i32::from(se.month),
        i32::from(se.day),
        i32::from(se.hour),
        i32::from(se.minute),
        se.second,
    );
    let station_rtk_epoch = RtklibEpoch::new(station_epoch as i64, 0.0).unwrap();
    let guess = [nominal[0] + 30.0, nominal[1] + 30.0, nominal[2] + 30.0, 0.0];

    let mut station_solves = Vec::new();
    for &(label, first, second, code) in &[
        (
            "b1c_pilot_sf",
            BeidouSppSignal::B1cPilot,
            BeidouSppSignal::B3i,
            PseudorangeCode::SingleFrequency,
        ),
        (
            "b2a_pilot_sf",
            BeidouSppSignal::B2aPilot,
            BeidouSppSignal::B3i,
            PseudorangeCode::SingleFrequency,
        ),
        (
            "b1c_pilot_b2a_pilot_if",
            BeidouSppSignal::B1cPilot,
            BeidouSppSignal::B2aPilot,
            PseudorangeCode::IonosphereFree,
        ),
    ] {
        station_store.set_beidou_spp_signals(first, second).unwrap();
        let observations: Vec<Observation> = raw_obs
            .iter()
            .map(|&(satellite_id, p1, p2)| {
                let pseudorange_m = match code {
                    PseudorangeCode::SingleFrequency if first == BeidouSppSignal::B2aPilot => p2,
                    PseudorangeCode::SingleFrequency => p1,
                    PseudorangeCode::IonosphereFree => {
                        ionosphere_free(p1, p2, first.frequency_hz(), second.frequency_hz())
                            .unwrap()
                    }
                };
                Observation {
                    satellite_id,
                    pseudorange_m,
                }
            })
            .collect();
        let inputs = SolveInputs {
            observations: observations.clone(),
            t_rx_j2000_s: station_epoch,
            t_rx_second_of_day_s: 0.0,
            day_of_year: 4.0,
            initial_guess: guess,
            corrections: Corrections {
                ionosphere: false,
                troposphere: true,
            },
            pseudorange_code: code,
            ..SolveInputs::default()
        };
        let sol = solve_broadcast(&station_store, &inputs, false).expect("station solve");
        let rtklib_json = if code == PseudorangeCode::SingleFrequency {
            let rtk_sol = solve_rtklib(
                &station_store,
                &inputs,
                station_rtk_epoch,
                RtklibSppOptions::default(),
            )
            .expect("station rtklib solve");
            json!({
                "position_m": hv(&rtk_sol.position_m),
                "gps_clock_s": h(rtk_sol.gps_clock_s),
                "inter_system_clock_s": hv(&rtk_sol.inter_system_clock_s),
            })
        } else {
            Value::Null
        };
        station_solves.push(json!({
            "label": label,
            "first": signal_label(first),
            "second": signal_label(second),
            "code": match code {
                PseudorangeCode::SingleFrequency => "single_frequency",
                PseudorangeCode::IonosphereFree => "ionosphere_free",
            },
            "observations": observations.iter().map(|o| json!([o.satellite_id.to_string(), h(o.pseudorange_m)])).collect::<Vec<_>>(),
            "position_m": hv(&sol.position.as_array()),
            "rx_clock_s": h(sol.rx_clock_s),
            "rtklib": rtklib_json,
        }));
    }

    station_store
        .set_beidou_spp_signals(BeidouSppSignal::B1cPilot, BeidouSppSignal::B3i)
        .unwrap();
    let pred_sat = raw_obs[0].0;
    let pred = predict(
        &station_store,
        pred_sat,
        [nominal[0], nominal[1], nominal[2]],
        station_epoch,
        PredictOptions::default(),
    )
    .expect("station predict");

    write(
        &goldens_dir(ctx),
        "modern_nav_47.json",
        &json!({
            "source": source(ctx, "rinex_nav modern BeiDou-3 CNAV and NavIC L1 records and code delays"),
            "signal_frequencies": signal_freqs,
            "legacy_try_beidou_code_delay_m": legacy_try,
            "beidou_records": bds_records.iter().map(record_summary_json).collect::<Vec<_>>(),
            "navic_records": navic_records.iter().map(record_summary_json).collect::<Vec<_>>(),
            "code_delays": code_delays,
            "encoded_modern_file": encoded_modern_file,
            "bds_epoch_j2000_s": h(bds_epoch),
            "bds_legacy_pos_clk": [
                h(legacy_pos_clk.0[0]),
                h(legacy_pos_clk.0[1]),
                h(legacy_pos_clk.0[2]),
                h(legacy_pos_clk.1),
            ],
            "bds_modern_pos_clk": [
                h(modern_pos_clk.0[0]),
                h(modern_pos_clk.0[1]),
                h(modern_pos_clk.0[2]),
                h(modern_pos_clk.1),
            ],
            "bds_if_code_b1c_data_b3i_m": h(if_code_b1c_data_b3i),
            "station_epoch_j2000_s": h(station_epoch),
            "station_nominal_m": hv(&nominal),
            "station_solves": station_solves,
            "station_predict_sat": pred_sat.to_string(),
            "station_predict": {
                "geometric_range_m": h(pred.geometric_range_m),
                "sat_clock_s": pred.sat_clock_s.map(h),
                "transmit_time_j2000_s": h(pred.transmit_time_j2000_s),
                "sat_position_ecef_m": hv(&pred.sat_pos_ecef_m),
            },
        }),
    );
}

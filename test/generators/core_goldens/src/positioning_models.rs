use super::{goldens_dir, gps, h, hv, load_sp3, source, write, Context};
use serde_json::{json, Value};
use sidereon_core::astro::sgp4::JulianDate;
use sidereon_core::astro::tca::{
    find_tca_candidates_between_tles, TcaCandidate, TcaFinderOptions, TcaTle, TcaWindow,
};
use sidereon_core::astro::time::civil::split_julian_date;
use sidereon_core::astro::time::{
    tai_to_utc_jd, try_find_leap_seconds, utc_to_tai_jd, ExactEpoch, RtklibEpoch,
};
use sidereon_core::carrier_phase::phase_meters;
use sidereon_core::combinations::{ionosphere_free_phase_cycles, ionosphere_free_phase_m};
use sidereon_core::ephemeris::{
    BroadcastEphemeris, EphemerisSource, MmapPreciseEphemerisInterpolant,
    PreciseEphemerisInterpolant, PreciseEphemerisSamples, Sp3,
};
use sidereon_core::observables::ObservableEphemerisSource;
use sidereon_core::positioning::{
    solve_spp_from_rinex_obs, solve_with_policy, spp_inputs_from_rinex_obs, GalileoIonosphereModel,
    RinexSppAssemblySource, RinexSppError, RinexSppOptions, SolvePolicy,
};
use sidereon_core::precise_positioning::ppp_filter_update;
use sidereon_core::quality::{raim_for_solution, RaimOptions, RaimResult, RaimWeights};
use sidereon_core::rinex::observations::ObservationFile;
use sidereon_core::rtcm::GlonassEphemeris;
use sidereon_core::rtk_filter::{
    rtklib_satellite_number, rtklib_satellite_system, RelposAmbiguityMode, RelposEpoch, RelposMode,
    RelposObservation, RelposOptions, RelposReceiver, RelposRoverFix, RtklibRelpos, RTKLIB_MAXSAT,
};
use sidereon_core::sbas::{
    parse_rtklib_lines, sbas_prn_to_sat, IssueAwareBroadcast, SbasBlock, SbasCorrectedEphemeris,
    SbasCorrectionStore, SbasSolveMode,
};
use sidereon_core::ssr::{
    MissingCorrectionAction, RegionalPolicy, SsrCorrectedEphemeris, SsrCorrectionStore,
    SsrFallbackPolicy,
};
use sidereon_core::{geodesic_direct_detailed, geodesic_inverse_detailed, GnssSystem};

pub(super) fn write_goldens(ctx: &Context) {
    let direct = geodesic_direct_detailed(47.5, 179.4, 80.0, 1200000.0).unwrap();
    let inverse = geodesic_inverse_detailed(-17.0, 2.0, 17.001, -177.999).unwrap();
    let utc = [86400.0 / 86401.0, 2457753.5];
    let tai = utc_to_tai_jd(utc).unwrap();
    let mut state = [5.1, 0.0, -1.8];
    let mut covariance = [4.0, 0.1, 0.2, 0.1, 1.0, 0.3, 0.2, 0.3, 3.0];
    ppp_filter_update(
        &mut state,
        &mut covariance,
        &[0.7, 2.0, -0.2, 0.6, -0.4, 1.5],
        &[0.03, -1.1],
        &[0.2, 0.07, 0.07, 0.8],
    )
    .unwrap();

    let models = json!({
        "source": source(ctx, "geodesics, time scales and positioning"),
        "direct": hv(&[direct.lat2_deg, direct.lon2_deg, direct.azi2_deg, direct.s12_m,
            direct.a12_deg, direct.m12_m, direct.scale12, direct.scale21]),
        "inverse": hv(&[inverse.s12_m, inverse.azi1_deg, inverse.azi2_deg,
            inverse.a12_deg, inverse.m12_m, inverse.scale12, inverse.scale21]),
        "offset": h(try_find_leap_seconds(2439000.75).unwrap()),
        "utc": hv(&utc),
        "tai": hv(&tai),
        "recovered_utc": hv(&tai_to_utc_jd(tai).unwrap()),
        "ppp_state": hv(&state),
        "ppp_covariance": hv(&covariance),
        "ionosphere_free_phase": ionosphere_free_phase(),
        "galileo": galileo(ctx),
        "glonass_1020": glonass_1020(),
        "relpos": relpos(),
        "query_time_scales": query_time_scales(ctx),
        "undefined_receive_time": undefined_receive_time(ctx),
        "split_epoch_velocities": split_epoch_velocities(ctx),
        "default_tca": default_tca(),
        "raim_for_solution": raim_for_solution_section(ctx),
    });
    write(&goldens_dir(ctx), "positioning_models.json", &models);
}

fn ionosphere_free_phase() -> Value {
    let [f1, f2] = [1_575_420_000.0, 1_227_600_000.0];
    let [phi1, phi2] = [123_456_789.25, 98_765_432.5];
    let l1_m = phase_meters(phi1, f1).unwrap();
    let l2_m = phase_meters(phi2, f2).unwrap();
    json!({
        "frequencies_hz": hv(&[f1, f2]),
        "cycles": hv(&[phi1, phi2]),
        "metres": hv(&[l1_m, l2_m]),
        "combined_from_metres": h(ionosphere_free_phase_m(l1_m, l2_m, f1, f2).unwrap()),
        "combined_from_cycles": h(ionosphere_free_phase_cycles(phi1, phi2, f1, f2).unwrap()),
    })
}

fn glonass_1020() -> Value {
    let ephemeris = GlonassEphemeris {
        satellite_id: 5,
        frequency_channel: 1,
        almanac_health: true,
        almanac_health_availability: true,
        p1: 1,
        t_k: 1,
        b_n_msb: false,
        p2: false,
        t_b: 1,
        xn_dot: 0,
        xn: 1,
        xn_dot_dot: 1,
        yn_dot: 1,
        yn: 1,
        yn_dot_dot: 1,
        zn_dot: 1,
        zn: 1,
        zn_dot_dot: 1,
        p3: false,
        gamma_n: 1,
        m_p: 1,
        m_l_n_third: false,
        tau_n: 1,
        delta_tau_n: 1,
        e_n: 1,
        m_p4: false,
        m_f_t: 1,
        m_n_t: 1,
        m_m: 1,
        additional_data_available: false,
        n_a: 1,
        tau_c: 1,
        m_n4: 1,
        m_tau_gps: 1,
        m_l_n_fifth: false,
        reserved: 0,
        negative_zero: GlonassEphemeris::NEGATIVE_ZERO_XN_DOT,
        trailing_bits: Vec::new(),
    };
    let reception = 646_272_018.0;
    let record = ephemeris.to_broadcast_record(reception).unwrap();
    json!({
        "reception": h(reception),
        "satellite": record.satellite_id.to_string(),
        "epochs": hv(&[record.toe_utc_j2000_s, record.epoch_utc_j2000_s, record.message_frame_time_s.unwrap()]),
        "position": hv(&record.pos_m),
        "velocity": hv(&record.vel_m_s),
        "acceleration": hv(&record.acc_m_s2),
        "clock": hv(&[record.clk_bias, record.gamma_n, record.l1_l2_group_delay_field_s.unwrap()]),
        "channels": [record.freq_channel, record.stated_freq_channel],
        "flags": hv(&[record.age_days.unwrap(), record.urai.unwrap(), record.sv_health,
            record.status_flags.unwrap(), record.health_flags.unwrap()]),
    })
}

fn galileo(ctx: &Context) -> Value {
    let read = |name| std::fs::read_to_string(ctx.fixtures.join(name)).unwrap();
    let obs =
        ObservationFile::parse(&read("obs/ESBC00DNK_R_20201770000_01D_30S_MO_trim.rnx")).unwrap();
    let nav =
        BroadcastEphemeris::from_nav(&read("nav/ESBC00DNK_R_20201770000_01D_MN.rnx")).unwrap();
    let options = RinexSppOptions::default_for(&obs).unwrap();
    let nequick = options
        .clone()
        .with_galileo_ionosphere(GalileoIonosphereModel::NequickG);
    let epochs = spp_inputs_from_rinex_obs(&obs, &nav, &nequick).unwrap();
    let gal = epochs[0].inputs.galileo_nequick.unwrap();
    let solution = |opts: &RinexSppOptions| {
        let epochs =
            solve_spp_from_rinex_obs(&nav, &obs, opts, true, SolvePolicy::default()).unwrap();
        let first = epochs[0].solution.as_ref().unwrap();
        json!({"position": hv(&first.position.as_array()), "clock": h(first.rx_clock_s)})
    };
    let sbas_store = SbasCorrectionStore::new();
    let sbas_source = SbasCorrectedEphemeris::new(&nav, &sbas_store, sbas_prn_to_sat(120).unwrap())
        .with_mode(SbasSolveMode::MixedAugmentation);
    let sbas_solution = |opts: &RinexSppOptions| {
        let assembled = spp_inputs_from_rinex_obs(&obs, &nav, opts).unwrap();
        let first = solve_with_policy(
            &sbas_source,
            &assembled[0].inputs,
            true,
            SolvePolicy::default(),
        )
        .unwrap();
        json!({"position": hv(&first.position.as_array()), "clock": h(first.rx_clock_s)})
    };
    json!({
        "coefficients": hv(&[gal.ai0, gal.ai1, gal.ai2]),
        "gps_klobuchar": solution(&options),
        "nequick_g": solution(&nequick),
        "sbas_gps_klobuchar": sbas_solution(&options),
        "sbas_nequick_g": sbas_solution(&nequick),
        "msm": galileo_msm(&nav, nequick)
    })
}

fn query_time_scales(ctx: &Context) -> Value {
    let read = |name| std::fs::read_to_string(ctx.fixtures.join(name)).unwrap();
    let nav =
        BroadcastEphemeris::from_nav(&read("nav/ESBC00DNK_R_20201770000_01D_MN.rnx")).unwrap();
    let sp3_gpst = load_sp3(ctx, "GRG0MGXFIN_20201760000_01D_15M_ORB.SP3");
    let raw_sp3 = read("sp3/GRG0MGXFIN_20201760000_01D_15M_ORB.SP3");
    let sp3_utc = Sp3::parse(raw_sp3.replace("cc GPS", "cc UTC").as_bytes()).unwrap();
    let sp3_glo = Sp3::parse(raw_sp3.replace("cc GPS", "cc GLO").as_bytes()).unwrap();
    let interp_utc = PreciseEphemerisInterpolant::from_sp3(&sp3_utc);
    let mmap_bytes = sp3_utc.precise_interpolant_store_bytes().unwrap();
    let mmap_utc = MmapPreciseEphemerisInterpolant::from_bytes(&mmap_bytes).unwrap();
    let ssr_store = SsrCorrectionStore::new();
    let ssr = SsrCorrectedEphemeris::new(&nav, &ssr_store);
    let sbas_store = SbasCorrectionStore::new();
    let sbas = SbasCorrectedEphemeris::new(&nav, &sbas_store, sbas_prn_to_sat(120).unwrap());
    let opt = |scale: Option<sidereon_core::astro::time::TimeScale>| {
        scale.map(|s| s.abbrev().to_string())
    };
    json!({
        "sp3_gpst": opt(sp3_gpst.query_time_scale()),
        "sp3_utc": opt(sp3_utc.query_time_scale()),
        "sp3_glo": opt(sp3_glo.query_time_scale()),
        "broadcast": opt(nav.query_time_scale()),
        "interpolant_utc": opt(interp_utc.query_time_scale()),
        "mmap_utc": opt(mmap_utc.query_time_scale()),
        "ssr": opt(ssr.query_time_scale()),
        "sbas": opt(sbas.query_time_scale()),
        "rinex_receive_broadcast": opt(nav.rinex_spp_receive_time_scale()),
        "rinex_receive_sp3_gpst": opt(sp3_gpst.rinex_spp_receive_time_scale()),
        "rinex_receive_sp3_utc": opt(sp3_utc.rinex_spp_receive_time_scale()),
        "rinex_receive_sp3_glo": opt(sp3_glo.rinex_spp_receive_time_scale()),
    })
}

fn undefined_receive_time(ctx: &Context) -> Value {
    let read = |name| std::fs::read_to_string(ctx.fixtures.join(name)).unwrap();
    let nav =
        BroadcastEphemeris::from_nav(&read("nav/ESBC00DNK_R_20201770000_01D_MN.rnx")).unwrap();
    let rnx = [
        "     3.04           OBSERVATION DATA    G                   RINEX VERSION / TYPE",
        " 4500000.0000  500000.0000 4500000.0000                  APPROX POSITION XYZ",
        "G    1 C1C                                                  SYS / # / OBS TYPES",
        "  1959    12    31    00    00    0.0000000     UTC         TIME OF FIRST OBS",
        "                                                            END OF HEADER",
        "> 1959 12 31 00 00  0.0000000  0  1",
        "G01  21000000.000",
        "",
    ]
    .join("\n");
    let obs = ObservationFile::parse(&rnx).unwrap();
    let opts = RinexSppOptions::default_for(&obs).unwrap();
    match spp_inputs_from_rinex_obs(&obs, &nav, &opts).unwrap_err() {
        RinexSppError::UndefinedReceiveTime {
            epoch_index,
            observation_scale,
            target_scale,
        } => json!({
            "rinex": rnx,
            "epoch_index": epoch_index,
            "observation_scale": observation_scale.abbrev(),
            "target_scale": target_scale.abbrev(),
        }),
        other => panic!("expected UndefinedReceiveTime, got {other}"),
    }
}

fn split_epoch_velocities(ctx: &Context) -> Value {
    let read = |name| std::fs::read_to_string(ctx.fixtures.join(name)).unwrap();
    let sp3 = load_sp3(ctx, "GRG0MGXFIN_20201760000_01D_15M_ORB.SP3");
    let samples = PreciseEphemerisSamples::from_samples(sp3.precise_ephemeris_samples()).unwrap();
    let interp = PreciseEphemerisInterpolant::from_sp3(&sp3);
    let mmap_bytes = sp3.precise_interpolant_store_bytes().unwrap();
    let mmap = MmapPreciseEphemerisInterpolant::from_bytes(&mmap_bytes).unwrap();
    let sp3_epoch = ExactEpoch::from_civil(2020, 6, 24, 12, 0, 0.0)
        .unwrap()
        .query()
        .checked_sub_binary_seconds(0.072_345_678_9)
        .unwrap();
    let sp3_selection = sp3_epoch.j2000_seconds() + 0.072_345_678_9;
    let sp3_sat = gps(10);

    let nav =
        BroadcastEphemeris::from_nav(&read("nav/ESBC00DNK_R_20201770000_01D_MN.rnx")).unwrap();
    let blocks = parse_rtklib_lines(&read("sbas/g02.rtklib")).unwrap();
    let geo = sbas_prn_to_sat(120).unwrap();
    let nav_sat = gps(2);
    let mut sbas_store = SbasCorrectionStore::new().allow_partial(true);
    for block in &blocks {
        let message = SbasBlock::decode(&block.bytes, block.form).unwrap().message;
        sbas_store
            .ingest(&message, block.satellite_id, block.epoch)
            .unwrap();
    }
    let sbas_t = sbas_store.fast(geo, nav_sat).unwrap().t_of_j2000_s + 30.0;
    let nav_selection_query = ExactEpoch::from_binary_j2000_seconds(sbas_t).unwrap();
    let nav_epoch = nav_selection_query
        .clone()
        .checked_sub_binary_seconds(0.071_234_567_8)
        .unwrap();
    let sbas_source =
        SbasCorrectedEphemeris::new(&nav, &sbas_store, geo).with_mode(SbasSolveMode::SbasOnly);
    let ssr_store = SsrCorrectionStore::new();
    let ssr_source =
        SsrCorrectedEphemeris::new(&nav, &ssr_store).with_fallback(SsrFallbackPolicy {
            on_missing_correction: MissingCorrectionAction::FallBackToBroadcast,
            regional: RegionalPolicy::DeclineRegional,
        });

    json!({
        "sp3_sat": sp3_sat.to_string(),
        "sp3_offset_s": h(0.072_345_678_9),
        "sp3_selection_j2000_s": h(sp3_selection),
        "sp3": hv(&sp3.velocity_selected_at_epoch_query(sp3_sat, &sp3_epoch, sp3_selection).unwrap()),
        "samples": hv(&samples.velocity_selected_at_epoch_query(sp3_sat, &sp3_epoch, sp3_selection).unwrap()),
        "interpolant": hv(&interp.velocity_selected_at_epoch_query(sp3_sat, &sp3_epoch, sp3_selection).unwrap()),
        "mmap": hv(&mmap.velocity_selected_at_epoch_query(sp3_sat, &sp3_epoch, sp3_selection).unwrap()),
        "nav_sat": nav_sat.to_string(),
        "nav_selection_j2000_s": h(sbas_t),
        "nav_offset_s": h(0.071_234_567_8),
        "broadcast": hv(&nav.velocity_selected_at_epoch_query(nav_sat, &nav_epoch, sbas_t).unwrap()),
        "broadcast_record_no_iode": hv(&nav.record_velocity_at_epoch_query(nav_sat, None, &nav_epoch, &nav_selection_query).unwrap()),
        "broadcast_record_iode_74": hv(&nav.record_velocity_at_epoch_query(nav_sat, Some(74), &nav_epoch, &nav_selection_query).unwrap()),
        "sbas": hv(&sbas_source.velocity_selected_at_epoch_query(nav_sat, &nav_epoch, sbas_t).unwrap()),
        "ssr": hv(&ssr_source.velocity_selected_at_epoch_query(nav_sat, &nav_epoch, sbas_t).unwrap()),
    })
}

fn default_tca() -> Value {
    let iss = TcaTle::new(
        "1 25544U 98067A   18184.80969102  .00001614  00000-0  31745-4 0  9993",
        "2 25544  51.6414 295.8524 0003435 262.6267 204.2868 15.54005638121106",
    );
    let debris = TcaTle::new(
        "1 43115U 18004E   18184.93592192  .00002627  00000-0  42316-4 0  9996",
        "2 43115  51.6381 296.5429 0001844 127.5881 232.5326 15.56879558 25072",
    );
    let (start_w, start_f) = split_julian_date(2018, 7, 3, 19, 25, 57.0);
    let (end_w, end_f) = split_julian_date(2018, 7, 4, 19, 25, 57.0);
    let window = TcaWindow::new(JulianDate(start_w, start_f), JulianDate(end_w, end_f));
    let candidates =
        find_tca_candidates_between_tles(iss, debris, window, TcaFinderOptions::default()).unwrap();
    let encode_candidate = |c: TcaCandidate| {
        json!({
            "tca_time_jd_whole": h(c.tca_time.0),
            "tca_time_jd_fraction": h(c.tca_time.1),
            "tca_time_jd": h(c.tca_time.0 + c.tca_time.1),
            "tca_seconds_since_window_start": h(c.tca_seconds_since_window_start),
            "miss_distance_km": h(c.miss_distance_km),
            "relative_position_km": hv(&c.relative_position_km),
            "relative_velocity_km_s": hv(&c.relative_velocity_km_s),
        })
    };
    json!({
        "candidates": candidates.into_iter().map(encode_candidate).collect::<Vec<_>>(),
    })
}

// The file holds the values of core 4.16.0 for this section, whose defaults differ.
fn raim_for_solution_section(ctx: &Context) -> Value {
    let read = |name| std::fs::read_to_string(ctx.fixtures.join(name)).unwrap();
    let obs =
        ObservationFile::parse(&read("obs/ESBC00DNK_R_20201770000_01D_30S_MO_trim.rnx")).unwrap();
    let nav =
        BroadcastEphemeris::from_nav(&read("nav/ESBC00DNK_R_20201770000_01D_MN.rnx")).unwrap();
    let options = RinexSppOptions::default_for(&obs).unwrap();
    let epochs =
        solve_spp_from_rinex_obs(&nav, &obs, &options, true, SolvePolicy::default()).unwrap();
    let first = epochs[0].solution.as_ref().unwrap();
    let raim_solution = raim_for_solution(first, &RaimOptions::default()).unwrap();
    let mut unit_opts = RaimOptions::default();
    unit_opts.weights = RaimWeights::Unit;
    let raim_unit = raim_for_solution(first, &unit_opts).unwrap();
    let encode = |r: RaimResult| {
        json!({
            "fault_detected": r.fault_detected,
            "test_statistic": h(r.test_statistic),
            "threshold": r.threshold.map(h),
            "dof": r.dof,
            "testable": r.testable,
            "worst_sat": r.worst_sat,
            "normalized_residuals": r
                .normalized_residuals
                .into_iter()
                .map(|(sat, value)| (sat, json!(h(value))))
                .collect::<serde_json::Map<String, Value>>(),
        })
    };
    json!({
        "solution_weights": encode(raim_solution),
        "unit_weights": encode(raim_unit),
    })
}

fn galileo_msm(nav: &BroadcastEphemeris, mut options: RinexSppOptions) -> Value {
    use sidereon_core::positioning::spp_inputs_from_rtcm_msm;
    use sidereon_core::rinex::observations::ObsEpochTime;
    use sidereon_core::rtcm::{
        msm_signal_mask, MsmHeader, MsmKind, MsmMessage, MsmSatellite, MsmSignal,
    };

    let signals = vec![MsmSignal {
        satellite_id: 5,
        signal_id: 2,
        fine_pseudorange: Some(10),
        fine_phase_range: Some(20),
        lock_time_indicator: Some(5),
        half_cycle_ambiguity: Some(false),
        cnr: Some(30),
        fine_phase_range_rate: None,
    }];
    let message = MsmMessage {
        message_number: 1094,
        system: GnssSystem::Galileo,
        kind: MsmKind::Msm4,
        header: MsmHeader {
            reference_station_id: 2003,
            epoch_time: 100,
            multiple_message: false,
            iods: 0,
            reserved: 0,
            clock_steering: 0,
            external_clock: 0,
            divergence_free_smoothing: false,
            smoothing_interval: 0,
        },
        satellites: vec![MsmSatellite {
            id: 5,
            rough_range_ms: Some(70),
            rough_range_mod1: 100,
            extended_info: None,
            rough_phase_range_rate_m_s: None,
        }],
        signal_mask: msm_signal_mask(&signals),
        signals,
        trailing_bits: Default::default(),
    };
    options.signal_policy.codes = [(GnssSystem::Galileo, vec!["C1C".to_owned()])].into();
    let epoch = ObsEpochTime {
        year: 2020,
        month: 6,
        day: 25,
        hour: 0,
        minute: 0,
        second: 0.0,
    };
    let rows = spp_inputs_from_rtcm_msm(&[message], nav, &options, |_, _| {
        Some((646_315_200.0, epoch))
    })
    .unwrap();
    let inputs = &rows[0].inputs;
    let gal = inputs.galileo_nequick.unwrap();
    json!({
        "coefficients": hv(&[gal.ai0, gal.ai1, gal.ai2]),
        "pseudorange_m": h(inputs.observations[0].pseudorange_m),
        "t_rx_j2000_s": h(inputs.t_rx_j2000_s),
        "t_rx_second_of_day_s": h(inputs.t_rx_second_of_day_s)
    })
}

// Preserve every nonzero bit pattern, including negative zero, without storing
// thousands of empty satellite slots.
fn sparse(values: &[f64]) -> Value {
    let entries: Vec<_> = values
        .iter()
        .enumerate()
        .filter(|(_, v)| v.to_bits() != 0)
        .map(|(i, v)| json!([i, h(*v)]))
        .collect();
    json!({"length": values.len(), "entries": entries})
}

fn relpos() -> Value {
    let mut options = RelposOptions::default();
    options.dynamics = false;
    options.mode = RelposMode::Static;
    options.systems = vec![GnssSystem::Gps];
    options.frequencies = 1;
    options.ambiguity_mode = RelposAmbiguityMode::Off;
    options.base_ecef_m = [6378137.0, 0.0, 0.0];
    let base = options.base_ecef_m;
    let rover = [6378137.4, -0.1, 0.25];
    let mut filter = RtklibRelpos::new(options).unwrap();
    let positions = [
        [26560000.0, 0.0, 0.0],
        [20200000.0, 17000000.0, 0.0],
        [20200000.0, -17000000.0, 0.0],
        [20200000.0, 0.0, 17000000.0],
        [20200000.0, 0.0, -17000000.0],
        [16000000.0, 15000000.0, 15000000.0],
    ];
    let mut epochs = Vec::new();
    for seconds in [10, 40] {
        let time = RtklibEpoch::new(seconds, 0.25).unwrap();
        let mut fix = RelposRoverFix::new(true, time, rover);
        fix.azimuth_elevation_rad = vec![[1.0, 0.9]; positions.len()];
        let mut observations = Vec::new();
        for receiver in [RelposReceiver::Rover, RelposReceiver::Base] {
            for (i, position) in positions.iter().enumerate() {
                let mut row =
                    RelposObservation::new(GnssSystem::Gps, (i + 1) as u16, receiver, time);
                row.codes[0] = 1;
                row.frequency_hz[0] = 1575420000.0;
                row.carrier_phase_cycles[0] = 110000000.5;
                row.pseudorange_m[0] = 21000000.0;
                row.satellite_position_m = *position;
                row.satellite_health = 0;
                observations.push(row);
            }
        }
        let solved = filter.update(&RelposEpoch::new(observations, fix)).unwrap();
        let valid: Vec<_> = (1..=RTKLIB_MAXSAT)
            .filter(|s| filter.valid_satellite(*s, 0))
            .collect();
        epochs.push(json!({
            "solved": solved, "time": seconds, "position": hv(&filter.position_ecef_m()),
            "state": sparse(filter.state()), "covariance": sparse(filter.covariance()),
            "fixed_state": hv(filter.fixed_state()), "fixed_covariance": hv(filter.fixed_covariance()),
            "status": filter.status().rtklib_code(), "valid": valid, "satellites": filter.satellites(),
            "ratio": h(filter.ratio().into()), "fix_count": filter.fix_count(), "count": filter.relative_epochs(),
        }));
    }
    let satellites: Vec<_> = (1..=RTKLIB_MAXSAT)
        .map(|sat| {
            let (sys, prn) = rtklib_satellite_system(sat).unwrap();
            json!([
                sys.letter().to_string(),
                prn,
                rtklib_satellite_number(sys, prn).unwrap()
            ])
        })
        .collect();
    json!({"satellites": satellites, "base": hv(&base), "rover": hv(&rover),
        "positions": positions.iter().map(|v| hv(v)).collect::<Vec<_>>(), "epochs": epochs})
}

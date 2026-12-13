use super::{goldens_dir, h, hv, source, write, Context};
use serde_json::{json, Value};
use sidereon_core::astro::time::{
    tai_to_utc_jd, try_find_leap_seconds, utc_to_tai_jd, RtklibEpoch,
};
use sidereon_core::carrier_phase::phase_meters;
use sidereon_core::combinations::{ionosphere_free_phase_cycles, ionosphere_free_phase_m};
use sidereon_core::ephemeris::BroadcastEphemeris;
use sidereon_core::positioning::{
    solve_spp_from_rinex_obs, spp_inputs_from_rinex_obs, GalileoIonosphereModel, RinexSppOptions,
    SolvePolicy,
};
use sidereon_core::precise_positioning::ppp_filter_update;
use sidereon_core::rinex::observations::ObservationFile;
use sidereon_core::rtcm::GlonassEphemeris;
use sidereon_core::rtk_filter::{
    rtklib_satellite_number, rtklib_satellite_system, RelposAmbiguityMode, RelposEpoch, RelposMode,
    RelposObservation, RelposOptions, RelposReceiver, RelposRoverFix, RtklibRelpos, RTKLIB_MAXSAT,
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
    json!({
        "coefficients": hv(&[gal.ai0, gal.ai1, gal.ai2]),
        "gps_klobuchar": solution(&options),
        "nequick_g": solution(&nequick),
        "msm": galileo_msm(&nav, nequick)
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

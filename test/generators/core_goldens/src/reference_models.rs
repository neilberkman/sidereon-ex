use std::collections::BTreeMap;
use std::path::Path;

use serde_json::{json, Value};
use sidereon_core::araim::{
    araim, araim_detailed, araim_with_algorithm, AraimAlgorithm, AraimGeometry, AraimRow,
    ConstellationIsm, FaultModeStatus, IntegrityAllocation, Ism, SatelliteIsmModel,
};
use sidereon_core::astro::attitude::gnss::{
    gnss_attitude_with_turn_timing, AttitudeMode, GnssAttitudeEvaluation, GnssAttitudeLaw,
    GnssBlock, OrbitAttitudeTrajectory, OrekitGnssAttitudeProvider, TurnTiming,
};
use sidereon_core::astro::bodies::sun_moon::sun_moon_gcrs_at_tdb_seconds;
use sidereon_core::astro::events::eclipse::{
    orekit_earth_lighting_ratio_m, orekit_earth_moon_lighting_ratio_m,
    orekit_earth_moon_shadow_fraction_m, orekit_moon_lighting_ratio_m, EarthShadowModel,
};
use sidereon_core::astro::forces::{IcgemGravityField, SolarRadiationPressure};
use sidereon_core::astro::frames::iau2006::Iau2006Rotation;
use sidereon_core::astro::frames::transforms::{
    gcrs_to_mean_of_date_vector, itrs_to_topocentric_skyfield, mean_of_date_to_gcrs_vector,
    GeodeticStationKm,
};
use sidereon_core::astro::frames::{
    EarthOrientationProvider, Iers2010EarthOrientationProvider, Iers2010EopSample,
};
use sidereon_core::astro::math::least_squares::{NetlibNumerics, SolveOptions};
use sidereon_core::astro::propagator::analytic::{
    brouwer_lyddane_mean_elements_with_orekit_terms,
    brouwer_lyddane_osculating_elements_with_orekit_terms, BrouwerLyddanePropagator,
    CircularElements, EcksteinHechlerPropagator, KeplerianElements, MeanConversionOptions,
    ZonalHarmonics,
};
use sidereon_core::astro::propagator::{
    ForceModelKind, IntegrationMethod, IntegratorKind, IntegratorOptions, StatePropagator,
};
use sidereon_core::astro::state::CartesianState;
use sidereon_core::astro::time::civil::split_julian_date;
use sidereon_core::astro::time::model::JulianDateSplit;
use sidereon_core::astro::time::scales::TimeScales;
use sidereon_core::astro::time::{j2000_seconds, Instant, RtklibEpoch, TimeScale};
use sidereon_core::ephemeris::{BroadcastEphemeris, Sp3};
use sidereon_core::frame::Wgs84Geodetic;
use sidereon_core::geometry::{
    azimuth_elevation_rtklib, dop_rtklib, try_azimuth_elevation_rtklib, DopError, LineOfSight,
};
use sidereon_core::orbit::{
    fit, fit_gcrs_trust_region, fit_with_model, position_velocity_gcrs_at_offset, CalendarEpoch,
    EcefSample, Elements, Model, ReducedOrbit,
};
use sidereon_core::orbit_determination::{
    fit_inertial_orbit_parameters_with_formal_covariance,
    fit_sp3_ecef_orbit_parameters_with_formal_covariance, InertialPositionSample,
    NormalizedQrOptions, OrbitParameterEstimator, OrbitParameterFitOptions,
};
use sidereon_core::orbit_scoring::{
    score_orbit_with_earth_orientation, score_orbit_with_hermite_reference, tnw_components,
    OrbitScoreOptions, OrbitTrajectory, TrajectorySample, TriadVelocity,
};
use sidereon_core::positioning::{
    solve_rtklib, Corrections, KlobucharCoeffs, Observation, PseudorangeCode, RtklibFaultExclusion,
    RtklibSppOptions, RtklibSppSolution, SolveInputs,
};
use sidereon_core::quality::{
    chi2_inv_accurate, chi2_inv_cephes, chi2_isf_accurate, chi2_isf_cephes,
};
use sidereon_core::rinex::observations::{pseudoranges, RinexObs, SignalPolicy};
use sidereon_core::tides::{ocean_tide_loading_rtklib, OceanLoadingBlq};
use sidereon_core::{GnssSatelliteId, GnssSystem};

use crate::{goldens_dir, h, hm3, hv, source, write, Context};

pub(crate) fn write_goldens(ctx: &Context) {
    let value = json!({
        "source": source(ctx, "reference models and extended estimation APIs"),
        "rtklib": rtklib_section(&ctx.fixtures),
        "araim": araim_section(),
        "chi2": chi2_section(),
        "attitude": attitude_section(),
        "eclipse_srp": eclipse_srp_section(),
        "frames": frames_section(),
        "analytic_gravity_scoring": analytic_gravity_scoring_section(&ctx.fixtures),
        "fits_and_reduced_orbit": fits_and_reduced_orbit_section(&ctx.fixtures),
    });
    write(&goldens_dir(ctx), "reference_models.json", &value);
}

fn rtklib_section(fixtures: &Path) -> Value {
    let e0 = RtklibEpoch::new(646_272_000, 0.25).unwrap();
    let e1 = e0.checked_add_seconds(1.875).unwrap();
    let e_civil = RtklibEpoch::from_civil(2020, 6, 25, 0, 0, 12.5).unwrap();

    let sp3 = Sp3::parse(
        &std::fs::read(fixtures.join("sp3/IGS0OPSFIN_20261200945_02H30M_15M_ORB.SP3")).unwrap(),
    )
    .unwrap();
    let sat_g01: GnssSatelliteId = "G01".parse().unwrap();
    let sp3_epoch = RtklibEpoch::from_civil(2026, 4, 30, 11, 0, 0.25).unwrap();
    let pos_state = sp3.position_rtklib(sat_g01, sp3_epoch).unwrap();
    let (tx_epoch, tx_state) = sp3
        .transmit_state_rtklib(sat_g01, sp3_epoch, 21_500_000.0)
        .unwrap();

    let nav = BroadcastEphemeris::from_nav(
        &std::fs::read_to_string(fixtures.join("nav/ESBC00DNK_R_20201770000_01D_MN.rnx")).unwrap(),
    )
    .unwrap();
    let obs_doc = RinexObs::parse(
        &std::fs::read_to_string(fixtures.join("obs/ESBC00DNK_R_20201770000_01D_30S_MO_trim.rnx"))
            .unwrap(),
    )
    .unwrap();
    let first = &obs_doc.epochs[0];
    let first_epoch = first.epoch.unwrap();
    let rx_epoch = RtklibEpoch::from_civil(
        first_epoch.year,
        i32::from(first_epoch.month),
        i32::from(first_epoch.day),
        i32::from(first_epoch.hour),
        i32::from(first_epoch.minute),
        first_epoch.second,
    )
    .unwrap();
    let policy = SignalPolicy::default_for(obs_doc.header.version).unwrap();
    let observations: Vec<Observation> = pseudoranges(&obs_doc, first, &policy)
        .unwrap()
        .into_iter()
        .filter(|(sat, _)| sat.system == GnssSystem::Gps)
        .map(|(satellite_id, pseudorange_m)| Observation {
            satellite_id,
            pseudorange_m,
        })
        .collect();
    let inputs = SolveInputs {
        observations: observations.clone(),
        t_rx_j2000_s: 0.0,
        t_rx_second_of_day_s: 0.0,
        day_of_year: 0.0,
        initial_guess: [3_546_000.0, 527_000.0, 5_231_000.0, 0.0],
        corrections: Corrections {
            ionosphere: true,
            troposphere: true,
        },
        klobuchar: KlobucharCoeffs {
            alpha: [0.0; 4],
            beta: [0.0; 4],
        },
        beidou_klobuchar: None,
        galileo_nequick: None,
        sbas_iono: None,
        glonass_channels: BTreeMap::new(),
        met: Default::default(),
        troposphere_model: Default::default(),
        robust: None,
        pseudorange_code: PseudorangeCode::SingleFrequency,
        qzss_clock: Default::default(),
    };
    let spp_defaults = RtklibSppOptions::default();
    let default_exclusion = match spp_defaults.fault_exclusion {
        RtklibFaultExclusion::Off => "off",
        RtklibFaultExclusion::OnFailure => "on_failure",
        RtklibFaultExclusion::Always => "always",
        other => panic!("unexpected fault exclusion: {other:?}"),
    };
    let spp_sol = solve_rtklib(&nav, &inputs, rx_epoch, spp_defaults).unwrap();

    let mut faulted_inputs = inputs.clone();
    faulted_inputs.observations[0].pseudorange_m += 500.0;
    let mut excl_options = RtklibSppOptions::default();
    excl_options.fault_exclusion = RtklibFaultExclusion::Always;
    let excl_sol = solve_rtklib(&nav, &faulted_inputs, rx_epoch, excl_options).unwrap();

    let receiver = [3_546_000.0, 527_000.0, 5_231_000.0];
    let sat_positions = [
        [20_200_000.0, 13_000_000.0, 21_500_000.0],
        [-21_300_000.0, 14_500_000.0, 20_700_000.0],
        [15_200_000.0, -22_000_000.0, 19_500_000.0],
        [-18_200_000.0, -16_000_000.0, 21_000_000.0],
        [22_000_000.0, -12_000_000.0, 20_200_000.0],
        [-12_000_000.0, 23_000_000.0, 18_000_000.0],
    ];
    let azels: Vec<[f64; 2]> = sat_positions
        .iter()
        .map(|&sat| azimuth_elevation_rtklib(receiver, sat))
        .collect();
    let checked_azels: Vec<_> = sat_positions
        .iter()
        .map(|&sat| hv(&try_azimuth_elevation_rtklib(receiver, sat).unwrap()))
        .collect();
    let Err(DopError::InvalidInput { field, reason }) =
        try_azimuth_elevation_rtklib(receiver, receiver)
    else {
        panic!("coincident RTKLIB positions must return invalid input");
    };
    let dop_0 = sidereon_core::geometry::try_dop_rtklib(&azels, 0.0).unwrap();
    let dop_10 = dop_rtklib(&azels, 10.0_f64.to_radians());

    let blq = OceanLoadingBlq {
        amplitude_m: [
            [
                0.00462, 0.00171, 0.00105, 0.00046, 0.00208, 0.00109, 0.00068, 0.00029, 0.00051,
                0.00028, 0.00026,
            ],
            [
                0.00148, 0.00046, 0.00033, 0.00013, 0.00055, 0.00044, 0.00018, 0.00011, 0.00017,
                0.00009, 0.00008,
            ],
            [
                0.00112, 0.00039, 0.00024, 0.00011, 0.00035, 0.00022, 0.00011, 0.00006, 0.00010,
                0.00005, 0.00004,
            ],
        ],
        phase_deg: [
            [
                -63.7, -33.2, -85.2, -31.1, -67.3, -152.9, -69.5, 160.2, 6.0, 3.1, 1.5,
            ],
            [
                57.1, 86.2, 34.0, 88.5, 92.3, 12.1, 89.4, -27.5, -173.4, -176.2, -178.1,
            ],
            [
                64.2, 95.3, 41.6, 97.2, 54.8, -45.2, 51.3, -98.1, 15.2, 9.8, 4.1,
            ],
        ],
    };
    let ocean_disp = ocean_tide_loading_rtklib(&receiver, 2024, 6, 15, 12.5, &blq).unwrap();

    let format_spp = |sol: &RtklibSppSolution| {
        json!({
            "position_m": hv(&sol.position_m),
            "gps_clock_s": h(sol.gps_clock_s),
            "inter_system_clock_s": hv(&sol.inter_system_clock_s),
            "iterations": sol.iterations,
            "chi_square": h(sol.chi_square),
            "used_satellites": sol.used_satellites.iter().map(ToString::to_string).collect::<Vec<_>>(),
            "residuals_m": hv(&sol.residuals_m),
            "variances_m2": hv(&sol.variances_m2),
            "excluded": sol.excluded.map(|s| s.to_string()),
            "dop": hv(&[sol.dop.gdop, sol.dop.pdop, sol.dop.hdop, sol.dop.vdop, sol.dop.tdop]),
        })
    };

    json!({
        "epoch": {
            "e0_parts": [e0.parts().0, h(e0.parts().1)],
            "e1_parts": [e1.parts().0, h(e1.parts().1)],
            "e_civil_parts": [e_civil.parts().0, h(e_civil.parts().1)],
            "seconds_since": h(e1.seconds_since(e0)),
        },
        "sp3": {
            "position_m": hv(&pos_state.position.as_array()),
            "velocity_m_s": hv(&pos_state.velocity.unwrap().as_array()),
            "clock_s": h(pos_state.clock_s.unwrap()),
            "clock_rate_s_s": h(pos_state.clock_rate_s_s.unwrap()),
            "tx_epoch_parts": [tx_epoch.parts().0, h(tx_epoch.parts().1)],
            "tx_position_m": hv(&tx_state.position.as_array()),
            "tx_clock_s": h(tx_state.clock_s.unwrap()),
        },
        "spp": {
            "defaults": {
                "elevation_mask_rad": h(spp_defaults.elevation_mask_rad),
                "fault_exclusion": default_exclusion,
            },
            "observations": observations.iter().map(|o| json!([o.satellite_id.to_string(), h(o.pseudorange_m)])).collect::<Vec<_>>(),
            "rx_epoch_parts": [rx_epoch.parts().0, h(rx_epoch.parts().1)],
            "nominal": format_spp(&spp_sol),
            "excluded_always": format_spp(&excl_sol),
        },
        "azel": azels.iter().map(|pair| hv(pair)).collect::<Vec<_>>(),
        "checked_azel": checked_azels,
        "coincident_azel": { "kind": "invalid_input", "field": field, "reason": reason },
        "dop_0": hv(&[dop_0.gdop, dop_0.pdop, dop_0.hdop, dop_0.vdop, dop_0.tdop]),
        "dop_10": hv(&[dop_10.gdop, dop_10.pdop, dop_10.hdop, dop_10.vdop, dop_10.tdop]),
        "ocean_tide_m": hv(&ocean_disp),
        "arg2_m": hv(&sidereon_core::tides::ocean_tide_loading_arg2(&receiver, 2024, 6, 15, 12.5, &blq).unwrap()),
    })
}

fn araim_section() -> Value {
    let receiver = Wgs84Geodetic::new(0.85, 0.15, 100.0).unwrap();
    let unit = |x: f64, y: f64, z: f64| {
        let n = (x * x + y * y + z * z).sqrt();
        LineOfSight::new(x / n, y / n, z / n)
    };
    let rows = vec![
        AraimRow {
            id: "G01".parse().unwrap(),
            line_of_sight: unit(0.6, 0.3, 0.7),
            system: GnssSystem::Gps,
            elevation_rad: 0.7,
        },
        AraimRow {
            id: "G02".parse().unwrap(),
            line_of_sight: unit(-0.5, 0.5, 0.7),
            system: GnssSystem::Gps,
            elevation_rad: 0.65,
        },
        AraimRow {
            id: "G03".parse().unwrap(),
            line_of_sight: unit(0.2, -0.7, 0.68),
            system: GnssSystem::Gps,
            elevation_rad: 0.6,
        },
        AraimRow {
            id: "G04".parse().unwrap(),
            line_of_sight: unit(-0.6, -0.4, 0.68),
            system: GnssSystem::Gps,
            elevation_rad: 0.55,
        },
        AraimRow {
            id: "G05".parse().unwrap(),
            line_of_sight: unit(0.1, 0.1, 0.99),
            system: GnssSystem::Gps,
            elevation_rad: 1.2,
        },
        AraimRow {
            id: "E01".parse().unwrap(),
            line_of_sight: unit(0.7, -0.2, 0.68),
            system: GnssSystem::Galileo,
            elevation_rad: 0.72,
        },
        AraimRow {
            id: "E02".parse().unwrap(),
            line_of_sight: unit(-0.3, 0.7, 0.65),
            system: GnssSystem::Galileo,
            elevation_rad: 0.62,
        },
        AraimRow {
            id: "E03".parse().unwrap(),
            line_of_sight: unit(-0.7, -0.1, 0.7),
            system: GnssSystem::Galileo,
            elevation_rad: 0.68,
        },
        AraimRow {
            id: "E04".parse().unwrap(),
            line_of_sight: unit(0.2, 0.65, 0.73),
            system: GnssSystem::Galileo,
            elevation_rad: 0.75,
        },
        AraimRow {
            id: "E05".parse().unwrap(),
            line_of_sight: unit(-0.1, -0.7, 0.7),
            system: GnssSystem::Galileo,
            elevation_rad: 0.66,
        },
    ];
    let geometry = AraimGeometry {
        rows,
        receiver,
        clock_systems: vec![GnssSystem::Gps, GnssSystem::Galileo],
        ut1_degraded: None,
    };
    let ism = Ism {
        constellations: vec![
            ConstellationIsm {
                system: GnssSystem::Gps,
                p_const: 1.0e-4,
                default_sat: SatelliteIsmModel {
                    sigma_ura_m: 1.0,
                    sigma_ure_m: 0.5,
                    effective_sigma_int_m: Some(1.0),
                    effective_sigma_acc_m: Some(0.5),
                    b_nom_m: 0.75,
                    p_sat: 1.0e-5,
                },
            },
            ConstellationIsm {
                system: GnssSystem::Galileo,
                p_const: 1.0e-4,
                default_sat: SatelliteIsmModel {
                    sigma_ura_m: 1.0,
                    sigma_ure_m: 0.5,
                    effective_sigma_int_m: Some(1.0),
                    effective_sigma_acc_m: Some(0.5),
                    b_nom_m: 0.75,
                    p_sat: 1.0e-5,
                },
            },
        ],
        satellites: Vec::new(),
    };
    let allocation = IntegrityAllocation {
        phmi_total: 1.0e-7,
        phmi_vert: 9.8e-8,
        phmi_hor: 2.0e-9,
        pfa_vert: 3.9e-6,
        pfa_hor: 9.0e-8,
        p_threshold_unmonitored: 8.0e-8,
        max_fault_order: 2,
        p_emt: 1.0e-5,
    };
    let status_label = |status: FaultModeStatus| match status {
        FaultModeStatus::Monitored => "monitored",
        FaultModeStatus::Unmonitorable => "unmonitorable",
        FaultModeStatus::RemovedInAllocation => "removed_in_allocation",
        _ => unreachable!(),
    };
    let run = |alg: AraimAlgorithm| {
        let detailed = araim_detailed(&geometry, &ism, &allocation, alg).unwrap();
        let simple = araim_with_algorithm(&geometry, &ism, &allocation, alg).unwrap();
        assert_eq!(detailed.result, simple);
        json!({
            "hpl_m": h(detailed.result.hpl_m),
            "vpl_m": h(detailed.result.vpl_m),
            "emt_m": h(detailed.result.emt_m),
            "p_unmonitored": h(detailed.result.p_unmonitored),
            "available": detailed.result.available,
            "mode_statuses": detailed.mode_statuses.iter().copied().map(status_label).collect::<Vec<_>>(),
        })
    };
    let small_geometry = AraimGeometry {
        rows: geometry.rows[..5].to_vec(),
        receiver,
        clock_systems: vec![GnssSystem::Gps],
        ut1_degraded: None,
    };
    let small_ism = Ism {
        constellations: vec![ism.constellations[0]],
        satellites: Vec::new(),
    };
    let small_alloc = IntegrityAllocation {
        phmi_total: 1.0e-4,
        phmi_vert: 9.0e-5,
        phmi_hor: 1.0e-5,
        pfa_vert: 3.9e-6,
        pfa_hor: 9.0e-8,
        p_threshold_unmonitored: 1.0e-12,
        max_fault_order: 2,
        p_emt: 1.0e-5,
    };
    let small_detailed = araim_detailed(
        &small_geometry,
        &small_ism,
        &small_alloc,
        AraimAlgorithm::Conservative,
    )
    .unwrap();
    let capped_allocation = IntegrityAllocation {
        max_fault_order: 0,
        ..allocation
    };
    let capped = araim(&geometry, &ism, &capped_allocation).unwrap();
    json!({
        "conservative": run(AraimAlgorithm::Conservative),
        "add_first_pass": run(AraimAlgorithm::AddFirstPass),
        "maast_automatic": run(AraimAlgorithm::MaastAutomatic),
        "capped_default": {
            "fault_modes": capped.fault_modes.len(),
            "p_unmonitored": h(capped.p_unmonitored),
        },
        "small_statuses": small_detailed.mode_statuses.iter().copied().map(status_label).collect::<Vec<_>>(),
    })
}

fn chi2_section() -> Value {
    json!({
        "inv_acc_095_4": h(chi2_inv_accurate(0.95, 4).unwrap()),
        "isf_acc_005_4": h(chi2_isf_accurate(0.05, 4).unwrap()),
        "inv_ceph_095_4": h(chi2_inv_cephes(0.95, 4).unwrap()),
        "isf_ceph_005_4": h(chi2_isf_cephes(0.05, 4).unwrap()),
        "isf_acc_tail": h(chi2_isf_accurate(1.0e-300, 5).unwrap()),
        "isf_ceph_tail": h(chi2_isf_cephes(1.0e-300, 5).unwrap()),
        "inv_acc_tail": h(chi2_inv_accurate(1.0e-300, 5).unwrap()),
        "inv_ceph_tail": h(chi2_inv_cephes(1.0e-300, 5).unwrap()),
    })
}

fn attitude_section() -> Value {
    let gravity = ZonalHarmonics::earth();
    let turn_orbit = EcksteinHechlerPropagator::from_mean_elements(
        0.0,
        CircularElements {
            a_km: 26560.0,
            ex: 0.0,
            ey: 0.0,
            i_rad: 0.409,
            raan_rad: 0.0,
            mean_latitude_argument_rad: 4.9,
        },
        &gravity,
    )
    .unwrap();
    let traj = OrbitAttitudeTrajectory::from_eckstein_hechler(&turn_orbit);
    let gps_iir = GnssAttitudeLaw::for_block(GnssBlock::GpsIIR, None).unwrap();
    let galileo_rate = GnssAttitudeLaw::GalileoIovYawRate {
        yaw_rate_rad_s: 0.002,
    };

    let mode_label = |mode: AttitudeMode| match mode {
        AttitudeMode::Nominal => "nominal",
        AttitudeMode::NoonTurn => "noon_turn",
        AttitudeMode::MidnightTurn => "midnight_turn",
        AttitudeMode::Shadow => "shadow",
        AttitudeMode::OrbitNormal => "orbit_normal",
        AttitudeMode::ModifiedYawSteering => "modified_yaw_steering",
        other => panic!("unexpected AttitudeMode: {other:?}"),
    };
    let format_eval = |e: GnssAttitudeEvaluation| {
        json!({
            "mode": mode_label(e.mode),
            "yaw_rad": h(e.yaw_rad),
            "nominal_yaw_rad": e.nominal_yaw_rad.map(h),
            "beta_rad": h(e.beta_rad),
            "orbit_angle_rad": e.orbit_angle_rad.map(h),
            "body_x": hv(&e.body_x),
            "body_y": hv(&e.body_y),
            "body_z": hv(&e.body_z),
            "dyb": e.dyb.map(|dyb| json!({
                "d": hv(&dyb.d),
                "y": hv(&dyb.y),
                "b": hv(&dyb.b),
            })),
        })
    };

    let geo = gnss_attitude_with_turn_timing(&gps_iir, &traj, 0.0, TurnTiming::Geometric).unwrap();
    assert!(geo.dyb.is_some());
    let single =
        gnss_attitude_with_turn_timing(&gps_iir, &traj, 0.0, TurnTiming::OrekitSingleEpoch)
            .unwrap();
    let gal_eval =
        gnss_attitude_with_turn_timing(&galileo_rate, &traj, 0.0, TurnTiming::OrekitSingleEpoch)
            .unwrap();

    let seq_epochs = [-600.0, 0.0, 400.0, 800.0];
    let mut provider = OrekitGnssAttitudeProvider::new(gps_iir);
    let seq_reused: Vec<Value> = seq_epochs
        .iter()
        .map(|&t| format_eval(provider.attitude(&traj, t).unwrap()))
        .collect();
    let seq_single: Vec<Value> = seq_epochs
        .iter()
        .map(|&t| {
            format_eval(
                gnss_attitude_with_turn_timing(&gps_iir, &traj, t, TurnTiming::OrekitSingleEpoch)
                    .unwrap(),
            )
        })
        .collect();

    let sun0 = sun_moon_gcrs_at_tdb_seconds(0.0).unwrap().sun;
    let r0_km = sun0.map(|v| (v / 1000.0) * 2.0_f64.powi(-13));
    let v0_km_s = [-r0_km[1] * 1.0e-4, r0_km[0] * 1.0e-4, 0.0];
    let mut dense_opts = IntegratorOptions::default();
    dense_opts.method = Some(IntegrationMethod::DormandPrince54);
    dense_opts.dense_output = true;
    let radial_dense = StatePropagator::new(
        0.0,
        r0_km,
        v0_km_s,
        ForceModelKind::two_body(),
        IntegratorKind::Dp54,
    )
    .with_options(dense_opts)
    .propagate_to(300.0)
    .unwrap()
    .dense
    .unwrap();
    let radial_traj = OrbitAttitudeTrajectory::from_dense_output(&radial_dense);
    let radial_eval = gnss_attitude_with_turn_timing(
        &GnssAttitudeLaw::OrbitNormal,
        &radial_traj,
        0.0,
        TurnTiming::OrekitSingleEpoch,
    )
    .unwrap();
    assert!(radial_eval.nominal_yaw_rad.is_none());
    assert!(radial_eval.dyb.is_none());

    json!({
        "geometric": format_eval(geo),
        "orekit_single": format_eval(single),
        "galileo_iov_yaw_rate": format_eval(gal_eval),
        "seq_epochs": hv(&seq_epochs),
        "seq_reused": seq_reused,
        "seq_single": seq_single,
        "radial_sun_r0_km": hv(&r0_km),
        "radial_sun_v0_km_s": hv(&v0_km_s),
        "radial_sun_eval": format_eval(radial_eval),
    })
}

fn eclipse_srp_section() -> Value {
    let sun = [149_597_870_700.0, 0.0, 0.0];
    let sat_umbra = [-7_000_000.0, 0.0, 0.0];
    let sat_penumbra = [-10_000_000.0, 6_410_000.0, 0.0];
    let sat_sunlit = [7_000_000.0, 0.0, 0.0];
    let moon_eclipse = [384_400_000.0, 0.0, 0.0];
    let sat_lunar = [380_000_000.0, 1_500_000.0, 0.0];
    let moon_overlap = [-7_000_000.0 + 384_400_000.0, 6_410_000.0, 0.0];

    let srp_moon = SolarRadiationPressure::with_pressure_and_spacecraft(
        1.25,
        15.0,
        1200.0,
        4.56e-6,
        149_597_870_700.0,
    )
    .unwrap();
    let srp_no_moon = srp_moon.with_moon_eclipse(false);

    let acc_moon = srp_moon
        .acceleration_with_orekit_eclipse_m(sat_penumbra.into(), sun.into(), moon_overlap.into())
        .unwrap();
    let acc_no_moon = srp_no_moon
        .acceleration_with_orekit_eclipse_m(sat_penumbra.into(), sun.into(), moon_overlap.into())
        .unwrap();

    json!({
        "earth_umbra_sph": h(orekit_earth_lighting_ratio_m(sat_umbra, sun, EarthShadowModel::Spherical).unwrap()),
        "earth_penumbra_wgs84": h(orekit_earth_lighting_ratio_m(sat_penumbra, sun, EarthShadowModel::Wgs84Oblate).unwrap()),
        "earth_sunlit_sph": h(orekit_earth_lighting_ratio_m(sat_sunlit, sun, EarthShadowModel::Spherical).unwrap()),
        "moon_partial": h(orekit_moon_lighting_ratio_m(sat_lunar, sun, moon_eclipse).unwrap()),
        "earth_moon_lighting": h(orekit_earth_moon_lighting_ratio_m(sat_penumbra, sun, moon_overlap, EarthShadowModel::Wgs84Oblate).unwrap()),
        "earth_moon_shadow": h(orekit_earth_moon_shadow_fraction_m(sat_penumbra, sun, moon_overlap, EarthShadowModel::Wgs84Oblate).unwrap()),
        "srp_acc_moon": hv(&[acc_moon.x, acc_moon.y, acc_moon.z]),
        "srp_acc_no_moon": hv(&[acc_no_moon.x, acc_no_moon.y, acc_no_moon.z]),
    })
}

fn frames_section() -> Value {
    let ts = TimeScales::from_utc(2020, 6, 24, 12, 0, 0.0).unwrap();
    let vec = [7000.0, -1200.0, 3400.0];
    let to_mod = gcrs_to_mean_of_date_vector(vec, &ts).unwrap();
    let back_gcrs = mean_of_date_to_gcrs_vector(to_mod, &ts).unwrap();

    let station = GeodeticStationKm {
        latitude_deg: 51.4769,
        longitude_deg: -0.0005,
        altitude_km: 0.05,
    };
    let (az, el, rng) = itrs_to_topocentric_skyfield([4200.0, 1200.0, 5100.0], &station).unwrap();

    let rot_new = Iau2006Rotation::new(
        [2_459_024.5, 0.5],
        [2_459_024.5, 0.499_998],
        [1.0e-6, 1.5e-6],
    )
    .unwrap();
    let before = Iers2010EopSample {
        mjd_utc: 59_024,
        xp_arcsec: 0.12,
        yp_arcsec: 0.34,
        ut1_minus_utc_s: -0.21,
        lod_s: 0.0005,
        dx_arcsec: 0.0,
        dy_arcsec: 0.0,
        pole_rates_rad_s: None,
    };
    let after = Iers2010EopSample {
        mjd_utc: 59_025,
        xp_arcsec: 0.13,
        yp_arcsec: 0.35,
        ut1_minus_utc_s: -0.211,
        lod_s: 0.0005,
        dx_arcsec: 0.0,
        dy_arcsec: 0.0,
        pole_rates_rad_s: None,
    };
    let rot_utc = Iau2006Rotation::from_utc([2_459_024.5, 0.5], before, after).unwrap();
    let rot_upper = Iau2006Rotation::from_utc([2_459_025.5, 0.0], before, after).unwrap();
    let pre72_lo = Iers2010EopSample {
        mjd_utc: 38_761,
        xp_arcsec: 0.05,
        yp_arcsec: 0.15,
        ut1_minus_utc_s: 0.01,
        lod_s: 0.0,
        dx_arcsec: 0.0,
        dy_arcsec: 0.0,
        pole_rates_rad_s: None,
    };
    let pre72_hi = Iers2010EopSample {
        mjd_utc: 38_762,
        xp_arcsec: 0.06,
        yp_arcsec: 0.16,
        ut1_minus_utc_s: 0.008,
        lod_s: 0.0,
        dx_arcsec: 0.0,
        dy_arcsec: 0.0,
        pole_rates_rad_s: None,
    };
    let rot_pre72 = Iau2006Rotation::from_utc([2_438_761.5, 0.25], pre72_lo, pre72_hi).unwrap();

    let eop = Iers2010EarthOrientationProvider::new(vec![before, after]).unwrap();
    let orient = eop.orientation_at_utc_mjd(59_024, 43_200.0).unwrap();
    let gcrf_pos = orient
        .itrf_to_gcrf_position_m([4_500_000.0, 500_000.0, 4_500_000.0])
        .unwrap();

    let gcrf_pos_tdb = eop
        .orientation_at_tdb_seconds(646_272_000.0)
        .unwrap()
        .itrf_to_gcrf_position_m([4_500_000.0, 500_000.0, 4_500_000.0])
        .unwrap();

    json!({
        "gcrs_to_mod": hv(&to_mod),
        "mod_to_gcrs": hv(&back_gcrs),
        "topocentric_skyfield": hv(&[az, el, rng]),
        "iau_new": {
            "gcrs_to_cirs": hm3(*rot_new.gcrs_to_cirs_matrix()),
            "cirs_to_itrs": hm3(*rot_new.cirs_to_itrs_matrix()),
            "to_itrs": hv(&rot_new.to_itrs(vec)),
            "to_gcrs": hv(&rot_new.to_gcrs(vec)),
        },
        "iau_utc_to_itrs": hv(&rot_utc.to_itrs(vec)),
        "iau_upper_to_gcrs": hv(&rot_upper.to_gcrs(vec)),
        "iau_pre72_to_itrs": hv(&rot_pre72.to_itrs(vec)),
        "itrf_to_gcrf_position_m": hv(&gcrf_pos),
        "itrf_to_gcrf_position_at_tdb_m": hv(&gcrf_pos_tdb),
    })
}

fn analytic_gravity_scoring_section(fixtures: &Path) -> Value {
    let gravity = ZonalHarmonics::earth();
    let mean_kep = KeplerianElements {
        a_km: 7000.0,
        e: 0.03,
        i_rad: 0.7,
        arg_perigee_rad: 0.2,
        raan_rad: 0.3,
        mean_anomaly_rad: 0.4,
    };
    let prop_from_mean = BrouwerLyddanePropagator::from_mean_elements_with_orekit_terms(
        0.0, mean_kep, &gravity, 1e-17,
    )
    .unwrap();
    let s0 = prop_from_mean.propagate(0.0).unwrap();
    let s600 = prop_from_mean.propagate(600.0).unwrap();
    let prop_from_state = BrouwerLyddanePropagator::new_with_orekit_terms(
        &s0,
        &gravity,
        1e-17,
        MeanConversionOptions::BROUWER_LYDDANE_DEFAULT,
    )
    .unwrap();
    let mean_conv = brouwer_lyddane_mean_elements_with_orekit_terms(
        &s0,
        &gravity,
        MeanConversionOptions::BROUWER_LYDDANE_DEFAULT,
    )
    .unwrap();
    let osc_conv =
        brouwer_lyddane_osculating_elements_with_orekit_terms(&mean_kep, &gravity).unwrap();

    let gfc = "\
begin_of_head ================================================
product_type               gravity_field
modelname                  TEST_SI
earth_gravity_constant     3.9860044150e+14
radius                     6.3781363000e+06
max_degree                 2
errors                     no
norm                       fully_normalized
tide_system                tide_free
end_of_head ==================================================
gfc 0 0 1.0 0.0
gfc 1 0 0.0 0.0
gfc 1 1 0.0 0.0
gfc 2 0 -4.84165371736e-04 0.0
gfc 2 1 0.0 0.0
gfc 2 2 2.43914352398e-06 -1.40016683654e-06
";
    let field = IcgemGravityField::parse(gfc).unwrap();
    let shg = field.gravity(2, 2).unwrap();
    let (pot_si, acc_si) = shg
        .body_fixed_perturbation_at_si([6_800_000.0, 1_200_000.0, 2_100_000.0], 0.0)
        .unwrap();

    let tnw = tnw_components(
        [1.5, -2.25, 0.75],
        [15_000_000.0, 20_000_000.0, 5_000_000.0],
        [-2_200.0, 1_900.0, 2_400.0],
    )
    .unwrap();

    let reference = Sp3::parse(
        &std::fs::read(fixtures.join("sp3/IGS0OPSFIN_20261200945_02H30M_15M_ORB.SP3")).unwrap(),
    )
    .unwrap();
    let sat: GnssSatelliteId = "G01".parse().unwrap();
    let origin = Instant::from_nanos(
        TimeScale::Gpst,
        (j2000_seconds(2026, 4, 30, 9, 45, 0.0) as i128) * 1_000_000_000,
    );
    let traj_samples: Vec<_> = (0..reference.epoch_count())
        .map(|idx| {
            let st = reference.state(sat, idx).unwrap();
            let pos = st.position.as_array();
            TrajectorySample {
                satellite: sat,
                epoch: reference.epochs[idx],
                position_ecef_m: [pos[0] + 1.0, pos[1] - 0.5, pos[2] + 0.25],
                clock_s: st.clock_s,
            }
        })
        .collect();
    let source = OrbitTrajectory::new(
        reference.header.coordinate_system.clone(),
        origin,
        traj_samples,
    )
    .unwrap();
    let eop_rows = [
        Iers2010EopSample {
            mjd_utc: 61_159,
            xp_arcsec: 0.1,
            yp_arcsec: 0.3,
            ut1_minus_utc_s: 0.04,
            lod_s: 0.0001,
            dx_arcsec: 0.0002,
            dy_arcsec: -0.0001,
            pole_rates_rad_s: None,
        },
        Iers2010EopSample {
            mjd_utc: 61_161,
            xp_arcsec: 0.12,
            yp_arcsec: 0.31,
            ut1_minus_utc_s: 0.041,
            lod_s: 0.0002,
            dx_arcsec: 0.0003,
            dy_arcsec: -0.0002,
            pole_rates_rad_s: None,
        },
    ];
    let eop = Iers2010EarthOrientationProvider::new(eop_rows.to_vec()).unwrap();
    let options_inertial = OrbitScoreOptions::new(vec![-1.0, 9000.0]);
    let hermite_inertial =
        score_orbit_with_earth_orientation(&source, &reference, &[sat], &options_inertial, &eop)
            .unwrap();
    let mut options_ef = OrbitScoreOptions::new(vec![-1.0, 9000.0]);
    options_ef.triad = TriadVelocity::EarthFixed;
    let hermite_ef =
        score_orbit_with_hermite_reference(&source, &reference, &[sat], &options_ef, None).unwrap();

    let kep_arr = |k: KeplerianElements| {
        hv(&[
            k.a_km,
            k.e,
            k.i_rad,
            k.arg_perigee_rad,
            k.raan_rad,
            k.mean_anomaly_rad,
        ])
    };
    json!({
        "bl_orekit": {
            "s0": [hv(&s0.position_array()), hv(&s0.velocity_array())],
            "s600": [hv(&s600.position_array()), hv(&s600.velocity_array())],
            "from_state_mean": kep_arr(prop_from_state.mean_elements()),
            "mean_iterations": mean_conv.iterations,
            "mean_elements": kep_arr(mean_conv.elements),
            "osc_elements": kep_arr(osc_conv),
        },
        "gravity_si": {
            "potential": h(pot_si),
            "acceleration": hv(&acc_si),
        },
        "tnw": hv(&tnw),
        "eop_rows": eop_rows.iter().map(|row| json!({
            "mjd_utc": row.mjd_utc,
            "xp_arcsec": h(row.xp_arcsec),
            "yp_arcsec": h(row.yp_arcsec),
            "ut1_minus_utc_s": h(row.ut1_minus_utc_s),
            "lod_s": h(row.lod_s),
            "dx_arcsec": h(row.dx_arcsec),
            "dy_arcsec": h(row.dy_arcsec)
        })).collect::<Vec<_>>(),
        "hermite_inertial_bin": {
            "radial_rms": h(hermite_inertial.per_satellite[0].bins[0].radial.unwrap().rms_m),
            "transverse_rms": h(hermite_inertial.per_satellite[0].bins[0].transverse.unwrap().rms_m),
            "normal_rms": h(hermite_inertial.per_satellite[0].bins[0].normal.unwrap().rms_m),
            "rms_3d": h(hermite_inertial.per_satellite[0].bins[0].orbit_3d.unwrap().rms_m),
        },
        "hermite_ef_bin": {
            "radial_rms": h(hermite_ef.per_satellite[0].bins[0].radial.unwrap().rms_m),
            "transverse_rms": h(hermite_ef.per_satellite[0].bins[0].transverse.unwrap().rms_m),
            "normal_rms": h(hermite_ef.per_satellite[0].bins[0].normal.unwrap().rms_m),
        },
    })
}

fn fits_and_reduced_orbit_section(fixtures: &Path) -> Value {
    let initial = CartesianState::new(0.0, [7000.0, 0.0, 0.0], [0.0, 7.5, 0.5]);
    let mut dp853_opts = IntegratorOptions::default();
    dp853_opts.method = Some(IntegrationMethod::DormandPrince853);
    let prop_dp853 = StatePropagator::new(
        0.0,
        initial.position_array(),
        initial.velocity_array(),
        ForceModelKind::two_body(),
        IntegratorKind::Dp54,
    )
    .with_options(dp853_opts);
    let dp853_state = prop_dp853.propagate_to(300.0).unwrap().final_state;

    let epoch_seconds = [0, 120, 240, 360, 480];
    let sample_states = prop_dp853.ephemeris(&epoch_seconds.map(f64::from)).unwrap();
    let samples: Vec<_> = sample_states
        .iter()
        .zip(epoch_seconds)
        .map(|(st, sec)| InertialPositionSample {
            epoch: Instant::from_nanos(TimeScale::Tdb, i128::from(sec) * 1_000_000_000),
            position_gcrf_m: st.position_array().map(|v| v * 1000.0),
        })
        .collect();

    let qr_defaults = NormalizedQrOptions::default();
    let mut qr_opts = qr_defaults.clone();
    qr_opts.position_tolerance_m = Some(1.0e-6);
    let mut fit_opts = OrbitParameterFitOptions::default();
    fit_opts.force_model = ForceModelKind::two_body();
    fit_opts.estimator = OrbitParameterEstimator::NormalizedQr(qr_opts);
    let formal_fit = fit_inertial_orbit_parameters_with_formal_covariance(
        &samples,
        "G01".parse().unwrap(),
        None,
        &fit_opts,
    )
    .unwrap();
    let formal_cov = formal_fit.formal_covariance.as_ref().unwrap();

    let zero_dof = fit_inertial_orbit_parameters_with_formal_covariance(
        &samples[..2],
        "G01".parse().unwrap(),
        None,
        &fit_opts,
    )
    .unwrap();
    let zero_dof_cov = zero_dof.formal_covariance.as_ref().unwrap();

    let sp3 = Sp3::parse(
        &std::fs::read(fixtures.join("sp3/IGS0OPSFIN_20261200945_02H30M_15M_ORB.SP3")).unwrap(),
    )
    .unwrap();
    let eop = Iers2010EarthOrientationProvider::new(vec![
        Iers2010EopSample {
            mjd_utc: 61_159,
            xp_arcsec: 0.0,
            yp_arcsec: 0.0,
            ut1_minus_utc_s: 0.0,
            lod_s: 0.0,
            dx_arcsec: 0.0,
            dy_arcsec: 0.0,
            pole_rates_rad_s: None,
        },
        Iers2010EopSample {
            mjd_utc: 61_161,
            xp_arcsec: 0.0,
            yp_arcsec: 0.0,
            ut1_minus_utc_s: 0.0,
            lod_s: 0.0,
            dx_arcsec: 0.0,
            dy_arcsec: 0.0,
            pole_rates_rad_s: None,
        },
    ])
    .unwrap();
    let mut sp3_opts = OrbitParameterFitOptions::default();
    sp3_opts.force_model = ForceModelKind::two_body();
    let sp3_formal = fit_sp3_ecef_orbit_parameters_with_formal_covariance(
        &sp3,
        "G01".parse().unwrap(),
        &eop,
        None,
        &sp3_opts,
    )
    .unwrap();
    let sp3_cov = sp3_formal.formal_covariance.as_ref().unwrap();

    let ref_epoch = CalendarEpoch::new(2026, 4, 30, 10, 0, 0.0);
    let truth_elements = Elements {
        model: Model::EccentricSecular,
        epoch: ref_epoch,
        a_m: 26_560_000.0,
        e: 0.01,
        i_rad: 0.96,
        raan_rad: 1.2,
        raan_rate_rad_s: -1.4e-8,
        raan_rate_j2_rad_s: 0.0,
        arg_lat_rad: 0.4,
        mean_motion_rad_s: 1.4585e-4,
        h: 0.006,
        k: 0.008,
        arg_perigee_rad: 0.006_f64.atan2(0.008),
    };
    let offsets = [0.0, 900.0, 1800.0, 2700.0, 3600.0, 4500.0, 5400.0, 6300.0];
    let gcrs_samples: Vec<(f64, [f64; 3])> = offsets
        .iter()
        .map(|&dt| {
            let (pos, _) =
                position_velocity_gcrs_at_offset(&truth_elements, dt, TimeScale::Utc).unwrap();
            (dt, pos)
        })
        .collect();
    let mut perturbed = truth_elements;
    perturbed.a_m += 200.0;
    perturbed.i_rad += 1.0e-5;
    perturbed.h += 1.0e-5;
    let scales = [
        1.0e5, 1.0e-3, 1.0e-3, 1.0e-9, 1.0e-3, 1.0e-3, 1.0e-3, 1.0e-7,
    ];
    let mut trf_opts = SolveOptions::default();
    trf_opts.max_nfev = 200;
    let fitted_gcrs = fit_gcrs_trust_region(
        &gcrs_samples,
        &perturbed,
        TimeScale::Utc,
        &scales,
        &trf_opts,
        &NetlibNumerics,
    )
    .unwrap();
    let (eval_pos, eval_vel) =
        position_velocity_gcrs_at_offset(&fitted_gcrs.elements, 1234.5, TimeScale::Utc).unwrap();

    let mut fit_results = Vec::new();
    for (estimator_name, estimator) in [
        ("normalized_qr", OrbitParameterEstimator::default()),
        ("column_scaled", OrbitParameterEstimator::ColumnScaled),
    ] {
        for (method_name, method, integrator) in [
            ("default", None, IntegratorKind::Dp54),
            ("legacy_rk4", None, IntegratorKind::Rk4),
            (
                "runge_kutta_4",
                Some(IntegrationMethod::RungeKutta4),
                IntegratorKind::Dp54,
            ),
            (
                "dormand_prince_54",
                Some(IntegrationMethod::DormandPrince54),
                IntegratorKind::Rk4,
            ),
            (
                "dormand_prince_853",
                Some(IntegrationMethod::DormandPrince853),
                IntegratorKind::Rk4,
            ),
        ] {
            let mut options = OrbitParameterFitOptions::default();
            options.force_model = ForceModelKind::two_body();
            options.estimator = estimator.clone();
            options.integrator = integrator;
            if method.is_some() {
                options.integrator_options = IntegratorOptions::default();
                options.integrator_options.method = method;
            }
            let formal = fit_inertial_orbit_parameters_with_formal_covariance(
                &samples,
                "G01".parse().unwrap(),
                None,
                &options,
            )
            .unwrap();
            let fit = formal.fit;
            fit_results.push(json!({
                "estimator": estimator_name,
                "method": method_name,
                "iterations": fit.iterations,
                "evaluations": formal.evaluations,
                "initial_epoch_tdb_seconds": h(fit.initial_state.epoch_tdb_seconds),
                "initial_position_km": hv(&fit.initial_state.position_array()),
                "initial_velocity_km_s": hv(&fit.initial_state.velocity_array()),
            }));
        }
    }

    json!({
        "dp853_state": [hv(&dp853_state.position_array()), hv(&dp853_state.velocity_array())],
        "normalized_qr_defaults": {
            "position_scale_m": h(qr_defaults.position_scale_m),
            "position_tolerance_m": qr_defaults.position_tolerance_m.map(h),
            "qr_threshold": h(qr_defaults.qr_threshold),
            "covariance_threshold": h(qr_defaults.covariance_threshold),
            "max_evaluations": qr_defaults.max_evaluations,
            "force_parameter_scales": qr_defaults.force_parameter_scales.iter()
                .map(|(name, value)| (name, h(*value))).collect::<BTreeMap<_, _>>(),
        },
        "orbit_parameter_fit_integrators": fit_results,
        "reduced_orbit_sp3": reduced_orbit_sp3(fixtures),
        "inertial_samples": samples.iter().map(|s| hv(&s.position_gcrf_m)).collect::<Vec<_>>(),
        "inertial_formal": {
            "evaluations": formal_fit.evaluations,
            "matrix": (0..formal_cov.matrix.nrows())
                .map(|r| {
                    (0..formal_cov.matrix.ncols())
                        .map(|c| h(formal_cov.matrix[(r, c)]))
                        .collect::<Vec<_>>()
                })
                .collect::<Vec<_>>(),
            "correlation": (0..formal_cov.correlation.nrows())
                .map(|r| {
                    (0..formal_cov.correlation.ncols())
                        .map(|c| h(formal_cov.correlation[(r, c)]))
                        .collect::<Vec<_>>()
                })
                .collect::<Vec<_>>(),
            "variance_factor": formal_cov.variance_factor.map(h),
            "degrees_of_freedom": formal_cov.degrees_of_freedom,
            "sigma_x_km": h(formal_fit.sigma("x_km").unwrap()),
            "corr_x_vx": h(formal_fit.correlation("x_km", "vx_km_s").unwrap()),
        },
        "zero_dof": {
            "evaluations": zero_dof.evaluations,
            "variance_factor": zero_dof_cov.variance_factor.map(h),
            "degrees_of_freedom": zero_dof_cov.degrees_of_freedom,
            "sigma_x_km": h(zero_dof.sigma("x_km").unwrap()),
        },
        "sp3_formal": {
            "evaluations": sp3_formal.evaluations,
            "degrees_of_freedom": sp3_cov.degrees_of_freedom,
            "variance_factor": sp3_cov.variance_factor.map(h),
            "sigma_x_km": h(sp3_formal.sigma("x_km").unwrap()),
            "corr_x_y": h(sp3_formal.correlation("x_km", "y_km").unwrap()),
        },
        "reduced_orbit_gcrs": {
            "fitted": hv(&[
                fitted_gcrs.elements.a_m,
                fitted_gcrs.elements.i_rad,
                fitted_gcrs.elements.raan_rad,
                fitted_gcrs.elements.raan_rate_rad_s,
                fitted_gcrs.elements.h,
                fitted_gcrs.elements.k,
                fitted_gcrs.elements.arg_lat_rad,
                fitted_gcrs.elements.mean_motion_rad_s,
                fitted_gcrs.stats.rms_m,
                fitted_gcrs.stats.max_m,
            ]),
            "eval_pos_m": hv(&eval_pos),
            "eval_vel_m_s": hv(&eval_vel),
        },
    })
}

fn reduced_orbit_sp3(fixtures: &Path) -> Value {
    let sp3 = Sp3::parse(
        &std::fs::read(fixtures.join("sp3/GRG0MGXFIN_20201760000_01D_15M_ORB.SP3")).unwrap(),
    )
    .unwrap();
    let samples = |sat: GnssSatelliteId| {
        (0..25)
            .map(|index| {
                let hour = index / 4;
                let minute = (index % 4) * 15;
                let epoch = CalendarEpoch::new(2020, 6, 24, hour, minute, 0.0);
                let (whole, fraction) = split_julian_date(2020, 6, 24, hour, minute, 0.0);
                let instant = Instant::from_julian_date(
                    TimeScale::Gpst,
                    JulianDateSplit::new(whole, fraction).unwrap(),
                );
                let [x, y, z] = sp3.position(sat, instant).unwrap().position.as_array();
                EcefSample::new(epoch, x, y, z)
            })
            .collect::<Vec<_>>()
    };
    let circular = fit(&samples("E01".parse().unwrap()), TimeScale::Gpst).unwrap();
    let eccentric = fit_with_model(
        &samples("G21".parse().unwrap()),
        TimeScale::Gpst,
        Model::EccentricSecular,
    )
    .unwrap();
    let encode = |orbit: ReducedOrbit| {
        let e = orbit.elements;
        json!({
            "elements": hv(&[
                e.a_m, e.e, e.i_rad, e.raan_rad, e.raan_rate_rad_s, e.raan_rate_j2_rad_s,
                e.arg_lat_rad, e.mean_motion_rad_s, e.h, e.k, e.arg_perigee_rad,
            ]),
            "rms_m": h(orbit.stats.rms_m),
            "max_m": h(orbit.stats.max_m),
            "n_samples": orbit.stats.n_samples,
        })
    };

    json!({
        "circular": encode(circular),
        "eccentric": encode(eccentric),
    })
}

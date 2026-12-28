//! Core-reference goldens for request-field coverage across IONEX height,
//! emission media batches, SPP/DGNSS/FDE/static solve inputs & policies,
//! troposphere models, covariance transport, TCA single-side covariance,
//! decay integrator options, RINEX SPP, pass mask/tolerance, and observables.

use std::collections::{BTreeMap, BTreeSet};

use serde_json::{json, Value};
use sidereon_core::astro::conjunction::PcMethod;
use sidereon_core::astro::covariance::Covariance6;
use sidereon_core::astro::forces::DragParameters;
use sidereon_core::astro::frames::transforms::itrs_to_geodetic_compute;
use sidereon_core::astro::passes::{
    find_passes_for_satellite, GroundStation, PassFinderOptions, UtcInstant,
};
use sidereon_core::astro::propagator::decay::{estimate_decay, DecayConfig};
use sidereon_core::astro::propagator::{
    CovarianceFrame, CovariancePropagationOptions, ForceModelKind, IntegrationMethod,
    IntegratorKind, IntegratorOptions, LabeledCovariance6, PropagationForceModel, StatePropagator,
};
use sidereon_core::astro::sgp4::{JulianDate, OpsMode, Satellite};
use sidereon_core::astro::state::CartesianState;
use sidereon_core::astro::tca::{
    find_tca_conjunctions_between_tles, TcaFinderOptions, TcaPcOptions, TcaTle, TcaWindow,
    DEFAULT_TCA_POSITION_COVARIANCE_KM2,
};
use sidereon_core::astro::time::model::{Instant, JulianDateSplit, TimeScale};
use sidereon_core::astro::time::{civil, RtklibEpoch};
use sidereon_core::astro::tle;
use sidereon_core::atmosphere::ionosphere::{
    ionex_slant_delay, ionex_slant_delay_at_rtklib_epoch, ionex_slant_delay_with_policy,
    GalileoNequickCoeffs, Ionex, IonexCoveragePolicy, IonexSlantPolicy, IonoModel,
};
use sidereon_core::atmosphere::troposphere::{
    tropo_mapping, tropo_slant, tropo_zenith, tropo_zwd_delay_xyz, zwd_zenith_wet_delay,
    AltitudeClamp, MappingModel, Met, TropoModel, ZwdEpoch, ZwdProfile, ZwdSlantOptions,
};
use sidereon_core::bias::{BiasSet, ClockReferenceObservables};
use sidereon_core::constants::{DEG_TO_RAD, F_L2_HZ};
use sidereon_core::dgnss::{solve_position as dgnss_solve_position, CodeObservation};
use sidereon_core::ephemeris::{
    check_continuity, merge as sp3_merge, ContinuityOptions, EphemerisSource, EpochWindow,
    MergeOptions, Sp3, SpeedBound, StencilExtent,
};
use sidereon_core::observables::{
    emission_media_batch_at_j2000_s, j2000_seconds_from_split, predict, EmissionMediaBatchOptions,
    ObservableIonosphereCorrection, ObservableMediaOptions, ObservableTroposphereCorrection,
    PredictOptions,
};
use sidereon_core::positioning::{
    solve_spp_from_rinex_obs, solve_static, solve_with_policy, Corrections, KlobucharCoeffs,
    Observation, PseudorangeCode, QzssClock, ReceiverSolution, RobustConfig, SolveInputs,
    SolvePolicy, StaticEpoch, StaticSolveOptions, TroposphereModel,
};
use sidereon_core::ppp_corrections::{
    build as build_ppp_corrections, CivilDateTime, CodeBiasOptions, PppCorrectionEpoch,
    PppCorrectionObservation, PppCorrectionsOptions,
};
use sidereon_core::precise_positioning::{
    build_ppp_lookup, solve_float_epoch, FloatEpoch, FloatObservation, FloatSolveConfig,
    FloatSolveOptions, FloatState, MeasurementWeights, RangeCorrections, TroposphereOptions,
};
use sidereon_core::quality::{
    spp_robust_fde_driver, FdeOptions, FdeSppOptions, RaimOptions, RaimWeights,
    SolutionValidationOptions,
};
use sidereon_core::rinex::observations::{ObservationFile, SignalPolicy};
use sidereon_core::sbas::{
    give_variance_m2_for_givei, SbasIgp, SbasIonoGrid, SbasIonoVarianceModel,
};
use sidereon_core::{GnssSatelliteId, GnssSystem, Wgs84Geodetic};

use super::{goldens_dir, h, hv, source, write, Context, C_M_S, F_L1_HZ, MET};

const ISS_L1: &str = "1 25544U 98067A   24354.52609954  .00020888  00000-0  37042-3 0  9993";
const ISS_L2: &str = "2 25544  51.6393 213.2584 0006955  37.7614  87.9783 15.49970085000007";

const IRIDIUM_L1: &str = "1 24946U 97051C   09040.78448243 +.00000153 +00000-0 +47668-4 0  9994";
const IRIDIUM_L2: &str = "2 24946 086.3994 121.7028 0002288 085.1644 274.9812 14.34219863597336";
const COSMOS_L1: &str = "1 22675U 93036A   09040.49834364 -.00000001  00000-0  95251-5 0  9996";
const COSMOS_L2: &str = "2 22675 074.0355 019.4646 0016027 098.7014 261.5952 14.31135643817415";

const ZERO_KLOB: KlobucharCoeffs = KlobucharCoeffs {
    alpha: [0.0; 4],
    beta: [0.0; 4],
};

fn encode_solution(sol: &ReceiverSolution) -> Value {
    json!({
        "position_m": hv(&sol.position.as_array()),
        "rx_clock_s": h(sol.rx_clock_s),
        "outer_iterations": sol.metadata.outer_iterations,
        "converged": sol.metadata.converged,
        "status": format!("{:?}", sol.metadata.status),
        "used_sats": sol.used_sats.iter().map(|s| s.to_string()).collect::<Vec<_>>(),
    })
}

fn synthetic_obs_for_sp3(
    sp3: &Sp3,
    system: GnssSystem,
    max_prn: u8,
    rx: [f64; 3],
    t_rx: f64,
    take: usize,
) -> Vec<Observation> {
    let pred_opts = PredictOptions::default();
    let mut out = Vec::new();
    for prn in 1..=max_prn {
        let Ok(sat) = GnssSatelliteId::new(system, prn) else {
            continue;
        };
        if let Ok(pred) = predict(sp3, sat, rx, t_rx, pred_opts) {
            if pred.elevation_deg >= 15.0 {
                if let Some(clk) = pred.sat_clock_s {
                    let rel = match sp3.clock_relativity_s(sat, pred.transmit_time_j2000_s) {
                        sidereon_core::positioning::ClockRelativity::Term(r) => r,
                        sidereon_core::positioning::ClockRelativity::NotApplicable => 0.0,
                        sidereon_core::positioning::ClockRelativity::Unavailable => continue,
                    };
                    let pr = pred.geometric_range_m - C_M_S * (clk + rel);
                    out.push(Observation {
                        satellite_id: sat,
                        pseudorange_m: pr,
                    });
                    if out.len() >= take {
                        break;
                    }
                }
            }
        }
    }
    out
}

pub(crate) fn write_goldens(ctx: &Context) {
    let out = json!({
        "source": source(ctx, "core-reference goldens for request options and field coverage"),
        "ionex_height": ionex_height(ctx),
        "emission_media": emission_media(ctx),
        "spp_and_dgnss": spp_and_dgnss(ctx),
        "solve_policy": solve_policy(ctx),
        "robust_and_fde": robust_and_fde(ctx),
        "tropo_models": tropo_models(),
        "covariance_dp54": covariance_dp54(),
        "tca_single_side_cov": tca_single_side_cov(),
        "decay_config": decay_config(),
        "rinex_spp": rinex_spp(ctx),
        "passes_mask_tol": passes_mask_tol(),
        "sp3_explicit_max_speed": sp3_explicit_max_speed(ctx),
        "predict_options": predict_options(ctx),
        "static_options": static_options(ctx),
        "ppp_code_bias": ppp_code_bias(ctx),
    });
    write(&goldens_dir(ctx), "request_boundary_47.json", &out);
}

fn ionex_height(ctx: &Context) -> Value {
    let ionex_bytes =
        std::fs::read(ctx.fixtures.join("synthetic_2map_7x7.20i")).expect("ionex fixture");
    let ionex = Ionex::parse(&ionex_bytes).expect("parse ionex");
    let (jd_w, jd_f) = civil::split_julian_date(2020, 6, 24, 1, 0, 0.0);
    let instant = Instant::from_julian_date(
        TimeScale::Utc,
        JulianDateSplit::new(jd_w, jd_f).expect("split jd"),
    );
    let rtk_epoch = RtklibEpoch::from_civil(2020, 6, 24, 1, 0, 0.0).expect("rtklib epoch");

    let lat_deg = 40.0;
    let lon_deg = 0.0;
    let el_deg = 10.0;
    let az_deg = 0.0;

    let rx_0 = Wgs84Geodetic::new(lat_deg * DEG_TO_RAD, lon_deg * DEG_TO_RAD, 0.0).unwrap();
    let rx_3km = Wgs84Geodetic::new(lat_deg * DEG_TO_RAD, lon_deg * DEG_TO_RAD, 3000.0).unwrap();
    let rx_10km = Wgs84Geodetic::new(lat_deg * DEG_TO_RAD, lon_deg * DEG_TO_RAD, 10_000.0).unwrap();

    let d0 = ionex_slant_delay(
        &ionex,
        rx_0,
        el_deg * DEG_TO_RAD,
        az_deg * DEG_TO_RAD,
        instant,
        F_L1_HZ,
    )
    .unwrap();
    let d3 = ionex_slant_delay(
        &ionex,
        rx_3km,
        el_deg * DEG_TO_RAD,
        az_deg * DEG_TO_RAD,
        instant,
        F_L1_HZ,
    )
    .unwrap();
    let d10 = ionex_slant_delay(
        &ionex,
        rx_10km,
        el_deg * DEG_TO_RAD,
        az_deg * DEG_TO_RAD,
        instant,
        F_L1_HZ,
    )
    .unwrap();
    assert_ne!(d0.to_bits(), d3.to_bits());
    assert_ne!(d3.to_bits(), d10.to_bits());

    let eval_3 = ionex_slant_delay_with_policy(
        &ionex,
        rx_3km,
        el_deg * DEG_TO_RAD,
        az_deg * DEG_TO_RAD,
        instant,
        F_L1_HZ,
        IonexSlantPolicy::default(),
    )
    .unwrap();
    let rtk_3 = ionex_slant_delay_at_rtklib_epoch(
        &ionex,
        rx_3km,
        el_deg * DEG_TO_RAD,
        az_deg * DEG_TO_RAD,
        rtk_epoch,
        F_L1_HZ,
    )
    .unwrap();

    json!({
        "delay_0m": h(d0),
        "delay_3000m": h(d3),
        "delay_10000m": h(d10),
        "eval_3000m": h(eval_3.delay_m),
        "rtk_3000m": h(rtk_3),
    })
}

fn emission_media(ctx: &Context) -> Value {
    let sp3_bytes = std::fs::read(
        ctx.fixtures
            .join("sp3/GRG0MGXFIN_20201760000_01D_15M_ORB.SP3"),
    )
    .unwrap();
    let sp3 = Sp3::parse(&sp3_bytes).unwrap();
    let ionex_bytes = std::fs::read(ctx.fixtures.join("synthetic_2map_7x7.20i")).unwrap();
    let ionex = Ionex::parse(&ionex_bytes).unwrap();

    let rx = [5_054_601.5, -1_354_376.2, 3_637_935.0];
    let t_in = civil::j2000_seconds(2020, 6, 24, 1, 0, 0.0);
    let t_hold = civil::j2000_seconds(2020, 6, 24, 3, 0, 0.0);
    let sats = [
        GnssSatelliteId::new(GnssSystem::Gps, 5).unwrap(),
        GnssSatelliteId::new(GnssSystem::Gps, 7).unwrap(),
        GnssSatelliteId::new(GnssSystem::Gps, 13).unwrap(),
    ];
    let epochs_in = [t_in, t_in, t_in];
    let epochs_hold = [t_hold, t_hold, t_hold];

    let mut media_vmf_nequick = ObservableMediaOptions::default();
    media_vmf_nequick.troposphere = Some(ObservableTroposphereCorrection {
        met: Met::new(795.0, 275.0, 0.20).unwrap(),
        mapping: MappingModel::Vmf1 {
            ah: 0.00123,
            aw: 0.00056,
        },
    });
    media_vmf_nequick.ionosphere = Some(ObservableIonosphereCorrection::Broadcast(
        IonoModel::GalileoNequickG(GalileoNequickCoeffs {
            ai0: 120.0,
            ai1: 0.4,
            ai2: 0.01,
        }),
    ));
    let mut opts_vmf_nequick = EmissionMediaBatchOptions::default();
    opts_vmf_nequick.carrier_hz = F_L1_HZ;
    opts_vmf_nequick.media = media_vmf_nequick;
    let batch_vmf_nequick =
        emission_media_batch_at_j2000_s(&sp3, &sats, &epochs_in, rx, opts_vmf_nequick).unwrap();

    // Hold policy outside synthetic_2map_7x7.20i time window (00:00..02:00)
    let mut hold_policy = IonexSlantPolicy::default();
    hold_policy.coverage = IonexCoveragePolicy::Hold;
    let mut media_hold = ObservableMediaOptions::default();
    media_hold.ionosphere = Some(ObservableIonosphereCorrection::IonexWithPolicy(
        &ionex,
        hold_policy,
    ));
    let mut opts_hold = EmissionMediaBatchOptions::default();
    opts_hold.carrier_hz = F_L1_HZ;
    opts_hold.media = media_hold;
    let batch_hold =
        emission_media_batch_at_j2000_s(&sp3, &sats, &epochs_hold, rx, opts_hold).unwrap();

    json!({
        "rx": hv(&rx),
        "t_in": h(t_in),
        "t_hold": h(t_hold),
        "sats": sats.iter().map(|s| s.to_string()).collect::<Vec<_>>(),
        "vmf1_nequick": {
            "tropo": batch_vmf_nequick.troposphere_delays_m.iter().map(|v| v.map(h)).collect::<Vec<_>>(),
            "iono": batch_vmf_nequick.ionosphere_slant_delays_m.iter().map(|v| v.map(h)).collect::<Vec<_>>(),
            "statuses": batch_vmf_nequick.statuses.iter().map(|s| format!("{s:?}")).collect::<Vec<_>>(),
        },
        "ionex_hold": {
            "iono": batch_hold.ionosphere_slant_delays_m.iter().map(|v| v.map(h)).collect::<Vec<_>>(),
            "statuses": batch_hold.statuses.iter().map(|s| format!("{s:?}")).collect::<Vec<_>>(),
        }
    })
}

fn spp_and_dgnss(ctx: &Context) -> Value {
    let sp3_bytes =
        std::fs::read(ctx.fixtures.join("sp3/made_up_day_20201770000_01D_05M.sp3")).unwrap();
    let sp3 = Sp3::parse(&sp3_bytes).unwrap();

    // ESBC Denmark ~ (55.5N, 8.5E), local solar noon so Klobuchar daytime cosine is active
    let rx = [3_590_000.0, 535_000.0, 5_230_000.0];
    let t_rx = civil::j2000_seconds(2020, 6, 25, 12, 0, 0.0);
    let sod = 12.0 * 3600.0;
    let doy = 177.0 + sod / 86_400.0;

    let gps_obs = synthetic_obs_for_sp3(&sp3, GnssSystem::Gps, 32, rx, t_rx, 6);
    let bds_obs = synthetic_obs_for_sp3(&sp3, GnssSystem::BeiDou, 63, rx, t_rx, 4);
    let gal_obs = synthetic_obs_for_sp3(&sp3, GnssSystem::Galileo, 36, rx, t_rx, 4);
    assert!(gps_obs.len() >= 5, "need >= 5 GPS sats");
    assert!(!bds_obs.is_empty(), "need BeiDou sats in COD0MGXFIN");
    assert!(!gal_obs.is_empty(), "need Galileo sats in COD0MGXFIN");

    let gps_klob = KlobucharCoeffs {
        alpha: [1.0e-8, 2.2e-8, -6.0e-8, -1.2e-7],
        beta: [96_256.0, 131_072.0, -65_536.0, -589_824.0],
    };
    let bds_klob = KlobucharCoeffs {
        alpha: [2.5e-8, -1.0e-8, -8.0e-8, 1.5e-7],
        beta: [110_592.0, -98_304.0, 131_072.0, -262_144.0],
    };
    let gal_nq = GalileoNequickCoeffs {
        ai0: 120.0,
        ai1: 0.4,
        ai2: 0.01,
    };

    // 1. BeiDou Klobuchar on direct SP3 SPP
    let mut mixed_bds = gps_obs.clone();
    mixed_bds.extend(bds_obs.clone());
    let mut inputs_bds_base = SolveInputs {
        observations: mixed_bds.clone(),
        t_rx_j2000_s: t_rx,
        t_rx_second_of_day_s: sod,
        day_of_year: doy,
        initial_guess: [rx[0] + 100.0, rx[1] - 100.0, rx[2] + 50.0, 0.0],
        corrections: Corrections {
            ionosphere: true,
            troposphere: false,
        },
        klobuchar: gps_klob,
        beidou_klobuchar: None,
        galileo_nequick: None,
        sbas_iono: None,
        glonass_channels: BTreeMap::new(),
        met: MET,
        qzss_clock: QzssClock::Gps,
        troposphere_model: TroposphereModel::Rtklib,
        robust: None,
        pseudorange_code: PseudorangeCode::SingleFrequency,
    };
    let sol_bds_none =
        solve_with_policy(&sp3, &inputs_bds_base, true, SolvePolicy::default()).unwrap();
    // The file holds the value of core 4.16.0, which has the model of the BeiDou document.
    inputs_bds_base.beidou_klobuchar = Some(bds_klob);
    let sol_bds_some =
        solve_with_policy(&sp3, &inputs_bds_base, true, SolvePolicy::default()).unwrap();
    assert_ne!(sol_bds_none.position, sol_bds_some.position);

    // 2. Galileo NeQuick-G on direct SP3 SPP
    let mut mixed_gal = gps_obs.clone();
    mixed_gal.extend(gal_obs.clone());
    let mut inputs_gal = SolveInputs {
        observations: mixed_gal.clone(),
        t_rx_j2000_s: t_rx,
        t_rx_second_of_day_s: sod,
        day_of_year: doy,
        initial_guess: [rx[0] + 100.0, rx[1] - 100.0, rx[2] + 50.0, 0.0],
        corrections: Corrections {
            ionosphere: true,
            troposphere: false,
        },
        klobuchar: gps_klob,
        beidou_klobuchar: None,
        galileo_nequick: None,
        sbas_iono: None,
        glonass_channels: BTreeMap::new(),
        met: MET,
        qzss_clock: QzssClock::Gps,
        troposphere_model: TroposphereModel::Rtklib,
        robust: None,
        pseudorange_code: PseudorangeCode::SingleFrequency,
    };
    let sol_gal_none = solve_with_policy(&sp3, &inputs_gal, true, SolvePolicy::default()).unwrap();
    inputs_gal.galileo_nequick = Some(gal_nq);
    let sol_gal_some = solve_with_policy(&sp3, &inputs_gal, true, SolvePolicy::default()).unwrap();
    assert_ne!(sol_gal_none.position, sol_gal_some.position);

    // 3. SBAS IonoGrid on direct SP3 SPP
    let give_5 = give_variance_m2_for_givei(5).unwrap();
    let mut igps = Vec::new();
    for lat in (25..=80).step_by(5) {
        let lon_step = if lat <= 55 { 5 } else { 10 };
        for lon in (-40..=60).step_by(lon_step) {
            igps.push(SbasIgp {
                lat_deg: lat as f64,
                lon_deg: lon as f64,
                vertical_delay_m: 2.5,
                give_variance_m2: Some(give_5),
                t0_j2000_s: t_rx - 60.0,
            });
        }
    }
    let sbas_grid =
        SbasIonoGrid::new(igps, 1).with_variance_model(SbasIonoVarianceModel::RtklibAgeScaled);
    let mut inputs_sbas = SolveInputs {
        observations: gps_obs.clone(),
        t_rx_j2000_s: t_rx,
        t_rx_second_of_day_s: sod,
        day_of_year: doy,
        initial_guess: [rx[0] + 100.0, rx[1] - 100.0, rx[2] + 50.0, 0.0],
        corrections: Corrections {
            ionosphere: true,
            troposphere: false,
        },
        klobuchar: gps_klob,
        beidou_klobuchar: None,
        galileo_nequick: None,
        sbas_iono: None,
        glonass_channels: BTreeMap::new(),
        met: MET,
        qzss_clock: QzssClock::Gps,
        troposphere_model: TroposphereModel::Rtklib,
        robust: None,
        pseudorange_code: PseudorangeCode::SingleFrequency,
    };
    let sol_sbas_none =
        solve_with_policy(&sp3, &inputs_sbas, true, SolvePolicy::default()).unwrap();
    inputs_sbas.sbas_iono = Some(sbas_grid);
    let sol_sbas_some =
        solve_with_policy(&sp3, &inputs_sbas, true, SolvePolicy::default()).unwrap();
    assert_ne!(sol_sbas_none.position, sol_sbas_some.position);

    // 4. DGNSS with robust, ionosphere_free, and separate QZSS clock
    let sp3_grg = Sp3::parse(
        &std::fs::read(
            ctx.fixtures
                .join("sp3/GRG0MGXFIN_20201760000_01D_15M_ORB.SP3"),
        )
        .unwrap(),
    )
    .unwrap();
    let base_rx = [3_590_000.0, 535_000.0, 5_230_000.0];
    let rover_rx = [3_590_050.0, 535_020.0, 5_229_970.0];
    let t_dgnss = civil::j2000_seconds(2020, 6, 24, 1, 0, 0.0);
    let sod_dgnss = 3600.0;
    let doy_dgnss = 176.0 + sod_dgnss / 86_400.0;
    let dgnss_sats = synthetic_obs_for_sp3(&sp3_grg, GnssSystem::Gps, 32, base_rx, t_dgnss, 7);
    let base_code: Vec<CodeObservation> = dgnss_sats
        .iter()
        .map(|o| CodeObservation {
            satellite_id: o.satellite_id.to_string(),
            pseudorange_m: o.pseudorange_m + 12.0,
        })
        .collect();
    let rover_clean: Vec<CodeObservation> = dgnss_sats
        .iter()
        .map(|o| {
            let pred = predict(
                &sp3_grg,
                o.satellite_id,
                rover_rx,
                t_dgnss,
                PredictOptions::default(),
            )
            .unwrap();
            let clk = pred.sat_clock_s.unwrap();
            let rel = match sp3_grg.clock_relativity_s(o.satellite_id, pred.transmit_time_j2000_s) {
                sidereon_core::positioning::ClockRelativity::Term(r) => r,
                _ => 0.0,
            };
            CodeObservation {
                satellite_id: o.satellite_id.to_string(),
                pseudorange_m: pred.geometric_range_m - C_M_S * (clk + rel) + 20.0,
            }
        })
        .collect();
    let mut rover_faulted = rover_clean.clone();
    rover_faulted[0].pseudorange_m += 300.0;

    let dgnss_inputs =
        |robust: Option<RobustConfig>, code: PseudorangeCode, qzss: QzssClock| SolveInputs {
            observations: Vec::new(),
            t_rx_j2000_s: t_dgnss,
            t_rx_second_of_day_s: sod_dgnss,
            day_of_year: doy_dgnss,
            initial_guess: [base_rx[0], base_rx[1], base_rx[2], 0.0],
            corrections: Corrections::NONE,
            klobuchar: ZERO_KLOB,
            beidou_klobuchar: None,
            galileo_nequick: None,
            sbas_iono: None,
            glonass_channels: BTreeMap::new(),
            met: MET,
            qzss_clock: qzss,
            troposphere_model: TroposphereModel::Rtklib,
            robust,
            pseudorange_code: code,
        };
    let dgnss_plain = dgnss_solve_position(
        &sp3_grg,
        base_rx,
        &base_code,
        &rover_faulted,
        dgnss_inputs(None, PseudorangeCode::SingleFrequency, QzssClock::Gps),
        true,
    )
    .unwrap();
    let dgnss_robust = dgnss_solve_position(
        &sp3_grg,
        base_rx,
        &base_code,
        &rover_faulted,
        dgnss_inputs(
            Some(RobustConfig::default()),
            PseudorangeCode::SingleFrequency,
            QzssClock::Gps,
        ),
        true,
    )
    .unwrap();
    assert_ne!(
        dgnss_plain.solution.position,
        dgnss_robust.solution.position
    );

    let dgnss_if = dgnss_solve_position(
        &sp3_grg,
        base_rx,
        &base_code,
        &rover_clean,
        dgnss_inputs(None, PseudorangeCode::IonosphereFree, QzssClock::Separate),
        true,
    )
    .unwrap();

    let encode_obs = |obs: &[Observation]| {
        obs.iter()
            .map(|o| json!([o.satellite_id.to_string(), h(o.pseudorange_m)]))
            .collect::<Vec<_>>()
    };
    let encode_code = |obs: &[CodeObservation]| {
        obs.iter()
            .map(|o| json!([o.satellite_id, h(o.pseudorange_m)]))
            .collect::<Vec<_>>()
    };

    json!({
        "rx": hv(&rx),
        "initial_guess": hv(&[rx[0] + 100.0, rx[1] - 100.0, rx[2] + 50.0, 0.0]),
        "gps_obs": encode_obs(&gps_obs),
        "mixed_bds_obs": encode_obs(&mixed_bds),
        "mixed_gal_obs": encode_obs(&mixed_gal),
        "sol_bds_none": encode_solution(&sol_bds_none),
        "sol_bds_some": encode_solution(&sol_bds_some),
        "sol_gal_none": encode_solution(&sol_gal_none),
        "sol_gal_some": encode_solution(&sol_gal_some),
        "sol_sbas_none": encode_solution(&sol_sbas_none),
        "sol_sbas_some": encode_solution(&sol_sbas_some),
        "dgnss": {
            "base_rx": hv(&base_rx),
            "base_obs": encode_code(&base_code),
            "rover_clean": encode_code(&rover_clean),
            "rover_faulted": encode_code(&rover_faulted),
            "plain_pos": hv(&dgnss_plain.solution.position.as_array()),
            "robust_pos": hv(&dgnss_robust.solution.position.as_array()),
            "robust_baseline_m": h(dgnss_robust.baseline_m),
            "if_sep_pos": hv(&dgnss_if.solution.position.as_array()),
        }
    })
}

fn solve_policy(ctx: &Context) -> Value {
    let sp3_bytes = std::fs::read(
        ctx.fixtures
            .join("sp3/GRG0MGXFIN_20201760000_01D_15M_ORB.SP3"),
    )
    .unwrap();
    let sp3 = Sp3::parse(&sp3_bytes).unwrap();
    let t_rx = civil::j2000_seconds(2020, 6, 24, 1, 0, 0.0);
    let sod = 3600.0;
    let doy = 176.0 + sod / 86_400.0;

    // Spaceborne LEO/MEO receiver at r = 8_500_000 m (> default max_plausible_radius_m 8_378_137 m)
    let space_rx = [8_500_000.0, 0.0, 0.0];
    let space_obs = synthetic_obs_for_sp3(&sp3, GnssSystem::Gps, 32, space_rx, t_rx, 7);
    assert!(space_obs.len() >= 5, "need >= 5 spaceborne visible sats");
    let inputs = SolveInputs {
        observations: space_obs.clone(),
        t_rx_j2000_s: t_rx,
        t_rx_second_of_day_s: sod,
        day_of_year: doy,
        initial_guess: [space_rx[0] + 50.0, 50.0, -50.0, 0.0],
        corrections: Corrections::NONE,
        klobuchar: ZERO_KLOB,
        beidou_klobuchar: None,
        galileo_nequick: None,
        sbas_iono: None,
        glonass_channels: BTreeMap::new(),
        met: MET,
        qzss_clock: QzssClock::Gps,
        troposphere_model: TroposphereModel::Rtklib,
        robust: None,
        pseudorange_code: PseudorangeCode::SingleFrequency,
    };
    let default_err = solve_with_policy(&sp3, &inputs, false, SolvePolicy::default());
    assert!(
        default_err.is_err(),
        "default policy should refuse r=8_500_000 m"
    );

    let mut validation = SolutionValidationOptions::default();
    validation.max_plausible_radius_m = 10_000_000.0;
    let space_policy = SolvePolicy {
        validation,
        coarse_search_seeds: None,
    };
    let space_sol = solve_with_policy(&sp3, &inputs, false, space_policy).unwrap();

    json!({
        "space_rx": hv(&space_rx),
        "initial_guess": hv(&[space_rx[0] + 50.0, 50.0, -50.0, 0.0]),
        "space_obs": space_obs.iter().map(|o| json!([o.satellite_id.to_string(), h(o.pseudorange_m)])).collect::<Vec<_>>(),
        "space_solution": encode_solution(&space_sol),
    })
}

fn robust_and_fde(ctx: &Context) -> Value {
    let sp3_bytes = std::fs::read(
        ctx.fixtures
            .join("sp3/GRG0MGXFIN_20201760000_01D_15M_ORB.SP3"),
    )
    .unwrap();
    let sp3 = Sp3::parse(&sp3_bytes).unwrap();
    let rx = [3_590_000.0, 535_000.0, 5_230_000.0];
    let t_rx = civil::j2000_seconds(2020, 6, 24, 1, 0, 0.0);
    let sod = 3600.0;
    let doy = 176.0 + sod / 86_400.0;

    let clean = synthetic_obs_for_sp3(&sp3, GnssSystem::Gps, 32, rx, t_rx, 8);
    assert!(clean.len() >= 7, "need >= 7 sats for robust fault");
    let mut faulted = clean.clone();
    faulted[0].pseudorange_m += 300.0;

    let make_inputs = |robust: Option<RobustConfig>| SolveInputs {
        observations: faulted.clone(),
        t_rx_j2000_s: t_rx,
        t_rx_second_of_day_s: sod,
        day_of_year: doy,
        initial_guess: [rx[0] + 200.0, rx[1] - 200.0, rx[2] + 150.0, 0.0],
        corrections: Corrections::NONE,
        klobuchar: ZERO_KLOB,
        beidou_klobuchar: None,
        galileo_nequick: None,
        sbas_iono: None,
        glonass_channels: BTreeMap::new(),
        met: MET,
        qzss_clock: QzssClock::Gps,
        troposphere_model: TroposphereModel::Rtklib,
        robust,
        pseudorange_code: PseudorangeCode::SingleFrequency,
    };

    let sol_default = solve_with_policy(
        &sp3,
        &make_inputs(Some(RobustConfig::default())),
        true,
        SolvePolicy::default(),
    )
    .unwrap();
    assert!(sol_default.metadata.converged);
    assert!(
        sol_default.metadata.outer_iterations > 5,
        "expected > 5 outer iterations for +300 m fault, got {}",
        sol_default.metadata.outer_iterations
    );

    let mut cfg_5 = RobustConfig::default();
    cfg_5.max_outer = 5;
    let sol_5 = solve_with_policy(
        &sp3,
        &make_inputs(Some(cfg_5)),
        true,
        SolvePolicy::default(),
    )
    .unwrap();
    assert!(!sol_5.metadata.converged);

    let mut cfg_custom = RobustConfig::default();
    cfg_custom.huber_k = 0.9;
    cfg_custom.scale_floor_m = 2.5;
    cfg_custom.max_outer = 150;
    cfg_custom.outer_tol_m = 1.0e-2;
    let sol_custom = solve_with_policy(
        &sp3,
        &make_inputs(Some(cfg_custom)),
        true,
        SolvePolicy::default(),
    )
    .unwrap();

    // Robust FDE driver with custom RobustConfig
    let mut raim = RaimOptions::default();
    raim.p_fa = 1.0e-3;
    raim.weights = RaimWeights::Unit;
    let fde_opts = FdeSppOptions::new(
        FdeOptions::new(raim, 2),
        SolutionValidationOptions::default(),
    );
    let fde_inputs = make_inputs(None);
    let fde_default =
        spp_robust_fde_driver(&sp3, &fde_inputs, true, RobustConfig::default(), &fde_opts).unwrap();
    let mut fde_custom_robust = RobustConfig::default();
    fde_custom_robust.huber_k = 0.8;
    fde_custom_robust.scale_floor_m = 3.0;
    fde_custom_robust.max_outer = 40;
    fde_custom_robust.outer_tol_m = 1.0e-2;
    let fde_custom =
        spp_robust_fde_driver(&sp3, &fde_inputs, true, fde_custom_robust, &fde_opts).unwrap();

    json!({
        "initial_guess": hv(&[rx[0] + 200.0, rx[1] - 200.0, rx[2] + 150.0, 0.0]),
        "faulted_obs": faulted.iter().map(|o| json!([o.satellite_id.to_string(), h(o.pseudorange_m)])).collect::<Vec<_>>(),
        "sol_default_100": encode_solution(&sol_default),
        "sol_max_outer_5": encode_solution(&sol_5),
        "sol_custom_tol": encode_solution(&sol_custom),
        "fde_default": encode_solution(&fde_default.solution),
        "fde_default_excluded": fde_default.excluded,
        "fde_custom": encode_solution(&fde_custom.solution),
        "fde_custom_excluded": fde_custom.excluded,
    })
}

fn tropo_models() -> Value {
    let profile = ZwdProfile {
        altitude_clamp: AltitudeClamp {
            min_m: -200.0,
            max_m: 8000.0,
        },
        sea_level_zenith_wet_delay_m: 0.30,
        wet_scale_height_m: 2200.0,
    };
    let receiver = Wgs84Geodetic::new(45.0 * DEG_TO_RAD, 10.0 * DEG_TO_RAD, 1500.0).unwrap();
    let met = Met::new(850.0, 280.0, 0.45).unwrap();
    let z_zwd = tropo_zenith(TropoModel::ZwdAltitudeScaled(profile), receiver, met).unwrap();
    let z_saast = tropo_zenith(TropoModel::Saastamoinen, receiver, met).unwrap();
    assert_ne!(z_zwd.wet_m.to_bits(), z_saast.wet_m.to_bits());

    let (jd_w, jd_f) = civil::split_julian_date(2020, 6, 24, 1, 0, 0.0);
    let epoch =
        Instant::from_julian_date(TimeScale::Gpst, JulianDateSplit::new(jd_w, jd_f).unwrap());
    let m_vmf1 = tropo_mapping(
        MappingModel::Vmf1 {
            ah: 0.00123,
            aw: 0.00056,
        },
        15.0 * DEG_TO_RAD,
        receiver,
        epoch,
    )
    .unwrap();
    let m_niell = tropo_mapping(MappingModel::Niell, 15.0 * DEG_TO_RAD, receiver, epoch).unwrap();
    assert_ne!(m_vmf1.dry.to_bits(), m_niell.dry.to_bits());

    let zwd_wet = zwd_zenith_wet_delay(profile, 1500.0).unwrap();

    let sat_xyz = [15_000_000.0, 10_000_000.0, 18_000_000.0];
    let rx_xyz = [4_500_000.0, 800_000.0, 4_450_000.0];
    let options = ZwdSlantOptions::new(ZwdEpoch::new(0, 176).unwrap(), profile).unwrap();
    let xyz_auto = tropo_zwd_delay_xyz(options, &sat_xyz, &rx_xyz, |ecef| {
        let (lat, lon, alt_km) =
            itrs_to_geodetic_compute(ecef[0] / 1000.0, ecef[1] / 1000.0, ecef[2] / 1000.0).unwrap();
        [lon, lat, alt_km * 1000.0]
    })
    .unwrap();
    let explicit_lla = [10.0, 45.0, 1500.0];
    let xyz_explicit = tropo_zwd_delay_xyz(options, &sat_xyz, &rx_xyz, |_| explicit_lla).unwrap();

    let slant_sub = tropo_slant(-5.0 * DEG_TO_RAD, receiver, met, epoch).unwrap();

    json!({
        "zenith_zwd": { "dry_m": h(z_zwd.dry_m), "wet_m": h(z_zwd.wet_m) },
        "mapping_vmf1": { "dry": h(m_vmf1.dry), "wet": h(m_vmf1.wet) },
        "zwd_wet_1500m": h(zwd_wet),
        "sat_xyz": hv(&sat_xyz),
        "rx_xyz": hv(&rx_xyz),
        "xyz_auto": h(xyz_auto),
        "xyz_explicit": h(xyz_explicit),
        "slant_sub_horizon": h(slant_sub),
    })
}

fn covariance_dp54() -> Value {
    let mut opts = IntegratorOptions::default();
    opts.method = Some(IntegrationMethod::DormandPrince54);
    opts.abs_tol = 1.0e-7;
    opts.rel_tol = 1.0e-8;
    opts.min_step = 1.0e-4;
    opts.max_step = 30.0;
    opts.initial_step = 15.0;
    let propagator = StatePropagator::new(
        0.0,
        [7000.0, 0.0, 0.0],
        [0.0, 7.546049108166282, 0.0],
        ForceModelKind::two_body(),
        IntegratorKind::Dp54,
    )
    .with_options(opts);
    let cov = Covariance6::from_diagonal([1e-6, 2e-6, 3e-6, 1e-8, 2e-8, 3e-8]).unwrap();
    let nodes = propagator
        .propagate_covariance(
            LabeledCovariance6 {
                covariance: cov,
                frame: CovarianceFrame::Inertial,
            },
            &[120.0],
            &CovariancePropagationOptions::default(),
        )
        .unwrap();
    let matrix = nodes.nodes()[0].covariance.into_matrix();
    json!({
        "final_covariance": matrix.iter().map(|r| hv(r)).collect::<Vec<_>>(),
    })
}

fn tca_single_side_cov() -> Value {
    let primary = TcaTle::new(IRIDIUM_L1, IRIDIUM_L2);
    let secondary = TcaTle::new(COSMOS_L1, COSMOS_L2);
    let (w0_jd, w0_f) = civil::split_julian_date(2009, 2, 10, 16, 50, 0.0);
    let (w1_jd, w1_f) = civil::split_julian_date(2009, 2, 10, 17, 2, 0.0);
    let window = TcaWindow::new(JulianDate(w0_jd, w0_f), JulianDate(w1_jd, w1_f));
    let mut finder = TcaFinderOptions::default();
    finder.coarse_step_seconds = 10.0;

    let cov_small = [[0.01, 0.0, 0.0], [0.0, 0.01, 0.0], [0.0, 0.0, 0.01]];
    let cov_large = [[100.0, 0.0, 0.0], [0.0, 100.0, 0.0], [0.0, 0.0, 100.0]];

    let both_default = find_tca_conjunctions_between_tles(
        primary,
        secondary,
        window,
        finder,
        TcaPcOptions::with_default_covariance(0.01, PcMethod::FosterEqualArea),
    )
    .unwrap();
    let primary_only = find_tca_conjunctions_between_tles(
        primary,
        secondary,
        window,
        finder,
        TcaPcOptions::with_covariances(
            0.01,
            PcMethod::FosterEqualArea,
            cov_small,
            DEFAULT_TCA_POSITION_COVARIANCE_KM2,
        ),
    )
    .unwrap();
    let secondary_only = find_tca_conjunctions_between_tles(
        primary,
        secondary,
        window,
        finder,
        TcaPcOptions::with_covariances(
            0.01,
            PcMethod::FosterEqualArea,
            DEFAULT_TCA_POSITION_COVARIANCE_KM2,
            cov_large,
        ),
    )
    .unwrap();
    fn closest(
        v: &[sidereon_core::astro::tca::TcaConjunction],
    ) -> &sidereon_core::astro::tca::TcaConjunction {
        v.iter()
            .min_by(|a, b| {
                a.candidate
                    .miss_distance_km
                    .total_cmp(&b.candidate.miss_distance_km)
            })
            .expect("conjunction")
    }
    let c_def = closest(&both_default);
    let c_pri = closest(&primary_only);
    let c_sec = closest(&secondary_only);
    assert!(c_def.collision_probability.pc > 0.0);
    assert_ne!(
        c_def.collision_probability.pc.to_bits(),
        c_pri.collision_probability.pc.to_bits()
    );
    assert_ne!(
        c_def.collision_probability.pc.to_bits(),
        c_sec.collision_probability.pc.to_bits()
    );

    let enc = |c: &sidereon_core::astro::tca::TcaConjunction| {
        json!({
            "pc": h(c.collision_probability.pc),
            "sigma_x_km": h(c.collision_probability.sigma_x_km),
            "sigma_z_km": h(c.collision_probability.sigma_z_km),
        })
    };
    json!({
        "both_default": enc(c_def),
        "primary_only": enc(c_pri),
        "secondary_only": enc(c_sec),
    })
}

fn decay_config() -> Value {
    // Low-altitude high-drag orbit that decays within a few minutes.
    let state = CartesianState::new(0.0, [6_530.0, 0.0, 0.0], [0.0, 7.81, 0.0]);
    let drag = DragParameters::from_bc_factor_m2_kg(2.0, Default::default(), 120.0).unwrap();

    // 1. Custom mu_km3_s2 + RK4 + initial_step + max_steps
    let mut rk4_opts = IntegratorOptions::default();
    rk4_opts.method = Some(IntegrationMethod::RungeKutta4);
    rk4_opts.initial_step = 5.0;
    rk4_opts.max_steps = 500_000;
    let rk4_cfg = DecayConfig::new(drag)
        .with_force_model(PropagationForceModel::TwoBody)
        .with_mu_km3_s2(Some(398_600.0))
        .with_integrator(IntegratorKind::Rk4)
        .with_options(rk4_opts)
        .with_reentry_altitude_km(140.0)
        .with_scan_step_s(30.0)
        .with_crossing_tolerance_s(0.5)
        .with_max_duration_s(10_000.0)
        .with_max_scan_samples(1_000);
    let rk4_est = estimate_decay(state, &rk4_cfg).unwrap();

    // 2. Explicit DP54 method with custom abs_tol, rel_tol, min_step, max_step, initial_step
    let mut dp54_opts = IntegratorOptions::default();
    dp54_opts.method = Some(IntegrationMethod::DormandPrince54);
    dp54_opts.abs_tol = 1.0e-7;
    dp54_opts.rel_tol = 1.0e-9;
    dp54_opts.min_step = 1.0e-4;
    dp54_opts.max_step = 120.0;
    dp54_opts.initial_step = 10.0;
    let dp54_cfg = DecayConfig::new(drag)
        .with_force_model(PropagationForceModel::TwoBodyJ2)
        .with_integrator(IntegratorKind::Dp54)
        .with_options(dp54_opts)
        .with_reentry_altitude_km(140.0)
        .with_scan_step_s(30.0)
        .with_crossing_tolerance_s(0.5)
        .with_max_duration_s(10_000.0)
        .with_max_scan_samples(1_000);
    let dp54_est = estimate_decay(state, &dp54_cfg).unwrap();

    let mut auto_cfg = dp54_cfg;
    auto_cfg.options.method = Some(IntegrationMethod::Automatic);
    // DP853 has no relative tolerance and no first step.
    auto_cfg.options.rel_tol = IntegratorOptions::default().rel_tol;
    auto_cfg.options.initial_step = IntegratorOptions::default().initial_step;
    let auto_est = estimate_decay(state, &auto_cfg).unwrap();
    assert_ne!(
        dp54_est.reentry_altitude_km.to_bits(),
        auto_est.reentry_altitude_km.to_bits()
    );
    assert_ne!(
        rk4_est.reentry_altitude_km.to_bits(),
        dp54_est.reentry_altitude_km.to_bits()
    );

    let enc = |e: &sidereon_core::astro::propagator::decay::DecayEstimate| {
        json!({
            "time_to_decay_s": h(e.time_to_decay_s),
            "reentry_altitude_km": h(e.reentry_altitude_km),
            "position_km": hv(&e.reentry_state.position_array()),
            "velocity_km_s": hv(&e.reentry_state.velocity_array()),
        })
    };
    json!({
        "rk4_custom_mu": enc(&rk4_est),
        "dp54_explicit": enc(&dp54_est),
        "auto_dp853": enc(&auto_est),
    })
}

fn rinex_spp(ctx: &Context) -> Value {
    let obs_text = std::fs::read_to_string(
        ctx.fixtures
            .join("obs/ESBC00DNK_R_20201770000_01D_30S_MO_trim.rnx"),
    )
    .unwrap();
    let nav_text =
        std::fs::read_to_string(ctx.fixtures.join("nav/ESBC00DNK_R_20201770000_01D_MN.rnx"))
            .unwrap();
    let obs = ObservationFile::parse(&obs_text).unwrap();
    let nav = crate::nearest_nav(&nav_text);

    let mut opts = crate::rtklib_rinex_options(&obs);
    let mut codes = BTreeMap::new();
    codes.insert(GnssSystem::Gps, vec!["C1C".to_string()]);
    opts.signal_policy = SignalPolicy { codes };
    let sats_allow: BTreeSet<GnssSatelliteId> = ["G02", "G05", "G06", "G07", "G09", "G13", "G30"]
        .iter()
        .map(|s| s.parse().unwrap())
        .collect();
    opts.satellites = Some(sats_allow);
    let mut robust = RobustConfig::default();
    robust.outer_tol_m = 1.0e-2;
    opts.robust = Some(robust);

    let solved = solve_spp_from_rinex_obs(&nav, &obs, &opts, true, SolvePolicy::default()).unwrap();
    let first = solved[0].solution.as_ref().unwrap();
    json!({
        "first_epoch": encode_solution(first),
    })
}

fn passes_mask_tol() -> Value {
    let iss_el = tle::parse(ISS_L1, ISS_L2)
        .unwrap()
        .elements
        .to_element_set()
        .unwrap();
    let station = GroundStation {
        latitude_deg: 51.5074,
        longitude_deg: -0.1278,
        altitude_m: 11.0,
    };
    let start = UtcInstant::from_utc(2024, 12, 19, 10, 0, 0, 0).unwrap();
    let end = UtcInstant::from_utc(2024, 12, 19, 16, 0, 0, 0).unwrap();

    let mut opts = PassFinderOptions::default();
    opts.elevation_mask_deg = 10.0;
    opts.coarse_step_seconds = 60.0;
    opts.time_tolerance_seconds = 0.05;

    let sat_afspc = Satellite::from_elements_with_opsmode(&iss_el, OpsMode::Afspc).unwrap();
    let passes_afspc = find_passes_for_satellite(&sat_afspc, station, start, end, opts).unwrap();
    let sat_imp = Satellite::from_elements_with_opsmode(&iss_el, OpsMode::Improved).unwrap();
    let passes_imp = find_passes_for_satellite(&sat_imp, station, start, end, opts).unwrap();
    assert!(!passes_afspc.is_empty());

    let enc = |passes: &[sidereon_core::astro::passes::SatellitePass]| {
        passes
            .iter()
            .map(|p| {
                json!({
                    "aos_us": p.aos.unix_microseconds(),
                    "los_us": p.los.unix_microseconds(),
                    "culmination_us": p.culmination.unix_microseconds(),
                    "max_elevation_deg": h(p.max_elevation_deg),
                })
            })
            .collect::<Vec<_>>()
    };
    json!({
        "afspc_masked": enc(&passes_afspc),
        "improved_masked": enc(&passes_imp),
    })
}

fn predict_options(ctx: &Context) -> Value {
    let sp3_bytes = std::fs::read(
        ctx.fixtures
            .join("sp3/GRG0MGXFIN_20201760000_01D_15M_ORB.SP3"),
    )
    .unwrap();
    let sp3 = Sp3::parse(&sp3_bytes).unwrap();
    let rx = [5_054_601.5, -1_354_376.2, 3_637_935.0];
    let (jd_w, jd_f) = civil::split_julian_date(2020, 6, 24, 1, 0, 0.0);
    let t_rx = j2000_seconds_from_split(jd_w, jd_f).unwrap();
    let sat = GnssSatelliteId::new(GnssSystem::Gps, 5).unwrap();

    let p_default = predict(&sp3, sat, rx, t_rx, PredictOptions::default()).unwrap();
    let mut no_lt = PredictOptions::default();
    no_lt.light_time = false;
    let p_no_lt = predict(&sp3, sat, rx, t_rx, no_lt).unwrap();
    let mut no_sag = PredictOptions::default();
    no_sag.sagnac = false;
    let p_no_sag = predict(&sp3, sat, rx, t_rx, no_sag).unwrap();

    json!({
        "rx": hv(&rx),
        "default_range_m": h(p_default.geometric_range_m),
        "default_tx_us": p_default.transmit_offset_us,
        "no_lt_range_m": h(p_no_lt.geometric_range_m),
        "no_lt_tx_us": p_no_lt.transmit_offset_us,
        "no_sagnac_range_m": h(p_no_sag.geometric_range_m),
        "no_sagnac_tx_us": p_no_sag.transmit_offset_us,
    })
}

fn static_options(ctx: &Context) -> Value {
    let sp3_bytes = std::fs::read(
        ctx.fixtures
            .join("sp3/GRG0MGXFIN_20201760000_01D_15M_ORB.SP3"),
    )
    .unwrap();
    let sp3 = Sp3::parse(&sp3_bytes).unwrap();
    let rx = [3_590_000.0, 535_000.0, 5_230_000.0];
    let t0 = civil::j2000_seconds(2020, 6, 24, 1, 0, 0.0);
    let t1 = civil::j2000_seconds(2020, 6, 24, 1, 15, 0.0);
    let obs0 = synthetic_obs_for_sp3(&sp3, GnssSystem::Gps, 32, rx, t0, 6);
    let obs1 = synthetic_obs_for_sp3(&sp3, GnssSystem::Gps, 32, rx, t1, 6);

    let mk_epoch = |obs: Vec<Observation>, t: f64, sod: f64| {
        StaticEpoch::from_solve_inputs(SolveInputs {
            observations: obs,
            t_rx_j2000_s: t,
            t_rx_second_of_day_s: sod,
            day_of_year: 176.0 + sod / 86_400.0,
            initial_guess: [rx[0] + 50.0, rx[1] - 50.0, rx[2] + 50.0, 0.0],
            corrections: Corrections::NONE,
            klobuchar: ZERO_KLOB,
            beidou_klobuchar: None,
            galileo_nequick: None,
            sbas_iono: None,
            glonass_channels: BTreeMap::new(),
            met: MET,
            qzss_clock: QzssClock::Gps,
            troposphere_model: TroposphereModel::Rtklib,
            robust: None,
            pseudorange_code: PseudorangeCode::SingleFrequency,
        })
    };
    let epochs = vec![
        mk_epoch(obs0.clone(), t0, 3600.0),
        mk_epoch(obs1.clone(), t1, 4500.0),
    ];

    let mut opts = StaticSolveOptions::default();
    opts.initial_position_m = [rx[0] + 50.0, rx[1] - 50.0, rx[2] + 50.0];
    opts.with_geodetic = false;
    let mut robust = RobustConfig::default();
    robust.outer_tol_m = 1.0e-2;
    opts.robust = Some(robust);

    let sol = solve_static(&sp3, &epochs, opts).unwrap();
    assert!(sol.geodetic.is_none());

    json!({
        "initial_position_m": hv(&opts.initial_position_m),
        "obs0": obs0.iter().map(|o| json!([o.satellite_id.to_string(), h(o.pseudorange_m)])).collect::<Vec<_>>(),
        "obs1": obs1.iter().map(|o| json!([o.satellite_id.to_string(), h(o.pseudorange_m)])).collect::<Vec<_>>(),
        "position_m": hv(&sol.position.as_array()),
        "residual_rms_m": h(sol.residual_rms_m()),
    })
}

fn sp3_explicit_max_speed(ctx: &Context) -> Value {
    let sp3_bytes = std::fs::read(
        ctx.fixtures
            .join("sp3/GRG0MGXFIN_20201760000_01D_15M_ORB.SP3"),
    )
    .unwrap();
    let sp3 = Sp3::parse(&sp3_bytes).unwrap();
    let samples = sp3.precise_ephemeris_samples();

    let opt_low = ContinuityOptions::new(Some(SpeedBound::ExplicitMaxSpeed(1500.0)), None).unwrap();
    let rep_low = check_continuity(&samples, &opt_low).unwrap();
    assert!(!rep_low.defects.is_empty());

    let opt_high =
        ContinuityOptions::new(Some(SpeedBound::ExplicitMaxSpeed(5000.0)), None).unwrap();
    let rep_high = check_continuity(&samples, &opt_high).unwrap();
    assert!(rep_high.defects.is_empty());
    assert!(rep_high.pairs_checked > 0);

    let opt_zero = ContinuityOptions::new(Some(SpeedBound::ExplicitMaxSpeed(0.0)), None).unwrap();
    let rep_zero = check_continuity(&samples, &opt_zero).unwrap();
    assert_eq!(rep_zero.defects.len(), rep_zero.pairs_checked);

    let stencil = StencilExtent::for_sp3(&sp3).unwrap();
    let from_s = civil::j2000_seconds(2020, 6, 24, 1, 0, 0.0);
    let through_s = civil::j2000_seconds(2020, 6, 24, 2, 0, 0.0);
    let window = EpochWindow::new(from_s, through_s).unwrap();
    let verdict = rep_low.verdict_for_window(window, stencil);

    let mut merge_opts = MergeOptions::default();
    merge_opts.min_agree = 1;
    merge_opts.clock_min_common = 1;
    merge_opts.verify_continuity = Some(opt_low.clone());
    let (_combined, merge_report) = sp3_merge(&[sp3], &merge_opts).unwrap();
    let merge_cont = merge_report.continuity.expect("continuity report");
    let merge_verdict = merge_cont.verdict_for_window(window);

    let enc_defect = |d: &sidereon_core::ephemeris::ContinuityDefect| match d {
        sidereon_core::ephemeris::ContinuityDefect::SpeedBound {
            sat,
            from_j2000_s,
            to_j2000_s,
            interval_s,
            displacement_m,
            implied_speed_m_s,
            bound_m_s,
        } => json!({
            "satellite": sat.to_string(),
            "from_j2000_s": h(*from_j2000_s),
            "to_j2000_s": h(*to_j2000_s),
            "interval_s": h(*interval_s),
            "displacement_m": h(*displacement_m),
            "implied_speed_m_s": h(*implied_speed_m_s),
            "bound_m_s": h(*bound_m_s),
        }),
        other => panic!("unexpected defect variant: {other:?}"),
    };

    json!({
        "low_bound_m_s": 1500.0,
        "high_bound_m_s": 5000.0,
        "low_pairs_checked": rep_low.pairs_checked,
        "low_defect_count": rep_low.defects.len(),
        "low_first_defects": rep_low.defects.iter().take(3).map(enc_defect).collect::<Vec<_>>(),
        "high_pairs_checked": rep_high.pairs_checked,
        "high_defect_count": rep_high.defects.len(),
        "zero_pairs_checked": rep_zero.pairs_checked,
        "zero_defect_count": rep_zero.defects.len(),
        "verdict_from_s": h(from_s),
        "verdict_through_s": h(through_s),
        "verdict_accepted": verdict.accepted(),
        "verdict_influencing_count": verdict.influencing_defects.len(),
        "verdict_all_count": verdict.all_defects.len(),
        "merge_pairs_checked": merge_cont.report.pairs_checked,
        "merge_defect_count": merge_cont.report.defects.len(),
        "merge_verdict_accepted": merge_verdict.accepted(),
        "merge_verdict_influencing_count": merge_verdict.influencing_defects.len(),
    })
}

fn bias_osb_row(sat: &str, svn: &str, obs: &str, value_ns: &str) -> String {
    let row = format!(
        " OSB  {svn:<4} {sat:<3}           {obs:<4}      2020:176:00000 2020:177:00000 ns   {value_ns:>21} {:>11}",
        "2.00000E-02"
    );
    assert_eq!(row.len(), 103);
    row
}

fn ppp_code_bias(ctx: &Context) -> Value {
    let sp3_bytes = std::fs::read(
        ctx.fixtures
            .join("sp3/GRG0MGXFIN_20201760000_01D_15M_ORB.SP3"),
    )
    .unwrap();
    let sp3 = Sp3::parse(&sp3_bytes).unwrap();
    let rx = [3_590_000.0, 535_000.0, 5_230_000.0];
    let (jd_w, jd_f) = civil::split_julian_date(2020, 6, 24, 1, 0, 0.0);
    let t_rx = j2000_seconds_from_split(jd_w, jd_f).unwrap();
    let gps_obs = synthetic_obs_for_sp3(&sp3, GnssSystem::Gps, 32, rx, t_rx, 6);
    assert!(gps_obs.len() >= 5);

    // Build a strict Bias-SINEX 1.00 product covering all selected GPS
    // satellites plus GLONASS R01 (channel -2), with C1W/C2W clock reference
    // for GPS and C1P/C2P for GLONASS.
    let mut rows = Vec::new();
    for (idx, obs) in gps_obs.iter().enumerate() {
        let sat_str = obs.satellite_id.to_string();
        let svn = format!("G{:03}", obs.satellite_id.prn);
        let c1c = format!("{:.4}", -1.25 + 0.35 * (idx as f64));
        let c1w = format!("{:.4}", 0.55 - 0.10 * (idx as f64));
        let c2w = format!("{:.4}", -0.40 + 0.05 * (idx as f64));
        let c2l = format!("{:.4}", 0.80 + 0.12 * (idx as f64));
        rows.push(bias_osb_row(&sat_str, &svn, "C1C", &c1c));
        rows.push(bias_osb_row(&sat_str, &svn, "C1W", &c1w));
        rows.push(bias_osb_row(&sat_str, &svn, "C2W", &c2w));
        rows.push(bias_osb_row(&sat_str, &svn, "C2L", &c2l));
    }
    rows.push(bias_osb_row("R01", "R701", "C1C", "0.9500"));
    rows.push(bias_osb_row("R01", "R701", "C1P", "1.7840"));
    rows.push(bias_osb_row("R01", "R701", "C2C", "2.1500"));
    rows.push(bias_osb_row("R01", "R701", "C2P", "2.9490"));

    let mut lines = vec![
        format!(
            "%=BIA 1.00 TST 2020:176:00000 TST 2020:176:00000 2020:177:00000 A {:08}",
            rows.len()
        ),
        "+FILE/REFERENCE".to_string(),
        " DESCRIPTION REQUEST BOUNDARY CODE BIAS TEST".to_string(),
        "-FILE/REFERENCE".to_string(),
        "+BIAS/DESCRIPTION".to_string(),
        " BIAS_MODE ABSOLUTE".to_string(),
        " TIME_SYSTEM G".to_string(),
        " SATELLITE_CLOCK_REFERENCE_OBSERVABLES G C1W C2W".to_string(),
        " SATELLITE_CLOCK_REFERENCE_OBSERVABLES R C1P C2P".to_string(),
        "-BIAS/DESCRIPTION".to_string(),
        "+BIAS/SOLUTION".to_string(),
    ];
    lines.extend(rows);
    lines.push("-BIAS/SOLUTION".to_string());
    lines.push("%=ENDBIA".to_string());
    let bias_sinex_text = lines.join("\n") + "\n";

    let bias_set = BiasSet::parse_bias_sinex(bias_sinex_text.as_bytes())
        .expect("parse bias sinex")
        .value;

    let first_gps = gps_obs[0].satellite_id;
    let r01 = GnssSatelliteId::new(GnssSystem::Glonass, 1).unwrap();
    let e05 = GnssSatelliteId::new(GnssSystem::Galileo, 5).unwrap();
    let glo_channel: i8 = -2;
    let glo_f1_hz = 1_602_000_000.0 + (glo_channel as f64) * 562_500.0;
    let glo_f2_hz = 1_246_000_000.0 + (glo_channel as f64) * 437_500.0;

    let civil_epoch = CivilDateTime {
        year: 2020,
        month: 6,
        day: 24,
        hour: 1,
        minute: 0,
        second: 0.0,
    };

    let mut ppp_obs: Vec<PppCorrectionObservation> = gps_obs
        .iter()
        .map(|o| PppCorrectionObservation {
            sat: o.satellite_id,
            freq1_hz: F_L1_HZ,
            freq2_hz: F_L2_HZ,
            glonass_channel: None,
        })
        .collect();
    ppp_obs.push(PppCorrectionObservation {
        sat: r01,
        freq1_hz: glo_f1_hz,
        freq2_hz: glo_f2_hz,
        glonass_channel: Some(glo_channel),
    });
    ppp_obs.push(PppCorrectionObservation {
        sat: e05,
        freq1_hz: F_L1_HZ,
        freq2_hz: 1_176_450_000.0,
        glonass_channel: None,
    });

    let ppp_epochs = vec![PppCorrectionEpoch {
        epoch: civil_epoch,
        t_rx_j2000_s: t_rx,
        observations: ppp_obs,
    }];

    // Case A: default clock_reference from BiasSet + per-sat override on first GPS + GLONASS channel + unmapped Galileo warning
    let mut cb_default = CodeBiasOptions::new(bias_set.clone());
    cb_default
        .used_observables_default
        .insert(GnssSystem::Gps, ("C1C".to_string(), "C2W".to_string()));
    cb_default
        .used_observables_default
        .insert(GnssSystem::Glonass, ("C1C".to_string(), "C2C".to_string()));
    cb_default
        .used_observables_per_sat
        .insert(first_gps, ("C1W".to_string(), "C2W".to_string()));

    let mut opts_a = PppCorrectionsOptions::new();
    opts_a.code_bias = Some(cb_default.clone());
    let corr_a = build_ppp_corrections(&sp3, &ppp_epochs, rx, &opts_a).unwrap();
    assert_eq!(corr_a.diagnostics.warnings.len(), 1);

    // Case B: explicit clock_reference override changing GPS reference to (C1W, C2L)
    let mut cb_override = cb_default.clone();
    let mut override_ref = BTreeMap::new();
    override_ref.insert(GnssSystem::Gps, ("C1W".to_string(), "C2L".to_string()));
    override_ref.insert(GnssSystem::Glonass, ("C1P".to_string(), "C2P".to_string()));
    cb_override.clock_reference = Some(ClockReferenceObservables {
        per_system: override_ref,
    });
    let mut opts_b = PppCorrectionsOptions::new();
    opts_b.code_bias = Some(cb_override);
    let corr_b = build_ppp_corrections(&sp3, &ppp_epochs, rx, &opts_b).unwrap();

    // Case C: PrecisePositioning single-epoch float solve with and without code_bias
    let float_obs: Vec<FloatObservation> = gps_obs
        .iter()
        .map(|o| FloatObservation {
            sat: o.satellite_id,
            satellite_id: o.satellite_id.to_string(),
            ambiguity_id: o.satellite_id.to_string(),
            code_m: o.pseudorange_m,
            phase_m: o.pseudorange_m + 10.0,
            freq1_hz: F_L1_HZ,
            freq2_hz: F_L2_HZ,
            glonass_channel: None,
            signals: None,
        })
        .collect();
    let float_epoch = FloatEpoch {
        epoch: civil_epoch,
        jd_whole: jd_w,
        jd_fraction: jd_f,
        t_rx_j2000_s: t_rx,
        observations: float_obs.clone(),
    };

    let init_pos = [rx[0] + 10.0, rx[1] - 10.0, rx[2] + 10.0];
    let init_amb: BTreeMap<String, f64> = float_obs
        .iter()
        .map(|o| (o.ambiguity_id.clone(), o.phase_m - o.code_m))
        .collect();
    let init_state = FloatState {
        position_m: init_pos,
        clocks_m: vec![0.0],
        ambiguities_m: init_amb,
        ztd_m: 0.0,
        tropo_gradient_north_m: 0.0,
        tropo_gradient_east_m: 0.0,
        residual_ionosphere_m: BTreeMap::new(),
    };
    let weights = MeasurementWeights {
        code: 1.0,
        phase: 100.0,
        elevation_weighting: false,
    };
    let tropo = TroposphereOptions::disabled();
    let mut solve_opts = FloatSolveOptions::default();
    solve_opts.max_iterations = 8;
    solve_opts.position_tolerance_m = 1.0e-4;
    solve_opts.clock_tolerance_m = 1.0e-4;
    solve_opts.ambiguity_tolerance_m = 1.0e-4;
    solve_opts.ztd_tolerance_m = 1.0e-4;

    let base_cfg = FloatSolveConfig::new(
        weights,
        tropo.clone(),
        RangeCorrections::disabled(),
        solve_opts,
        None,
        false,
        false,
    );
    let base_sol = solve_float_epoch(
        &sp3,
        float_epoch.clone(),
        init_state.clone(),
        base_cfg.clone(),
    )
    .unwrap();

    let mut geocentric_state = init_state.clone();
    geocentric_state.position_m = [0.0, 0.0, 0.0];
    let geocentric_sol =
        solve_float_epoch(&sp3, float_epoch.clone(), geocentric_state, base_cfg).unwrap();

    let mut cb_solve = CodeBiasOptions::new(bias_set);
    cb_solve
        .used_observables_default
        .insert(GnssSystem::Gps, ("C1C".to_string(), "C2W".to_string()));
    let mut ppp_solve_opts = PppCorrectionsOptions::new();
    ppp_solve_opts.code_bias = Some(cb_solve);
    let lookup = build_ppp_lookup(&sp3, &[float_epoch.clone()], init_pos, &ppp_solve_opts).unwrap();
    let mut corr_solve = RangeCorrections::disabled();
    corr_solve.ppp = lookup;
    let biased_cfg =
        FloatSolveConfig::new(weights, tropo, corr_solve, solve_opts, None, false, false);
    let biased_sol = solve_float_epoch(&sp3, float_epoch, init_state, biased_cfg).unwrap();
    assert_ne!(
        base_sol.position_m[0].to_bits(),
        biased_sol.position_m[0].to_bits()
    );

    let enc_cb = |entries: &[sidereon_core::ppp_corrections::SatScalarCorrection]| {
        entries
            .iter()
            .map(|e| (e.sat.to_string(), Value::String(h(e.value_m))))
            .collect::<serde_json::Map<String, Value>>()
    };

    json!({
        "bias_sinex_text": bias_sinex_text,
        "rx": hv(&rx),
        "init_pos": hv(&init_pos),
        "first_gps": first_gps.to_string(),
        "glo_channel": glo_channel,
        "glo_f1_hz": h(glo_f1_hz),
        "glo_f2_hz": h(glo_f2_hz),
        "gps_obs": gps_obs.iter().map(|o| json!([o.satellite_id.to_string(), h(o.pseudorange_m)])).collect::<Vec<_>>(),
        "default_code_bias_m": enc_cb(&corr_a.code_bias_m),
        "default_warning_sat": corr_a.diagnostics.warnings[0].at.satellite,
        "default_warning_count": corr_a.diagnostics.warnings.len(),
        "override_code_bias_m": enc_cb(&corr_b.code_bias_m),
        "base_float_position_m": hv(&base_sol.position_m),
        "base_float_clock_m": h(base_sol.epoch_clocks_m[0]),
        "geocentric_float_position_m": hv(&geocentric_sol.position_m),
        "geocentric_float_clock_m": h(geocentric_sol.epoch_clocks_m[0]),
        "biased_float_position_m": hv(&biased_sol.position_m),
        "biased_float_clock_m": h(biased_sol.epoch_clocks_m[0]),
        "biased_float_code_rms_m": h(biased_sol.code_rms_m),
    })
}

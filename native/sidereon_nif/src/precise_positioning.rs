//! Rustler boundary for static multi-epoch PPP float positioning.
//!
//! The solver and range-correction algebra live in
//! `sidereon_core::precise_positioning`; this module decodes Sidereon'
//! normalized epoch/option terms and encodes the unchanged public solution
//! fields.

use crate::callback::nif_with_functions;
use crate::ephemeris_source::{with_observable_source, Source};
use crate::estimation_strategy::{foreign_result, StrategyTerm};
use crate::narrow::{optional, Int};
use rustler::{Encoder, Env, Error, NifResult, NifUntaggedEnum, Term};
use sidereon_core::astro::time::ValidityMode;
use sidereon_core::estimation::{
    estimate, EstimateError, EstimateInput, EstimateOutput, Technique,
};
use sidereon_core::observables::j2000_seconds_from_split;
use sidereon_core::positioning::SurfaceMet;
use sidereon_core::ppp_corrections as ppp;
use sidereon_core::precise_positioning as core;
use sidereon_core::precise_positioning::auto_init::{
    solve_ppp_auto_init_fixed_with_strategy, solve_ppp_auto_init_float_with_strategy,
    PppAutoInitError, PppAutoInitOptions, PppAutoInitStrategy, PppInitialGuess,
};
use sidereon_core::ssr::SsrCorrectedEphemeris;
use sidereon_core::tides::StationTideConstants;
use sidereon_core::{GnssSatelliteId, GnssSystem};
use std::collections::BTreeMap;

type Vec3 = (f64, f64, f64);
type DateTuple = (i32, i32, i32);
type TimeTuple = (i32, i32, i32, i32);
type DateTimeTuple = (DateTuple, TimeTuple);
// (code1, code2, phase1, phase2) signal codes, each `"1C"` or `"C1C"`.
type ObservationSignalsTerm = (String, String, String, String);
type ObservationTerm = (
    String,
    String,
    f64,
    f64,
    f64,
    f64,
    (Option<ObservationSignalsTerm>, Option<Int<i8>>),
);
type EpochTerm = (DateTimeTuple, f64, f64, Vec<ObservationTerm>);
type InitialStateTerm = (
    Vec3,
    Vec<f64>,
    Vec<(String, f64)>,
    Option<f64>,
    Option<(f64, f64)>,
    Vec<(String, f64)>,
);
type CovarianceMatrixTerm = (Vec<Vec<f64>>, Vec<Vec<f64>>);
type OptionalMatrixTerm = Option<Vec<Vec<f64>>>;
type TemporalCorrelationTerm = (f64, f64, Option<f64>, u64, f64, f64, u64);
// (position_covariance, formal_position_covariance, posterior_variance_factor,
//  position_covariance_scale_factor, temporal_position_covariance,
//  temporal_position_covariance_scale_factor, temporal_correlation,
//  tropo_gradient_covariance_m2, formal_tropo_gradient_covariance_m2).
// Position covariances are (ecef_m2, enu_m2) 3x3 row lists; gradient
// covariances are optional north/east 2x2 row lists.
type FloatCovarianceTerm = (
    CovarianceMatrixTerm,
    CovarianceMatrixTerm,
    (f64, f64, bool),
    CovarianceMatrixTerm,
    (f64, TemporalCorrelationTerm),
    OptionalMatrixTerm,
    OptionalMatrixTerm,
);
type FloatStateExtrasTerm = (
    Vec<(String, f64)>,
    Vec<(String, f64)>,
    Option<f64>,
    Option<(f64, f64)>,
);
// (epoch_index, satellite_id, ambiguity_id, code_m, phase_m, code_weight,
//  phase_weight).
type ResidualTerm = (u64, String, String, f64, f64, (f64, f64));
// (max_iterations, position_tolerance_m, clock_tolerance_m,
//  ambiguity_tolerance_m, ztd_tolerance_m).
type FloatSolveOptionsTerm = (u64, f64, f64, f64, f64);

#[derive(Debug, Clone, rustler::NifMap)]
struct SsrCorrectionSizeFields {
    orbit_m: f64,
    clock_m: f64,
}
use crate::ssr_bias_exclusion::{
    decode_ssr_bias_exclusions, encode_ssr_bias_exclusions, PhaseContinuityTokenTerm,
    SsrBiasExclusionTerm, SsrBiasReportTerm,
};
// (epoch_index, satellite_id, ambiguity_id, reason).
type UnplacedObservationTerm<'a> = (u64, String, String, Term<'a>);
// (ssr_bias_exclusions, unplaced_observations, residual_screen,
//  solve_options, residual_screen_removals, solved_epoch_indices).
type FloatProvenanceTerm<'a> = (
    Vec<SsrBiasExclusionTerm>,
    Vec<UnplacedObservationTerm<'a>>,
    bool,
    FloatSolveOptionsTerm,
    Vec<(u64, String)>,
    Vec<u64>,
);
type FloatPayloadTerm<'a> = (
    Vec3,
    Vec<f64>,
    FloatStateExtrasTerm,
    Vec<ResidualTerm>,
    Vec<String>,
    (u64, bool, Term<'a>, f64, f64, f64, FloatCovarianceTerm),
    FloatProvenanceTerm<'a>,
);
type WeightsTerm = (f64, f64, bool);
type SolveOptionsTerm = (u64, f64, f64, f64, f64, Option<f64>, bool);
// (enabled, estimate_ztd, estimate_tropo_gradients,
//  {pressure_hpa, temperature_k, relative_humidity} | nil, vmf1_site_samples | nil).
//  The trailing element selects the tropospheric mapping: `nil` is Niell (the default),
//  `Some([{mjd, ah, aw}, ...])` is VMF1.
type TropoTerm = (
    bool,
    bool,
    bool,
    Option<(f64, f64, f64)>,
    Option<Vec<(f64, f64, f64)>>,
);
/// Weights, solve options, troposphere and range corrections.
type SettingsTerm<'a> = (
    WeightsTerm,
    SolveOptionsTerm,
    TropoTerm,
    CorrectionsTerm<'a>,
);
type FixedAmbiguityTerm = (Vec<(String, f64)>, Vec<(String, f64)>, f64);
type ReceiverFrequencyTerm = (String, Vec3, Vec<(Option<f64>, f64, f64)>);
type ReceiverAntennaTerm = (String, f64, String, f64, Vec<ReceiverFrequencyTerm>);
type SatelliteClockTerm = Vec<(String, Vec<(f64, f64)>)>;
type SatelliteFrequencyTerm = (String, Vec3, Vec<(f64, f64)>);
type SatelliteAntennaTerm = (
    String,
    Option<ValidityTerm>,
    Option<ValidityTerm>,
    Vec<SatelliteFrequencyTerm>,
);
type SatelliteAntennaOptionsTerm = (String, f64, String, f64, Vec<SatelliteAntennaTerm>);
// Precomputed PPP extras (pole tide, ocean loading, code bias) grouped into
// one trailing element so the corrections term stays within rustler's
// seven-element tuple-decoder ceiling.
use crate::ppp_corrections::{CodeBiasTerm, OceanLoadingTerm, PoleTideTerm};
// The last two are the labels of the UT1 policy and of the constants of the station tide.
type TideExtrasTerm<'a> = (
    Option<PoleTideTerm>,
    Option<OceanLoadingTerm>,
    Option<CodeBiasTerm<'a>>,
    Option<SsrBiasesTerm>,
    (String, String),
);
/// `{epoch_index, satellite, ambiguity_id, code_bias_m | nil, phase_bias_m | nil}`.
type StatedBiasTerm = (u64, String, String, Option<f64>, Option<f64>);
/// `{code?, phase?, [{ambiguity_id, signal, token}]}` for the biases of an SSR store.
type StoredBiasesTerm = (bool, bool, Vec<(String, String, PhaseContinuityTokenTerm)>);

#[derive(NifUntaggedEnum)]
enum SsrBiasesTerm {
    Store(StoredBiasesTerm),
    Stated(Vec<StatedBiasTerm>),
}

/// The code and phase biases that a solve takes.
enum SsrBiases {
    /// Those of the store behind the source.
    Store(core::SsrPppBiasOptions),
    /// Those of the caller.
    Stated(Vec<StatedBiasTerm>),
}
type CorrectionsTerm<'a> = (
    bool,
    Option<SatelliteClockTerm>,
    Option<ReceiverAntennaTerm>,
    bool,
    bool,
    Option<SatelliteAntennaOptionsTerm>,
    TideExtrasTerm<'a>,
);

mod atoms {
    rustler::atoms! {
        ok,
        error,
        nil,
        no_ephemeris,
        singular_geometry,
        missing_ambiguity,
        missing_correction,
        missing_satellite_clock,
        missing_wavelength,
        missing_offset,
        fixed,
        not_fixed,
        infinity,
        no_integer_candidates,
        too_many_integer_candidates,
        invalid_dimensions,
        singular_innovation,
        non_finite_result,
        filter_error,
        negative_posterior_variance,
        non_finite_input,
        search_limit_exceeded,
        state_tolerance,
        max_iterations,
        invalid_option,
        invalid_clock_count,
        invalid_solve_option,
        invalid_input,
        insufficient_observations_after_elevation_cutoff,
        insufficient_observations_after_ssr_bias_exclusion,
        no_epochs,
        code_seed_failed,
        code_not_positive,
        ssr_correction_exceeds_limit,
        unrecognized_reason,
        too_few_observations,
        singular_velocity_geometry,
        clean,
        untested,
        numerical_protection_level,
        unsupported_noncentrality,
        unsupported_dof,
        restored,
        cannot_exclude,
        integrity_not_restored,
        passed,
        fault_detected,
        not_enough_redundancy,
        raim,
        invalid_config,
        invalid_residual,
        invalid_geometry,
        dop,
        singular_raim_geometry,
        unsupported_option,
        estimate_residual_ionosphere,
        invalid_field,
        residual_ionosphere_m,
        solid_earth_tide,
        pole_tide,
        ocean_loading,
        phase_windup,
        satellite_antenna,
        code_bias,
        ssr_biases
    }
}

// (initial_guess {position, clock_m} | nil, spp_initial_guess [x, y, z, b],
//  spp_troposphere | nil, spp_met {pressure_hpa, temperature_k, relative_humidity},
//  limits, coarse_search_seeds | nil).
type PppAutoInitTerm<'a> = (
    Option<(Vec3, f64)>,
    (f64, f64, f64, f64),
    Option<bool>,
    Option<(f64, f64, f64)>,
    Term<'a>,
    Option<usize>,
);
type VelocityObservationTerm = (String, Vec3, Vec3, f64, f64, f64);
type VelocityRobustConfigTerm = (f64, f64, u64, f64);
type VelocityConfigTerm = (u64, Option<VelocityRobustConfigTerm>);
type ReceiverVelocityStateTerm = (Vec3, Vec3, f64);
type KinematicStateTerm = (Vec3, f64, f64, Vec<(String, f64)>);
type KinematicNoiseTerm = (String, f64, f64, f64, f64);
type KinematicMotionTerm = (String, Vec3);
type KinematicBaseConfigTerm = (
    KinematicStateTerm,
    Vec<Vec<f64>>,
    KinematicMotionTerm,
    KinematicNoiseTerm,
    f64,
    WeightsTerm,
);

#[rustler::nif]
pub fn precise_positioning_vmf_site_max_samples() -> u64 {
    core::VMF_SITE_MAX_SAMPLES as u64
}

#[rustler::nif]
pub fn precise_positioning_vmf_site_single_sample_clamp_days() -> f64 {
    core::VMF_SITE_SINGLE_SAMPLE_CLAMP_DAYS
}

#[rustler::nif]
pub fn precise_positioning_ppp_auto_init_strategy_default() -> String {
    match PppAutoInitStrategy::default() {
        PppAutoInitStrategy::Reference => "reference",
        PppAutoInitStrategy::Canonical => "canonical",
    }
    .to_string()
}

#[rustler::nif]
pub fn precise_positioning_velocity_config_default() -> VelocityConfigTerm {
    let config = core::VelocityConfig::default();
    (
        config.minimum_observations as u64,
        config.robust.map(encode_velocity_robust_config),
    )
}

#[rustler::nif]
pub fn precise_positioning_velocity_robust_config_default() -> VelocityRobustConfigTerm {
    encode_velocity_robust_config(core::VelocityRobustConfig::default())
}

fn encode_velocity_robust_config(config: core::VelocityRobustConfig) -> VelocityRobustConfigTerm {
    (
        config.huber_k,
        config.scale_floor_m_s,
        config.max_outer as u64,
        config.outer_tol_m_s,
    )
}

#[rustler::nif]
pub fn precise_positioning_stationary_velocity_state(
    position_m: Vec3,
) -> ReceiverVelocityStateTerm {
    let state = core::ReceiverVelocityState::stationary_at(vec3_to_array(position_m));
    (
        array_to_vec3(state.position_m),
        array_to_vec3(state.velocity_m_s),
        state.clock_drift_m_s,
    )
}

#[rustler::nif]
pub fn precise_positioning_predict_range_rate_m_s<'a>(
    env: Env<'a>,
    observation: VelocityObservationTerm,
    receiver: ReceiverVelocityStateTerm,
) -> Term<'a> {
    let observation = match decode_velocity_observation(observation) {
        Ok(observation) => observation,
        Err(field) => return (atoms::error(), (atoms::invalid_input(), field)).encode(env),
    };
    let receiver = core::ReceiverVelocityState {
        position_m: vec3_to_array(receiver.0),
        velocity_m_s: vec3_to_array(receiver.1),
        clock_drift_m_s: receiver.2,
    };
    match core::predict_range_rate_m_s(&observation, receiver) {
        Some(prediction) => (
            atoms::ok(),
            (
                array_to_vec3(prediction.los_unit),
                prediction.range_rate_m_s,
            ),
        )
            .encode(env),
        None => (atoms::error(), (atoms::invalid_input(), "geometry")).encode(env),
    }
}

/// Solve the precise-positioning leaf velocity model from precomputed states.
#[rustler::nif(schedule = "DirtyCpu")]
pub fn precise_positioning_solve_velocity_least_squares<'a>(
    env: Env<'a>,
    observations: Vec<VelocityObservationTerm>,
    receiver_position_m: Vec3,
    config: VelocityConfigTerm,
) -> Term<'a> {
    let observations = match observations
        .into_iter()
        .map(decode_velocity_observation)
        .collect::<Result<Vec<_>, _>>()
    {
        Ok(observations) => observations,
        Err(field) => return (atoms::error(), (atoms::invalid_input(), field)).encode(env),
    };
    let robust = config
        .1
        .map(|(huber_k, scale_floor_m_s, max_outer, outer_tol_m_s)| {
            let mut robust = core::VelocityRobustConfig::default();
            robust.huber_k = huber_k;
            robust.scale_floor_m_s = scale_floor_m_s;
            robust.max_outer = max_outer as usize;
            robust.outer_tol_m_s = outer_tol_m_s;
            robust
        });
    let mut config_value = core::VelocityConfig::default();
    config_value.minimum_observations = config.0 as usize;
    config_value.robust = robust;
    match core::velocity::solve_velocity_least_squares(
        &observations,
        vec3_to_array(receiver_position_m),
        config_value,
    ) {
        Ok(solution) => (
            atoms::ok(),
            (
                array_to_vec3(solution.velocity_m_s),
                solution.clock_drift_m_s,
                solution.residual_rms_m_s,
                solution
                    .used_sats
                    .into_iter()
                    .map(|sat| sat.to_string())
                    .collect::<Vec<_>>(),
                solution
                    .downweighted_sats
                    .into_iter()
                    .map(|sat| sat.to_string())
                    .collect::<Vec<_>>(),
                solution.robust_iterations as u64,
                solution.robust_scale_m_s,
            ),
        )
            .encode(env),
        Err(error @ core::VelocitySolveError::TooFewObservations { required, actual }) => (
            atoms::error(),
            (
                atoms::too_few_observations(),
                required as u64,
                actual as u64,
                error.to_string(),
            ),
        )
            .encode(env),
        Err(error @ core::VelocitySolveError::InvalidInput { field, reason }) => (
            atoms::error(),
            (atoms::invalid_input(), field, reason, error.to_string()),
        )
            .encode(env),
        Err(error @ core::VelocitySolveError::SingularGeometry) => (
            atoms::error(),
            (atoms::singular_velocity_geometry(), error.to_string()),
        )
            .encode(env),
    }
}

fn decode_velocity_observation(
    term: VelocityObservationTerm,
) -> Result<core::VelocityObservation, &'static str> {
    let (sat, position, velocity, measured_range_rate_m_s, sigma_m_s, clock_drift) = term;
    Ok(core::VelocityObservation {
        sat: sat_from_token(&sat).map_err(|_| "satellite_id")?,
        satellite_position_m: vec3_to_array(position),
        satellite_velocity_m_s: vec3_to_array(velocity),
        measured_range_rate_m_s,
        sigma_m_s,
        satellite_clock_drift_m_s: clock_drift,
    })
}

fn precise_positioning_solve_float<'a>(
    env: Env<'a>,
    source: Term<'a>,
    epoch: EpochTerm,
    initial: InitialStateTerm,
    settings: SettingsTerm<'a>,
) -> NifResult<Term<'a>> {
    let epoch = decode_epoch(epoch)?;
    let initial = decode_initial(initial);
    let settings = Settings::decode(settings)?;
    with_observable_source(source, |source, product| {
        let range = settings.range(product, std::slice::from_ref(&epoch), initial.position_m)?;
        let config = settings.float(range, false);
        Ok(encode_result(
            env,
            core::solve_float_epoch(source, epoch, initial, config),
        ))
    })
}

nif_with_functions!(precise_positioning_solve_float(
    source, epoch, initial, settings
));

fn encode_raim_status(status: core::RaimStatus) -> rustler::Atom {
    match status {
        core::RaimStatus::Passed => atoms::passed(),
        core::RaimStatus::FaultDetected => atoms::fault_detected(),
        core::RaimStatus::NotEnoughRedundancy => atoms::not_enough_redundancy(),
    }
}

fn encode_fde_status(status: core::RaimFdeStatus) -> rustler::Atom {
    match status {
        core::RaimFdeStatus::Untested => atoms::untested(),
        core::RaimFdeStatus::Clean => atoms::clean(),
        core::RaimFdeStatus::Restored => atoms::restored(),
        core::RaimFdeStatus::CannotExclude => atoms::cannot_exclude(),
        core::RaimFdeStatus::IntegrityNotRestored => atoms::integrity_not_restored(),
    }
}

fn encode_raim_fde_result<'a>(
    env: Env<'a>,
    result: Result<core::RaimFdeResult, core::RaimFdeError>,
) -> Term<'a> {
    match result {
        Ok(value) => {
            let statistics = value
                .raim
                .satellite_statistics
                .into_iter()
                .map(|s| {
                    (
                        s.satellite_id,
                        s.code,
                        s.phase,
                        s.statistic,
                        s.code_testable,
                        s.phase_testable,
                    )
                })
                .collect::<Vec<_>>();
            let raim = (
                encode_raim_status(value.raim.status),
                value.raim.detected,
                value.raim.test_statistic,
                value.raim.threshold,
                value.raim.redundancy as i64,
                statistics,
                (
                    value.raim.most_likely_fault,
                    value.raim.hpl_m,
                    value.raim.vpl_m,
                ),
            );
            (
                atoms::ok(),
                (
                    encode_float_payload(env, value.solution),
                    raim,
                    value.excluded_sats,
                    encode_fde_status(value.status),
                ),
            )
                .encode(env)
        }
        Err(core::RaimFdeError::Solve(error)) => encode_float_error_detailed(env, error),
        Err(core::RaimFdeError::Raim(error)) => encode_raim_error(env, error),
    }
}

fn encode_raim_error<'a>(env: Env<'a>, error: core::RaimError) -> Term<'a> {
    let message = error.to_string();
    let detail = match error {
        core::RaimError::InvalidConfig { field, reason } => {
            (atoms::invalid_config(), field, Some(reason), message).encode(env)
        }
        core::RaimError::InvalidResidual { field } => (
            atoms::invalid_residual(),
            field,
            Option::<&str>::None,
            message,
        )
            .encode(env),
        core::RaimError::InvalidGeometry { field, reason } => {
            (atoms::invalid_geometry(), field, Some(reason), message).encode(env)
        }
        core::RaimError::Dop(_) => (atoms::dop(), "dop", Option::<&str>::None, message).encode(env),
        core::RaimError::NumericalProtectionLevel => (
            atoms::numerical_protection_level(),
            "",
            None::<&str>,
            message,
        )
            .encode(env),
        core::RaimError::UnsupportedNoncentrality => (
            atoms::unsupported_noncentrality(),
            "",
            None::<&str>,
            message,
        )
            .encode(env),
        core::RaimError::UnsupportedDof { dof, max } => (
            atoms::unsupported_dof(),
            "",
            None::<&str>,
            message,
            (dof as u64, max as u64),
        )
            .encode(env),
        core::RaimError::SingularGeometry => (
            atoms::singular_raim_geometry(),
            "geometry",
            Option::<&str>::None,
            message,
        )
            .encode(env),
    };
    (atoms::error(), (atoms::raim(), detail)).encode(env)
}

/// One float epoch with the RAIM test, and with the exclusion of faults when `exclude` is set.
fn precise_positioning_solve_float_epoch_with_raim<'a>(
    env: Env<'a>,
    source: Term<'a>,
    epoch: EpochTerm,
    initial: InitialStateTerm,
    settings: SettingsTerm<'a>,
    raim: (f64, f64, f64, Option<f64>),
    exclude: bool,
) -> NifResult<Term<'a>> {
    let epoch = decode_epoch(epoch)?;
    let initial = decode_initial(initial);
    let settings = Settings::decode(settings)?;
    let mut rc = core::RaimConfig::default();
    rc.false_alarm_probability = raim.0;
    rc.missed_detection_probability = raim.1;
    rc.measurement_sigma_m = raim.2;
    rc.chi_square_threshold = raim.3;
    with_observable_source(source, |source, product| {
        let range = settings.range(product, std::slice::from_ref(&epoch), initial.position_m)?;
        let config = settings.float(range, false);
        let result = if exclude {
            core::raim::fde_float_epoch(source, epoch, initial, config, rc)
        } else {
            core::solve_float_epoch_with_raim(source, epoch, initial, config, rc)
        };
        Ok(encode_raim_fde_result(env, result))
    })
}

nif_with_functions!(precise_positioning_solve_float_epoch_with_raim(
    source, epoch, initial, settings, raim, exclude
));

fn decode_kinematic_state(term: KinematicStateTerm) -> core::KinematicState {
    core::KinematicState {
        position_m: vec3_to_array(term.0),
        clock_m: term.1,
        ztd_residual_m: term.2,
        ambiguities_m: term.3.into_iter().collect(),
    }
}

fn encode_kinematic_state(state: core::KinematicState) -> KinematicStateTerm {
    (
        array_to_vec3(state.position_m),
        state.clock_m,
        state.ztd_residual_m,
        state.ambiguities_m.into_iter().collect(),
    )
}

fn decode_kinematic_config(
    term: KinematicBaseConfigTerm,
    tropo: core::TroposphereOptions,
    corrections: core::RangeCorrections,
) -> core::KinematicConfig {
    let mut config = core::KinematicConfig::default();
    config.initial_state = decode_kinematic_state(term.0);
    config.initial_covariance_m2 = term.1;
    config.motion = match term.2 .0.as_str() {
        "hold" => core::KinematicMotionModel::Hold,
        _ => core::KinematicMotionModel::ConstantVelocity {
            velocity_m_s: vec3_to_array(term.2 .1),
        },
    };
    config.process_noise = core::KinematicProcessNoise {
        position: match term.3 .0.as_str() {
            "random_walk" => core::KinematicPositionProcessNoise::RandomWalk {
                spectral_density_m2_s: term.3 .1,
            },
            _ => core::KinematicPositionProcessNoise::WhiteNoiseAcceleration {
                spectral_density_m2_s3: term.3 .1,
            },
        },
        clock_white_m2_s: term.3 .2,
        ztd_random_walk_m2_s: term.3 .3,
        ambiguity_hold_m2_s: term.3 .4,
    };
    config.new_ambiguity_variance_m2 = term.4;
    config.weights = decode_weights(term.5);
    config.tropo = tropo;
    config.corrections = corrections;
    config
}

fn encode_kinematic_error<'a>(env: Env<'a>, error: core::KinematicSolveError) -> Term<'a> {
    let message = error.to_string();
    let detail = match error {
        core::KinematicSolveError::NoEphemeris {
            satellite_id,
            reason,
        } => (
            "no_ephemeris",
            Some(satellite_id),
            None::<String>,
            Some(reason.to_string()),
            message,
        )
            .encode(env),
        core::KinematicSolveError::SingularGeometry => (
            "singular_geometry",
            None::<String>,
            None::<String>,
            None::<String>,
            message,
        )
            .encode(env),
        core::KinematicSolveError::InvalidSolveOption { field, reason } => (
            "invalid_solve_option",
            None::<String>,
            Some(field.to_string()),
            Some(reason.to_string()),
            message,
        )
            .encode(env),
        core::KinematicSolveError::InvalidInput { field, reason } => (
            "invalid_input",
            None::<String>,
            Some(field.to_string()),
            Some(reason.to_string()),
            message,
        )
            .encode(env),
        core::KinematicSolveError::MissingCorrection {
            satellite_id,
            correction,
        } => (
            "missing_correction",
            Some(satellite_id),
            None::<String>,
            Some(correction.to_string()),
            message,
        )
            .encode(env),
        core::KinematicSolveError::Ut1OutsideCoverage(reason) => (
            "ut1_outside_coverage",
            None::<String>,
            None::<String>,
            Some(reason.to_string()),
            message,
        )
            .encode(env),
    };
    (atoms::error(), detail).encode(env)
}

fn encode_kinematic_summary<'a>(env: Env<'a>, value: core::KinematicUpdateSummary) -> Term<'a> {
    (
        value.innovation_rms_m,
        value.used_sats,
        encode_ssr_bias_exclusions(&value.ssr_bias_exclusions),
        encode_unplaced_observations(env, &value.unplaced_observations),
    )
        .encode(env)
}

fn encode_kinematic_solution<'a>(env: Env<'a>, value: core::KinematicEpochSolution) -> Term<'a> {
    let status = match value.status {
        core::KinematicEpochStatus::Updated => "updated",
        core::KinematicEpochStatus::PredictedOnly => "predicted_only",
    };
    (
        encode_kinematic_state(core::KinematicState {
            position_m: value.position_m,
            clock_m: value.clock_m,
            ztd_residual_m: value.ztd_residual_m,
            ambiguities_m: value.ambiguities_m,
        }),
        matrix3_to_lists(value.position_covariance_m2),
        value.used_sats,
        value.innovation_rms_m,
        encode_ssr_bias_exclusions(&value.ssr_bias_exclusions),
        encode_unplaced_observations(env, &value.unplaced_observations),
        status,
    )
        .encode(env)
}

#[allow(clippy::too_many_arguments)]
fn precise_positioning_correct_kinematic_state<'a>(
    env: Env<'a>,
    source: Term<'a>,
    correction_epochs: Vec<EpochTerm>,
    epoch_index: u64,
    state: KinematicStateTerm,
    covariance: Vec<Vec<f64>>,
    base: KinematicBaseConfigTerm,
    tropo: TropoTerm,
    corrections: CorrectionsTerm<'a>,
) -> NifResult<Term<'a>> {
    let epochs = decode_epochs(correction_epochs)?;
    let Some(epoch) = usize::try_from(epoch_index)
        .ok()
        .and_then(|index| epochs.get(index))
    else {
        let error = core::KinematicSolveError::InvalidInput {
            field: "epoch_index",
            reason: "outside correction epochs",
        };
        return Ok(encode_kinematic_error(env, error));
    };
    let mut state = decode_kinematic_state(state);
    let mut covariance = covariance;
    let corrections = decode_corrections(corrections)?;
    let tropo = decode_tropo(&tropo)?;
    with_observable_source(source, |source, product| {
        let range = range_corrections(product, &epochs, state.position_m, &corrections)?;
        match core::correct_kinematic_state(
            source,
            epoch_index as usize,
            epoch,
            &mut state,
            &mut covariance,
            &decode_kinematic_config(base, tropo, range),
        ) {
            Ok(summary) => Ok((
                atoms::ok(),
                (
                    encode_kinematic_state(state),
                    covariance,
                    encode_kinematic_summary(env, summary),
                ),
            )
                .encode(env)),
            Err(error) => Ok(encode_kinematic_error(env, error)),
        }
    })
}

nif_with_functions!(precise_positioning_correct_kinematic_state(
    source,
    correction_epochs,
    epoch_index,
    state,
    covariance,
    base,
    tropo,
    corrections
));

fn precise_positioning_solve_kinematic_ppp<'a>(
    env: Env<'a>,
    source: Term<'a>,
    epochs: Vec<EpochTerm>,
    base: KinematicBaseConfigTerm,
    tropo: TropoTerm,
    corrections: CorrectionsTerm<'a>,
) -> NifResult<Term<'a>> {
    let epochs = decode_epochs(epochs)?;
    let initial_position = decode_kinematic_state(base.0.clone()).position_m;
    let corrections = decode_corrections(corrections)?;
    let tropo = decode_tropo(&tropo)?;
    with_observable_source(source, |source, product| {
        let range = range_corrections(product, &epochs, initial_position, &corrections)?;
        let config = decode_kinematic_config(base, tropo, range);
        match core::solve_kinematic_ppp(source, &epochs, config) {
            Ok(values) => Ok((
                atoms::ok(),
                values
                    .into_iter()
                    .map(|value| encode_kinematic_solution(env, value))
                    .collect::<Vec<_>>(),
            )
                .encode(env)),
            Err(error) => Ok(encode_kinematic_error(env, error)),
        }
    })
}

nif_with_functions!(precise_positioning_solve_kinematic_ppp(
    source,
    epochs,
    base,
    tropo,
    corrections
));

/// A float arc from a stated start. `detailed` keeps the field and the reason of a refusal.
#[allow(clippy::too_many_arguments)]
fn precise_positioning_solve_ppp_float<'a>(
    env: Env<'a>,
    source: Term<'a>,
    epochs: Vec<EpochTerm>,
    initial: InitialStateTerm,
    settings: SettingsTerm<'a>,
    residual_screen: bool,
    strategy: StrategyTerm,
    detailed: bool,
) -> NifResult<Term<'a>> {
    let epochs = decode_epochs(epochs)?;
    let initial_state = decode_initial(initial);
    let settings = Settings::decode(settings)?;
    let options = strategy.options(Technique::Ppp)?;
    with_observable_source(source, |source, product| {
        let range = settings.range(product, &epochs, initial_state.position_m)?;
        let input = EstimateInput::PppFloat {
            source,
            epochs: &epochs,
            initial_state,
            config: settings.float(range, residual_screen),
        };
        let result = match estimate(input, options) {
            Ok(EstimateOutput::PppFloat(solution)) => Ok(*solution),
            Err(EstimateError::PppFloat(error)) => Err(error),
            Ok(_) | Err(_) => return Err(foreign_result()),
        };
        Ok(if detailed {
            encode_result_detailed(env, result)
        } else {
            encode_result(env, result)
        })
    })
}

nif_with_functions!(precise_positioning_solve_ppp_float(
    source,
    epochs,
    initial,
    settings,
    residual_screen,
    strategy,
    detailed
));

/// The satellites of each epoch whose state the source extrapolates in a PPP solve.
pub fn precise_positioning_extrapolated_sats(
    _env: Env<'_>,
    source: Term<'_>,
    epochs: Vec<EpochTerm>,
) -> NifResult<Vec<Vec<String>>> {
    let epochs = decode_epochs(epochs)?;
    let sats = with_observable_source(source, |source, _product| {
        Ok(core::extrapolated_sats(source, &epochs))
    })?;
    Ok(sats
        .iter()
        .map(|sats| crate::errors::sat_names(sats))
        .collect())
}

nif_with_functions!(precise_positioning_extrapolated_sats(source, epochs));

/// Decode a float-solution payload into the core solution, as the fixed solve
/// does, and encode it back, as the float solve does. Returns the payload, or
/// `{:error, reason}` for one the decoder refuses.
#[rustler::nif]
pub fn precise_positioning_float_solution_round_trip<'a>(
    env: Env<'a>,
    float_solution: FloatPayloadTerm<'a>,
) -> NifResult<Term<'a>> {
    Ok(encode_float_payload(
        env,
        decode_float_payload(float_solution)?,
    ))
}

/// A fixed arc from a float solution. `detailed` as in the float solve.
#[allow(clippy::too_many_arguments)]
fn precise_positioning_solve_ppp_fixed<'a>(
    env: Env<'a>,
    source: Term<'a>,
    epochs: Vec<EpochTerm>,
    float_solution: FloatPayloadTerm<'a>,
    settings: SettingsTerm<'a>,
    ambiguity: FixedAmbiguityTerm,
    strategy: StrategyTerm,
    detailed: bool,
) -> NifResult<Term<'a>> {
    let epochs = decode_epochs(epochs)?;
    let float_solution = decode_float_payload(float_solution)?;
    let settings = Settings::decode(settings)?;
    let options = strategy.options(Technique::Ppp)?;
    with_observable_source(source, |source, product| {
        let range = settings.range(product, &epochs, float_solution.position_m)?;
        let input = EstimateInput::PppFixed {
            source,
            epochs: &epochs,
            float_solution,
            config: settings.fixed(range, decode_fixed_ambiguity(ambiguity)),
        };
        let result = match estimate(input, options) {
            Ok(EstimateOutput::PppFixed(solution)) => Ok(*solution),
            Err(EstimateError::PppFixed(error)) => Err(error),
            Ok(_) | Err(_) => return Err(foreign_result()),
        };
        Ok(if detailed {
            encode_fixed_result_detailed(env, result)
        } else {
            encode_fixed_result(env, result)
        })
    })
}

nif_with_functions!(precise_positioning_solve_ppp_fixed(
    source,
    epochs,
    float_solution,
    settings,
    ambiguity,
    strategy,
    detailed
));

/// A float arc whose start comes from the code of its epochs.
#[allow(clippy::too_many_arguments)]
fn precise_positioning_solve_ppp_auto_init_float<'a>(
    env: Env<'a>,
    source: Term<'a>,
    epochs: Vec<EpochTerm>,
    auto_init: PppAutoInitTerm<'a>,
    settings: SettingsTerm<'a>,
    residual_screen: bool,
    strategy: StrategyTerm,
) -> NifResult<Term<'a>> {
    let epochs = decode_epochs(epochs)?;
    let options = decode_auto_init(auto_init)?;
    let settings = Settings::decode(settings)?;
    let strategy = auto_init_strategy(strategy)?;
    with_observable_source(source, |source, product| {
        let range = settings.range(product, &epochs, auto_init_reference(&options))?;
        let config = settings.float(range, residual_screen);
        let result =
            solve_ppp_auto_init_float_with_strategy(source, &epochs, options, config, strategy);
        Ok(match result {
            Ok(solution) => encode_result(env, Ok(solution)),
            Err(error) => encode_auto_init_float_error(env, error),
        })
    })
}

nif_with_functions!(precise_positioning_solve_ppp_auto_init_float(
    source,
    epochs,
    auto_init,
    settings,
    residual_screen,
    strategy
));

/// A fixed arc whose start comes from the code of its epochs.
#[allow(clippy::too_many_arguments)]
fn precise_positioning_solve_ppp_auto_init_fixed<'a>(
    env: Env<'a>,
    source: Term<'a>,
    epochs: Vec<EpochTerm>,
    auto_init: PppAutoInitTerm<'a>,
    settings: SettingsTerm<'a>,
    residual_screen: bool,
    ambiguity: FixedAmbiguityTerm,
    strategy: StrategyTerm,
) -> NifResult<Term<'a>> {
    let epochs = decode_epochs(epochs)?;
    let options = decode_auto_init(auto_init)?;
    let settings = Settings::decode(settings)?;
    let strategy = auto_init_strategy(strategy)?;
    with_observable_source(source, |source, product| {
        let range = settings.range(product, &epochs, auto_init_reference(&options))?;
        let float_config = settings.float(range.clone(), residual_screen);
        let fixed_config = settings.fixed(range, decode_fixed_ambiguity(ambiguity));
        let result = solve_ppp_auto_init_fixed_with_strategy(
            source,
            &epochs,
            options,
            float_config,
            fixed_config,
            strategy,
        );
        Ok(match result {
            Ok(solution) => encode_fixed_result(env, Ok(solution)),
            Err(PppAutoInitError::Float(error)) => {
                encode_fixed_result(env, Err(core::FixedSolveError::Float(error)))
            }
            Err(PppAutoInitError::Fixed(error)) => encode_fixed_result(env, Err(error)),
            Err(error) => encode_auto_init_seed_error(env, error),
        })
    })
}

nif_with_functions!(precise_positioning_solve_ppp_auto_init_fixed(
    source,
    epochs,
    auto_init,
    settings,
    residual_screen,
    ambiguity,
    strategy
));

fn auto_init_strategy(strategy: StrategyTerm) -> NifResult<PppAutoInitStrategy> {
    match strategy {
        StrategyTerm::Reference => Ok(PppAutoInitStrategy::Reference),
        StrategyTerm::Canonical => Ok(PppAutoInitStrategy::Canonical),
        StrategyTerm::OwnedDeterministic => Err(crate::estimation_strategy::no_such_strategy()),
    }
}

/// Decode the auto-init policy term into [`PppAutoInitOptions`].
fn decode_auto_init(term: PppAutoInitTerm<'_>) -> NifResult<PppAutoInitOptions> {
    let (initial_guess, spp_initial_guess, spp_troposphere, met, limits, coarse_search_seeds) =
        term;
    let options = PppAutoInitOptions::default()
        .with_initial_guess(initial_guess.map(|(position, clock_m)| PppInitialGuess {
            position_m: vec3_to_array(position),
            clock_m,
        }))
        .with_spp_initial_guess([
            spp_initial_guess.0,
            spp_initial_guess.1,
            spp_initial_guess.2,
            spp_initial_guess.3,
        ])
        .with_spp_met(met.map_or(SurfaceMet::default(), |met| SurfaceMet {
            pressure_hpa: met.0,
            temperature_k: met.1,
            relative_humidity: met.2,
        }))
        .with_spp_policy(crate::spp::decode_policy(limits, coarse_search_seeds)?);
    // A stated choice replaces the troposphere of the PPP solve.
    Ok(match spp_troposphere {
        None => options,
        Some(true) => options.with_spp_troposphere(true),
        Some(false) => options.with_follow_ppp_troposphere(false),
    })
}

fn has_ppp_precomputed_options(options: &ppp::PppCorrectionsOptions) -> bool {
    options.solid_earth_tide
        || options.pole_tide.is_some()
        || options.ocean_loading.is_some()
        || options.phase_windup
        || options.satellite_antenna.is_some()
        || options.code_bias.is_some()
}

fn unsupported_ppp_option(options: &ppp::PppCorrectionsOptions) -> rustler::Atom {
    if options.solid_earth_tide {
        atoms::solid_earth_tide()
    } else if options.pole_tide.is_some() {
        atoms::pole_tide()
    } else if options.ocean_loading.is_some() {
        atoms::ocean_loading()
    } else if options.phase_windup {
        atoms::phase_windup()
    } else if options.satellite_antenna.is_some() {
        atoms::satellite_antenna()
    } else {
        atoms::code_bias()
    }
}

/// The position where an auto-init solve evaluates its range corrections: the stated start, or
/// else the start of the code solve.
fn auto_init_reference(options: &PppAutoInitOptions) -> [f64; 3] {
    let [x, y, z, _clock] = options.spp_initial_guess;
    options
        .initial_guess
        .map_or([x, y, z], |guess| guess.position_m)
}

/// The range corrections of an arc at a reference position. The precomputed ones take an SP3
/// product, and the biases of a store the source that applies its orbits and clocks.
fn range_corrections(
    product: &Source<'_>,
    epochs: &[core::FloatEpoch],
    reference_position: [f64; 3],
    corrections: &DecodedCorrections,
) -> NifResult<core::RangeCorrections> {
    let options = &corrections.ppp_options;
    let ppp = match product.sp3() {
        _ if !has_ppp_precomputed_options(options) => core::PppCorrectionLookup::default(),
        Some(sp3) => {
            let built = ppp::build_with_validity_and_tide_constants(
                sp3,
                &correction_epochs(epochs),
                reference_position,
                options,
                corrections.validity,
                corrections.tide_constants,
            )
            .map_err(crate::ppp_corrections::encode_ppp_corrections_error)?;
            core::PppCorrectionLookup::from_options(built.value, options)
        }
        None => {
            return Err(Error::Term(Box::new((
                atoms::unsupported_option(),
                unsupported_ppp_option(options),
            ))));
        }
    };
    let ppp = match &corrections.ssr_biases {
        None => ppp,
        Some(SsrBiases::Store(options)) => {
            ppp.with_ssr_biases(ssr_product(product)?, epochs, options)
                .0
        }
        Some(SsrBiases::Stated(rows)) => with_stated_biases(ppp, epochs, rows)?,
    };
    Ok(core::RangeCorrections {
        receiver_antenna: corrections.receiver_antenna.clone(),
        sat_clock_relativity: corrections.sat_clock_relativity,
        satellite_clock: corrections.satellite_clock.clone(),
        ppp,
    })
}

fn ssr_product<'a>(product: &Source<'a>) -> NifResult<&'a SsrCorrectedEphemeris<'a>> {
    product
        .ssr
        .ok_or_else(|| Error::Term(Box::new((atoms::unsupported_option(), atoms::ssr_biases()))))
}

fn correction_epochs(epochs: &[core::FloatEpoch]) -> Vec<ppp::PppCorrectionEpoch> {
    epochs
        .iter()
        .map(|epoch| ppp::PppCorrectionEpoch {
            epoch: epoch.epoch,
            t_rx_j2000_s: epoch.t_rx_j2000_s,
            observations: epoch
                .observations
                .iter()
                .map(|obs| ppp::PppCorrectionObservation {
                    sat: obs.sat,
                    freq1_hz: obs.freq1_hz,
                    freq2_hz: obs.freq2_hz,
                    glonass_channel: obs.glonass_channel,
                })
                .collect(),
        })
        .collect()
}

/// The lookup with the biases of the caller. A row that belongs to no observation or repeats
/// one is refused.
fn with_stated_biases(
    mut lookup: core::PppCorrectionLookup,
    epochs: &[core::FloatEpoch],
    rows: &[StatedBiasTerm],
) -> NifResult<core::PppCorrectionLookup> {
    let refused = || Error::Term(Box::new((atoms::invalid_option(), atoms::ssr_biases())));
    for (epoch_index, satellite, ambiguity_id, code_m, phase_m) in rows {
        let sat = sat_from_token(satellite)?;
        let epoch_index = usize_from(*epoch_index, "ssr_biases epoch_index")?;
        let observed = epochs.get(epoch_index).is_some_and(|epoch| {
            epoch
                .observations
                .iter()
                .any(|obs| obs.sat == sat && obs.ambiguity_id == *ambiguity_id)
        });
        let key = (sat, epoch_index, ambiguity_id.clone());
        let repeated =
            lookup.ssr_code_bias_m.contains_key(&key) || lookup.phase_bias_m.contains_key(&key);
        if !observed || repeated {
            return Err(refused());
        }
        if let Some(code_m) = code_m {
            lookup.ssr_code_bias_m.insert(key.clone(), *code_m);
        }
        if let Some(phase_m) = phase_m {
            lookup.phase_bias_m.insert(key, *phase_m);
        }
    }
    lookup.ssr_code_bias_enabled = !lookup.ssr_code_bias_m.is_empty();
    lookup.phase_bias_enabled = !lookup.phase_bias_m.is_empty();
    Ok(lookup)
}

fn decode_ssr_biases(term: SsrBiasesTerm) -> NifResult<SsrBiases> {
    Ok(match term {
        SsrBiasesTerm::Stated(rows) => SsrBiases::Stated(rows),
        SsrBiasesTerm::Store(stored) => SsrBiases::Store(decode_stored_biases(stored)?),
    })
}

fn decode_stored_biases(
    (code, phase, continuity): StoredBiasesTerm,
) -> NifResult<core::SsrPppBiasOptions> {
    let mut options = core::SsrPppBiasOptions::new()
        .with_apply_code_biases(code)
        .with_apply_phase_biases(phase);
    for (ambiguity_id, signal, token) in continuity {
        let signal = sidereon_core::ssr::SignalCode::parse(&signal)
            .ok_or_else(|| Error::Term(Box::new((atoms::invalid_option(), atoms::ssr_biases()))))?;
        options = options.with_phase_continuity_token(ambiguity_id, signal, token.decode()?);
    }
    Ok(options)
}

/// What the store behind a source has for the biases of each observation.
fn precise_positioning_ssr_bias_report<'a>(
    env: Env<'a>,
    source: Term<'a>,
    epochs: Vec<EpochTerm>,
    options: StoredBiasesTerm,
) -> NifResult<Term<'a>> {
    let epochs = decode_epochs(epochs)?;
    let options = decode_stored_biases(options)?;
    with_observable_source(source, |_source, product| {
        let (_, report) = core::PppCorrectionLookup::default().with_ssr_biases(
            ssr_product(product)?,
            &epochs,
            &options,
        );
        Ok((atoms::ok(), SsrBiasReportTerm::from(report)).encode(env))
    })
}

nif_with_functions!(precise_positioning_ssr_bias_report(source, epochs, options));

/// `{code?, phase?}`, the biases that are asked for when nothing is stated.
#[rustler::nif]
fn precise_positioning_ssr_bias_options_default() -> (bool, bool) {
    let options = core::SsrPppBiasOptions::default();
    (options.apply_code_biases, options.apply_phase_biases)
}

/// The settings that the static PPP solves share.
struct Settings {
    weights: core::MeasurementWeights,
    tropo: core::TroposphereOptions,
    options: core::FloatSolveOptions,
    elevation_cutoff_deg: Option<f64>,
    estimate_residual_ionosphere: bool,
    corrections: DecodedCorrections,
}

impl Settings {
    fn decode((weights, options, tropo, corrections): SettingsTerm<'_>) -> NifResult<Self> {
        Ok(Self {
            weights: decode_weights(weights),
            tropo: decode_tropo(&tropo)?,
            options: decode_solve_options(options),
            elevation_cutoff_deg: options.5,
            estimate_residual_ionosphere: options.6,
            corrections: decode_corrections(corrections)?,
        })
    }

    fn range(
        &self,
        product: &Source<'_>,
        epochs: &[core::FloatEpoch],
        reference_position: [f64; 3],
    ) -> NifResult<core::RangeCorrections> {
        range_corrections(product, epochs, reference_position, &self.corrections)
    }

    fn float(&self, range: core::RangeCorrections, screen: bool) -> core::FloatSolveConfig {
        core::FloatSolveConfig::new(
            self.weights,
            self.tropo,
            range,
            self.options,
            self.elevation_cutoff_deg,
            screen,
            self.estimate_residual_ionosphere,
        )
    }

    fn fixed(
        &self,
        range: core::RangeCorrections,
        ambiguity: core::FixedAmbiguityOptions,
    ) -> core::FixedSolveConfig {
        core::FixedSolveConfig::new(
            self.weights,
            self.tropo,
            range,
            self.options,
            self.elevation_cutoff_deg,
            ambiguity,
            self.estimate_residual_ionosphere,
        )
    }
}

/// Encode an auto-init float-driver error. The driver only surfaces the empty
/// arc, an SPP seed failure, or a float solve failure on this path.
fn encode_auto_init_float_error<'a>(env: Env<'a>, error: PppAutoInitError) -> Term<'a> {
    match error {
        PppAutoInitError::Float(error) => encode_result(env, Err(error)),
        other => encode_auto_init_seed_error(env, other),
    }
}

/// Encode the auto-init seed-stage errors (empty arc or SPP code-seed failure).
fn encode_auto_init_seed_error<'a>(env: Env<'a>, error: PppAutoInitError) -> Term<'a> {
    match error {
        PppAutoInitError::EmptyEpochs => (atoms::error(), atoms::no_epochs()).encode(env),
        PppAutoInitError::CodeSeedFailed {
            epoch_index,
            source,
        } => (
            atoms::error(),
            (
                atoms::code_seed_failed(),
                epoch_index as i64,
                source.to_string(),
            ),
        )
            .encode(env),
        PppAutoInitError::Float(error) => encode_result(env, Err(error)),
        PppAutoInitError::Fixed(error) => encode_fixed_result(env, Err(error)),
    }
}

struct DecodedCorrections {
    sat_clock_relativity: bool,
    satellite_clock: Option<core::SatelliteClockCorrections>,
    receiver_antenna: Option<core::ReceiverAntennaOptions>,
    ppp_options: ppp::PppCorrectionsOptions,
    ssr_biases: Option<SsrBiases>,
    validity: ValidityMode,
    tide_constants: StationTideConstants,
}

fn decode_epochs(epochs: Vec<EpochTerm>) -> NifResult<Vec<core::FloatEpoch>> {
    epochs.into_iter().map(decode_epoch).collect()
}

fn decode_epoch(epoch: EpochTerm) -> NifResult<core::FloatEpoch> {
    let (datetime, jd_whole, jd_fraction, observations) = epoch;
    let observations = observations
        .into_iter()
        .map(
            |(
                satellite_id,
                ambiguity_id,
                code_m,
                phase_m,
                freq1_hz,
                freq2_hz,
                (signals, glonass_channel),
            )| {
                Ok(core::FloatObservation {
                    sat: sat_from_token(&satellite_id)?,
                    satellite_id,
                    ambiguity_id,
                    code_m,
                    phase_m,
                    freq1_hz,
                    freq2_hz,
                    glonass_channel: optional(glonass_channel),
                    signals: signals.map(decode_observation_signals).transpose()?,
                })
            },
        )
        .collect::<NifResult<Vec<_>>>()?;
    Ok(core::FloatEpoch {
        epoch: civil_from_tuple(datetime)?,
        jd_whole,
        jd_fraction,
        t_rx_j2000_s: j2000_seconds_from_split(jd_whole, jd_fraction)
            .map_err(crate::errors::invalid_input)?,
        observations,
    })
}

/// The tracking codes of an observation's two pseudoranges and two carrier
/// phases, each a band and attribute (`"1C"`) or a RINEX 3 observation code
/// (`"C1C"`, `"L1C"`) read as written.
fn decode_observation_signals(
    term: ObservationSignalsTerm,
) -> NifResult<core::FloatObservationSignals> {
    let (code1, code2, phase1, phase2) = term;
    let parse = |text: &str, name: &str| {
        sidereon_core::ssr::SignalCode::parse(text).ok_or_else(|| {
            Error::Term(Box::new(format!(
                "observation signal {name} {text:?} is not a band and tracking attribute"
            )))
        })
    };
    Ok(core::FloatObservationSignals {
        code1: parse(&code1, "code1")?,
        code2: parse(&code2, "code2")?,
        phase1: parse(&phase1, "phase1")?,
        phase2: parse(&phase2, "phase2")?,
    })
}

fn decode_initial(initial: InitialStateTerm) -> core::FloatState {
    let (position, clocks_m, ambiguities, ztd_m, tropo_gradients, residual_ionosphere) = initial;
    let (tropo_gradient_north_m, tropo_gradient_east_m) = tropo_gradients.unwrap_or((0.0, 0.0));
    core::FloatState {
        position_m: vec3_to_array(position),
        clocks_m,
        ambiguities_m: ambiguities.into_iter().collect(),
        ztd_m: ztd_m.unwrap_or(0.0),
        tropo_gradient_north_m,
        tropo_gradient_east_m,
        residual_ionosphere_m: residual_ionosphere.into_iter().collect(),
    }
}

fn matrix3_to_lists(m: [[f64; 3]; 3]) -> Vec<Vec<f64>> {
    m.iter().map(|row| row.to_vec()).collect()
}

fn lists_to_matrix3(v: &[Vec<f64>]) -> NifResult<[[f64; 3]; 3]> {
    if v.len() != 3 || v.iter().any(|row| row.len() != 3) {
        return Err(Error::Term(Box::new(
            "expected a 3x3 covariance matrix".to_string(),
        )));
    }
    Ok([
        [v[0][0], v[0][1], v[0][2]],
        [v[1][0], v[1][1], v[1][2]],
        [v[2][0], v[2][1], v[2][2]],
    ])
}

fn matrix2_to_lists(m: [[f64; 2]; 2]) -> Vec<Vec<f64>> {
    m.iter().map(|row| row.to_vec()).collect()
}

fn lists_to_matrix2(v: &[Vec<f64>]) -> NifResult<[[f64; 2]; 2]> {
    if v.len() != 2 || v.iter().any(|row| row.len() != 2) {
        return Err(Error::Term(Box::new(
            "expected a 2x2 covariance matrix".to_string(),
        )));
    }
    Ok([[v[0][0], v[0][1]], [v[1][0], v[1][1]]])
}

fn decode_float_payload<'a>(term: FloatPayloadTerm<'a>) -> NifResult<core::FloatSolution> {
    let (
        position,
        epoch_clocks_m,
        (ambiguities_m, residual_ionosphere_m, ztd_residual_m, tropo_gradients),
        residuals_m,
        used_sats,
        (
            iterations,
            converged,
            status,
            code_rms_m,
            phase_rms_m,
            weighted_rms_m,
            (
                (position_cov_ecef, position_cov_enu),
                (formal_cov_ecef, formal_cov_enu),
                (
                    posterior_variance_factor,
                    position_covariance_scale_factor,
                    posterior_variance_factor_estimated,
                ),
                (temporal_cov_ecef, temporal_cov_enu),
                (temporal_position_covariance_scale_factor, temporal_correlation),
                tropo_gradient_covariance_m2,
                formal_tropo_gradient_covariance_m2,
            ),
        ),
        (
            ssr_bias_exclusions,
            unplaced_observations,
            residual_screen,
            solve_options,
            residual_screen_removals,
            solved_epoch_indices,
        ),
    ) = term;
    let (tropo_gradient_north_m, tropo_gradient_east_m) = match tropo_gradients {
        Some((north, east)) => (Some(north), Some(east)),
        None => (None, None),
    };
    Ok(core::FloatSolution {
        position_m: vec3_to_array(position),
        epoch_clocks_m,
        ambiguities_m: ambiguities_m.into_iter().collect(),
        residual_ionosphere_m: residual_ionosphere_m.into_iter().collect(),
        ztd_residual_m,
        tropo_gradient_north_m,
        tropo_gradient_east_m,
        tropo_gradient_covariance_m2: tropo_gradient_covariance_m2
            .as_deref()
            .map(lists_to_matrix2)
            .transpose()?,
        formal_tropo_gradient_covariance_m2: formal_tropo_gradient_covariance_m2
            .as_deref()
            .map(lists_to_matrix2)
            .transpose()?,
        residuals_m: residuals_m
            .into_iter()
            .map(
                |(
                    epoch_index,
                    satellite_id,
                    ambiguity_id,
                    code_m,
                    phase_m,
                    (code_weight, phase_weight),
                )| {
                    Ok(core::FloatResidual {
                        epoch_index: usize_from(epoch_index, "residual epoch_index")?,
                        satellite_id,
                        ambiguity_id,
                        code_m,
                        phase_m,
                        code_weight,
                        phase_weight,
                    })
                },
            )
            .collect::<NifResult<Vec<_>>>()?,
        used_sats,
        iterations: iterations as usize,
        converged,
        status: decode_float_status(status)?,
        code_rms_m,
        phase_rms_m,
        weighted_rms_m,
        position_covariance: core::PositionCovariance {
            ecef_m2: lists_to_matrix3(&position_cov_ecef)?,
            enu_m2: lists_to_matrix3(&position_cov_enu)?,
        },
        formal_position_covariance: core::PositionCovariance {
            ecef_m2: lists_to_matrix3(&formal_cov_ecef)?,
            enu_m2: lists_to_matrix3(&formal_cov_enu)?,
        },
        posterior_variance_factor,
        posterior_variance_factor_estimated,
        position_covariance_scale_factor,
        temporal_position_covariance: core::PositionCovariance {
            ecef_m2: lists_to_matrix3(&temporal_cov_ecef)?,
            enu_m2: lists_to_matrix3(&temporal_cov_enu)?,
        },
        temporal_position_covariance_scale_factor,
        temporal_correlation: decode_temporal_correlation(temporal_correlation),
        ssr_bias_exclusions: decode_ssr_bias_exclusions(ssr_bias_exclusions)?,
        solved_epoch_indices: solved_epoch_indices
            .into_iter()
            .map(|index| usize_from(index, "solved_epoch_indices"))
            .collect::<NifResult<Vec<_>>>()?,
        unplaced_observations: unplaced_observations
            .into_iter()
            .map(decode_unplaced_observation)
            .collect::<NifResult<Vec<_>>>()?,
        residual_screen,
        solve_options: decode_float_solve_options(solve_options),
        residual_screen_removals: decode_observation_keys(
            residual_screen_removals,
            "residual_screen_removals",
        )?,
    })
}

fn usize_from(value: u64, name: &str) -> NifResult<usize> {
    usize::try_from(value).map_err(|_| {
        Error::Term(Box::new(format!(
            "float solution {name} {value} does not fit this platform's index width"
        )))
    })
}

fn decode_observation_keys(
    keys: Vec<(u64, String)>,
    name: &str,
) -> NifResult<Vec<(usize, String)>> {
    keys.into_iter()
        .map(|(epoch_index, ambiguity_id)| Ok((usize_from(epoch_index, name)?, ambiguity_id)))
        .collect()
}

fn decode_float_solve_options(term: FloatSolveOptionsTerm) -> core::FloatSolveOptions {
    core::FloatSolveOptions::default()
        .with_max_iterations(term.0 as usize)
        .with_position_tolerance_m(term.1)
        .with_clock_tolerance_m(term.2)
        .with_ambiguity_tolerance_m(term.3)
        .with_ztd_tolerance_m(term.4)
}

fn encode_float_solve_options(options: core::FloatSolveOptions) -> FloatSolveOptionsTerm {
    (
        options.max_iterations as u64,
        options.position_tolerance_m,
        options.clock_tolerance_m,
        options.ambiguity_tolerance_m,
        options.ztd_tolerance_m,
    )
}

fn encode_residuals(residuals: Vec<core::FloatResidual>) -> Vec<ResidualTerm> {
    residuals
        .into_iter()
        .map(|r| {
            (
                r.epoch_index as u64,
                r.satellite_id,
                r.ambiguity_id,
                r.code_m,
                r.phase_m,
                (r.code_weight, r.phase_weight),
            )
        })
        .collect()
}

pub(crate) fn encode_unplaced_observations<'a>(
    env: Env<'a>,
    unplaced: &[core::UnplacedObservation],
) -> Vec<UnplacedObservationTerm<'a>> {
    unplaced
        .iter()
        .map(|observation| {
            (
                observation.epoch_index as u64,
                observation.satellite_id.clone(),
                observation.ambiguity_id.clone(),
                match observation.reason {
                    core::UnplacedObservationReason::CodeNotPositive => {
                        atoms::code_not_positive().encode(env)
                    }
                    core::UnplacedObservationReason::SsrCorrectionExceedsLimit(size) => (
                        atoms::ssr_correction_exceeds_limit(),
                        SsrCorrectionSizeFields {
                            orbit_m: size.orbit_m,
                            clock_m: size.clock_m,
                        },
                    )
                        .encode(env),
                    _ => atoms::unrecognized_reason().encode(env),
                },
            )
        })
        .collect()
}

fn decode_unplaced_observation(
    term: UnplacedObservationTerm<'_>,
) -> NifResult<core::UnplacedObservation> {
    let (epoch_index, satellite_id, ambiguity_id, reason) = term;
    let reason = if reason
        .decode::<rustler::Atom>()
        .is_ok_and(|value| value == atoms::code_not_positive())
    {
        core::UnplacedObservationReason::CodeNotPositive
    } else if let Ok((reason_atom, size)) =
        reason.decode::<(rustler::Atom, SsrCorrectionSizeFields)>()
    {
        if reason_atom != atoms::ssr_correction_exceeds_limit() {
            return Err(Error::Term(Box::new("unknown unplaced-observation reason")));
        }
        core::UnplacedObservationReason::SsrCorrectionExceedsLimit(
            sidereon_core::ssr::SsrCorrectionSize {
                orbit_m: size.orbit_m,
                clock_m: size.clock_m,
            },
        )
    } else {
        return Err(Error::Term(Box::new("invalid unplaced-observation reason")));
    };
    Ok(core::UnplacedObservation {
        epoch_index: usize_from(epoch_index, "unplaced_observations")?,
        satellite_id,
        ambiguity_id,
        reason,
    })
}

fn encode_observation_keys(keys: &[(usize, String)]) -> Vec<(u64, String)> {
    keys.iter()
        .map(|(epoch_index, ambiguity_id)| (*epoch_index as u64, ambiguity_id.clone()))
        .collect()
}

fn decode_temporal_correlation(term: TemporalCorrelationTerm) -> core::TemporalCorrelationSummary {
    core::TemporalCorrelationSummary {
        lag1_autocorrelation: term.0,
        decorrelation_time_epochs: term.1,
        decorrelation_time_s: term.2,
        nominal_sample_count: term.3 as usize,
        effective_sample_count: term.4,
        variance_inflation_factor: term.5,
        arcs_used: term.6 as usize,
    }
}

fn decode_float_status(status: Term<'_>) -> NifResult<core::FloatStatus> {
    match status.atom_to_string()?.as_str() {
        "state_tolerance" => Ok(core::FloatStatus::StateTolerance),
        "max_iterations" => Ok(core::FloatStatus::MaxIterations),
        other => Err(Error::Term(Box::new(format!(
            "unknown PPP float status {other}"
        )))),
    }
}

/// `{:ok, {code, phase}}`, the weights of two standard deviations in metres.
#[rustler::nif]
fn precise_positioning_weights_from_sigmas(
    env: Env<'_>,
    code_sigma_m: f64,
    phase_sigma_m: f64,
) -> Term<'_> {
    match core::MeasurementWeights::from_sigmas(code_sigma_m, phase_sigma_m, false) {
        Ok(weights) => (atoms::ok(), (weights.code, weights.phase)).encode(env),
        Err(_) => {
            let key = if core::MeasurementWeights::from_sigmas(code_sigma_m, 1.0, false).is_err() {
                "code_sigma_m"
            } else {
                "phase_sigma_m"
            };
            let refusal = crate::spp::atom_from(env, "invalid_sigma");
            (atoms::error(), (refusal, crate::spp::atom_from(env, key))).encode(env)
        }
    }
}

fn decode_weights(weights: WeightsTerm) -> core::MeasurementWeights {
    core::MeasurementWeights {
        code: weights.0,
        phase: weights.1,
        elevation_weighting: weights.2,
    }
}

fn decode_solve_options(options: SolveOptionsTerm) -> core::FloatSolveOptions {
    core::FloatSolveOptions::default()
        .with_max_iterations(options.0 as usize)
        .with_position_tolerance_m(options.1)
        .with_clock_tolerance_m(options.2)
        .with_ambiguity_tolerance_m(options.3)
        .with_ztd_tolerance_m(options.4)
}

fn decode_tropo(tropo: &TropoTerm) -> NifResult<core::TroposphereOptions> {
    // Without stated weather the core decides on it.
    let met = match tropo.3 {
        Some((pressure_hpa, temperature_k, relative_humidity)) => {
            sidereon_core::atmosphere::troposphere::Met::new(
                pressure_hpa,
                temperature_k,
                relative_humidity,
            )
            .map_err(crate::errors::invalid_input)?
        }
        None => core::TroposphereOptions::disabled().met,
    };
    Ok(core::TroposphereOptions::new(met)
        .with_enabled(tropo.0)
        .with_estimate_ztd(tropo.1)
        .with_estimate_tropo_gradients(tropo.2)
        .with_mapping(decode_tropo_mapping(tropo.4.clone())?))
}

/// Decode the tropospheric mapping selection. `None` is the climatological
/// Niell (1996) mapping (the prior, byte-identical default). `Some(samples)` is
/// VMF1 driven by a site-wise `a`-coefficient series, each sample
/// `{mjd, ah, aw}`.
fn decode_tropo_mapping(
    term: Option<Vec<(f64, f64, f64)>>,
) -> NifResult<sidereon_core::precise_positioning::TropoMapping> {
    use sidereon_core::precise_positioning::{TropoMapping, VmfSiteSample, VmfSiteSeries};
    match term {
        None => Ok(TropoMapping::Niell),
        Some(samples) => {
            let parsed: Vec<VmfSiteSample> = samples
                .into_iter()
                .map(|(mjd, ah, aw)| VmfSiteSample { mjd, ah, aw })
                .collect();
            let series = VmfSiteSeries::new(&parsed).map_err(crate::errors::invalid_input)?;
            Ok(TropoMapping::Vmf1(series))
        }
    }
}

fn decode_fixed_ambiguity(term: FixedAmbiguityTerm) -> core::FixedAmbiguityOptions {
    let (wavelengths_m, offsets_m, ratio_threshold) = term;
    let mut options = core::FixedAmbiguityOptions::new(ratio_threshold);
    options.wavelengths_m = wavelengths_m.into_iter().collect();
    options.offsets_m = offsets_m.into_iter().collect();
    options
}

fn decode_corrections(term: CorrectionsTerm<'_>) -> NifResult<DecodedCorrections> {
    let (
        sat_clock_relativity,
        satellite_clock,
        receiver_antenna,
        solid_earth_tide,
        phase_windup,
        satellite_antenna,
        (pole_tide, ocean_loading, code_bias, ssr_biases, (validity, tide_constants)),
    ) = term;
    let ppp_options = ppp::PppCorrectionsOptions::new()
        .with_solid_earth_tide(solid_earth_tide)
        .with_pole_tide(crate::ppp_corrections::decode_pole_tide(pole_tide))
        .with_ocean_loading(crate::ppp_corrections::decode_ocean_loading(ocean_loading)?)
        .with_phase_windup(phase_windup)
        .with_satellite_antenna(decode_satellite_antenna_options(satellite_antenna)?)
        .with_code_bias(crate::ppp_corrections::decode_code_bias(code_bias)?);
    Ok(DecodedCorrections {
        sat_clock_relativity,
        satellite_clock: decode_satellite_clock(satellite_clock)?,
        receiver_antenna: decode_receiver_antenna(receiver_antenna),
        ppp_options,
        ssr_biases: ssr_biases.map(decode_ssr_biases).transpose()?,
        validity: crate::ppp_corrections::validity_mode(&validity)?,
        tide_constants: crate::ppp_corrections::station_tide_constants(&tide_constants)?,
    })
}

fn decode_satellite_clock(
    term: Option<SatelliteClockTerm>,
) -> NifResult<Option<core::SatelliteClockCorrections>> {
    let Some(series) = term else {
        return Ok(None);
    };
    let mut out = BTreeMap::new();
    for (sat, records) in series {
        out.insert(sat_from_token(&sat)?, records);
    }
    Ok(Some(core::SatelliteClockCorrections { series: out }))
}

fn decode_receiver_antenna(
    term: Option<ReceiverAntennaTerm>,
) -> Option<core::ReceiverAntennaOptions> {
    term.map(
        |(freq1_label, freq1_hz, freq2_label, freq2_hz, frequencies)| {
            core::ReceiverAntennaOptions::new(
                freq1_label,
                freq1_hz,
                freq2_label,
                freq2_hz,
                frequencies
                    .into_iter()
                    .map(|(label, pco, pcv_samples)| core::ReceiverAntennaFrequency {
                        label,
                        pco_m: vec3_to_array(pco),
                        pcv_samples: pcv_samples
                            .into_iter()
                            .map(|(azimuth_deg, zenith_deg, value_m)| core::PcvSample {
                                azimuth_deg,
                                zenith_deg,
                                value_m,
                            })
                            .collect(),
                    })
                    .collect(),
            )
        },
    )
}

fn decode_satellite_antenna_options(
    term: Option<SatelliteAntennaOptionsTerm>,
) -> NifResult<Option<ppp::SatelliteAntennaOptions>> {
    let Some((freq1_label, freq1_hz, freq2_label, freq2_hz, antennas)) = term else {
        return Ok(None);
    };
    let antennas = antennas
        .into_iter()
        .map(|(sat, valid_from, valid_until, frequencies)| {
            let frequencies = frequencies
                .into_iter()
                .map(|(label, pco, noazi_pcv)| ppp::SatelliteAntennaFrequency {
                    label,
                    pco_m: vec3_to_array(pco),
                    noazi_pcv_m: noazi_pcv,
                })
                .collect();
            Ok(ppp::SatelliteAntenna {
                sat: sat_from_token(&sat)?,
                valid_from: valid_from.map(civil_from_validity).transpose()?,
                valid_until: valid_until.map(civil_from_validity).transpose()?,
                frequencies,
            })
        })
        .collect::<NifResult<Vec<_>>>()?;
    Ok(Some(ppp::SatelliteAntennaOptions::new(
        freq1_label,
        freq1_hz,
        freq2_label,
        freq2_hz,
        antennas,
    )))
}

fn civil_from_tuple(tuple: DateTimeTuple) -> NifResult<ppp::CivilDateTime> {
    let (date, time) = tuple;
    let field = |value: i32, name: &str| {
        u8::try_from(value)
            .map_err(|_| Error::Term(Box::new(format!("epoch {name} {value} is out of range"))))
    };
    Ok(ppp::CivilDateTime {
        year: date.0,
        month: field(date.1, "month")?,
        day: field(date.2, "day")?,
        hour: field(time.0, "hour")?,
        minute: field(time.1, "minute")?,
        second: time.2 as f64 + time.3 as f64 / 1_000_000.0,
    })
}

/// A satellite antenna validity bound: date, whole clock fields and the exact
/// fraction of the second as `(digits, scale)`, as the ANTEX reader keeps it.
type ValidityTerm = ((i32, i32, i32), (i32, i32, i32), (u64, u64));

/// A validity bound as the civil epoch the antenna selection compares, its
/// seconds the nearest double to the exact decimal the bound states.
fn civil_from_validity(term: ValidityTerm) -> NifResult<ppp::CivilDateTime> {
    let ((year, month, day), (hour, minute, second), (digits, scale)) = term;
    let field = |value: i32, name: &'static str| {
        u8::try_from(value).map_err(|_| {
            Error::Term(Box::new(format!(
                "antenna validity {name} {value} is outside 0..=255"
            )))
        })
    };
    let second = field(second, "second")?;
    Ok(ppp::CivilDateTime {
        year,
        month: field(month, "month")?,
        day: field(day, "day")?,
        hour: field(hour, "hour")?,
        minute: field(minute, "minute")?,
        second: crate::antex::validity_seconds(second, digits, scale).ok_or_else(|| {
            Error::Term(Box::new(
                "antenna validity fraction is not below one second",
            ))
        })?,
    })
}

fn sat_from_token(token: &str) -> NifResult<GnssSatelliteId> {
    let Some(letter) = token.chars().next() else {
        return Err(Error::Term(Box::new("empty satellite token")));
    };
    let Some(system) = GnssSystem::from_letter(letter) else {
        return Err(Error::Term(Box::new(format!(
            "unknown GNSS system letter {letter:?}"
        ))));
    };
    let prn_text = &token[letter.len_utf8()..];
    let prn = prn_text
        .parse::<u8>()
        .map_err(|_| Error::Term(Box::new(format!("bad satellite token {token:?}"))))?;
    GnssSatelliteId::new(system, prn).map_err(crate::errors::invalid_input)
}

fn vec3_to_array(vec: Vec3) -> [f64; 3] {
    [vec.0, vec.1, vec.2]
}

fn array_to_vec3(array: [f64; 3]) -> Vec3 {
    (array[0], array[1], array[2])
}

fn encode_result_detailed<'a>(
    env: Env<'a>,
    result: Result<core::FloatSolution, core::FloatSolveError>,
) -> Term<'a> {
    match result {
        Err(error @ core::FloatSolveError::InvalidSolveOption { .. })
        | Err(error @ core::FloatSolveError::InvalidInput { .. }) => {
            encode_float_error_detailed(env, error)
        }
        other => encode_result(env, other),
    }
}

fn encode_result<'a>(
    env: Env<'a>,
    result: Result<core::FloatSolution, core::FloatSolveError>,
) -> Term<'a> {
    match result {
        Ok(solution) => (atoms::ok(), encode_float_payload(env, solution)).encode(env),
        Err(err) => encode_float_error(env, err),
    }
}

fn encode_float_payload<'a>(env: Env<'a>, solution: core::FloatSolution) -> Term<'a> {
    let covariance_bundle = encode_float_covariance_bundle(&solution);
    let ztd = match solution.ztd_residual_m {
        Some(value) => value.encode(env),
        None => atoms::nil().encode(env),
    };
    let tropo_gradients: Term<'a> = match (
        solution.tropo_gradient_north_m,
        solution.tropo_gradient_east_m,
    ) {
        (Some(north), Some(east)) => (north, east).encode(env),
        _ => atoms::nil().encode(env),
    };
    let status = encode_float_status(solution.status);
    let provenance: FloatProvenanceTerm<'a> = (
        encode_ssr_bias_exclusions(&solution.ssr_bias_exclusions),
        encode_unplaced_observations(env, &solution.unplaced_observations),
        solution.residual_screen,
        encode_float_solve_options(solution.solve_options),
        encode_observation_keys(&solution.residual_screen_removals),
        solution
            .solved_epoch_indices
            .iter()
            .map(|index| *index as u64)
            .collect(),
    );
    let residuals = encode_residuals(solution.residuals_m);
    (
        array_to_vec3(solution.position_m),
        solution.epoch_clocks_m,
        (
            solution.ambiguities_m.into_iter().collect::<Vec<_>>(),
            solution
                .residual_ionosphere_m
                .into_iter()
                .collect::<Vec<_>>(),
            ztd,
            tropo_gradients,
        ),
        residuals,
        solution.used_sats,
        (
            solution.iterations as u64,
            solution.converged,
            status,
            solution.code_rms_m,
            solution.phase_rms_m,
            solution.weighted_rms_m,
            covariance_bundle,
        ),
        provenance,
    )
        .encode(env)
}

fn encode_float_covariance_bundle(solution: &core::FloatSolution) -> FloatCovarianceTerm {
    (
        (
            matrix3_to_lists(solution.position_covariance.ecef_m2),
            matrix3_to_lists(solution.position_covariance.enu_m2),
        ),
        (
            matrix3_to_lists(solution.formal_position_covariance.ecef_m2),
            matrix3_to_lists(solution.formal_position_covariance.enu_m2),
        ),
        (
            solution.posterior_variance_factor,
            solution.position_covariance_scale_factor,
            solution.posterior_variance_factor_estimated,
        ),
        (
            matrix3_to_lists(solution.temporal_position_covariance.ecef_m2),
            matrix3_to_lists(solution.temporal_position_covariance.enu_m2),
        ),
        (
            solution.temporal_position_covariance_scale_factor,
            encode_temporal_correlation(solution.temporal_correlation),
        ),
        solution.tropo_gradient_covariance_m2.map(matrix2_to_lists),
        solution
            .formal_tropo_gradient_covariance_m2
            .map(matrix2_to_lists),
    )
}

fn encode_fixed_covariance_bundle(solution: &core::FixedSolution) -> FloatCovarianceTerm {
    (
        (
            matrix3_to_lists(solution.position_covariance.ecef_m2),
            matrix3_to_lists(solution.position_covariance.enu_m2),
        ),
        (
            matrix3_to_lists(solution.formal_position_covariance.ecef_m2),
            matrix3_to_lists(solution.formal_position_covariance.enu_m2),
        ),
        (
            solution.posterior_variance_factor,
            solution.position_covariance_scale_factor,
            solution.posterior_variance_factor_estimated,
        ),
        (
            matrix3_to_lists(solution.temporal_position_covariance.ecef_m2),
            matrix3_to_lists(solution.temporal_position_covariance.enu_m2),
        ),
        (
            solution.temporal_position_covariance_scale_factor,
            encode_temporal_correlation(solution.temporal_correlation),
        ),
        solution.tropo_gradient_covariance_m2.map(matrix2_to_lists),
        solution
            .formal_tropo_gradient_covariance_m2
            .map(matrix2_to_lists),
    )
}

fn encode_temporal_correlation(
    temporal: core::TemporalCorrelationSummary,
) -> TemporalCorrelationTerm {
    (
        temporal.lag1_autocorrelation,
        temporal.decorrelation_time_epochs,
        temporal.decorrelation_time_s,
        temporal.nominal_sample_count as u64,
        temporal.effective_sample_count,
        temporal.variance_inflation_factor,
        temporal.arcs_used as u64,
    )
}

fn encode_fixed_result_detailed<'a>(
    env: Env<'a>,
    result: Result<core::FixedSolution, core::FixedSolveError>,
) -> Term<'a> {
    match result {
        Err(core::FixedSolveError::Float(
            error @ core::FloatSolveError::InvalidSolveOption { .. },
        ))
        | Err(core::FixedSolveError::Float(error @ core::FloatSolveError::InvalidInput { .. })) => {
            encode_float_error_detailed(env, error)
        }
        other => encode_fixed_result(env, other),
    }
}

fn encode_fixed_result<'a>(
    env: Env<'a>,
    result: Result<core::FixedSolution, core::FixedSolveError>,
) -> Term<'a> {
    match result {
        Ok(solution) => {
            let status = encode_float_status(solution.status);
            let integer_status = match solution.integer.integer_status {
                core::IntegerStatus::Fixed => atoms::fixed(),
                core::IntegerStatus::NotFixed => atoms::not_fixed(),
            };
            let ratio_term: Term<'a> = if solution.integer.integer_ratio.is_infinite() {
                atoms::infinity().encode(env)
            } else {
                solution.integer.integer_ratio.encode(env)
            };
            let second_term: Term<'a> = match solution.integer.integer_second_best_score {
                Some(value) => value.encode(env),
                None => atoms::nil().encode(env),
            };
            let ztd = match solution.ztd_residual_m {
                Some(value) => value.encode(env),
                None => atoms::nil().encode(env),
            };
            let tropo_gradients: Term<'a> = match (
                solution.tropo_gradient_north_m,
                solution.tropo_gradient_east_m,
            ) {
                (Some(north), Some(east)) => (north, east).encode(env),
                _ => atoms::nil().encode(env),
            };
            let residual_ionosphere_m = solution
                .residual_ionosphere_m
                .clone()
                .into_iter()
                .collect::<Vec<_>>();
            let covariance_bundle = encode_fixed_covariance_bundle(&solution);
            let integer_best_score = solution.integer.integer_best_score;
            let integer_candidates = solution.integer.integer_candidates as u64;
            let fixed_provenance = (
                encode_ssr_bias_exclusions(&solution.ssr_bias_exclusions),
                solution
                    .solved_epoch_indices
                    .iter()
                    .map(|index| *index as u64)
                    .collect::<Vec<_>>(),
                encode_unplaced_observations(env, &solution.unplaced_observations),
            );
            let residuals = encode_residuals(solution.residuals_m);
            let search = solution.integer.ambiguity_search;
            (
                atoms::ok(),
                (
                    array_to_vec3(solution.position_m),
                    solution.epoch_clocks_m,
                    (
                        solution
                            .fixed_ambiguities_cycles
                            .into_iter()
                            .collect::<Vec<_>>(),
                        solution.fixed_ambiguities_m.into_iter().collect::<Vec<_>>(),
                        residual_ionosphere_m,
                    ),
                    (
                        ztd,
                        tropo_gradients,
                        encode_float_payload(env, solution.float_solution),
                        fixed_provenance,
                    ),
                    residuals,
                    solution.used_sats,
                    (
                        solution.iterations as u64,
                        solution.converged,
                        status,
                        solution.code_rms_m,
                        solution.phase_rms_m,
                        solution.weighted_rms_m,
                        (
                            (
                                integer_status,
                                ratio_term,
                                integer_best_score,
                                second_term,
                                integer_candidates,
                                (
                                    search.order,
                                    search.float_cycles.into_iter().collect::<Vec<_>>(),
                                    search.covariance_cycles,
                                    search.covariance_inverse_cycles,
                                ),
                            ),
                            covariance_bundle,
                        ),
                    ),
                ),
            )
                .encode(env)
        }
        Err(core::FixedSolveError::Float(core::FloatSolveError::InvalidInput {
            field: "ppp fixed ambiguity ratio_threshold",
            ..
        })) => (
            atoms::error(),
            (
                crate::spp::atom_from(env, "invalid_option"),
                crate::spp::atom_from(env, "integer_ratio_threshold"),
            ),
        )
            .encode(env),
        // The core refuses the states of the residual ionosphere in a fixed solve, stated
        // as an option or carried by the float solution.
        Err(core::FixedSolveError::Float(core::FloatSolveError::InvalidInput {
            field: "estimate_residual_ionosphere",
            ..
        })) => (
            atoms::error(),
            (
                atoms::unsupported_option(),
                atoms::estimate_residual_ionosphere(),
            ),
        )
            .encode(env),
        Err(core::FixedSolveError::Float(core::FloatSolveError::InvalidInput {
            field: "ppp float_solution residual_ionosphere_m",
            ..
        })) => (
            atoms::error(),
            (atoms::invalid_field(), atoms::residual_ionosphere_m()),
        )
            .encode(env),
        Err(core::FixedSolveError::Float(err)) => encode_float_error(env, err),
        Err(core::FixedSolveError::Integer(err)) => encode_ils_error(env, err),
        Err(core::FixedSolveError::MissingWavelength(id)) => {
            (atoms::error(), (atoms::missing_wavelength(), id)).encode(env)
        }
        Err(core::FixedSolveError::MissingOffset(id)) => {
            (atoms::error(), (atoms::missing_offset(), id)).encode(env)
        }
        Err(core::FixedSolveError::MissingFixedAmbiguity(id)) => {
            (atoms::error(), (atoms::missing_ambiguity(), id)).encode(env)
        }
    }
}

fn encode_float_status(status: core::FloatStatus) -> rustler::Atom {
    match status {
        core::FloatStatus::StateTolerance => atoms::state_tolerance(),
        core::FloatStatus::MaxIterations => atoms::max_iterations(),
    }
}

fn encode_float_error_detailed<'a>(env: Env<'a>, err: core::FloatSolveError) -> Term<'a> {
    match err {
        error @ core::FloatSolveError::InvalidSolveOption { field, reason } => (
            atoms::error(),
            (
                atoms::invalid_solve_option(),
                field,
                reason,
                error.to_string(),
            ),
        )
            .encode(env),
        error @ core::FloatSolveError::InvalidInput { field, reason } => (
            atoms::error(),
            (atoms::invalid_input(), field, reason, error.to_string()),
        )
            .encode(env),
        other => encode_float_error(env, other),
    }
}

fn encode_float_error<'a>(env: Env<'a>, err: core::FloatSolveError) -> Term<'a> {
    match err {
        core::FloatSolveError::NoEphemeris {
            satellite_id,
            reason,
        } => {
            let reason = match reason {
                core::NoEphemerisReason::NoEphemeris => atoms::no_ephemeris().encode(env),
                core::NoEphemerisReason::MissingSatelliteClock => {
                    atoms::missing_satellite_clock().encode(env)
                }
                core::NoEphemerisReason::Reason(reason) => reason.encode(env),
            };
            (
                atoms::error(),
                (atoms::no_ephemeris(), satellite_id, reason),
            )
                .encode(env)
        }
        core::FloatSolveError::SingularGeometry => {
            (atoms::error(), atoms::singular_geometry()).encode(env)
        }
        core::FloatSolveError::InvalidClockCount { expected, actual } => (
            atoms::error(),
            (atoms::invalid_clock_count(), expected as u64, actual as u64),
        )
            .encode(env),
        core::FloatSolveError::InvalidSolveOption { .. } => {
            (atoms::error(), atoms::invalid_solve_option()).encode(env)
        }
        core::FloatSolveError::InvalidInput { .. } => {
            (atoms::error(), atoms::invalid_input()).encode(env)
        }
        core::FloatSolveError::InsufficientObservationsAfterElevationCutoff {
            cutoff_deg,
            retained_observations,
            required_observations,
        } => (
            atoms::error(),
            (
                atoms::insufficient_observations_after_elevation_cutoff(),
                cutoff_deg,
                retained_observations as u64,
                required_observations as u64,
            ),
        )
            .encode(env),
        core::FloatSolveError::InsufficientObservationsAfterSsrBiasExclusion {
            excluded_observations,
            retained_observations,
            required_observations,
        } => (
            atoms::error(),
            (
                atoms::insufficient_observations_after_ssr_bias_exclusion(),
                excluded_observations as u64,
                retained_observations as u64,
                required_observations as u64,
            ),
        )
            .encode(env),
        core::FloatSolveError::Ut1OutsideCoverage(reason) => (
            atoms::error(),
            crate::errors::ut1_outside_coverage_term(env, reason),
        )
            .encode(env),
        core::FloatSolveError::MissingAmbiguity(ambiguity_id) => {
            (atoms::error(), (atoms::missing_ambiguity(), ambiguity_id)).encode(env)
        }
        core::FloatSolveError::MissingCorrection {
            satellite_id,
            correction,
        } => (
            atoms::error(),
            (
                atoms::missing_correction(),
                satellite_id,
                correction.to_string(),
            ),
        )
            .encode(env),
    }
}

fn encode_ils_error<'a>(env: Env<'a>, err: sidereon_core::ils::IlsError) -> Term<'a> {
    match err {
        sidereon_core::ils::IlsError::Singular => {
            (atoms::error(), atoms::singular_geometry()).encode(env)
        }
        sidereon_core::ils::IlsError::NoCandidates(n) => {
            (atoms::error(), (atoms::no_integer_candidates(), n)).encode(env)
        }
        sidereon_core::ils::IlsError::TooManyCandidates { evaluated, limit } => (
            atoms::error(),
            (atoms::too_many_integer_candidates(), evaluated, limit),
        )
            .encode(env),
        sidereon_core::ils::IlsError::InvalidDimensions { n, rows } => {
            (atoms::error(), (atoms::invalid_dimensions(), n, rows)).encode(env)
        }
        sidereon_core::ils::IlsError::NonFinite => {
            (atoms::error(), atoms::non_finite_input()).encode(env)
        }
        sidereon_core::ils::IlsError::SearchLimitExceeded => {
            (atoms::error(), atoms::search_limit_exceeded()).encode(env)
        }
        sidereon_core::ils::IlsError::InvalidInput { .. } => {
            (atoms::error(), atoms::invalid_input()).encode(env)
        }
    }
}

#[rustler::nif(schedule = "DirtyCpu")]
fn ppp_filter_update(
    env: Env<'_>,
    state: Vec<f64>,
    covariance: Vec<f64>,
    design: Vec<f64>,
    innovation: Vec<f64>,
    noise: Vec<f64>,
) -> Term<'_> {
    use sidereon_core::precise_positioning::PppFilterError;
    let (mut state, mut covariance) = (state, covariance);
    match core::ppp_filter_update(&mut state, &mut covariance, &design, &innovation, &noise) {
        Ok(()) => (atoms::ok(), state, covariance).encode(env),
        Err(error) => {
            let reason = match error {
                PppFilterError::Dimensions => atoms::invalid_dimensions().encode(env),
                PppFilterError::NonFiniteInput => atoms::non_finite_input().encode(env),
                PppFilterError::SingularInnovation => atoms::singular_innovation().encode(env),
                PppFilterError::NonFiniteResult => atoms::non_finite_result().encode(env),
                PppFilterError::NegativePosteriorVariance { state_index } => {
                    (atoms::negative_posterior_variance(), state_index).encode(env)
                }
                _ => atoms::filter_error().encode(env),
            };
            (atoms::error(), reason).encode(env)
        }
    }
}

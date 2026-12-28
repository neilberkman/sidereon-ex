//! Rustler boundary for stateful GNSS/INS fusion filters.
//!
//! This module owns an opaque `InertialFilter` resource and marshals public
//! Elixir maps into core filter state, IMU samples, loose fixes, tight raw GNSS
//! epochs, time-sync configuration, and versioned state bytes. All fusion
//! numerics remain in `sidereon_core::fusion` and `sidereon_core::inertial`.

use std::sync::Mutex;

use rustler::{Binary, Encoder, Env, NifResult, OwnedBinary, ResourceArc, Term};
use sidereon_core::fusion::ekf::{
    apply_closed_loop_error, ekf_correct_closed_loop, joseph_covariance_update, EkfCorrection,
    EkfCorrectionReport, EkfUpdateOptions, InnovationGate, InnovationGateReport,
};
use sidereon_core::fusion::error_state::{
    error_state_process_noise_discrete, error_state_transition_matrix,
    linearize_error_state_ecef_with_imu_to_body, predict_error_state_covariance,
    ErrorStateImuKinematics,
};
use sidereon_core::fusion::loose::{
    FusionUpdate, GnssFixMeasurement, IggIiiMeasurementReweighting, InertialFilter,
    InertialFilterConfig, LooseCouplingConfig, YangPredictionAdaptiveFactor,
};
use sidereon_core::fusion::smoother::{
    smooth_fusion_rts as core_smooth_fusion_rts, FusionRtsEpoch, FusionRtsHistory,
    FusionRtsHistoryBuilder, SmoothedFusionEpoch, SmoothedFusionTrajectory,
};
use sidereon_core::fusion::state::{
    covariance_is_positive_semidefinite, reproject_covariance_psd, ErrorStateLayout, FusionError,
    FusionFilterKind, InsFilterState,
};
use sidereon_core::fusion::tight::{
    TightCarrierPhaseObservation, TightClockState, TightCouplingConfig, TightFilterSnapshot,
    TightGnssEpoch, TightGnssObservation, TightRangeRateObservation,
};
use sidereon_core::fusion::timesync::{
    InertialFilterSnapshot, TimeSyncHistoryConfig, TimeSyncHistoryStatus, TimeSyncUpdate,
};
use sidereon_core::fusion::ukf::{
    ukf_correct_closed_loop, UkfUpdateOptions, UnscentedTransformOptions,
};
use sidereon_core::fusion::{
    velocity_match_outage, GnssFixStatus, GnssFixStatusWeighting, NonHolonomicConstraintConfig,
    StationaryDetectorConfig, StationaryUpdateConfig, VelocityMatchState,
    VelocityMatchedTrajectory, VelocityMatchingConfig,
};
use sidereon_core::inertial::{
    simulate_imu_samples as core_simulate_imu_samples,
    simulate_imu_samples_from_increments as core_simulate_imu_samples_from_increments,
    true_imu_increment_between as core_true_imu_increment_between, ConingCorrection, ImuBias,
    ImuCalibration, ImuErrorModel, ImuGrade, ImuRateRandomWalk, ImuSample, ImuSimulationOptions,
    ImuSimulationOutput, ImuSimulator, ImuSpec, InertialError, MechanizationConfig, NavState,
    StrapdownMechanizer,
};
use sidereon_core::GnssSatelliteId;

use crate::callback::{nif_with_functions, Shared};
use crate::ephemeris_source::with_source;
use crate::finite::{finite_or, Finite};

mod atoms {
    rustler::atoms! {
        ok,
        error,
        invalid_input,
        dimension_mismatch,
        singular_innovation,
        non_positive_semidefinite,
        non_positive_definite,
        nominal_state,
        non_monotonic_sample,
        singular_calibration,
        degenerate_attitude,
        poisoned_resource,
        codec
    }
}

type Vec3Term = Vec<f64>;
type MatrixTerm = Vec<Vec<f64>>;

struct FusionFilterResource {
    filter: Shared<InertialFilter>,
}

struct StrapdownMechanizerResource {
    mechanizer: Mutex<StrapdownMechanizer>,
}

struct ImuSimulatorResource {
    simulator: Mutex<ImuSimulator>,
}

#[rustler::resource_impl]
impl rustler::Resource for FusionFilterResource {}

#[rustler::resource_impl]
impl rustler::Resource for StrapdownMechanizerResource {}

#[rustler::resource_impl]
impl rustler::Resource for ImuSimulatorResource {}

struct FusionRtsHistoryBuilderResource {
    builder: Shared<FusionRtsHistoryBuilder>,
}

#[rustler::resource_impl]
impl rustler::Resource for FusionRtsHistoryBuilderResource {}

struct FusionRtsHistoryResource {
    history: FusionRtsHistory,
}

#[rustler::resource_impl]
impl rustler::Resource for FusionRtsHistoryResource {}

struct SmoothedFusionTrajectoryResource {
    trajectory: SmoothedFusionTrajectory,
}

#[rustler::resource_impl]
impl rustler::Resource for SmoothedFusionTrajectoryResource {}

/// Return one built-in core IMU preset.
#[rustler::nif]
fn fusion_imu_spec_preset<'a>(env: Env<'a>, grade: String) -> Term<'a> {
    let grade = match grade.as_str() {
        "mems" => ImuGrade::Mems,
        "tactical" => ImuGrade::Tactical,
        "navigation" => ImuGrade::Navigation,
        _ => {
            return fusion_error(
                env,
                FusionError::InvalidInput {
                    field: "grade",
                    reason: "must be mems, tactical, or navigation",
                },
            )
        }
    };

    (atoms::ok(), encode_imu_spec(ImuSpec::preset(grade))).encode(env)
}

#[rustler::nif(schedule = "DirtyCpu")]
fn fusion_strapdown_new<'a>(
    env: Env<'a>,
    state: NavStateTerm,
    model: ImuModelTerm,
    config: MechanizationTerm,
) -> Term<'a> {
    let state = match decode_nav_state_inertial(state) {
        Ok(state) => state,
        Err(error) => return fusion_inertial_decode_error(env, error),
    };
    let model = match decode_imu_model_term(model) {
        Ok(model) => model,
        Err(error) => return fusion_error(env, error),
    };
    let config = match decode_mechanization(config) {
        Ok(config) => config,
        Err(error) => return fusion_error(env, error),
    };
    let mechanizer = match StrapdownMechanizer::new(state)
        .and_then(|mechanizer| mechanizer.with_imu_model(model))
    {
        Ok(mechanizer) => mechanizer.with_config(config),
        Err(error) => return fusion_inertial_error(env, error),
    };
    (
        atoms::ok(),
        ResourceArc::new(StrapdownMechanizerResource {
            mechanizer: Mutex::new(mechanizer),
        }),
    )
        .encode(env)
}

#[rustler::nif(schedule = "DirtyCpu")]
fn fusion_strapdown_state<'a>(
    env: Env<'a>,
    handle: ResourceArc<StrapdownMechanizerResource>,
) -> Term<'a> {
    match handle.mechanizer.lock() {
        Ok(mechanizer) => (atoms::ok(), encode_nav_state(mechanizer.state())).encode(env),
        Err(_) => (atoms::error(), atoms::poisoned_resource()).encode(env),
    }
}

#[rustler::nif(schedule = "DirtyCpu")]
fn fusion_strapdown_propagate<'a>(
    env: Env<'a>,
    handle: ResourceArc<StrapdownMechanizerResource>,
    sample: ImuSampleTerm,
) -> Term<'a> {
    let sample = match decode_imu_sample(sample) {
        Ok(sample) => sample,
        Err(error) => return fusion_error(env, error),
    };
    let mut mechanizer = match handle.mechanizer.lock() {
        Ok(mechanizer) => mechanizer,
        Err(_) => return (atoms::error(), atoms::poisoned_resource()).encode(env),
    };
    match mechanizer.propagate(sample) {
        Ok(state) => (atoms::ok(), encode_nav_state(state)).encode(env),
        Err(error) => fusion_inertial_error(env, error),
    }
}

#[rustler::nif(schedule = "DirtyCpu")]
fn fusion_imu_simulator_new<'a>(
    env: Env<'a>,
    spec: ImuSpecTerm,
    options: ImuSimulationOptionsTerm,
) -> Term<'a> {
    let spec = match decode_imu_spec_inertial(spec) {
        Ok(spec) => spec,
        Err(error) => return fusion_inertial_error(env, error),
    };
    let options = match decode_imu_simulation_options_inertial(options) {
        Ok(options) => options,
        Err(error) => return fusion_inertial_decode_error(env, error),
    };
    match ImuSimulator::new(spec, options) {
        Ok(simulator) => (
            atoms::ok(),
            ResourceArc::new(ImuSimulatorResource {
                simulator: Mutex::new(simulator),
            }),
        )
            .encode(env),
        Err(error) => fusion_inertial_error(env, error),
    }
}

#[rustler::nif(schedule = "DirtyCpu")]
fn fusion_imu_simulator_sample_increment<'a>(
    env: Env<'a>,
    handle: ResourceArc<ImuSimulatorResource>,
    truth: CorrectedImuIncrementTerm,
) -> Term<'a> {
    let truth = match decode_corrected_increment(truth) {
        Ok(truth) => truth,
        Err(error) => return fusion_error(env, error),
    };
    let mut simulator = match handle.simulator.lock() {
        Ok(simulator) => simulator,
        Err(_) => return (atoms::error(), atoms::poisoned_resource()).encode(env),
    };
    match simulator.sample_increment(&truth) {
        Ok(sample) => (atoms::ok(), encode_imu_sample(sample)).encode(env),
        Err(error) => fusion_inertial_error(env, error),
    }
}

#[rustler::nif(schedule = "DirtyCpu")]
fn fusion_imu_simulator_bias<'a>(
    env: Env<'a>,
    handle: ResourceArc<ImuSimulatorResource>,
) -> Term<'a> {
    match handle.simulator.lock() {
        Ok(simulator) => (atoms::ok(), encode_imu_bias(simulator.bias())).encode(env),
        Err(_) => (atoms::error(), atoms::poisoned_resource()).encode(env),
    }
}

#[rustler::nif(schedule = "DirtyCpu")]
fn fusion_imu_simulator_rate_random_walk<'a>(
    env: Env<'a>,
    handle: ResourceArc<ImuSimulatorResource>,
) -> Term<'a> {
    match handle.simulator.lock() {
        Ok(simulator) => (atoms::ok(), encode_imu_bias(simulator.rate_random_walk())).encode(env),
        Err(_) => (atoms::error(), atoms::poisoned_resource()).encode(env),
    }
}

#[rustler::nif(schedule = "DirtyCpu")]
fn fusion_true_imu_increment_between<'a>(
    env: Env<'a>,
    start: NavStateTerm,
    end: NavStateTerm,
) -> Term<'a> {
    let start = match decode_nav_state_inertial(start) {
        Ok(state) => state,
        Err(error) => return fusion_inertial_decode_error(env, error),
    };
    let end = match decode_nav_state_inertial(end) {
        Ok(state) => state,
        Err(error) => return fusion_inertial_decode_error(env, error),
    };
    match core_true_imu_increment_between(&start, &end) {
        Ok(increment) => (
            atoms::ok(),
            CorrectedImuIncrementTerm {
                t_j2000_s: increment.t_j2000_s,
                delta_velocity_mps: increment.delta_velocity_mps.to_vec(),
                delta_theta_rad: increment.delta_theta_rad.to_vec(),
                dt_s: increment.dt_s,
            },
        )
            .encode(env),
        Err(error) => fusion_inertial_error(env, error),
    }
}

#[derive(Debug, Clone, rustler::NifMap)]
struct SimulatedImuSequenceTerm {
    samples: Vec<ImuSampleTerm>,
    bias_history: Vec<ImuBiasTerm>,
    rate_random_walk_history: Vec<ImuBiasTerm>,
}

#[rustler::nif(schedule = "DirtyCpu")]
fn fusion_simulate_imu_samples<'a>(
    env: Env<'a>,
    trajectory: Vec<NavStateTerm>,
    spec: ImuSpecTerm,
    options: ImuSimulationOptionsTerm,
) -> Term<'a> {
    let trajectory = match trajectory
        .into_iter()
        .map(decode_nav_state_inertial)
        .collect::<Result<Vec<_>, _>>()
    {
        Ok(trajectory) => trajectory,
        Err(error) => return fusion_inertial_decode_error(env, error),
    };
    let spec = match decode_imu_spec_inertial(spec) {
        Ok(spec) => spec,
        Err(error) => return fusion_inertial_error(env, error),
    };
    let options = match decode_imu_simulation_options_inertial(options) {
        Ok(options) => options,
        Err(error) => return fusion_inertial_decode_error(env, error),
    };
    match core_simulate_imu_samples(&trajectory, spec, options) {
        Ok(sequence) => (
            atoms::ok(),
            SimulatedImuSequenceTerm {
                samples: sequence
                    .samples
                    .into_iter()
                    .map(encode_imu_sample)
                    .collect(),
                bias_history: sequence
                    .bias_history
                    .into_iter()
                    .map(encode_imu_bias)
                    .collect(),
                rate_random_walk_history: sequence
                    .rate_random_walk_history
                    .into_iter()
                    .map(encode_imu_bias)
                    .collect(),
            },
        )
            .encode(env),
        Err(error) => fusion_inertial_error(env, error),
    }
}

#[rustler::nif(schedule = "DirtyCpu")]
fn fusion_simulate_imu_samples_from_increments<'a>(
    env: Env<'a>,
    increments: Vec<CorrectedImuIncrementTerm>,
    spec: ImuSpecTerm,
    options: ImuSimulationOptionsTerm,
) -> Term<'a> {
    let increments = match increments
        .into_iter()
        .map(decode_corrected_increment)
        .collect::<Result<Vec<_>, _>>()
    {
        Ok(increments) => increments,
        Err(error) => return fusion_error(env, error),
    };
    let spec = match decode_imu_spec_inertial(spec) {
        Ok(spec) => spec,
        Err(error) => return fusion_inertial_error(env, error),
    };
    let options = match decode_imu_simulation_options_inertial(options) {
        Ok(options) => options,
        Err(error) => return fusion_inertial_decode_error(env, error),
    };
    match core_simulate_imu_samples_from_increments(&increments, spec, options) {
        Ok(sequence) => (
            atoms::ok(),
            SimulatedImuSequenceTerm {
                samples: sequence
                    .samples
                    .into_iter()
                    .map(encode_imu_sample)
                    .collect(),
                bias_history: sequence
                    .bias_history
                    .into_iter()
                    .map(encode_imu_bias)
                    .collect(),
                rate_random_walk_history: sequence
                    .rate_random_walk_history
                    .into_iter()
                    .map(encode_imu_bias)
                    .collect(),
            },
        )
            .encode(env),
        Err(error) => fusion_inertial_error(env, error),
    }
}

#[derive(Debug, Clone, rustler::NifMap)]
struct NavStateTerm {
    t_j2000_s: f64,
    position_ecef_m: Vec3Term,
    velocity_ecef_mps: Vec3Term,
    attitude_body_to_ecef: MatrixTerm,
    accel_bias_mps2: Vec3Term,
    gyro_bias_rps: Vec3Term,
}

#[derive(Debug, Clone, rustler::NifMap)]
struct FilterStateTerm {
    nominal: NavStateTerm,
    layout: String,
    covariance: Option<MatrixTerm>,
    covariance_diagonal: Option<Vec<f64>>,
    accel_scale_factor: Vec3Term,
    gyro_scale_factor: Vec3Term,
}

#[derive(Debug, Clone, rustler::NifMap)]
struct ImuSpecTerm {
    accel_vrw_mps_sqrt_s: f64,
    gyro_arw_rad_sqrt_s: f64,
    accel_bias_instab_mps2: f64,
    gyro_bias_instab_rps: f64,
    accel_bias_tau_s: Option<f64>,
    gyro_bias_tau_s: Option<f64>,
    accel_scale_instab_ppm: Option<f64>,
    gyro_scale_instab_ppm: Option<f64>,
}

#[derive(Debug, Clone, rustler::NifMap)]
struct ImuBiasTerm {
    accel_mps2: Vec3Term,
    gyro_rps: Vec3Term,
}

#[derive(Debug, Clone, rustler::NifMap)]
struct ImuCalibrationTerm {
    accel_scale_misalignment: MatrixTerm,
    gyro_scale_misalignment: MatrixTerm,
}

#[derive(Debug, Clone, rustler::NifMap)]
struct ImuModelTerm {
    bias: ImuBiasTerm,
    calibration: ImuCalibrationTerm,
}

#[derive(Debug, Clone, rustler::NifMap)]
struct MechanizationTerm {
    coning_correction: String,
}

#[derive(Debug, Clone, rustler::NifMap)]
struct InnovationGateTerm {
    threshold_sigma: f64,
    min_rows: u64,
}

#[derive(Debug, Clone, rustler::NifMap)]
struct EkfOptionsTerm {
    joint_innovation_gate_probability: Option<f64>,
    innovation_gate: Option<InnovationGateTerm>,
}

#[derive(Debug, Clone, rustler::NifMap)]
struct IggIiiMeasurementReweightingTerm {
    k0_sigma: f64,
    k1_sigma: f64,
}

#[derive(Debug, Clone, rustler::NifMap)]
struct YangPredictionAdaptiveFactorTerm {
    threshold: f64,
    outlier_gate_probability: f64,
}

#[derive(Debug, Clone, rustler::NifMap)]
struct FixStatusWeightingTerm {
    single_sigma_multiplier: f64,
    float_sigma_multiplier: f64,
    fixed_sigma_multiplier: f64,
}

#[derive(Debug, Clone, rustler::NifMap)]
struct StationaryDetectorTerm {
    window_len: u64,
    max_specific_force_norm_error_mps2: f64,
    max_body_rate_wrt_ecef_norm_rps: f64,
}

#[derive(Debug, Clone, rustler::NifMap)]
struct StationaryUpdateTerm {
    detector: StationaryDetectorTerm,
    zero_velocity_sigma_mps: f64,
    zero_angular_rate_sigma_rps: f64,
}

#[derive(Debug, Clone, rustler::NifMap)]
struct NonHolonomicTerm {
    lateral_velocity_sigma_mps: f64,
    vertical_velocity_sigma_mps: f64,
    min_speed_mps: f64,
    max_body_rate_wrt_ecef_norm_rps: f64,
}

#[derive(Debug, Clone, rustler::NifMap)]
struct VelocityMatchingConfigTerm {
    max_outage_duration_s: f64,
}

#[derive(Debug, Clone, rustler::NifMap)]
struct VelocityMatchStateTerm {
    t_j2000_s: f64,
    position_ecef_m: Vec3Term,
    velocity_ecef_mps: Vec3Term,
}

#[derive(Debug, Clone, rustler::NifMap)]
struct LooseConfigTerm {
    lever_arm_body_m: Vec3Term,
    update_options: EkfOptionsTerm,
    fix_status_weighting: FixStatusWeightingTerm,
    measurement_reweighting: Option<IggIiiMeasurementReweightingTerm>,
    prediction_adaptation: Option<YangPredictionAdaptiveFactorTerm>,
    stationary_updates: Option<StationaryUpdateTerm>,
    non_holonomic: Option<NonHolonomicTerm>,
}

#[derive(Debug, Clone, rustler::NifMap)]
struct TightConfigTerm {
    lever_arm_body_m: Vec3Term,
    light_time: bool,
    sagnac: bool,
    initial_clock_bias_variance_m2: f64,
    initial_clock_drift_variance_m2_s2: f64,
    clock_bias_random_walk_m2_s: f64,
    clock_drift_random_walk_m2_s3: f64,
    update_options: EkfOptionsTerm,
}

#[derive(Debug, Clone, rustler::NifMap)]
struct UkfOptionsTerm {
    joint_innovation_gate_probability: Option<f64>,
    alpha: f64,
    beta: f64,
    kappa: f64,
    innovation_gate: Option<InnovationGateTerm>,
}

#[derive(Debug, Clone, rustler::NifMap)]
struct FilterConfigTerm {
    imu_spec: ImuSpecTerm,
    filter_kind: String,
    imu_model: ImuModelTerm,
    imu_to_body_dcm: MatrixTerm,
    mechanization: MechanizationTerm,
    loose: LooseConfigTerm,
    tight: TightConfigTerm,
    ukf_update_options: UkfOptionsTerm,
}

#[derive(Debug, Clone, rustler::NifMap)]
struct ImuSampleTerm {
    t_j2000_s: f64,
    kind: String,
    specific_force_mps2: Vec3Term,
    angular_rate_rps: Vec3Term,
    delta_velocity_mps: Vec3Term,
    delta_theta_rad: Vec3Term,
    dt_s: f64,
}

#[derive(Debug, Clone, rustler::NifMap)]
struct CorrectedImuIncrementTerm {
    t_j2000_s: f64,
    delta_velocity_mps: Vec<f64>,
    delta_theta_rad: Vec<f64>,
    dt_s: f64,
}

#[derive(Debug, Clone, rustler::NifMap)]
struct ImuSimulationOptionsTerm {
    output: String,
    seed: Option<u64>,
    initial_bias: ImuBiasTerm,
    calibration: ImuCalibrationTerm,
    rate_random_walk: Option<ImuRateRandomWalkTerm>,
}

#[derive(Debug, Clone, rustler::NifMap)]
struct ImuRateRandomWalkTerm {
    accel_mps2_sqrt_s: f64,
    gyro_rps_sqrt_s: f64,
}

#[derive(Debug, Clone, rustler::NifMap)]
struct LooseMeasurementTerm {
    t_j2000_s: f64,
    position_ecef_m: Vec3Term,
    velocity_ecef_mps: Option<Vec3Term>,
    covariance: MatrixTerm,
    satellites_used: u64,
    solution_valid: bool,
    fix_status: String,
}

#[derive(Debug, Clone, rustler::NifMap)]
struct TightRangeRateTerm {
    measured_range_rate_m_s: f64,
    sigma_m_s: f64,
    satellite_clock_drift_m_s: f64,
}

#[derive(Debug, Clone, rustler::NifMap)]
struct TightCarrierPhaseTerm {
    phase_range_m: f64,
    sigma_m: f64,
    float_ambiguity_m: f64,
}

#[derive(Debug, Clone, rustler::NifMap)]
struct TightObservationTerm {
    satellite_id: String,
    pseudorange_m: f64,
    pseudorange_sigma_m: f64,
    range_rate: Option<TightRangeRateTerm>,
    carrier_phase: Option<TightCarrierPhaseTerm>,
    ionosphere_delay_m: f64,
    troposphere_delay_m: f64,
}

#[derive(Debug, Clone, rustler::NifMap)]
struct TightEpochTerm {
    t_j2000_s: f64,
    observations: Vec<TightObservationTerm>,
}

#[derive(Debug, Clone, rustler::NifMap)]
struct TimeSyncConfigTerm {
    imu_capacity: u64,
    checkpoint_capacity: u64,
}

#[derive(Debug, Clone, rustler::NifMap)]
struct NavStateOut {
    t_j2000_s: f64,
    position_ecef_m: Vec<f64>,
    velocity_ecef_mps: Vec<f64>,
    attitude_body_to_ecef: Vec<Vec<f64>>,
    accel_bias_mps2: Vec<f64>,
    gyro_bias_rps: Vec<f64>,
}

#[derive(Debug, Clone, rustler::NifMap)]
struct FilterStateOut {
    nominal: NavStateOut,
    layout: String,
    error_state: Vec<f64>,
    covariance: Vec<Vec<f64>>,
    accel_scale_factor: Vec<f64>,
    gyro_scale_factor: Vec<f64>,
}

#[derive(Debug, Clone, rustler::NifMap)]
struct TightFilterSnapshotOut {
    clock_bias_m: f64,
    clock_drift_m_s: f64,
    augmented_covariance: Vec<Vec<f64>>,
}

#[derive(Debug, Clone, rustler::NifMap)]
struct InertialFilterSnapshotOut {
    state: FilterStateOut,
    last_body_rate_wrt_ecef_rps: Vec<f64>,
    tight: TightFilterSnapshotOut,
}

#[derive(Debug, Clone, rustler::NifMap)]
struct FusionRtsEpochOut {
    t_j2000_s: f64,
    predicted: InertialFilterSnapshotOut,
    updated: InertialFilterSnapshotOut,
    transition_from_previous: Option<Vec<Vec<f64>>>,
}

#[derive(Debug, Clone, rustler::NifMap)]
struct SmoothedFusionEpochOut {
    t_j2000_s: f64,
    snapshot: InertialFilterSnapshotOut,
    error_state_correction: Vec<f64>,
    covariance: Vec<Vec<f64>>,
    rts_gain_to_next: Option<Vec<Vec<f64>>>,
}

#[derive(Debug, Clone, rustler::NifMap)]
struct GateReportOut {
    threshold_sigma: f64,
    min_rows: u64,
    input_rows: u64,
    accepted_rows: u64,
    rejected_rows: u64,
    max_abs_normalized_innovation: Option<f64>,
    max_rejected_abs_normalized_innovation: Option<f64>,
    coasted: bool,
}

#[derive(Debug, Clone, rustler::NifMap)]
struct JointGateReportOut {
    statistic: f64,
    degrees_of_freedom: u64,
    threshold: f64,
    false_alarm_probability: f64,
    accepted: bool,
}

#[derive(Debug, Clone, rustler::NifMap)]
struct EkfReportOut {
    joint_innovation_gate: Option<JointGateReportOut>,
    applied: bool,
    normalized_innovation_squared: f64,
    accepted_rows: u64,
    rejected_rows: u64,
    innovation_gate: Option<GateReportOut>,
    innovation_covariance: Vec<Vec<f64>>,
    kalman_gain: Vec<Vec<f64>>,
    dx: Vec<f64>,
}

#[derive(Debug, Clone, rustler::NifMap)]
struct FusionUpdateOut {
    applied: bool,
    nis: f64,
    rows: u64,
    accepted_rows: u64,
    rejected_rows: u64,
    ekf: EkfReportOut,
    /// `nil`, or the side of the UT1 table a satellite state was read outside
    /// under a permissive UT1 policy.
    ut1_degraded: Option<rustler::Atom>,
}

#[derive(Debug, Clone, rustler::NifMap)]
struct TimeSyncUpdateOut {
    update: FusionUpdateOut,
    late_measurement: bool,
    replayed_imu_segments: u64,
    restored_checkpoint_epoch_j2000_s: f64,
    current_epoch_j2000_s: f64,
}

#[derive(Debug, Clone, rustler::NifMap)]
struct TimeSyncStatusOut {
    imu_capacity: u64,
    imu_len: u64,
    checkpoint_capacity: u64,
    checkpoint_len: u64,
    oldest_imu_epoch_j2000_s: Option<f64>,
    newest_imu_epoch_j2000_s: Option<f64>,
    oldest_checkpoint_epoch_j2000_s: Option<f64>,
    newest_checkpoint_epoch_j2000_s: Option<f64>,
}

#[derive(Debug, Clone, rustler::NifMap)]
struct TightClockStateOut {
    bias_m: f64,
    drift_m_s: f64,
    covariance: Vec<Vec<f64>>,
}

#[derive(Debug, Clone, rustler::NifMap)]
struct VelocityMatchedTrajectoryOut {
    states: Vec<VelocityMatchStateTerm>,
    endpoint_position_correction_ecef_m: Vec<f64>,
    endpoint_velocity_correction_ecef_mps: Vec<f64>,
}

/// Build an opaque stateful inertial fusion filter.
#[rustler::nif(schedule = "DirtyCpu")]
fn fusion_new<'a>(env: Env<'a>, state: FilterStateTerm, config: FilterConfigTerm) -> Term<'a> {
    let state = match decode_filter_state(state) {
        Ok(state) => state,
        Err(error) => return fusion_error(env, error),
    };
    let config = match decode_config(config) {
        Ok(config) => config,
        Err(error) => return fusion_error(env, error),
    };
    match InertialFilter::with_config(state, config) {
        Ok(filter) => (
            atoms::ok(),
            ResourceArc::new(FusionFilterResource {
                filter: Shared::new(filter),
            }),
        )
            .encode(env),
        Err(error) => fusion_error(env, error),
    }
}

/// Restore a stateful filter from versioned fusion state bytes.
#[rustler::nif(schedule = "DirtyCpu")]
fn fusion_from_state_bytes<'a>(
    env: Env<'a>,
    bytes: Binary<'a>,
    config: FilterConfigTerm,
) -> Term<'a> {
    let config = match decode_config(config) {
        Ok(config) => config,
        Err(error) => return fusion_error(env, error),
    };
    let snapshot =
        match sidereon_core::fusion::timesync::InertialFilterSnapshot::decode_fusion_state(
            bytes.as_slice(),
        ) {
            Ok(snapshot) => snapshot,
            Err(error) => return codec_error(env, error),
        };
    let mut filter = match InertialFilter::with_config(snapshot.state.clone(), config) {
        Ok(filter) => filter,
        Err(error) => return fusion_error(env, error),
    };
    if let Err(error) = filter.restore_encoded_state(bytes.as_slice()) {
        return codec_error(env, error);
    }
    (
        atoms::ok(),
        ResourceArc::new(FusionFilterResource {
            filter: Shared::new(filter),
        }),
    )
        .encode(env)
}

/// Return the current closed-loop filter state.
#[rustler::nif(schedule = "DirtyCpu")]
fn fusion_state<'a>(env: Env<'a>, handle: ResourceArc<FusionFilterResource>) -> Term<'a> {
    read_filter(env, handle, |filter| {
        (atoms::ok(), encode_state(filter.state())).encode(env)
    })
}

/// Propagate the filter by one IMU sample.
#[rustler::nif(schedule = "DirtyCpu")]
fn fusion_propagate<'a>(
    env: Env<'a>,
    handle: ResourceArc<FusionFilterResource>,
    sample: ImuSampleTerm,
) -> Term<'a> {
    let sample = match decode_imu_sample(sample) {
        Ok(sample) => sample,
        Err(error) => return fusion_error(env, error),
    };
    with_filter(env, handle, |filter| match filter.propagate(sample) {
        Ok(state) => (atoms::ok(), encode_state(state)).encode(env),
        Err(error) => fusion_error(env, error),
    })
}

/// Propagate the filter and record the transition for RTS smoothing.
#[rustler::nif(schedule = "DirtyCpu")]
fn fusion_propagate_recorded<'a>(
    env: Env<'a>,
    handle: ResourceArc<FusionFilterResource>,
    sample: ImuSampleTerm,
    history: ResourceArc<FusionRtsHistoryBuilderResource>,
) -> Term<'a> {
    let sample = match decode_imu_sample(sample) {
        Ok(sample) => sample,
        Err(error) => return fusion_error(env, error),
    };
    with_recorded(env, handle, history, |filter, history| {
        match filter.propagate_recorded(sample, history) {
            Ok(state) => (atoms::ok(), encode_state(state)).encode(env),
            Err(error) => fusion_error(env, error),
        }
    })
}

/// Apply one loose GNSS position or position-velocity update.
#[rustler::nif(schedule = "DirtyCpu")]
fn fusion_update_loose<'a>(
    env: Env<'a>,
    handle: ResourceArc<FusionFilterResource>,
    measurement: LooseMeasurementTerm,
) -> Term<'a> {
    let measurement = match decode_loose_measurement(measurement) {
        Ok(measurement) => measurement,
        Err(error) => return fusion_error(env, error),
    };
    with_filter(env, handle, |filter| {
        match filter.update_loose(&measurement) {
            Ok(update) => updated(env, encode_update(update)),
            Err(error) => fusion_error(env, error),
        }
    })
}

/// Apply one loose GNSS update and record before/after checkpoints.
#[rustler::nif(schedule = "DirtyCpu")]
fn fusion_update_loose_recorded<'a>(
    env: Env<'a>,
    handle: ResourceArc<FusionFilterResource>,
    measurement: LooseMeasurementTerm,
    history: ResourceArc<FusionRtsHistoryBuilderResource>,
) -> Term<'a> {
    let measurement = match decode_loose_measurement(measurement) {
        Ok(measurement) => measurement,
        Err(error) => return fusion_error(env, error),
    };
    with_recorded(env, handle, history, |filter, history| {
        match filter.update_loose_recorded(&measurement, history) {
            Ok(update) => updated(env, encode_update(update)),
            Err(error) => fusion_error(env, error),
        }
    })
}

/// Apply configured stationary ZUPT/ZARU constraints when the detector fires.
#[rustler::nif(schedule = "DirtyCpu")]
fn fusion_update_stationary<'a>(
    env: Env<'a>,
    handle: ResourceArc<FusionFilterResource>,
) -> Term<'a> {
    with_filter(env, handle, |filter| match filter.update_stationary() {
        Ok(update) => updated(env, update.map(encode_update)),
        Err(error) => fusion_error(env, error),
    })
}

/// Apply configured stationary constraints and record checkpoints when applied.
#[rustler::nif(schedule = "DirtyCpu")]
fn fusion_update_stationary_recorded<'a>(
    env: Env<'a>,
    handle: ResourceArc<FusionFilterResource>,
    history: ResourceArc<FusionRtsHistoryBuilderResource>,
) -> Term<'a> {
    with_recorded(env, handle, history, |filter, history| {
        match filter.update_stationary_recorded(history) {
            Ok(update) => updated(env, update.map(encode_update)),
            Err(error) => fusion_error(env, error),
        }
    })
}

/// Apply configured non-holonomic vehicle constraints when motion gates pass.
#[rustler::nif(schedule = "DirtyCpu")]
fn fusion_update_non_holonomic<'a>(
    env: Env<'a>,
    handle: ResourceArc<FusionFilterResource>,
) -> Term<'a> {
    with_filter(env, handle, |filter| match filter.update_non_holonomic() {
        Ok(update) => updated(env, update.map(encode_update)),
        Err(error) => fusion_error(env, error),
    })
}

/// Apply configured non-holonomic constraints and record when applied.
#[rustler::nif(schedule = "DirtyCpu")]
fn fusion_update_non_holonomic_recorded<'a>(
    env: Env<'a>,
    handle: ResourceArc<FusionFilterResource>,
    history: ResourceArc<FusionRtsHistoryBuilderResource>,
) -> Term<'a> {
    with_recorded(env, handle, history, |filter, history| {
        match filter.update_non_holonomic_recorded(history) {
            Ok(update) => updated(env, update.map(encode_update)),
            Err(error) => fusion_error(env, error),
        }
    })
}

/// Apply one time-synchronized loose GNSS update.
#[rustler::nif(schedule = "DirtyCpu")]
fn fusion_update_loose_time_sync<'a>(
    env: Env<'a>,
    handle: ResourceArc<FusionFilterResource>,
    measurement: LooseMeasurementTerm,
) -> Term<'a> {
    let measurement = match decode_loose_measurement(measurement) {
        Ok(measurement) => measurement,
        Err(error) => return fusion_error(env, error),
    };
    with_filter(env, handle, |filter| {
        match filter.update_loose_time_sync(&measurement) {
            Ok(update) => updated(env, encode_time_sync_update(update)),
            Err(error) => fusion_error(env, error),
        }
    })
}

/// Apply one tight GNSS update over any ephemeris source.
fn fusion_update_tight<'a>(
    env: Env<'a>,
    handle: ResourceArc<FusionFilterResource>,
    source: Term<'a>,
    epoch: TightEpochTerm,
) -> NifResult<Term<'a>> {
    let epoch = match decode_tight_epoch(epoch) {
        Ok(epoch) => epoch,
        Err(error) => return Ok(fusion_error(env, error)),
    };
    with_source(source, |source| {
        Ok(with_filter(env, handle, |filter| {
            match filter.update_tight(source.states, &epoch) {
                Ok(update) => updated(env, encode_update(update)),
                Err(error) => fusion_error(env, error),
            }
        }))
    })
}

nif_with_functions!(fusion_update_tight(handle, source, epoch));

/// Apply and record one tight GNSS update over any ephemeris source.
fn fusion_update_tight_recorded<'a>(
    env: Env<'a>,
    handle: ResourceArc<FusionFilterResource>,
    source: Term<'a>,
    epoch: TightEpochTerm,
    history: ResourceArc<FusionRtsHistoryBuilderResource>,
) -> NifResult<Term<'a>> {
    let epoch = match decode_tight_epoch(epoch) {
        Ok(epoch) => epoch,
        Err(error) => return Ok(fusion_error(env, error)),
    };
    with_source(source, |source| {
        Ok(with_recorded(
            env,
            handle,
            history,
            |filter, history| match filter.update_tight_recorded(source.states, &epoch, history) {
                Ok(update) => updated(env, encode_update(update)),
                Err(error) => fusion_error(env, error),
            },
        ))
    })
}

nif_with_functions!(fusion_update_tight_recorded(handle, source, epoch, history));

/// Apply one time-synchronized tight GNSS update over any ephemeris source.
fn fusion_update_tight_time_sync<'a>(
    env: Env<'a>,
    handle: ResourceArc<FusionFilterResource>,
    source: Term<'a>,
    epoch: TightEpochTerm,
) -> NifResult<Term<'a>> {
    let epoch = match decode_tight_epoch(epoch) {
        Ok(epoch) => epoch,
        Err(error) => return Ok(fusion_error(env, error)),
    };
    with_source(source, |source| {
        Ok(with_filter(env, handle, |filter| {
            match filter.update_tight_time_sync(source.states, &epoch) {
                Ok(update) => updated(env, encode_time_sync_update(update)),
                Err(error) => fusion_error(env, error),
            }
        }))
    })
}

nif_with_functions!(fusion_update_tight_time_sync(handle, source, epoch));

/// Configure retained history capacities for time synchronization.
#[rustler::nif(schedule = "DirtyCpu")]
fn fusion_configure_time_sync<'a>(
    env: Env<'a>,
    handle: ResourceArc<FusionFilterResource>,
    config: TimeSyncConfigTerm,
) -> Term<'a> {
    let config = TimeSyncHistoryConfig::new(
        config.imu_capacity as usize,
        config.checkpoint_capacity as usize,
    );
    with_filter(env, handle, |filter| {
        match filter.configure_time_sync_history(config) {
            Ok(()) => (
                atoms::ok(),
                encode_time_sync_status(filter.time_sync_history_status()),
            )
                .encode(env),
            Err(error) => fusion_error(env, error),
        }
    })
}

/// Return retained-history status for time synchronization.
#[rustler::nif(schedule = "DirtyCpu")]
fn fusion_time_sync_status<'a>(
    env: Env<'a>,
    handle: ResourceArc<FusionFilterResource>,
) -> Term<'a> {
    read_filter(env, handle, |filter| {
        (
            atoms::ok(),
            encode_time_sync_status(filter.time_sync_history_status()),
        )
            .encode(env)
    })
}

/// Return the tight receiver-clock state.
#[rustler::nif(schedule = "DirtyCpu")]
fn fusion_tight_clock_state<'a>(
    env: Env<'a>,
    handle: ResourceArc<FusionFilterResource>,
) -> Term<'a> {
    read_filter(env, handle, |filter| match filter.tight_clock_state() {
        Ok(clock) => (atoms::ok(), encode_clock(clock)).encode(env),
        Err(error) => fusion_error(env, error),
    })
}

/// Encode the current fusion state and retained time-sync history as bytes.
#[rustler::nif(schedule = "DirtyCpu")]
fn fusion_encode_state<'a>(env: Env<'a>, handle: ResourceArc<FusionFilterResource>) -> Term<'a> {
    read_filter(env, handle, |filter| match encode_filter_state(filter) {
        Ok(bytes) => (atoms::ok(), bytes_to_binary(env, &bytes)).encode(env),
        Err(error) => codec_error(env, error),
    })
}

/// Restore the current filter from versioned fusion state bytes.
#[rustler::nif(schedule = "DirtyCpu")]
fn fusion_restore_state<'a>(
    env: Env<'a>,
    handle: ResourceArc<FusionFilterResource>,
    bytes: Binary<'a>,
) -> Term<'a> {
    with_filter(env, handle, |filter| {
        match filter.restore_encoded_state(bytes.as_slice()) {
            Ok(()) => (atoms::ok(), encode_state(filter.state())).encode(env),
            Err(error) => codec_error(env, error),
        }
    })
}

/// Create an empty fusion RTS history builder.
#[rustler::nif]
fn fusion_rts_history_builder_new() -> ResourceArc<FusionRtsHistoryBuilderResource> {
    ResourceArc::new(FusionRtsHistoryBuilderResource {
        builder: Shared::new(FusionRtsHistoryBuilder::empty()),
    })
}

/// Create a fusion RTS history builder from the filter's current checkpoint.
#[rustler::nif(schedule = "DirtyCpu")]
fn fusion_rts_history_builder_from_filter<'a>(
    env: Env<'a>,
    handle: ResourceArc<FusionFilterResource>,
) -> Term<'a> {
    read_filter(
        env,
        handle,
        |filter| match FusionRtsHistoryBuilder::from_filter(filter) {
            Ok(builder) => (
                atoms::ok(),
                ResourceArc::new(FusionRtsHistoryBuilderResource {
                    builder: Shared::new(builder),
                }),
            )
                .encode(env),
            Err(error) => fusion_error(env, error),
        },
    )
}

/// Finish a fusion RTS history builder.
#[rustler::nif(schedule = "DirtyCpu")]
fn fusion_rts_history_builder_finish<'a>(
    env: Env<'a>,
    builder: ResourceArc<FusionRtsHistoryBuilderResource>,
) -> Term<'a> {
    match builder.builder.read(Clone::clone) {
        Ok(builder) => match builder.finish() {
            Ok(history) => (
                atoms::ok(),
                ResourceArc::new(FusionRtsHistoryResource { history }),
            )
                .encode(env),
            Err(error) => fusion_error(env, error),
        },
        Err(refusal) => refusal.term(env),
    }
}

#[rustler::nif]
fn fusion_rts_history_epoch_count(handle: ResourceArc<FusionRtsHistoryResource>) -> u64 {
    handle.history.epochs.len() as u64
}

#[rustler::nif(schedule = "DirtyCpu")]
fn fusion_rts_history_epochs(
    handle: ResourceArc<FusionRtsHistoryResource>,
) -> Vec<FusionRtsEpochOut> {
    handle.history.epochs.iter().map(encode_rts_epoch).collect()
}

/// Smooth a finished fusion RTS history.
#[rustler::nif(schedule = "DirtyCpu")]
fn fusion_smooth_rts<'a>(env: Env<'a>, history: ResourceArc<FusionRtsHistoryResource>) -> Term<'a> {
    match core_smooth_fusion_rts(&history.history) {
        Ok(trajectory) => (
            atoms::ok(),
            ResourceArc::new(SmoothedFusionTrajectoryResource { trajectory }),
        )
            .encode(env),
        Err(error) => fusion_error(env, error),
    }
}

#[rustler::nif]
fn fusion_smoothed_trajectory_epoch_count(
    handle: ResourceArc<SmoothedFusionTrajectoryResource>,
) -> u64 {
    handle.trajectory.epochs.len() as u64
}

#[rustler::nif(schedule = "DirtyCpu")]
fn fusion_smoothed_trajectory_epochs(
    handle: ResourceArc<SmoothedFusionTrajectoryResource>,
) -> Vec<SmoothedFusionEpochOut> {
    handle
        .trajectory
        .epochs
        .iter()
        .map(encode_smoothed_epoch)
        .collect()
}

/// Blend a first good GNSS position/velocity fix back over an outage span.
#[rustler::nif(schedule = "DirtyCpu")]
fn fusion_velocity_match_outage<'a>(
    env: Env<'a>,
    states: Vec<VelocityMatchStateTerm>,
    first_good_fix: LooseMeasurementTerm,
    config: VelocityMatchingConfigTerm,
) -> Term<'a> {
    let states = match states
        .into_iter()
        .map(decode_velocity_match_state)
        .collect::<Result<Vec<_>, _>>()
    {
        Ok(states) => states,
        Err(error) => return fusion_error(env, error),
    };
    let first_good_fix = match decode_loose_measurement(first_good_fix) {
        Ok(measurement) => measurement,
        Err(error) => return fusion_error(env, error),
    };
    let config = VelocityMatchingConfig::new(config.max_outage_duration_s);

    match velocity_match_outage(&states, &first_good_fix, config) {
        Ok(matched) => (atoms::ok(), encode_velocity_matched_trajectory(matched)).encode(env),
        Err(error) => fusion_error(env, error),
    }
}

/// Change a filter, and give the term of `f` or the reason why it is not at hand.
fn with_filter<'a>(
    env: Env<'a>,
    handle: ResourceArc<FusionFilterResource>,
    f: impl FnOnce(&mut InertialFilter) -> Term<'a>,
) -> Term<'a> {
    handle
        .filter
        .change(f)
        .unwrap_or_else(|refusal| refusal.term(env))
}

/// Read a filter, and give the term of `f` or the reason why it is not at hand.
fn read_filter<'a>(
    env: Env<'a>,
    handle: ResourceArc<FusionFilterResource>,
    f: impl FnOnce(&InertialFilter) -> Term<'a>,
) -> Term<'a> {
    handle
        .filter
        .read(f)
        .unwrap_or_else(|refusal| refusal.term(env))
}

/// Change a filter and the history that records it.
fn with_recorded<'a>(
    env: Env<'a>,
    handle: ResourceArc<FusionFilterResource>,
    history: ResourceArc<FusionRtsHistoryBuilderResource>,
    f: impl FnOnce(&mut InertialFilter, &mut FusionRtsHistoryBuilder) -> Term<'a>,
) -> Term<'a> {
    with_filter(env, handle, |filter| {
        history
            .builder
            .change(|history| f(filter, history))
            .unwrap_or_else(|refusal| refusal.term(env))
    })
}

fn decode_filter_state(term: FilterStateTerm) -> Result<InsFilterState, FusionError> {
    let layout = decode_layout(&term.layout)?;
    let nominal = decode_nav_state(term.nominal)?;
    let mut state = match (term.covariance, term.covariance_diagonal) {
        (Some(covariance), _) => InsFilterState::new(nominal, layout, covariance)?,
        (None, Some(diagonal)) => InsFilterState::from_diagonal(nominal, layout, &diagonal)?,
        (None, None) => {
            return Err(FusionError::InvalidInput {
                field: "covariance",
                reason: "covariance or covariance_diagonal is required",
            })
        }
    };
    state.accel_scale_factor = vec3(term.accel_scale_factor, "accel_scale_factor")?;
    state.gyro_scale_factor = vec3(term.gyro_scale_factor, "gyro_scale_factor")?;
    state.validate()?;
    Ok(state)
}

fn decode_nav_state(term: NavStateTerm) -> Result<NavState, FusionError> {
    let state = NavState::new(
        term.t_j2000_s,
        vec3(term.position_ecef_m, "position_ecef_m")?,
        vec3(term.velocity_ecef_mps, "velocity_ecef_mps")?,
        mat3(term.attitude_body_to_ecef, "attitude_body_to_ecef")?,
    )
    .map_err(FusionError::from)?;
    state
        .with_biases(
            vec3(term.accel_bias_mps2, "accel_bias_mps2")?,
            vec3(term.gyro_bias_rps, "gyro_bias_rps")?,
        )
        .map_err(FusionError::from)
}

enum InertialDecodeError {
    Fusion(FusionError),
    Inertial(InertialError),
}

impl From<FusionError> for InertialDecodeError {
    fn from(error: FusionError) -> Self {
        Self::Fusion(error)
    }
}

impl From<InertialError> for InertialDecodeError {
    fn from(error: InertialError) -> Self {
        Self::Inertial(error)
    }
}

fn decode_nav_state_inertial(term: NavStateTerm) -> Result<NavState, InertialDecodeError> {
    let state = NavState::new(
        term.t_j2000_s,
        vec3(term.position_ecef_m, "position_ecef_m")?,
        vec3(term.velocity_ecef_mps, "velocity_ecef_mps")?,
        mat3(term.attitude_body_to_ecef, "attitude_body_to_ecef")?,
    )?;
    Ok(state.with_biases(
        vec3(term.accel_bias_mps2, "accel_bias_mps2")?,
        vec3(term.gyro_bias_rps, "gyro_bias_rps")?,
    )?)
}

fn decode_config(term: FilterConfigTerm) -> Result<InertialFilterConfig, FusionError> {
    let loose = LooseCouplingConfig::default()
        .with_lever_arm_body_m(vec3(term.loose.lever_arm_body_m, "loose.lever_arm_body_m")?)
        .with_update_options(decode_ekf_options(term.loose.update_options)?)
        .with_fix_status_weighting(decode_fix_status_weighting(term.loose.fix_status_weighting))
        .with_measurement_reweighting(
            term.loose
                .measurement_reweighting
                .map(decode_igg_iii_reweighting),
        )
        .with_prediction_adaptation(
            term.loose
                .prediction_adaptation
                .map(decode_yang_prediction_adaptive_factor),
        )
        .with_stationary_updates(term.loose.stationary_updates.map(decode_stationary_update))
        .with_non_holonomic(term.loose.non_holonomic.map(decode_non_holonomic));
    let tight = TightCouplingConfig::default()
        .with_lever_arm_body_m(vec3(term.tight.lever_arm_body_m, "tight.lever_arm_body_m")?)
        .with_light_time(term.tight.light_time)
        .with_sagnac(term.tight.sagnac)
        .with_initial_clock_bias_variance_m2(term.tight.initial_clock_bias_variance_m2)
        .with_initial_clock_drift_variance_m2_s2(term.tight.initial_clock_drift_variance_m2_s2)
        .with_clock_bias_random_walk_m2_s(term.tight.clock_bias_random_walk_m2_s)
        .with_clock_drift_random_walk_m2_s3(term.tight.clock_drift_random_walk_m2_s3)
        .with_update_options(decode_ekf_options(term.tight.update_options)?);
    let config = InertialFilterConfig::new(decode_imu_spec(term.imu_spec)?)?
        .with_filter_kind(decode_filter_kind(&term.filter_kind)?)
        .with_imu_model(decode_imu_model(term.imu_model)?)
        .with_imu_to_body_dcm(mat3(term.imu_to_body_dcm, "imu_to_body_dcm")?)
        .with_mechanization(decode_mechanization(term.mechanization)?)
        .with_loose(loose)
        .with_tight(tight)
        .with_ukf_update_options(decode_ukf_options(term.ukf_update_options)?);
    config.validate()?;
    Ok(config)
}

fn decode_imu_spec(term: ImuSpecTerm) -> Result<ImuSpec, FusionError> {
    let spec = decode_imu_spec_term(term);
    spec.validate().map_err(FusionError::from)?;
    Ok(spec)
}

fn decode_imu_spec_inertial(term: ImuSpecTerm) -> Result<ImuSpec, InertialError> {
    let spec = decode_imu_spec_term(term);
    spec.validate()?;
    Ok(spec)
}

fn decode_imu_spec_term(term: ImuSpecTerm) -> ImuSpec {
    ImuSpec::datasheet(
        term.accel_vrw_mps_sqrt_s,
        term.gyro_arw_rad_sqrt_s,
        term.accel_bias_instab_mps2,
        term.gyro_bias_instab_rps,
        term.accel_bias_tau_s.unwrap_or(f64::INFINITY),
        term.gyro_bias_tau_s.unwrap_or(f64::INFINITY),
        term.accel_scale_instab_ppm,
        term.gyro_scale_instab_ppm,
    )
}

fn decode_imu_simulation_options_inertial(
    term: ImuSimulationOptionsTerm,
) -> Result<ImuSimulationOptions, InertialDecodeError> {
    let options = decode_imu_simulation_options_term(term)?;
    options.validate()?;
    Ok(options)
}

fn decode_imu_simulation_options_term(
    term: ImuSimulationOptionsTerm,
) -> Result<ImuSimulationOptions, FusionError> {
    let output = match term.output.as_str() {
        "rate" => ImuSimulationOutput::Rate,
        "increment" => ImuSimulationOutput::Increment,
        _ => {
            return Err(FusionError::InvalidInput {
                field: "imu_simulation.output",
                reason: "must be rate or increment",
            })
        }
    };
    let initial_bias = ImuBias {
        accel_mps2: vec3(term.initial_bias.accel_mps2, "initial_bias.accel_mps2")?,
        gyro_rps: vec3(term.initial_bias.gyro_rps, "initial_bias.gyro_rps")?,
    };
    let calibration = ImuCalibration {
        accel_scale_misalignment: mat3(
            term.calibration.accel_scale_misalignment,
            "calibration.accel_scale_misalignment",
        )?,
        gyro_scale_misalignment: mat3(
            term.calibration.gyro_scale_misalignment,
            "calibration.gyro_scale_misalignment",
        )?,
    };
    let rate_random_walk = term.rate_random_walk.map(|walk| ImuRateRandomWalk {
        accel_mps2_sqrt_s: walk.accel_mps2_sqrt_s,
        gyro_rps_sqrt_s: walk.gyro_rps_sqrt_s,
    });
    let mut options = ImuSimulationOptions::default();
    options.output = output;
    options.seed = term
        .seed
        .unwrap_or(sidereon_core::inertial::DEFAULT_IMU_SIM_SEED);
    options.initial_bias = initial_bias;
    options.calibration = calibration;
    options.rate_random_walk = rate_random_walk;
    Ok(options)
}

fn decode_corrected_increment(
    term: CorrectedImuIncrementTerm,
) -> Result<sidereon_core::inertial::CorrectedImuIncrement, FusionError> {
    Ok(sidereon_core::inertial::CorrectedImuIncrement {
        t_j2000_s: term.t_j2000_s,
        delta_velocity_mps: vec3(term.delta_velocity_mps, "delta_velocity_mps")?,
        delta_theta_rad: vec3(term.delta_theta_rad, "delta_theta_rad")?,
        dt_s: term.dt_s,
    })
}

fn decode_imu_model(term: ImuModelTerm) -> Result<ImuErrorModel, FusionError> {
    let model = decode_imu_model_term(term)?;
    model.bias.validate().map_err(FusionError::from)?;
    model.calibration.validate().map_err(FusionError::from)?;
    Ok(model)
}

fn decode_imu_model_term(term: ImuModelTerm) -> Result<ImuErrorModel, FusionError> {
    Ok(ImuErrorModel {
        bias: ImuBias {
            accel_mps2: vec3(term.bias.accel_mps2, "imu_model.bias.accel_mps2")?,
            gyro_rps: vec3(term.bias.gyro_rps, "imu_model.bias.gyro_rps")?,
        },
        calibration: ImuCalibration {
            accel_scale_misalignment: mat3(
                term.calibration.accel_scale_misalignment,
                "imu_model.calibration.accel_scale_misalignment",
            )?,
            gyro_scale_misalignment: mat3(
                term.calibration.gyro_scale_misalignment,
                "imu_model.calibration.gyro_scale_misalignment",
            )?,
        },
    })
}

fn decode_mechanization(term: MechanizationTerm) -> Result<MechanizationConfig, FusionError> {
    match term.coning_correction.as_str() {
        "off" => {
            let mut config = MechanizationConfig::default();
            config.coning_correction = ConingCorrection::Off;
            Ok(config)
        }
        _ => Err(FusionError::InvalidInput {
            field: "mechanization.coning_correction",
            reason: "must be off",
        }),
    }
}

fn decode_ekf_options(term: EkfOptionsTerm) -> Result<EkfUpdateOptions, FusionError> {
    Ok(EkfUpdateOptions::default()
        .with_joint_innovation_gate_probability(term.joint_innovation_gate_probability)
        .with_innovation_gate(term.innovation_gate.map(|gate| InnovationGate {
            threshold_sigma: gate.threshold_sigma,
            min_rows: gate.min_rows as usize,
        })))
}

fn decode_igg_iii_reweighting(
    term: IggIiiMeasurementReweightingTerm,
) -> IggIiiMeasurementReweighting {
    IggIiiMeasurementReweighting {
        k0_sigma: term.k0_sigma,
        k1_sigma: term.k1_sigma,
    }
}

fn decode_yang_prediction_adaptive_factor(
    term: YangPredictionAdaptiveFactorTerm,
) -> YangPredictionAdaptiveFactor {
    YangPredictionAdaptiveFactor {
        threshold: term.threshold,
        outlier_gate_probability: term.outlier_gate_probability,
    }
}

fn decode_fix_status_weighting(term: FixStatusWeightingTerm) -> GnssFixStatusWeighting {
    GnssFixStatusWeighting {
        single_sigma_multiplier: term.single_sigma_multiplier,
        float_sigma_multiplier: term.float_sigma_multiplier,
        fixed_sigma_multiplier: term.fixed_sigma_multiplier,
    }
}

fn decode_stationary_update(term: StationaryUpdateTerm) -> StationaryUpdateConfig {
    let detector = StationaryDetectorConfig::new(
        term.detector.window_len as usize,
        term.detector.max_specific_force_norm_error_mps2,
        term.detector.max_body_rate_wrt_ecef_norm_rps,
    );
    StationaryUpdateConfig::new(
        detector,
        term.zero_velocity_sigma_mps,
        term.zero_angular_rate_sigma_rps,
    )
}

fn decode_non_holonomic(term: NonHolonomicTerm) -> NonHolonomicConstraintConfig {
    NonHolonomicConstraintConfig::new(
        term.lateral_velocity_sigma_mps,
        term.vertical_velocity_sigma_mps,
        term.min_speed_mps,
        term.max_body_rate_wrt_ecef_norm_rps,
    )
}

fn decode_ukf_options(term: UkfOptionsTerm) -> Result<UkfUpdateOptions, FusionError> {
    let transform = UnscentedTransformOptions::default()
        .with_alpha(term.alpha)
        .with_beta(term.beta)
        .with_kappa(term.kappa);

    Ok(UkfUpdateOptions::default()
        .with_transform(transform)
        .with_joint_innovation_gate_probability(term.joint_innovation_gate_probability)
        .with_innovation_gate(term.innovation_gate.map(|gate| InnovationGate {
            threshold_sigma: gate.threshold_sigma,
            min_rows: gate.min_rows as usize,
        })))
}

fn decode_imu_sample(term: ImuSampleTerm) -> Result<ImuSample, FusionError> {
    match term.kind.as_str() {
        "rate" => Ok(ImuSample::rate(
            term.t_j2000_s,
            vec3(term.specific_force_mps2, "specific_force_mps2")?,
            vec3(term.angular_rate_rps, "angular_rate_rps")?,
        )),
        "increment" => Ok(ImuSample::increment(
            term.t_j2000_s,
            vec3(term.delta_velocity_mps, "delta_velocity_mps")?,
            vec3(term.delta_theta_rad, "delta_theta_rad")?,
            term.dt_s,
        )),
        _ => Err(FusionError::InvalidInput {
            field: "imu_sample.kind",
            reason: "must be rate or increment",
        }),
    }
}

fn encode_imu_sample(sample: ImuSample) -> ImuSampleTerm {
    match sample.kind {
        sidereon_core::inertial::ImuSampleKind::Rate {
            specific_force_mps2,
            angular_rate_rps,
        } => ImuSampleTerm {
            t_j2000_s: sample.t_j2000_s,
            kind: "rate".to_string(),
            specific_force_mps2: specific_force_mps2.to_vec(),
            angular_rate_rps: angular_rate_rps.to_vec(),
            delta_velocity_mps: Vec::new(),
            delta_theta_rad: Vec::new(),
            dt_s: 0.0,
        },
        sidereon_core::inertial::ImuSampleKind::Increment {
            delta_velocity_mps,
            delta_theta_rad,
            dt_s,
        } => ImuSampleTerm {
            t_j2000_s: sample.t_j2000_s,
            kind: "increment".to_string(),
            specific_force_mps2: Vec::new(),
            angular_rate_rps: Vec::new(),
            delta_velocity_mps: delta_velocity_mps.to_vec(),
            delta_theta_rad: delta_theta_rad.to_vec(),
            dt_s,
        },
    }
}

fn encode_imu_bias(bias: ImuBias) -> ImuBiasTerm {
    ImuBiasTerm {
        accel_mps2: bias.accel_mps2.to_vec(),
        gyro_rps: bias.gyro_rps.to_vec(),
    }
}

fn decode_loose_measurement(term: LooseMeasurementTerm) -> Result<GnssFixMeasurement, FusionError> {
    let measurement = GnssFixMeasurement {
        t_j2000_s: term.t_j2000_s,
        position_ecef_m: vec3(term.position_ecef_m, "position_ecef_m")?,
        velocity_ecef_mps: term
            .velocity_ecef_mps
            .map(|v| vec3(v, "velocity_ecef_mps"))
            .transpose()?,
        covariance: term.covariance,
        satellites_used: term.satellites_used as usize,
        solution_valid: term.solution_valid,
        fix_status: decode_fix_status(&term.fix_status)?,
    };
    measurement.validate()?;
    Ok(measurement)
}

fn decode_fix_status(label: &str) -> Result<GnssFixStatus, FusionError> {
    match label {
        "single" => Ok(GnssFixStatus::Single),
        "float" => Ok(GnssFixStatus::Float),
        "fixed" => Ok(GnssFixStatus::Fixed),
        _ => Err(FusionError::InvalidInput {
            field: "fix_status",
            reason: "must be single, float, or fixed",
        }),
    }
}

fn decode_velocity_match_state(
    term: VelocityMatchStateTerm,
) -> Result<VelocityMatchState, FusionError> {
    VelocityMatchState::new(
        term.t_j2000_s,
        vec3(term.position_ecef_m, "position_ecef_m")?,
        vec3(term.velocity_ecef_mps, "velocity_ecef_mps")?,
    )
}

fn decode_tight_epoch(term: TightEpochTerm) -> Result<TightGnssEpoch, FusionError> {
    let observations = term
        .observations
        .into_iter()
        .map(decode_tight_observation)
        .collect::<Result<Vec<_>, _>>()?;
    TightGnssEpoch::new(term.t_j2000_s, observations)
}

fn decode_tight_observation(
    term: TightObservationTerm,
) -> Result<TightGnssObservation, FusionError> {
    let satellite_id =
        term.satellite_id
            .parse::<GnssSatelliteId>()
            .map_err(|_| FusionError::InvalidInput {
                field: "satellite_id",
                reason: "invalid GNSS satellite token",
            })?;
    let observation = TightGnssObservation {
        satellite_id,
        pseudorange_m: term.pseudorange_m,
        pseudorange_sigma_m: term.pseudorange_sigma_m,
        range_rate: term.range_rate.map(|range_rate| TightRangeRateObservation {
            measured_range_rate_m_s: range_rate.measured_range_rate_m_s,
            sigma_m_s: range_rate.sigma_m_s,
            satellite_clock_drift_m_s: range_rate.satellite_clock_drift_m_s,
        }),
        carrier_phase: term
            .carrier_phase
            .map(|carrier_phase| TightCarrierPhaseObservation {
                phase_range_m: carrier_phase.phase_range_m,
                sigma_m: carrier_phase.sigma_m,
                float_ambiguity_m: carrier_phase.float_ambiguity_m,
            }),
        ionosphere_delay_m: term.ionosphere_delay_m,
        troposphere_delay_m: term.troposphere_delay_m,
    };
    observation.validate()?;
    Ok(observation)
}

fn decode_layout(label: &str) -> Result<ErrorStateLayout, FusionError> {
    match label {
        "fifteen" => Ok(ErrorStateLayout::Fifteen),
        "twenty_one" => Ok(ErrorStateLayout::TwentyOne),
        _ => Err(FusionError::InvalidInput {
            field: "layout",
            reason: "must be fifteen or twenty_one",
        }),
    }
}

fn decode_filter_kind(label: &str) -> Result<FusionFilterKind, FusionError> {
    match label {
        "ekf" => Ok(FusionFilterKind::Ekf),
        "ukf" => Ok(FusionFilterKind::Ukf),
        _ => Err(FusionError::InvalidInput {
            field: "filter_kind",
            reason: "must be ekf or ukf",
        }),
    }
}

fn vec3(values: Vec<f64>, field: &'static str) -> Result<[f64; 3], FusionError> {
    if values.len() != 3 {
        return Err(FusionError::DimensionMismatch {
            field,
            expected: 3,
            actual: values.len(),
        });
    }
    Ok([values[0], values[1], values[2]])
}

fn mat3(values: MatrixTerm, field: &'static str) -> Result<[[f64; 3]; 3], FusionError> {
    if values.len() != 3 {
        return Err(FusionError::DimensionMismatch {
            field,
            expected: 3,
            actual: values.len(),
        });
    }
    Ok([
        vec3(values[0].clone(), field)?,
        vec3(values[1].clone(), field)?,
        vec3(values[2].clone(), field)?,
    ])
}

fn encode_imu_spec(spec: ImuSpec) -> ImuSpecTerm {
    ImuSpecTerm {
        accel_vrw_mps_sqrt_s: spec.accel_vrw_mps_sqrt_s,
        gyro_arw_rad_sqrt_s: spec.gyro_arw_rad_sqrt_s,
        accel_bias_instab_mps2: spec.accel_bias_instab_mps2,
        gyro_bias_instab_rps: spec.gyro_bias_instab_rps,
        accel_bias_tau_s: Some(spec.accel_bias_tau_s),
        gyro_bias_tau_s: Some(spec.gyro_bias_tau_s),
        accel_scale_instab_ppm: spec.accel_scale_instab_ppm,
        gyro_scale_instab_ppm: spec.gyro_scale_instab_ppm,
    }
}

fn encode_filter_state(
    filter: &InertialFilter,
) -> Result<Vec<u8>, sidereon_core::fusion::serial::FusionStateCodecError> {
    let mut state = filter.serializable_state()?;
    dedupe_same_epoch_checkpoints(&mut state.time_sync.checkpoints);
    state.encode_versioned()
}

fn dedupe_same_epoch_checkpoints(
    checkpoints: &mut Vec<sidereon_core::fusion::serial::SerializableStoredCheckpoint>,
) {
    let mut deduped: Vec<sidereon_core::fusion::serial::SerializableStoredCheckpoint> =
        Vec::with_capacity(checkpoints.len());
    for checkpoint in std::mem::take(checkpoints) {
        if let Some(last) = deduped.last_mut() {
            if last.t_j2000_s.bits == checkpoint.t_j2000_s.bits {
                *last = checkpoint;
                continue;
            }
        }
        deduped.push(checkpoint);
    }
    *checkpoints = deduped;
}

fn encode_state(state: &InsFilterState) -> FilterStateOut {
    FilterStateOut {
        nominal: NavStateOut {
            t_j2000_s: state.nominal.t_j2000_s,
            position_ecef_m: state.nominal.position_ecef_m.to_vec(),
            velocity_ecef_mps: state.nominal.velocity_ecef_mps.to_vec(),
            attitude_body_to_ecef: state
                .nominal
                .attitude_body_to_ecef
                .iter()
                .map(|row| row.to_vec())
                .collect(),
            accel_bias_mps2: state.nominal.accel_bias_mps2.to_vec(),
            gyro_bias_rps: state.nominal.gyro_bias_rps.to_vec(),
        },
        layout: match state.layout() {
            ErrorStateLayout::Fifteen => "fifteen",
            ErrorStateLayout::TwentyOne => "twenty_one",
        }
        .to_string(),
        error_state: state.error_state.as_slice().to_vec(),
        covariance: state.covariance.clone(),
        accel_scale_factor: state.accel_scale_factor.to_vec(),
        gyro_scale_factor: state.gyro_scale_factor.to_vec(),
    }
}

fn encode_nav_state(state: &NavState) -> NavStateOut {
    NavStateOut {
        t_j2000_s: state.t_j2000_s,
        position_ecef_m: state.position_ecef_m.to_vec(),
        velocity_ecef_mps: state.velocity_ecef_mps.to_vec(),
        attitude_body_to_ecef: state
            .attitude_body_to_ecef
            .iter()
            .map(|row| row.to_vec())
            .collect(),
        accel_bias_mps2: state.accel_bias_mps2.to_vec(),
        gyro_bias_rps: state.gyro_bias_rps.to_vec(),
    }
}

fn encode_tight_snapshot(snapshot: &TightFilterSnapshot) -> TightFilterSnapshotOut {
    TightFilterSnapshotOut {
        clock_bias_m: snapshot.clock_bias_m,
        clock_drift_m_s: snapshot.clock_drift_m_s,
        augmented_covariance: snapshot.augmented_covariance.clone(),
    }
}

fn encode_snapshot(snapshot: &InertialFilterSnapshot) -> InertialFilterSnapshotOut {
    InertialFilterSnapshotOut {
        state: encode_state(&snapshot.state),
        last_body_rate_wrt_ecef_rps: snapshot.last_body_rate_wrt_ecef_rps.to_vec(),
        tight: encode_tight_snapshot(&snapshot.tight),
    }
}

fn encode_rts_epoch(epoch: &FusionRtsEpoch) -> FusionRtsEpochOut {
    FusionRtsEpochOut {
        t_j2000_s: epoch.t_j2000_s,
        predicted: encode_snapshot(&epoch.predicted),
        updated: encode_snapshot(&epoch.updated),
        transition_from_previous: epoch.transition_from_previous.clone(),
    }
}

fn encode_smoothed_epoch(epoch: &SmoothedFusionEpoch) -> SmoothedFusionEpochOut {
    SmoothedFusionEpochOut {
        t_j2000_s: epoch.t_j2000_s,
        snapshot: encode_snapshot(&epoch.snapshot),
        error_state_correction: epoch.error_state_correction.clone(),
        covariance: epoch.covariance.clone(),
        rts_gain_to_next: epoch.rts_gain_to_next.clone(),
    }
}

/// `{:ok, value}` of a function without a filter, or the reason of its refusal. A result
/// that is not finite is refused.
fn stateless<'a, T: Encoder>(
    env: Env<'a>,
    result: Result<T, FusionError>,
    finite: impl FnOnce(&T) -> bool,
) -> Term<'a> {
    match result {
        Ok(value) if finite(&value) => (atoms::ok(), value).encode(env),
        Ok(_) => fusion_error(
            env,
            FusionError::InvalidInput {
                field: "result",
                reason: "not finite",
            },
        ),
        Err(error) => fusion_error(env, error),
    }
}

/// Whether a covariance is symmetric and positive semidefinite within rounding.
#[rustler::nif(schedule = "DirtyCpu")]
fn fusion_covariance_positive_semidefinite<'a>(env: Env<'a>, covariance: MatrixTerm) -> Term<'a> {
    stateless(
        env,
        covariance_is_positive_semidefinite(&covariance),
        |_| true,
    )
}

/// A covariance made symmetric, without negative eigenvalues of the size of rounding.
#[rustler::nif(schedule = "DirtyCpu")]
fn fusion_reproject_covariance_psd<'a>(env: Env<'a>, covariance: MatrixTerm) -> Term<'a> {
    let mut covariance = covariance;
    let result = reproject_covariance_psd(&mut covariance, "covariance").map(|()| covariance);
    stateless(env, result, Finite::all_finite)
}

/// Correct a state by one extended Kalman update with rows of the caller.
#[rustler::nif(schedule = "DirtyCpu")]
fn fusion_ekf_correct<'a>(
    env: Env<'a>,
    state: FilterStateTerm,
    innovation: Vec<f64>,
    design: MatrixTerm,
    measurement_covariance: MatrixTerm,
    options: EkfOptionsTerm,
) -> Term<'a> {
    let result = decode_filter_state(state).and_then(|mut state| {
        let correction = EkfCorrection::new(innovation, design, measurement_covariance)?;
        let report =
            ekf_correct_closed_loop(&mut state, &correction, decode_ekf_options(options)?)?;
        Ok((encode_state(&state), encode_ekf_report(report)))
    });
    stateless(env, result, |(_, report)| report.all_finite())
}

/// Correct a state by one unscented Kalman update with rows of the caller.
#[rustler::nif(schedule = "DirtyCpu")]
fn fusion_ukf_correct<'a>(
    env: Env<'a>,
    state: FilterStateTerm,
    innovation: Vec<f64>,
    design: MatrixTerm,
    measurement_covariance: MatrixTerm,
    options: UkfOptionsTerm,
) -> Term<'a> {
    let result = decode_filter_state(state).and_then(|mut state| {
        let correction = EkfCorrection::new(innovation, design, measurement_covariance)?;
        let report =
            ukf_correct_closed_loop(&mut state, &correction, decode_ukf_options(options)?)?;
        Ok((encode_state(&state), encode_ekf_report(report)))
    });
    stateless(env, result, |(_, report)| report.all_finite())
}

/// The covariance after an update with any gain, in the form of Joseph.
#[rustler::nif(schedule = "DirtyCpu")]
fn fusion_joseph_covariance_update<'a>(
    env: Env<'a>,
    covariance: MatrixTerm,
    design: MatrixTerm,
    kalman_gain: MatrixTerm,
    measurement_covariance: MatrixTerm,
) -> Term<'a> {
    let result =
        joseph_covariance_update(&covariance, &design, &kalman_gain, &measurement_covariance);
    stateless(env, result, Finite::all_finite)
}

/// The error-state model for one prediction: `{f, phi, q_d, specific_force_ecef_mps2}`.
#[rustler::nif(schedule = "DirtyCpu")]
#[allow(clippy::too_many_arguments)]
fn fusion_linearize_error_state<'a>(
    env: Env<'a>,
    state: NavStateTerm,
    specific_force_body_mps2: Vec3Term,
    angular_rate_body_rps: Vec3Term,
    imu_spec: ImuSpecTerm,
    dt_s: f64,
    layout: String,
    imu_to_body_dcm: MatrixTerm,
) -> Term<'a> {
    let result = decode_nav_state(state).and_then(|state| {
        let kinematics = ErrorStateImuKinematics::new(
            vec3(specific_force_body_mps2, "specific_force_body_mps2")?,
            vec3(angular_rate_body_rps, "angular_rate_body_rps")?,
        )?;
        let model = linearize_error_state_ecef_with_imu_to_body(
            &state,
            kinematics,
            &decode_imu_spec(imu_spec)?,
            dt_s,
            decode_layout(&layout)?,
            mat3(imu_to_body_dcm, "imu_to_body_dcm")?,
        )?;
        Ok((
            model.f,
            model.phi,
            model.q_d,
            model.specific_force_ecef_mps2.to_vec(),
        ))
    });
    stateless(env, result, |(f, phi, q_d, force)| {
        f.all_finite() && phi.all_finite() && q_d.all_finite() && force.all_finite()
    })
}

/// The transition matrix of a system matrix, to the second order.
#[rustler::nif(schedule = "DirtyCpu")]
fn fusion_error_state_transition_matrix<'a>(
    env: Env<'a>,
    system_matrix: MatrixTerm,
    dt_s: f64,
) -> Term<'a> {
    stateless(
        env,
        error_state_transition_matrix(&system_matrix, dt_s),
        Finite::all_finite,
    )
}

/// The covariance of the process noise of an inertial unit over one step.
#[rustler::nif(schedule = "DirtyCpu")]
fn fusion_error_state_process_noise<'a>(
    env: Env<'a>,
    imu_spec: ImuSpecTerm,
    dt_s: f64,
    layout: String,
) -> Term<'a> {
    let result = decode_imu_spec(imu_spec)
        .and_then(|spec| error_state_process_noise_discrete(&spec, dt_s, decode_layout(&layout)?));
    stateless(env, result, Finite::all_finite)
}

/// Predict the covariance of the errors over one step.
#[rustler::nif(schedule = "DirtyCpu")]
fn fusion_predict_error_state_covariance<'a>(
    env: Env<'a>,
    covariance: MatrixTerm,
    transition_matrix: MatrixTerm,
    process_noise: MatrixTerm,
) -> Term<'a> {
    let mut covariance = covariance;
    let result =
        predict_error_state_covariance(&mut covariance, &transition_matrix, &process_noise)
            .map(|()| covariance);
    stateless(env, result, Finite::all_finite)
}

/// Take estimated errors out of a navigation state.
#[rustler::nif(schedule = "DirtyCpu")]
fn fusion_apply_error_state<'a>(
    env: Env<'a>,
    state: NavStateTerm,
    dx: Vec<f64>,
    layout: String,
) -> Term<'a> {
    let result = decode_nav_state(state).and_then(|mut state| {
        apply_closed_loop_error(&mut state, &dx, decode_layout(&layout)?)?;
        Ok(encode_nav_state(&state))
    });
    stateless(env, result, |_| true)
}

impl Finite for FusionUpdateOut {
    fn all_finite(&self) -> bool {
        self.nis.is_finite() && self.ekf.all_finite()
    }
}

impl Finite for EkfReportOut {
    fn all_finite(&self) -> bool {
        let ekf = self;
        ekf.normalized_innovation_squared.is_finite()
            && ekf.joint_innovation_gate.iter().all(|gate| {
                gate.statistic.is_finite()
                    && gate.threshold.is_finite()
                    && gate.false_alarm_probability.is_finite()
            })
            && ekf.innovation_gate.iter().all(|gate| {
                gate.threshold_sigma.is_finite()
                    && gate.max_abs_normalized_innovation.all_finite()
                    && gate.max_rejected_abs_normalized_innovation.all_finite()
            })
            && ekf.innovation_covariance.all_finite()
            && ekf.kalman_gain.all_finite()
            && ekf.dx.all_finite()
    }
}

impl Finite for TimeSyncUpdateOut {
    fn all_finite(&self) -> bool {
        self.update.all_finite()
            && self.restored_checkpoint_epoch_j2000_s.is_finite()
            && self.current_epoch_j2000_s.is_finite()
    }
}

/// `{:ok, update}`, or an error when a number of the update is not finite.
fn updated<'a>(env: Env<'a>, update: impl Finite + Encoder) -> Term<'a> {
    let error = FusionError::InvalidInput {
        field: "result",
        reason: "not finite",
    };
    match finite_or(update, error) {
        Ok(update) => (atoms::ok(), update).encode(env),
        Err(error) => fusion_error(env, error),
    }
}

fn encode_update(update: FusionUpdate) -> FusionUpdateOut {
    FusionUpdateOut {
        applied: update.applied,
        nis: update.nis,
        rows: update.rows as u64,
        accepted_rows: update.accepted_rows as u64,
        rejected_rows: update.rejected_rows as u64,
        ekf: encode_ekf_report(update.ekf),
        ut1_degraded: update.ut1_degraded.map(crate::errors::degrade_reason_atom),
    }
}

fn encode_ekf_report(report: EkfCorrectionReport) -> EkfReportOut {
    EkfReportOut {
        joint_innovation_gate: report.joint_innovation_gate.map(|gate| JointGateReportOut {
            statistic: gate.statistic,
            degrees_of_freedom: gate.degrees_of_freedom as u64,
            threshold: gate.threshold,
            false_alarm_probability: gate.false_alarm_probability,
            accepted: gate.accepted,
        }),
        applied: report.applied,
        normalized_innovation_squared: report.normalized_innovation_squared,
        accepted_rows: report.accepted_rows as u64,
        rejected_rows: report.rejected_rows as u64,
        innovation_gate: report.innovation_gate.map(encode_gate_report),
        innovation_covariance: report.innovation_covariance,
        kalman_gain: report.kalman_gain,
        dx: report.dx,
    }
}

fn encode_gate_report(report: InnovationGateReport) -> GateReportOut {
    GateReportOut {
        threshold_sigma: report.threshold_sigma,
        min_rows: report.min_rows as u64,
        input_rows: report.input_rows as u64,
        accepted_rows: report.accepted_rows as u64,
        rejected_rows: report.rejected_rows as u64,
        max_abs_normalized_innovation: report.max_abs_normalized_innovation,
        max_rejected_abs_normalized_innovation: report.max_rejected_abs_normalized_innovation,
        coasted: report.coasted,
    }
}

fn encode_time_sync_update(update: TimeSyncUpdate) -> TimeSyncUpdateOut {
    TimeSyncUpdateOut {
        update: encode_update(update.update),
        late_measurement: update.late_measurement,
        replayed_imu_segments: update.replayed_imu_segments as u64,
        restored_checkpoint_epoch_j2000_s: update.restored_checkpoint_epoch_j2000_s,
        current_epoch_j2000_s: update.current_epoch_j2000_s,
    }
}

fn encode_time_sync_status(status: TimeSyncHistoryStatus) -> TimeSyncStatusOut {
    TimeSyncStatusOut {
        imu_capacity: status.imu_capacity as u64,
        imu_len: status.imu_len as u64,
        checkpoint_capacity: status.checkpoint_capacity as u64,
        checkpoint_len: status.checkpoint_len as u64,
        oldest_imu_epoch_j2000_s: status.oldest_imu_epoch_j2000_s,
        newest_imu_epoch_j2000_s: status.newest_imu_epoch_j2000_s,
        oldest_checkpoint_epoch_j2000_s: status.oldest_checkpoint_epoch_j2000_s,
        newest_checkpoint_epoch_j2000_s: status.newest_checkpoint_epoch_j2000_s,
    }
}

fn encode_velocity_matched_trajectory(
    value: VelocityMatchedTrajectory,
) -> VelocityMatchedTrajectoryOut {
    VelocityMatchedTrajectoryOut {
        states: value
            .states
            .into_iter()
            .map(|state| VelocityMatchStateTerm {
                t_j2000_s: state.t_j2000_s,
                position_ecef_m: state.position_ecef_m.to_vec(),
                velocity_ecef_mps: state.velocity_ecef_mps.to_vec(),
            })
            .collect(),
        endpoint_position_correction_ecef_m: value.endpoint_position_correction_ecef_m.to_vec(),
        endpoint_velocity_correction_ecef_mps: value.endpoint_velocity_correction_ecef_mps.to_vec(),
    }
}

fn encode_clock(clock: TightClockState) -> TightClockStateOut {
    TightClockStateOut {
        bias_m: clock.bias_m,
        drift_m_s: clock.drift_m_s,
        covariance: clock.covariance.iter().map(|row| row.to_vec()).collect(),
    }
}

fn fusion_error<'a>(env: Env<'a>, error: FusionError) -> Term<'a> {
    let reason = match error {
        FusionError::InvalidInput { field, reason } => {
            (atoms::invalid_input(), field, reason).encode(env)
        }
        FusionError::DimensionMismatch {
            field,
            expected,
            actual,
        } => (
            atoms::dimension_mismatch(),
            field,
            expected as u64,
            actual as u64,
        )
            .encode(env),
        FusionError::SingularInnovation => atoms::singular_innovation().encode(env),
        FusionError::NonPositiveSemidefinite { field } => {
            (atoms::non_positive_semidefinite(), field).encode(env)
        }
        FusionError::NonPositiveDefinite { field } => {
            (atoms::non_positive_definite(), field).encode(env)
        }
        FusionError::NominalState => atoms::nominal_state().encode(env),
        FusionError::Ut1OutsideCoverage(reason) => {
            crate::errors::ut1_outside_coverage_term(env, reason)
        }
    };
    (atoms::error(), reason).encode(env)
}

fn fusion_inertial_error<'a>(env: Env<'a>, error: InertialError) -> Term<'a> {
    let reason = match error {
        InertialError::InvalidInput { field, reason } => {
            (atoms::invalid_input(), field, reason).encode(env)
        }
        InertialError::NonMonotonicSample => atoms::non_monotonic_sample().encode(env),
        InertialError::SingularCalibration => atoms::singular_calibration().encode(env),
        InertialError::DegenerateAttitude => atoms::degenerate_attitude().encode(env),
    };
    (atoms::error(), reason).encode(env)
}

fn fusion_inertial_decode_error<'a>(env: Env<'a>, error: InertialDecodeError) -> Term<'a> {
    match error {
        InertialDecodeError::Fusion(error) => fusion_error(env, error),
        InertialDecodeError::Inertial(error) => fusion_inertial_error(env, error),
    }
}

fn codec_error<'a>(
    env: Env<'a>,
    error: sidereon_core::fusion::serial::FusionStateCodecError,
) -> Term<'a> {
    (atoms::error(), (atoms::codec(), error.to_string())).encode(env)
}

fn bytes_to_binary<'a>(env: Env<'a>, bytes: &[u8]) -> Term<'a> {
    let mut binary = OwnedBinary::new(bytes.len()).expect("allocate fusion state binary");
    binary.as_mut_slice().copy_from_slice(bytes);
    binary.release(env).encode(env)
}

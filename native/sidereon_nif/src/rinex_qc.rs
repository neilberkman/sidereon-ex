//! Rustler boundary for RINEX observation QC, lint, and repair.
//!
//! The binding only marshals parsed observation handles or text buffers into
//! core QC and repair entry points, then encodes the resulting reports.

use rustler::{Encoder, Env, ResourceArc, Term};
use sidereon_core::observation_qc::{
    observation_qc_with_options, render_html as render_observation_qc_html,
    render_text as render_observation_qc_text, ClockJump, CycleSlipQc, IntervalSource, MpStats,
    MultipathReport, ObservationDataGap, ObservationQcAntenna, ObservationQcFinding,
    ObservationQcHeader, ObservationQcNote, ObservationQcOptions, ObservationQcReceiver,
    ObservationQcReport, ObservationQcTime, SatelliteMultipathQc, SatelliteObservationQc,
    SatelliteSignalQc, SnrStats, SsiHistogram, SystemCycleSlipQc, SystemMultipathQc,
    SystemObservationQc, SystemSignalQc,
};
use sidereon_core::rinex::encode_crinex;
use sidereon_core::rinex::nav::encode_nav;
use sidereon_core::rinex::observations::{ObsEpochTime, PgmRunByDate};
use sidereon_core::rinex::qc::{
    lint_nav_text, lint_obs, lint_obs_text, repair_nav_text, repair_obs_text, FindingRef,
    LintReport, RepairAction, RepairOptions, Severity,
};
use sidereon_core::{Error as CoreError, GnssSystem};

mod atoms {
    rustler::atoms! {
        ok,
        error,
        invalid_interval,
        invalid_gap_factor,
        invalid_clock_jump_threshold,
        parse,
        invalid_input,
        unhandled,
        repaired_product_unwritable,
        crinex_encode_failed,
        not_representable,
        nan,
        infinity,
        negative_infinity
    }
}

pub struct ObservationQcReportResource {
    pub report: ObservationQcReport,
}

#[rustler::resource_impl]
impl rustler::Resource for ObservationQcReportResource {}

#[derive(Debug, Clone, rustler::NifMap)]
struct SsiHistogramTerm {
    counts: Vec<i64>,
}

#[derive(Debug, Clone, rustler::NifMap)]
struct SnrStatsTerm {
    n: i64,
    mean: f64,
    min: f64,
    max: f64,
    std: Option<f64>,
}

#[derive(Debug, Clone, rustler::NifMap)]
struct DataGapTerm {
    start_epoch: ((i32, i64, i64), (i64, i64, f64)),
    end_epoch: ((i32, i64, i64), (i64, i64, f64)),
    nominal_interval_s: f64,
    observed_delta_s: f64,
    missing_epochs: i64,
}

type Vec3Term = (f64, f64, f64);

#[derive(Debug, Clone, rustler::NifMap)]
struct ObservationReceiverTerm {
    number: String,
    receiver_type: String,
    version: String,
}

#[derive(Debug, Clone, rustler::NifMap)]
struct ObservationAntennaTerm {
    number: String,
    antenna_type: String,
}

#[derive(Debug, Clone, rustler::NifMap)]
struct ObservationTimeTerm {
    epoch: ((i32, i64, i64), (i64, i64, f64)),
    time_scale: Option<String>,
}

#[derive(Debug, Clone, rustler::NifMap)]
struct ObservationHeaderTerm {
    marker_name: Option<String>,
    marker_number: Option<String>,
    marker_type: Option<String>,
    receiver: Option<ObservationReceiverTerm>,
    antenna: Option<ObservationAntennaTerm>,
    approx_position_m: Option<Vec3Term>,
    antenna_delta_hen_m: Option<Vec3Term>,
    time_of_first_obs: Option<ObservationTimeTerm>,
    time_of_last_obs: Option<ObservationTimeTerm>,
    duration_s: Option<f64>,
}

#[derive(Debug, Clone, rustler::NifMap)]
struct SystemObservationTerm {
    system: String,
    satellites_seen: i64,
    epochs_with_observations: i64,
    value_observations: i64,
    expected_observations: i64,
    completeness_ratio: Option<f64>,
    gap_count: i64,
    total_gap_s: f64,
}

#[derive(Debug, Clone, rustler::NifMap)]
struct SatelliteQcTerm {
    satellite: String,
    epochs_with_observations: i64,
    value_observations: i64,
}

#[derive(Debug, Clone, rustler::NifMap)]
struct SatelliteSignalQcTerm {
    satellite: String,
    code: String,
    value_observations: i64,
    ssi: Option<SsiHistogramTerm>,
    snr: Option<SnrStatsTerm>,
}

#[derive(Debug, Clone, rustler::NifMap)]
struct SystemSignalQcTerm {
    system: String,
    code: String,
    value_observations: i64,
    ssi: Option<SsiHistogramTerm>,
    snr: Option<SnrStatsTerm>,
}

#[derive(Debug, Clone, rustler::NifMap)]
struct ObservationNoteTerm {
    kind: String,
    epoch_index: Option<i64>,
}

#[derive(Debug, Clone, rustler::NifMap)]
struct ObservationFindingTerm {
    code: String,
    severity: String,
    spec_ref: String,
}

#[derive(Debug, Clone, rustler::NifMap)]
struct ClockJumpTerm {
    epoch_index: i64,
    epoch: ((i32, i64, i64), (i64, i64, f64)),
    delta_s: f64,
}

#[derive(Debug, Clone, rustler::NifMap)]
struct SystemCycleSlipTerm {
    system: String,
    observations: i64,
    slips: i64,
    observations_per_slip: Option<f64>,
}

#[derive(Debug, Clone, rustler::NifMap)]
struct CycleSlipTerm {
    observations: i64,
    total_slips: i64,
    observations_per_slip: Option<f64>,
    by_system: Vec<SystemCycleSlipTerm>,
}

#[derive(Debug, Clone, rustler::NifMap)]
struct MultipathStatsTerm {
    n: i64,
    rms_m: f64,
}

#[derive(Debug, Clone, rustler::NifMap)]
struct SatelliteMultipathTerm {
    satellite: String,
    mp1: Option<MultipathStatsTerm>,
    mp2: Option<MultipathStatsTerm>,
}

#[derive(Debug, Clone, rustler::NifMap)]
struct SystemMultipathTerm {
    system: String,
    mp1: Option<MultipathStatsTerm>,
    mp2: Option<MultipathStatsTerm>,
}

#[derive(Debug, Clone, rustler::NifMap)]
struct MultipathReportTerm {
    satellites: Vec<SatelliteMultipathTerm>,
    systems: Vec<SystemMultipathTerm>,
}

#[derive(Clone, rustler::NifMap)]
struct ObservationReportTerm {
    handle: ResourceArc<ObservationQcReportResource>,
    header: ObservationHeaderTerm,
    total_epoch_records: i64,
    observation_epochs: i64,
    event_records: i64,
    power_failure_epochs: i64,
    skipped_records: i64,
    interval_s: Option<f64>,
    interval_source: String,
    missing_epochs: i64,
    data_gaps: Vec<DataGapTerm>,
    clock_jumps: Vec<ClockJumpTerm>,
    cycle_slips: CycleSlipTerm,
    multipath: MultipathReportTerm,
    systems: Vec<SystemObservationTerm>,
    satellites: Vec<SatelliteQcTerm>,
    satellite_signals: Vec<SatelliteSignalQcTerm>,
    system_signals: Vec<SystemSignalQcTerm>,
    lint_findings: Vec<ObservationFindingTerm>,
    notes: Vec<ObservationNoteTerm>,
}

#[derive(Debug, Clone, rustler::NifMap)]
struct FindingRefTerm {
    epoch_index: Option<u64>,
    satellite: Option<String>,
    field: Option<String>,
}

#[derive(Debug, Clone, rustler::NifMap)]
struct FindingTerm<'a> {
    kind: String,
    details: Term<'a>,
    code: String,
    severity: String,
    spec_ref: String,
    repairable: bool,
    at: FindingRefTerm,
}

#[derive(Debug, Clone, PartialEq)]
enum FindingNumberTerm {
    Finite(f64),
    NaN,
    PositiveInfinity,
    NegativeInfinity,
}

impl From<f64> for FindingNumberTerm {
    fn from(value: f64) -> Self {
        if value.is_nan() {
            Self::NaN
        } else if value == f64::INFINITY {
            Self::PositiveInfinity
        } else if value == f64::NEG_INFINITY {
            Self::NegativeInfinity
        } else {
            Self::Finite(value)
        }
    }
}

impl Encoder for FindingNumberTerm {
    fn encode<'a>(&self, env: Env<'a>) -> Term<'a> {
        match self {
            Self::Finite(value) => value.encode(env),
            Self::NaN => atoms::nan().encode(env),
            Self::PositiveInfinity => atoms::infinity().encode(env),
            Self::NegativeInfinity => atoms::negative_infinity().encode(env),
        }
    }
}

#[derive(Debug, Clone, PartialEq, rustler::NifTaggedEnum)]
enum FindingDetailsTerm<'a> {
    ObsFatalParse {
        message: String,
    },
    ObsUnpublishedVersion {
        version: Term<'a>,
    },
    ObsMissingHeader {
        label: String,
    },
    ObsMissingObsTypes,
    ObsInvalidObsCode {
        system: String,
        code: String,
    },
    ObsDuplicateObsCode {
        system: String,
        code: String,
    },
    ObsTimeOfFirstMismatch {
        declared: ((i32, i64, i64), (i64, i64, f64)),
        declared_scale: String,
        observed: ((i32, i64, i64), (i64, i64, f64)),
        observed_scale: String,
    },
    ObsTimeOfLastMismatch {
        declared: ((i32, i64, i64), (i64, i64, f64)),
        declared_scale: String,
        observed: ((i32, i64, i64), (i64, i64, f64)),
        observed_scale: String,
    },
    ObsIntervalMismatch {
        declared_s: Term<'a>,
        observed_s: Term<'a>,
    },
    ObsSatelliteCountMismatch {
        declared: u64,
        observed: u64,
    },
    ObsPrnObsCountMismatch {
        satellite: String,
        code: String,
        declared: Option<u64>,
        observed: u64,
    },
    ObsGlonassSlotIssue {
        satellite: String,
        issue: String,
    },
    ObsPhaseShiftUndeclaredCode {
        system: String,
        code: String,
    },
    ObsScaleFactorIssue {
        system: String,
        code: Option<String>,
    },
    ObsMarkerTypeIssue {
        marker_type: String,
    },
    ObsIdentityFieldIssue {
        label: String,
        value: String,
    },
    ObsImplausibleApproxPosition {
        radius_m: Term<'a>,
    },
    ObsImplausibleAntennaDelta {
        component: u64,
        value_m: Term<'a>,
    },
    ObsEpochOrder {
        previous: ((i32, i64, i64), (i64, i64, f64)),
        current: ((i32, i64, i64), (i64, i64, f64)),
    },
    ObsDuplicateEpoch {
        epoch: ((i32, i64, i64), (i64, i64, f64)),
    },
    ObsSkippedRecords {
        count: u64,
    },
    ObsEpochSatCountMismatch {
        declared: u64,
        retained: u64,
    },
    ObsUnretainedHeader {
        label: String,
    },
    ObsPseudorangeOutOfRange {
        code: String,
        value_m: Term<'a>,
    },
    ObsLossOfLockOutOfRange {
        code: String,
        lli: i64,
    },
    ObsEventHeaderUnreadable {
        message: String,
    },
    ObsEventEpoch {
        flag: i64,
    },
    ObsEmptySatelliteRecord,
    ObsEpochGap {
        gap_s: Term<'a>,
        interval_s: Term<'a>,
    },
    NavFatalParse {
        message: String,
    },
    NavLeapSecondsAbsent,
    NavIonoMalformed {
        message: String,
    },
    NavDroppedBlock {
        satellite: String,
        message: String,
    },
    NavDuplicateRecord {
        satellite: String,
        same_payload: bool,
    },
    NavUnsortedRecords,
    NavImplausibleRecord {
        satellite: String,
        field: String,
        value: Term<'a>,
    },
    NavUnhealthyRecords {
        system: String,
        count: u64,
    },
    NavOutOfScopeRecords {
        class: String,
        count: u64,
    },
    ObsIntervalUnavailable,
    ObsInvalidInterval {
        declared_s: Term<'a>,
    },
    Unknown,
}

impl FindingDetailsTerm<'_> {
    fn kind(&self) -> &'static str {
        match self {
            Self::ObsFatalParse { .. } => "ObsFatalParse",
            Self::ObsUnpublishedVersion { .. } => "ObsUnpublishedVersion",
            Self::ObsMissingHeader { .. } => "ObsMissingHeader",
            Self::ObsMissingObsTypes => "ObsMissingObsTypes",
            Self::ObsInvalidObsCode { .. } => "ObsInvalidObsCode",
            Self::ObsDuplicateObsCode { .. } => "ObsDuplicateObsCode",
            Self::ObsTimeOfFirstMismatch { .. } => "ObsTimeOfFirstMismatch",
            Self::ObsTimeOfLastMismatch { .. } => "ObsTimeOfLastMismatch",
            Self::ObsIntervalMismatch { .. } => "ObsIntervalMismatch",
            Self::ObsSatelliteCountMismatch { .. } => "ObsSatelliteCountMismatch",
            Self::ObsPrnObsCountMismatch { .. } => "ObsPrnObsCountMismatch",
            Self::ObsGlonassSlotIssue { .. } => "ObsGlonassSlotIssue",
            Self::ObsPhaseShiftUndeclaredCode { .. } => "ObsPhaseShiftUndeclaredCode",
            Self::ObsScaleFactorIssue { .. } => "ObsScaleFactorIssue",
            Self::ObsMarkerTypeIssue { .. } => "ObsMarkerTypeIssue",
            Self::ObsIdentityFieldIssue { .. } => "ObsIdentityFieldIssue",
            Self::ObsImplausibleApproxPosition { .. } => "ObsImplausibleApproxPosition",
            Self::ObsImplausibleAntennaDelta { .. } => "ObsImplausibleAntennaDelta",
            Self::ObsEpochOrder { .. } => "ObsEpochOrder",
            Self::ObsDuplicateEpoch { .. } => "ObsDuplicateEpoch",
            Self::ObsSkippedRecords { .. } => "ObsSkippedRecords",
            Self::ObsEpochSatCountMismatch { .. } => "ObsEpochSatCountMismatch",
            Self::ObsUnretainedHeader { .. } => "ObsUnretainedHeader",
            Self::ObsPseudorangeOutOfRange { .. } => "ObsPseudorangeOutOfRange",
            Self::ObsLossOfLockOutOfRange { .. } => "ObsLossOfLockOutOfRange",
            Self::ObsEventHeaderUnreadable { .. } => "ObsEventHeaderUnreadable",
            Self::ObsEventEpoch { .. } => "ObsEventEpoch",
            Self::ObsEmptySatelliteRecord => "ObsEmptySatelliteRecord",
            Self::ObsEpochGap { .. } => "ObsEpochGap",
            Self::NavFatalParse { .. } => "NavFatalParse",
            Self::NavLeapSecondsAbsent => "NavLeapSecondsAbsent",
            Self::NavIonoMalformed { .. } => "NavIonoMalformed",
            Self::NavDroppedBlock { .. } => "NavDroppedBlock",
            Self::NavDuplicateRecord { .. } => "NavDuplicateRecord",
            Self::NavUnsortedRecords => "NavUnsortedRecords",
            Self::NavImplausibleRecord { .. } => "NavImplausibleRecord",
            Self::NavUnhealthyRecords { .. } => "NavUnhealthyRecords",
            Self::NavOutOfScopeRecords { .. } => "NavOutOfScopeRecords",
            Self::ObsIntervalUnavailable => "ObsIntervalUnavailable",
            Self::ObsInvalidInterval { .. } => "ObsInvalidInterval",
            Self::Unknown => "Unknown",
        }
    }
}

fn finding_details_term<'a>(
    env: Env<'a>,
    finding: &sidereon_core::rinex::qc::Finding,
) -> FindingDetailsTerm<'a> {
    use sidereon_core::rinex::qc::Finding as F;
    match finding {
        F::ObsFatalParse { message, .. } => FindingDetailsTerm::ObsFatalParse {
            message: message.clone(),
        },
        F::ObsUnpublishedVersion { version, .. } => FindingDetailsTerm::ObsUnpublishedVersion {
            version: FindingNumberTerm::from(*version).encode(env),
        },
        F::ObsMissingHeader { label, .. } => FindingDetailsTerm::ObsMissingHeader {
            label: (*label).to_string(),
        },
        F::ObsMissingObsTypes { .. } => FindingDetailsTerm::ObsMissingObsTypes,
        F::ObsInvalidObsCode { system, code, .. } => FindingDetailsTerm::ObsInvalidObsCode {
            system: system.to_string(),
            code: code.clone(),
        },
        F::ObsDuplicateObsCode { system, code, .. } => FindingDetailsTerm::ObsDuplicateObsCode {
            system: system.to_string(),
            code: code.clone(),
        },
        F::ObsTimeOfFirstMismatch {
            declared,
            declared_scale,
            observed,
            observed_scale,
            ..
        } => FindingDetailsTerm::ObsTimeOfFirstMismatch {
            declared: epoch_term(*declared),
            declared_scale: declared_scale.abbrev().to_string(),
            observed: epoch_term(*observed),
            observed_scale: observed_scale.abbrev().to_string(),
        },
        F::ObsTimeOfLastMismatch {
            declared,
            declared_scale,
            observed,
            observed_scale,
            ..
        } => FindingDetailsTerm::ObsTimeOfLastMismatch {
            declared: epoch_term(*declared),
            declared_scale: declared_scale.abbrev().to_string(),
            observed: epoch_term(*observed),
            observed_scale: observed_scale.abbrev().to_string(),
        },
        F::ObsIntervalMismatch {
            declared_s,
            observed_s,
            ..
        } => FindingDetailsTerm::ObsIntervalMismatch {
            declared_s: FindingNumberTerm::from(*declared_s).encode(env),
            observed_s: FindingNumberTerm::from(*observed_s).encode(env),
        },
        F::ObsSatelliteCountMismatch {
            declared, observed, ..
        } => FindingDetailsTerm::ObsSatelliteCountMismatch {
            declared: usize_term(*declared),
            observed: usize_term(*observed),
        },
        F::ObsPrnObsCountMismatch {
            satellite,
            code,
            declared,
            observed,
            ..
        } => FindingDetailsTerm::ObsPrnObsCountMismatch {
            satellite: satellite.to_string(),
            code: code.clone(),
            declared: optional_usize_term(*declared),
            observed: usize_term(*observed),
        },
        F::ObsGlonassSlotIssue {
            satellite, issue, ..
        } => FindingDetailsTerm::ObsGlonassSlotIssue {
            satellite: satellite.to_string(),
            issue: (*issue).to_string(),
        },
        F::ObsPhaseShiftUndeclaredCode { system, code, .. } => {
            FindingDetailsTerm::ObsPhaseShiftUndeclaredCode {
                system: system.to_string(),
                code: code.clone(),
            }
        }
        F::ObsScaleFactorIssue { system, code, .. } => FindingDetailsTerm::ObsScaleFactorIssue {
            system: system.to_string(),
            code: code.clone(),
        },
        F::ObsMarkerTypeIssue { marker_type, .. } => FindingDetailsTerm::ObsMarkerTypeIssue {
            marker_type: marker_type.clone(),
        },
        F::ObsIdentityFieldIssue { label, value, .. } => {
            FindingDetailsTerm::ObsIdentityFieldIssue {
                label: (*label).to_string(),
                value: value.clone(),
            }
        }
        F::ObsImplausibleApproxPosition { radius_m, .. } => {
            FindingDetailsTerm::ObsImplausibleApproxPosition {
                radius_m: FindingNumberTerm::from(*radius_m).encode(env),
            }
        }
        F::ObsImplausibleAntennaDelta {
            component, value_m, ..
        } => FindingDetailsTerm::ObsImplausibleAntennaDelta {
            component: usize_term(*component),
            value_m: FindingNumberTerm::from(*value_m).encode(env),
        },
        F::ObsEpochOrder {
            previous, current, ..
        } => FindingDetailsTerm::ObsEpochOrder {
            previous: epoch_term(*previous),
            current: epoch_term(*current),
        },
        F::ObsDuplicateEpoch { epoch, .. } => FindingDetailsTerm::ObsDuplicateEpoch {
            epoch: epoch_term(*epoch),
        },
        F::ObsSkippedRecords { count, .. } => FindingDetailsTerm::ObsSkippedRecords {
            count: usize_term(*count),
        },
        F::ObsEpochSatCountMismatch {
            declared, retained, ..
        } => FindingDetailsTerm::ObsEpochSatCountMismatch {
            declared: usize_term(*declared),
            retained: usize_term(*retained),
        },
        F::ObsUnretainedHeader { label, .. } => FindingDetailsTerm::ObsUnretainedHeader {
            label: label.clone(),
        },
        F::ObsPseudorangeOutOfRange { code, value_m, .. } => {
            FindingDetailsTerm::ObsPseudorangeOutOfRange {
                code: code.clone(),
                value_m: FindingNumberTerm::from(*value_m).encode(env),
            }
        }
        F::ObsLossOfLockOutOfRange { code, lli, .. } => {
            FindingDetailsTerm::ObsLossOfLockOutOfRange {
                code: code.clone(),
                lli: *lli as i64,
            }
        }
        F::ObsEventHeaderUnreadable { message, .. } => {
            FindingDetailsTerm::ObsEventHeaderUnreadable {
                message: message.clone(),
            }
        }
        F::ObsEventEpoch { flag, .. } => FindingDetailsTerm::ObsEventEpoch { flag: *flag as i64 },
        F::ObsEmptySatelliteRecord { .. } => FindingDetailsTerm::ObsEmptySatelliteRecord,
        F::ObsEpochGap {
            gap_s, interval_s, ..
        } => FindingDetailsTerm::ObsEpochGap {
            gap_s: FindingNumberTerm::from(*gap_s).encode(env),
            interval_s: FindingNumberTerm::from(*interval_s).encode(env),
        },
        F::NavFatalParse { message, .. } => FindingDetailsTerm::NavFatalParse {
            message: message.clone(),
        },
        F::NavLeapSecondsAbsent { .. } => FindingDetailsTerm::NavLeapSecondsAbsent,
        F::NavIonoMalformed { message, .. } => FindingDetailsTerm::NavIonoMalformed {
            message: message.clone(),
        },
        F::NavDroppedBlock {
            satellite, message, ..
        } => FindingDetailsTerm::NavDroppedBlock {
            satellite: satellite.clone(),
            message: message.clone(),
        },
        F::NavDuplicateRecord {
            satellite,
            same_payload,
            ..
        } => FindingDetailsTerm::NavDuplicateRecord {
            satellite: satellite.to_string(),
            same_payload: *same_payload,
        },
        F::NavUnsortedRecords { .. } => FindingDetailsTerm::NavUnsortedRecords,
        F::NavImplausibleRecord {
            satellite,
            field,
            value,
            ..
        } => FindingDetailsTerm::NavImplausibleRecord {
            satellite: satellite.to_string(),
            field: (*field).to_string(),
            value: FindingNumberTerm::from(*value).encode(env),
        },
        F::NavUnhealthyRecords { system, count, .. } => FindingDetailsTerm::NavUnhealthyRecords {
            system: system.to_string(),
            count: usize_term(*count),
        },
        F::NavOutOfScopeRecords { class, count, .. } => FindingDetailsTerm::NavOutOfScopeRecords {
            class: class.clone(),
            count: usize_term(*count),
        },
        F::ObsIntervalUnavailable { .. } => FindingDetailsTerm::ObsIntervalUnavailable,
        F::ObsInvalidInterval { declared_s, .. } => FindingDetailsTerm::ObsInvalidInterval {
            declared_s: FindingNumberTerm::from(*declared_s).encode(env),
        },
        _ => FindingDetailsTerm::Unknown,
    }
}

#[derive(Debug, Clone, rustler::NifMap)]
struct SeverityCountsTerm {
    fatal: i64,
    error: i64,
    warning: i64,
    info: i64,
}

#[derive(Debug, Clone, rustler::NifMap)]
struct LintReportTerm<'a> {
    clean: bool,
    decoded_from_crinex: bool,
    counts: SeverityCountsTerm,
    findings: Vec<FindingTerm<'a>>,
}

#[derive(Debug, Clone, rustler::NifMap)]
struct PgmRunByDateTerm {
    program: String,
    run_by: String,
    date: String,
}

#[derive(Debug, Clone, rustler::NifMap)]
struct RepairOptionsTerm {
    file_stamp: Option<PgmRunByDateTerm>,
    set_interval: bool,
    set_time_of_last_obs: bool,
    set_obs_counts: bool,
    drop_empty_records: bool,
    sort_records: bool,
    drop_unsupported: bool,
}

#[derive(Debug, Clone, rustler::NifMap)]
struct RepairActionTerm {
    id: String,
    message: String,
}

#[derive(Debug, Clone, rustler::NifMap)]
struct IonoTupleTerm {
    gps: Option<(Vec<f64>, Vec<f64>)>,
    beidou: Option<(Vec<f64>, Vec<f64>)>,
    galileo: Option<Vec<f64>>,
    galileo_disturbance_flags: Option<f64>,
    qzss: Option<(Vec<f64>, Vec<f64>)>,
    navic: Option<(Vec<f64>, Vec<f64>)>,
    beidou_bdgim: Option<Vec<f64>>,
}

#[derive(Debug, Clone, rustler::NifMap)]
struct ObsRepairTerm<'a> {
    rinex: String,
    crinex: String,
    actions: Vec<RepairActionTerm>,
    remaining: LintReportTerm<'a>,
    decoded_from_crinex: bool,
}

#[derive(Debug, Clone, rustler::NifMap)]
struct NavRepairTerm<'a> {
    rinex: String,
    actions: Vec<RepairActionTerm>,
    remaining: LintReportTerm<'a>,
    iono: IonoTupleTerm,
    leap_seconds: Option<f64>,
}

fn epoch_term(epoch: ObsEpochTime) -> ((i32, i64, i64), (i64, i64, f64)) {
    (
        (epoch.year, i64::from(epoch.month), i64::from(epoch.day)),
        (i64::from(epoch.hour), i64::from(epoch.minute), epoch.second),
    )
}

fn vec3_term(values: [f64; 3]) -> Vec3Term {
    (values[0], values[1], values[2])
}

fn interval_source_label(source: IntervalSource) -> String {
    match source {
        IntervalSource::Override => "override",
        IntervalSource::Header => "header",
        IntervalSource::Inferred => "inferred",
        IntervalSource::Unresolved => "unresolved",
    }
    .to_string()
}

fn observation_receiver_term(receiver: ObservationQcReceiver) -> ObservationReceiverTerm {
    ObservationReceiverTerm {
        number: receiver.number,
        receiver_type: receiver.receiver_type,
        version: receiver.version,
    }
}

fn observation_antenna_term(antenna: ObservationQcAntenna) -> ObservationAntennaTerm {
    ObservationAntennaTerm {
        number: antenna.number,
        antenna_type: antenna.antenna_type,
    }
}

fn observation_time_term(time: ObservationQcTime) -> ObservationTimeTerm {
    ObservationTimeTerm {
        epoch: epoch_term(time.epoch),
        time_scale: time.time_scale,
    }
}

fn observation_header_term(header: ObservationQcHeader) -> ObservationHeaderTerm {
    ObservationHeaderTerm {
        marker_name: header.marker_name,
        marker_number: header.marker_number,
        marker_type: header.marker_type,
        receiver: header.receiver.map(observation_receiver_term),
        antenna: header.antenna.map(observation_antenna_term),
        approx_position_m: header.approx_position_m.map(vec3_term),
        antenna_delta_hen_m: header.antenna_delta_hen_m.map(vec3_term),
        time_of_first_obs: header.time_of_first_obs.map(observation_time_term),
        time_of_last_obs: header.time_of_last_obs.map(observation_time_term),
        duration_s: header.duration_s,
    }
}

fn note_term(note: ObservationQcNote) -> ObservationNoteTerm {
    match note {
        ObservationQcNote::NonMonotonicEpoch { epoch_index } => ObservationNoteTerm {
            kind: "non_monotonic_epoch".to_string(),
            epoch_index: Some(epoch_index as i64),
        },
        ObservationQcNote::IntervalUnresolved => ObservationNoteTerm {
            kind: "interval_unresolved".to_string(),
            epoch_index: None,
        },
        // Every epoch was taken with the file header because an event's header
        // records did not read. A product read from text always reads.
        ObservationQcNote::EventHeaderRecordsUnread => ObservationNoteTerm {
            kind: "event_header_records_unread".to_string(),
            epoch_index: None,
        },
    }
}

fn ssi_term(ssi: SsiHistogram) -> SsiHistogramTerm {
    SsiHistogramTerm {
        counts: ssi.counts.iter().map(|&value| value as i64).collect(),
    }
}

fn snr_term(snr: SnrStats) -> SnrStatsTerm {
    SnrStatsTerm {
        n: snr.n as i64,
        mean: snr.mean,
        min: snr.min,
        max: snr.max,
        std: snr.std,
    }
}

fn data_gap_term(gap: ObservationDataGap) -> DataGapTerm {
    DataGapTerm {
        start_epoch: epoch_term(gap.start_epoch),
        end_epoch: epoch_term(gap.end_epoch),
        nominal_interval_s: gap.nominal_interval_s,
        observed_delta_s: gap.observed_delta_s,
        missing_epochs: gap.missing_epochs as i64,
    }
}

fn system_observation_term(row: SystemObservationQc) -> SystemObservationTerm {
    SystemObservationTerm {
        system: system_letter(row.system),
        satellites_seen: row.satellites_seen as i64,
        epochs_with_observations: row.epochs_with_observations as i64,
        value_observations: row.value_observations as i64,
        expected_observations: row.expected_observations as i64,
        completeness_ratio: row.completeness_ratio,
        gap_count: row.gap_count as i64,
        total_gap_s: row.total_gap_s,
    }
}

fn satellite_qc_term(row: SatelliteObservationQc) -> SatelliteQcTerm {
    SatelliteQcTerm {
        satellite: row.satellite.to_string(),
        epochs_with_observations: row.epochs_with_observations as i64,
        value_observations: row.value_observations as i64,
    }
}

fn satellite_signal_qc_term(row: SatelliteSignalQc) -> SatelliteSignalQcTerm {
    SatelliteSignalQcTerm {
        satellite: row.satellite.to_string(),
        code: row.code,
        value_observations: row.value_observations as i64,
        ssi: row.ssi.map(ssi_term),
        snr: row.snr.map(snr_term),
    }
}

fn system_letter(system: GnssSystem) -> String {
    system.letter().to_string()
}

fn system_signal_qc_term(row: SystemSignalQc) -> SystemSignalQcTerm {
    SystemSignalQcTerm {
        system: system_letter(row.system),
        code: row.code,
        value_observations: row.value_observations as i64,
        ssi: row.ssi.map(ssi_term),
        snr: row.snr.map(snr_term),
    }
}

fn observation_finding_term(finding: ObservationQcFinding) -> ObservationFindingTerm {
    ObservationFindingTerm {
        code: finding.code,
        severity: severity_label(finding.severity),
        spec_ref: finding.spec_ref,
    }
}

fn clock_jump_term(row: ClockJump) -> ClockJumpTerm {
    ClockJumpTerm {
        epoch_index: row.epoch_index as i64,
        epoch: epoch_term(row.epoch),
        delta_s: row.delta_s,
    }
}

fn system_cycle_slip_term(row: SystemCycleSlipQc) -> SystemCycleSlipTerm {
    SystemCycleSlipTerm {
        system: system_letter(row.system),
        observations: row.observations as i64,
        slips: row.slips as i64,
        observations_per_slip: row.observations_per_slip,
    }
}

fn cycle_slip_term(row: CycleSlipQc) -> CycleSlipTerm {
    CycleSlipTerm {
        observations: row.observations as i64,
        total_slips: row.total_slips as i64,
        observations_per_slip: row.observations_per_slip,
        by_system: row
            .by_system
            .into_iter()
            .map(system_cycle_slip_term)
            .collect(),
    }
}

fn multipath_stats_term(stats: MpStats) -> MultipathStatsTerm {
    MultipathStatsTerm {
        n: stats.n as i64,
        rms_m: stats.rms_m,
    }
}

fn satellite_multipath_term(row: SatelliteMultipathQc) -> SatelliteMultipathTerm {
    SatelliteMultipathTerm {
        satellite: row.satellite.to_string(),
        mp1: row.mp1.map(multipath_stats_term),
        mp2: row.mp2.map(multipath_stats_term),
    }
}

fn system_multipath_term(row: SystemMultipathQc) -> SystemMultipathTerm {
    SystemMultipathTerm {
        system: system_letter(row.system),
        mp1: row.mp1.map(multipath_stats_term),
        mp2: row.mp2.map(multipath_stats_term),
    }
}

fn multipath_report_term(report: MultipathReport) -> MultipathReportTerm {
    MultipathReportTerm {
        satellites: report
            .satellites
            .into_iter()
            .map(satellite_multipath_term)
            .collect(),
        systems: report
            .systems
            .into_iter()
            .map(system_multipath_term)
            .collect(),
    }
}

fn observation_report_term(report: ObservationQcReport) -> ObservationReportTerm {
    let handle = ResourceArc::new(ObservationQcReportResource {
        report: report.clone(),
    });

    ObservationReportTerm {
        handle,
        header: observation_header_term(report.header),
        total_epoch_records: report.total_epoch_records as i64,
        observation_epochs: report.observation_epochs as i64,
        event_records: report.event_records as i64,
        power_failure_epochs: report.power_failure_epochs as i64,
        skipped_records: report.skipped_records as i64,
        interval_s: report.interval_s,
        interval_source: interval_source_label(report.interval_source),
        missing_epochs: report.missing_epochs as i64,
        data_gaps: report.data_gaps.into_iter().map(data_gap_term).collect(),
        clock_jumps: report
            .clock_jumps
            .into_iter()
            .map(clock_jump_term)
            .collect(),
        cycle_slips: cycle_slip_term(report.cycle_slips),
        multipath: multipath_report_term(report.multipath),
        systems: report
            .systems
            .into_iter()
            .map(system_observation_term)
            .collect(),
        satellites: report
            .satellites
            .into_iter()
            .map(satellite_qc_term)
            .collect(),
        satellite_signals: report
            .satellite_signals
            .into_iter()
            .map(satellite_signal_qc_term)
            .collect(),
        system_signals: report
            .system_signals
            .into_iter()
            .map(system_signal_qc_term)
            .collect(),
        lint_findings: report
            .lint_findings
            .into_iter()
            .map(observation_finding_term)
            .collect(),
        notes: report.notes.into_iter().map(note_term).collect(),
    }
}

fn severity_label(severity: Severity) -> String {
    match severity {
        Severity::Fatal => "fatal",
        Severity::Error => "error",
        Severity::Warning => "warning",
        Severity::Info => "info",
    }
    .to_string()
}

fn usize_term(value: usize) -> u64 {
    u64::try_from(value).expect("usize fits in u64 on supported targets")
}

fn optional_usize_term(value: Option<usize>) -> Option<u64> {
    value.map(usize_term)
}

fn finding_ref_term(at: &FindingRef) -> FindingRefTerm {
    FindingRefTerm {
        epoch_index: at.epoch_index.map(usize_term),
        satellite: at.satellite.clone(),
        field: at.field.map(str::to_string),
    }
}

fn lint_report_term<'a>(env: Env<'a>, report: LintReport) -> LintReportTerm<'a> {
    LintReportTerm {
        clean: report.is_clean(),
        decoded_from_crinex: report.decoded_from_crinex,
        counts: SeverityCountsTerm {
            fatal: report.count(Severity::Fatal) as i64,
            error: report.count(Severity::Error) as i64,
            warning: report.count(Severity::Warning) as i64,
            info: report.count(Severity::Info) as i64,
        },
        findings: report
            .findings
            .iter()
            .map(|finding| {
                let details = finding_details_term(env, finding);
                FindingTerm {
                    kind: details.kind().to_string(),
                    details: details.encode(env),
                    code: finding.code().to_string(),
                    severity: severity_label(finding.severity()),
                    spec_ref: finding.spec_ref().to_string(),
                    repairable: finding.is_repairable(),
                    at: finding_ref_term(finding.at()),
                }
            })
            .collect(),
    }
}

fn repair_options(term: RepairOptionsTerm) -> RepairOptions {
    let mut options = RepairOptions::default();
    options.file_stamp = term.file_stamp.map(|stamp| PgmRunByDate {
        program: stamp.program,
        run_by: stamp.run_by,
        date: stamp.date,
    });
    options.set_interval = term.set_interval;
    options.set_time_of_last_obs = term.set_time_of_last_obs;
    options.set_obs_counts = term.set_obs_counts;
    options.drop_empty_records = term.drop_empty_records;
    options.sort_records = term.sort_records;
    options.drop_unsupported = term.drop_unsupported;
    options
}

fn action_terms(actions: Vec<RepairAction>) -> Vec<RepairActionTerm> {
    actions
        .into_iter()
        .map(|action| RepairActionTerm {
            id: action.id.to_string(),
            message: action.message,
        })
        .collect()
}

fn iono_term(iono: Option<sidereon_core::rinex::nav::IonoCorrections>) -> IonoTupleTerm {
    let Some(iono) = iono else {
        return IonoTupleTerm {
            gps: None,
            beidou: None,
            galileo: None,
            galileo_disturbance_flags: None,
            qzss: None,
            navic: None,
            beidou_bdgim: None,
        };
    };
    let coeffs = |value: sidereon_core::rinex::nav::KlobucharAlphaBeta| {
        (value.alpha.to_vec(), value.beta.to_vec())
    };
    IonoTupleTerm {
        gps: iono.gps.map(coeffs),
        beidou: iono.beidou.map(coeffs),
        galileo: iono
            .galileo
            .map(|values| vec![values.ai0, values.ai1, values.ai2]),
        galileo_disturbance_flags: iono.galileo_disturbance_flags,
        qzss: iono.qzss.map(coeffs),
        navic: iono.navic.map(coeffs),
        beidou_bdgim: iono.beidou_bdgim.map(|alpha| alpha.to_vec()),
    }
}

/// The checks of the inputs are those of the caller.
#[rustler::nif]
fn qc_multipath_combination_m(
    code_m: f64,
    phase_m: f64,
    other_phase_m: f64,
    frequency_hz: f64,
    other_frequency_hz: f64,
) -> f64 {
    sidereon_core::observation_qc::mp_combination(
        code_m,
        phase_m,
        other_phase_m,
        frequency_hz,
        other_frequency_hz,
    )
}

#[rustler::nif(schedule = "DirtyCpu")]
fn qc_multipath_arc_rms_m(series_m: Vec<f64>) -> f64 {
    sidereon_core::observation_qc::arc_multipath_rms(&series_m)
}

#[rustler::nif(schedule = "DirtyCpu")]
fn rinex_obs_observation_qc<'a>(
    env: Env<'a>,
    handle: ResourceArc<crate::rinex_obs::RinexObsResource>,
    interval_override_s: Option<f64>,
    gap_factor: f64,
    clock_jump_threshold_s: Option<f64>,
) -> Term<'a> {
    let mut options = ObservationQcOptions::default();
    options.interval_override_s = interval_override_s;
    options.gap_factor = gap_factor;
    options.clock_jump_threshold_s = clock_jump_threshold_s
        .unwrap_or(sidereon_core::observation_qc::DEFAULT_CLOCK_JUMP_THRESHOLD_S);
    match observation_qc_with_options(&handle.obs, options) {
        Ok(report) => (atoms::ok(), observation_report_term(report)).encode(env),
        Err(sidereon_core::observation_qc::ObservationQcError::InvalidInterval) => {
            (atoms::error(), atoms::invalid_interval()).encode(env)
        }
        Err(sidereon_core::observation_qc::ObservationQcError::InvalidGapFactor) => {
            (atoms::error(), atoms::invalid_gap_factor()).encode(env)
        }
        Err(sidereon_core::observation_qc::ObservationQcError::InvalidClockJumpThreshold) => {
            (atoms::error(), atoms::invalid_clock_jump_threshold()).encode(env)
        }
    }
}

#[rustler::nif(schedule = "DirtyCpu")]
fn rinex_qc_report_render_text(handle: ResourceArc<ObservationQcReportResource>) -> String {
    render_observation_qc_text(&handle.report)
}

#[rustler::nif(schedule = "DirtyCpu")]
fn rinex_qc_report_render_html(handle: ResourceArc<ObservationQcReportResource>) -> String {
    render_observation_qc_html(&handle.report)
}

#[rustler::nif(schedule = "DirtyCpu")]
fn rinex_qc_report_to_json<'a>(
    env: Env<'a>,
    handle: ResourceArc<ObservationQcReportResource>,
) -> Term<'a> {
    match serde_json::to_string(&handle.report) {
        Ok(json) => (atoms::ok(), json).encode(env),
        Err(error) => (atoms::error(), error.to_string()).encode(env),
    }
}

#[rustler::nif(schedule = "DirtyCpu")]
fn rinex_qc_lint_obs<'a>(
    env: Env<'a>,
    handle: ResourceArc<crate::rinex_obs::RinexObsResource>,
) -> Term<'a> {
    (atoms::ok(), lint_report_term(env, lint_obs(&handle.obs))).encode(env)
}

#[rustler::nif(schedule = "DirtyCpu")]
fn rinex_qc_lint_obs_text<'a>(env: Env<'a>, text: String) -> Term<'a> {
    (atoms::ok(), lint_report_term(env, lint_obs_text(&text))).encode(env)
}

#[rustler::nif(schedule = "DirtyCpu")]
fn rinex_qc_lint_nav_text<'a>(env: Env<'a>, text: String) -> Term<'a> {
    (atoms::ok(), lint_report_term(env, lint_nav_text(&text))).encode(env)
}

/// Repair RINEX observation or CRINEX text and write the repaired product
/// back as RINEX and as CRINEX.
///
/// The repaired product is written with its own fallible writer and the text
/// then compressed, rather than through the core's one-call CRINEX helper,
/// which reports a writer refusal only as text. Each failure keeps its own
/// shape:
///
/// - the input does not read, or repair refuses it: `{:parse, message}` or
///   `{:invalid_input, message}`, as the core names it;
/// - the repaired product cannot be written exactly:
///   `{:repaired_product_unwritable, {tag, fields}}`, the writer's refusal with
///   every field its variant carries;
/// - the written RINEX does not compress: `{:crinex_encode_failed, reason}`,
///   `reason` again tagged by the core's error kind.
#[rustler::nif(schedule = "DirtyCpu")]
fn rinex_qc_repair_obs_text<'a>(
    env: Env<'a>,
    text: String,
    options: RepairOptionsTerm,
) -> Term<'a> {
    let repair = match repair_obs_text(&text, &repair_options(options)) {
        Ok(repair) => repair,
        Err(error) => return (atoms::error(), core_error_term(env, error)).encode(env),
    };
    let rinex = match repair.repaired.to_rinex_string() {
        Ok(rinex) => rinex,
        Err(error) => {
            return (
                atoms::error(),
                (
                    atoms::repaired_product_unwritable(),
                    crate::rinex_obs::encode_write_error(env, error),
                ),
            )
                .encode(env)
        }
    };
    let crinex = match encode_crinex(&rinex) {
        Ok(crinex) => crinex,
        Err(error) => {
            return (
                atoms::error(),
                (atoms::crinex_encode_failed(), core_error_term(env, error)),
            )
                .encode(env)
        }
    };
    (
        atoms::ok(),
        ObsRepairTerm {
            rinex,
            crinex,
            actions: action_terms(repair.actions),
            remaining: lint_report_term(env, repair.remaining),
            decoded_from_crinex: repair.decoded_from_crinex,
        },
    )
        .encode(env)
}

/// A core error tagged by its kind: `{:parse, message}` for text that does not
/// read, `{:invalid_input, message}` for a value the operation refuses, and
/// `{:unhandled, message}` for any other kind, each with the core's own text.
fn core_error_term<'a>(env: Env<'a>, error: CoreError) -> Term<'a> {
    match error {
        CoreError::Parse(message) => (atoms::parse(), message).encode(env),
        CoreError::InvalidInput(message) => (atoms::invalid_input(), message).encode(env),
        other => (atoms::unhandled(), other.to_string()).encode(env),
    }
}

#[rustler::nif(schedule = "DirtyCpu")]
fn rinex_qc_repair_nav_text<'a>(
    env: Env<'a>,
    text: String,
    options: RepairOptionsTerm,
) -> Term<'a> {
    match repair_nav_text(&text, &repair_options(options)) {
        Ok(repair) => {
            let rinex = match encode_nav(&repair.records) {
                Ok(rinex) => rinex,
                Err(sidereon_core::rinex::nav::NavWriteError::NotRepresentable {
                    line,
                    reason,
                }) => {
                    return (
                        atoms::error(),
                        (
                            atoms::repaired_product_unwritable(),
                            (atoms::not_representable(), line as u64, reason),
                        ),
                    )
                        .encode(env)
                }
            };
            (
                atoms::ok(),
                NavRepairTerm {
                    rinex,
                    actions: action_terms(repair.actions),
                    remaining: lint_report_term(env, repair.remaining),
                    iono: iono_term(repair.iono),
                    leap_seconds: repair.leap_seconds,
                },
            )
                .encode(env)
        }
        Err(error) => (atoms::error(), error.to_string()).encode(env),
    }
}

#[cfg(test)]
mod finding_details_tests {
    use super::{optional_usize_term, usize_term, FindingNumberTerm};

    #[test]
    fn usize_values_encode_without_signed_truncation_and_options_keep_presence() {
        assert_eq!(usize_term(usize::MAX), u64::try_from(usize::MAX).unwrap());
        assert_eq!(optional_usize_term(Some(0)), Some(0));
        assert_eq!(optional_usize_term(None), None);
    }

    #[test]
    fn finding_numbers_classify_finite_and_non_finite_values() {
        assert_eq!(FindingNumberTerm::from(f64::NAN), FindingNumberTerm::NaN);
        assert_eq!(
            FindingNumberTerm::from(f64::INFINITY),
            FindingNumberTerm::PositiveInfinity
        );
        assert_eq!(
            FindingNumberTerm::from(f64::NEG_INFINITY),
            FindingNumberTerm::NegativeInfinity
        );
        assert_eq!(
            FindingNumberTerm::from(12.5),
            FindingNumberTerm::Finite(12.5)
        );
        let FindingNumberTerm::Finite(negative_zero) = FindingNumberTerm::from(-0.0) else {
            panic!("negative zero must remain an ordinary finite number");
        };
        assert!(negative_zero.is_sign_negative());
    }
}

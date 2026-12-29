//! Rustler boundary for the `sidereon-core` broadcast-navigation product.
//!
//! Pure glue: `broadcast_parse/1` decodes RINEX navigation text, calls
//! [`BroadcastEphemeris::from_nav`], and returns a resource handle holding the
//! parsed records. `broadcast_position/4` evaluates one satellite's orbit and
//! clock at an instant via the crate's [`EphemerisSource`] contract; the
//! single-point-positioning solve consumes the same handle via
//! `spp::spp_solve_broadcast/15`. No parsing grammar or orbit math lives here.

use crate::narrow::{optional, Int};
use crate::time::{ExactEpochQueryResource, RtklibEpochResource};
use rustler::{Encoder, Env, Error, NifResult, ResourceArc, Term};
use sidereon_core::astro::time::model::{GnssWeekTow, TimeScale};
use sidereon_core::ephemeris::{
    eccentric_anomaly, is_beidou_geo, relativistic_clock_correction_s, satellite_clock_bias_s,
    satellite_position_ecef, satellite_position_ecef_cnav, satellite_state, satellite_state_cnav,
    BeidouSppSignal, BroadcastEphemeris, BroadcastIssue, BroadcastRecord, BroadcastSelectionPolicy,
    ClockOffset, ClockPolynomial, CnavRates, ConstellationConstants, EphemerisSource,
    KeplerianElements, OrbitState,
};
use sidereon_core::observables::ObservableEphemerisSource;
use sidereon_core::rinex::nav::{
    cnav_ura_ned_m, cnav_ura_nominal_m, encode_nav, encode_nav_file, parse_glonass,
    parse_glonass_lenient, parse_leap_seconds, parse_nav, parse_nav_file, parse_nav_lenient,
    parse_sbas, BeidouCnavFields, BeidouSatelliteType, BroadcastGroupDelays, CnavParameters,
    CnavSignal, GalileoNequickCoeffs, GlonassRecord, IonoCorrections, KlobucharAlphaBeta,
    ModernBroadcastRecord, ModernNavMessage, ModernNavParameters, NavDiagnostic, NavEntry,
    NavEpoch, NavFile, NavHeader, NavMessage, NavMessagePreference, NavParseError, NavVersion,
    NavWriteError, NavicL1Fields, OtherNavBlock, OtherNavBlockKind, SbasRecord, SkippedNavBlock,
    StatedNavFields,
};
use sidereon_core::sbas::IssueAwareBroadcast;
use sidereon_core::{Error as CoreError, GnssSatelliteId, GnssSystem};

mod atoms {
    rustler::atoms! {
        ok,
        error,
        not_representable,
        non_finite_input,
        non_finite_result,
        missing_broadcast_group_delay,
        invalid_input,
        unsupported_header,
        missing_header_end,
        truncated_record,
        bad_field,
        bad_header_field,
        unexpected_line,
        extra_record_lines
    }
}

/// Resource handle holding a parsed broadcast-navigation product across calls.
pub struct BroadcastResource {
    pub store: BroadcastEphemeris,
    pub leap_seconds: Option<f64>,
    pub beidou_spp_signals: (BeidouSppSignal, BeidouSppSignal),
}

type Vec3Tuple = (f64, f64, f64);
type ElementsList = Vec<f64>;
type ClockTuple = (f64, f64, f64, f64);
type RecordMetaTuple = (f64, f64, Option<f64>, Option<f64>);
type BroadcastRecordTuple = (
    String,
    &'static str,
    u32,
    ElementsList,
    ClockTuple,
    RecordMetaTuple,
);
type GlonassMetaTuple = (f64, f64, f64, i32);
#[derive(Debug, Clone, rustler::NifMap)]
pub(crate) struct GlonassRecordDetails {
    epoch_utc_j2000_s: f64,
    stated_freq_channel: i32,
    message_frame_time_s: Option<f64>,
    known_message_frame_time_s: Option<f64>,
    age_days: Option<f64>,
    status_flags: Option<f64>,
    l1_l2_group_delay_field_s: Option<f64>,
    urai: Option<f64>,
    health_flags: Option<f64>,
}

pub(crate) type GlonassRecordTuple = (
    String,
    f64,
    Vec3Tuple,
    Vec3Tuple,
    Vec3Tuple,
    GlonassMetaTuple,
    GlonassRecordDetails,
);
type KlobucharTuple = (Vec<f64>, Vec<f64>);

#[derive(Debug, Clone, rustler::NifMap)]
pub(crate) struct WeekTowTerm {
    pub(crate) system: String,
    pub(crate) week: u32,
    pub(crate) tow_s: f64,
}

#[derive(Debug, Clone, rustler::NifMap)]
struct IssueTerm {
    issue: u32,
    message: String,
}

#[derive(Debug, Clone, rustler::NifMap)]
struct GroupDelaysTerm {
    gps_tgd_s: Option<f64>,
    galileo_bgd_e5a_e1_s: Option<f64>,
    galileo_bgd_e5b_e1_s: Option<f64>,
    beidou_tgd1_s: Option<f64>,
    beidou_tgd2_s: Option<f64>,
    cnav_isc_l1ca_s: Option<f64>,
    cnav_isc_l2c_s: Option<f64>,
    cnav_isc_l5i5_s: Option<f64>,
    cnav_isc_l5q5_s: Option<f64>,
    cnav_isc_l1cd_s: Option<f64>,
    cnav_isc_l1cp_s: Option<f64>,
}

#[derive(Debug, Clone, rustler::NifMap)]
struct CnavTerm {
    adot_m_s: f64,
    delta_n0_dot_rad_s2: f64,
    top: WeekTowTerm,
    ura_ed_index: i64,
    ura_ed_nominal_m: Option<f64>,
    ura_ned0_index: i64,
    ura_ned0_nominal_m: Option<f64>,
    ura_ned1_index: i64,
    ura_ned2_index: i64,
    transmission_time_sow: f64,
    flags: Option<u32>,
}

#[derive(Debug, Clone, rustler::NifMap)]
struct CnavCorrectionsTerm {
    l1ca_s: Option<f64>,
    l2c_s: Option<f64>,
    l5i5_s: Option<f64>,
    l5q5_s: Option<f64>,
    l1cp_s: Option<f64>,
    l1cd_s: Option<f64>,
}

/// The fields of a legacy record the orbit and clock models do not read, as the
/// record states them; `nil` for a blank field or one the source does not carry.
#[derive(Debug, Clone, rustler::NifMap)]
struct StatedNavFieldsTerm {
    orbit5_field2: Option<f64>,
    orbit5_field4: Option<f64>,
    orbit6_field4: Option<f64>,
    transmission_time_sow: Option<f64>,
    orbit7_field2: Option<f64>,
    orbit7_field3: Option<f64>,
    orbit7_field4: Option<f64>,
}

#[derive(Debug, Clone, rustler::NifMap)]
pub(crate) struct BroadcastRecordDetailTerm {
    satellite_id: String,
    message: String,
    issue_of_data: Option<IssueTerm>,
    week: u32,
    toe: WeekTowTerm,
    toc: WeekTowTerm,
    elements: ElementsList,
    clock: ClockTuple,
    group_delays: GroupDelaysTerm,
    cnav: Option<CnavTerm>,
    cnav_corrections: CnavCorrectionsTerm,
    group_delay_s: f64,
    sv_health: f64,
    sv_accuracy_m: Option<f64>,
    fit_interval_s: Option<f64>,
    stated: StatedNavFieldsTerm,
    known_transmission_time_sow: Option<f64>,
}

#[derive(Debug, Clone, rustler::NifMap)]
struct SkippedNavBlockTerm {
    satellite: String,
    message: String,
    line: u64,
}

#[derive(Debug, Clone, rustler::NifMap)]
struct NavDiagnosticTerm {
    line: u64,
    satellite: String,
    message: String,
}

#[derive(Debug, Clone, rustler::NifMap)]
struct OtherNavBlockTerm {
    line: u64,
    satellite: String,
    message_token: Option<String>,
    kind: String,
}

#[derive(Debug, Clone, rustler::NifMap)]
struct RinexNavParseTerm {
    records: Vec<BroadcastRecordDetailTerm>,
    skipped: Vec<SkippedNavBlockTerm>,
    departures: Vec<NavDiagnosticTerm>,
    other: Vec<OtherNavBlockTerm>,
}

#[derive(Debug, Clone, rustler::NifMap)]
struct SkippedGlonassTerm {
    token: String,
    line: u64,
}

#[derive(Debug, Clone, rustler::NifMap)]
struct GlonassParseTerm {
    records: Vec<GlonassRecordTuple>,
    skipped: Vec<SkippedGlonassTerm>,
    invalid: Vec<SkippedNavBlockTerm>,
    departures: Vec<NavDiagnosticTerm>,
}

#[derive(Debug, Clone, rustler::NifMap)]
pub(crate) struct IonoCorrectionsTerm {
    gps: Option<KlobucharTuple>,
    beidou: Option<KlobucharTuple>,
    qzss: Option<KlobucharTuple>,
    navic: Option<KlobucharTuple>,
    galileo: Option<(f64, f64, f64)>,
    galileo_disturbance_flags: Option<f64>,
    beidou_bdgim: Option<Vec<f64>>,
}

#[rustler::resource_impl]
impl rustler::Resource for BroadcastResource {}

/// Map a GNSS single-letter system identifier (e.g. `"G"`) onto the crate's
/// [`GnssSystem`]. Pure identifier translation; mirrors `sp3::system_from_letter`.
pub(crate) fn system_from_letter(letter: &str) -> NifResult<GnssSystem> {
    let c = letter
        .chars()
        .next()
        .ok_or_else(|| Error::Term(Box::new("empty GNSS system letter")))?;
    GnssSystem::from_letter(c)
        .ok_or_else(|| Error::Term(Box::new(format!("unknown GNSS system letter {letter:?}"))))
}

pub(crate) fn nav_message_label(message: NavMessage) -> &'static str {
    match message {
        NavMessage::GpsLnav => "gps_lnav",
        NavMessage::GpsCnav => "gps_cnav",
        NavMessage::GpsCnav2 => "gps_cnav2",
        NavMessage::QzssLnav => "qzss_lnav",
        NavMessage::QzssCnav => "qzss_cnav",
        NavMessage::QzssCnav2 => "qzss_cnav2",
        NavMessage::GalileoInav => "galileo_inav",
        NavMessage::GalileoFnav => "galileo_fnav",
        NavMessage::GalileoUnclassified => "galileo_unclassified",
        NavMessage::BeidouD1 => "beidou_d1",
        NavMessage::BeidouD2 => "beidou_d2",
        NavMessage::NavicLnav => "navic_lnav",
    }
}

fn nav_message_preference_label(preference: NavMessagePreference) -> &'static str {
    match preference {
        NavMessagePreference::PreferLegacy => "legacy",
        NavMessagePreference::PreferModern => "modern",
    }
}

fn nav_message_preference(label: &str) -> NifResult<NavMessagePreference> {
    match label {
        "legacy" => Ok(NavMessagePreference::PreferLegacy),
        "modern" => Ok(NavMessagePreference::PreferModern),
        _ => Err(Error::Term(Box::new(
            "invalid broadcast message preference",
        ))),
    }
}

fn time_scale_label(scale: TimeScale) -> String {
    scale.abbrev().to_string()
}

fn week_tow_term(time: GnssWeekTow) -> WeekTowTerm {
    WeekTowTerm {
        system: time_scale_label(time.system),
        week: time.week,
        tow_s: time.tow_s,
    }
}

fn issue_term(issue: BroadcastIssue) -> IssueTerm {
    IssueTerm {
        issue: issue.issue,
        message: nav_message_label(issue.message).to_string(),
    }
}

fn group_delays_term(delays: BroadcastGroupDelays) -> GroupDelaysTerm {
    GroupDelaysTerm {
        gps_tgd_s: delays.gps_tgd_s,
        galileo_bgd_e5a_e1_s: delays.galileo_bgd_e5a_e1_s,
        galileo_bgd_e5b_e1_s: delays.galileo_bgd_e5b_e1_s,
        beidou_tgd1_s: delays.beidou_tgd1_s,
        beidou_tgd2_s: delays.beidou_tgd2_s,
        cnav_isc_l1ca_s: delays.cnav_isc_l1ca_s,
        cnav_isc_l2c_s: delays.cnav_isc_l2c_s,
        cnav_isc_l5i5_s: delays.cnav_isc_l5i5_s,
        cnav_isc_l5q5_s: delays.cnav_isc_l5q5_s,
        cnav_isc_l1cd_s: delays.cnav_isc_l1cd_s,
        cnav_isc_l1cp_s: delays.cnav_isc_l1cp_s,
    }
}

fn cnav_term(cnav: CnavParameters) -> CnavTerm {
    CnavTerm {
        adot_m_s: cnav.adot_m_s,
        delta_n0_dot_rad_s2: cnav.delta_n0_dot_rad_s2,
        top: week_tow_term(cnav.top),
        ura_ed_index: i64::from(cnav.ura_ed_index),
        ura_ed_nominal_m: cnav_ura_nominal_m(cnav.ura_ed_index),
        ura_ned0_index: i64::from(cnav.ura_ned0_index),
        ura_ned0_nominal_m: cnav_ura_nominal_m(cnav.ura_ned0_index),
        ura_ned1_index: i64::from(cnav.ura_ned1_index),
        ura_ned2_index: i64::from(cnav.ura_ned2_index),
        transmission_time_sow: cnav.transmission_time_sow,
        flags: cnav.flags,
    }
}

fn cnav_corrections_term(delays: BroadcastGroupDelays) -> CnavCorrectionsTerm {
    CnavCorrectionsTerm {
        l1ca_s: delays.cnav_single_frequency_correction_s(CnavSignal::L1Ca),
        l2c_s: delays.cnav_single_frequency_correction_s(CnavSignal::L2C),
        l5i5_s: delays.cnav_single_frequency_correction_s(CnavSignal::L5I5),
        l5q5_s: delays.cnav_single_frequency_correction_s(CnavSignal::L5Q5),
        l1cp_s: delays.cnav_single_frequency_correction_s(CnavSignal::L1Cp),
        l1cd_s: delays.cnav_single_frequency_correction_s(CnavSignal::L1Cd),
    }
}

fn elements_list(record: &sidereon_core::ephemeris::BroadcastRecord) -> ElementsList {
    let elements = record.elements;
    vec![
        elements.sqrt_a,
        elements.e,
        elements.m0,
        elements.delta_n,
        elements.omega0,
        elements.i0,
        elements.omega,
        elements.omega_dot,
        elements.idot,
        elements.cuc,
        elements.cus,
        elements.crc,
        elements.crs,
        elements.cic,
        elements.cis,
        elements.toe_sow,
    ]
}

fn clock_tuple(record: &sidereon_core::ephemeris::BroadcastRecord) -> ClockTuple {
    let clock = record.clock;
    (clock.af0, clock.af1, clock.af2, clock.toc_sow)
}

fn stated_term(stated: StatedNavFields) -> StatedNavFieldsTerm {
    StatedNavFieldsTerm {
        orbit5_field2: stated.orbit5_field2,
        orbit5_field4: stated.orbit5_field4,
        orbit6_field4: stated.orbit6_field4,
        transmission_time_sow: stated.transmission_time_sow,
        orbit7_field2: stated.orbit7_field2,
        orbit7_field3: stated.orbit7_field3,
        orbit7_field4: stated.orbit7_field4,
    }
}

fn decode_stated(term: &StatedNavFieldsTerm) -> StatedNavFields {
    StatedNavFields {
        orbit5_field2: term.orbit5_field2,
        orbit5_field4: term.orbit5_field4,
        orbit6_field4: term.orbit6_field4,
        transmission_time_sow: term.transmission_time_sow,
        orbit7_field2: term.orbit7_field2,
        orbit7_field3: term.orbit7_field3,
        orbit7_field4: term.orbit7_field4,
    }
}

fn skipped_block_term(block: &SkippedNavBlock) -> SkippedNavBlockTerm {
    SkippedNavBlockTerm {
        satellite: block.satellite.clone(),
        message: block.message.clone(),
        line: block.line as u64,
    }
}

fn nav_diagnostic_term(diagnostic: &NavDiagnostic) -> NavDiagnosticTerm {
    NavDiagnosticTerm {
        line: diagnostic.line as u64,
        satellite: diagnostic.satellite.clone(),
        message: diagnostic.error.to_string(),
    }
}

fn other_block_kind_label(kind: OtherNavBlockKind) -> &'static str {
    match kind {
        OtherNavBlockKind::Glonass => "glonass",
        OtherNavBlockKind::Sbas => "sbas",
        OtherNavBlockKind::SystemTimeOffset => "system_time_offset",
        OtherNavBlockKind::EarthOrientation => "earth_orientation",
        OtherNavBlockKind::Ionosphere => "ionosphere",
        OtherNavBlockKind::NotDecoded => "not_decoded",
    }
}

fn other_block_term(block: &OtherNavBlock) -> OtherNavBlockTerm {
    OtherNavBlockTerm {
        line: block.line as u64,
        satellite: block.satellite.clone(),
        message_token: block.message_token.clone(),
        kind: other_block_kind_label(block.kind).to_string(),
    }
}

/// `{:ok, text}`, or `{:error, {:not_representable, line, reason}}` for a record
/// set the writer refuses.
pub(crate) fn encode_nav_result<'a>(
    env: Env<'a>,
    result: Result<String, NavWriteError>,
) -> Term<'a> {
    match result {
        Ok(text) => (atoms::ok(), text).encode(env),
        Err(NavWriteError::NotRepresentable { line, reason }) => (
            atoms::error(),
            (atoms::not_representable(), line as u64, reason),
        )
            .encode(env),
    }
}

pub(crate) fn record_detail_term(record: &BroadcastRecord) -> BroadcastRecordDetailTerm {
    BroadcastRecordDetailTerm {
        satellite_id: record.satellite_id.to_string(),
        message: nav_message_label(record.message).to_string(),
        issue_of_data: record.issue_of_data.map(issue_term),
        week: record.week,
        toe: week_tow_term(record.toe),
        toc: week_tow_term(record.toc),
        elements: elements_list(record),
        clock: clock_tuple(record),
        group_delays: group_delays_term(record.group_delays),
        cnav: record.cnav.map(cnav_term),
        cnav_corrections: cnav_corrections_term(record.group_delays),
        group_delay_s: record.broadcast_clock_group_delay_s(),
        sv_health: record.sv_health,
        sv_accuracy_m: record.sv_accuracy_m,
        fit_interval_s: record.fit_interval_s,
        stated: stated_term(record.stated),
        known_transmission_time_sow: record.transmission_time_sow(),
    }
}

pub(crate) fn glonass_record_term(record: &GlonassRecord) -> GlonassRecordTuple {
    (
        record.satellite_id.to_string(),
        record.toe_utc_j2000_s,
        (record.pos_m[0], record.pos_m[1], record.pos_m[2]),
        (record.vel_m_s[0], record.vel_m_s[1], record.vel_m_s[2]),
        (record.acc_m_s2[0], record.acc_m_s2[1], record.acc_m_s2[2]),
        (
            record.clk_bias,
            record.gamma_n,
            record.sv_health,
            record.freq_channel,
        ),
        GlonassRecordDetails {
            epoch_utc_j2000_s: record.epoch_utc_j2000_s,
            stated_freq_channel: record.stated_freq_channel,
            message_frame_time_s: record.message_frame_time_s,
            known_message_frame_time_s: record.known_message_frame_time_s(),
            age_days: record.age_days,
            status_flags: record.status_flags,
            l1_l2_group_delay_field_s: record.l1_l2_group_delay_field_s,
            urai: record.urai,
            health_flags: record.health_flags,
        },
    )
}

pub(crate) fn decode_glonass_record(term: &GlonassRecordTuple) -> Result<GlonassRecord, String> {
    let (satellite, toe_utc_j2000_s, position, velocity, acceleration, meta, details) = term;
    Ok(GlonassRecord {
        satellite_id: satellite
            .parse::<GnssSatelliteId>()
            .map_err(|_| format!("invalid GNSS satellite token {satellite:?}"))?,
        toe_utc_j2000_s: *toe_utc_j2000_s,
        epoch_utc_j2000_s: details.epoch_utc_j2000_s,
        pos_m: [position.0, position.1, position.2],
        vel_m_s: [velocity.0, velocity.1, velocity.2],
        acc_m_s2: [acceleration.0, acceleration.1, acceleration.2],
        clk_bias: meta.0,
        gamma_n: meta.1,
        sv_health: meta.2,
        freq_channel: meta.3,
        stated_freq_channel: details.stated_freq_channel,
        message_frame_time_s: details.message_frame_time_s,
        age_days: details.age_days,
        status_flags: details.status_flags,
        l1_l2_group_delay_field_s: details.l1_l2_group_delay_field_s,
        urai: details.urai,
        health_flags: details.health_flags,
    })
}

/// `{:error, {:invalid_input, text}}`.
fn refused(reason: impl ToString) -> Error {
    Error::Term(Box::new((atoms::invalid_input(), reason.to_string())))
}

/// What a GLONASS record says beside its fields.
#[derive(Debug, Clone, rustler::NifMap)]
struct GlonassViewTerm {
    healthy: bool,
    health_flags_word: Option<u32>,
    status_flags_word: Option<u32>,
    l1_l2_group_delay_s: Option<f64>,
    single_frequency_group_delay_s: Option<f64>,
    toe_gpst_j2000_s: f64,
}

#[rustler::nif]
fn broadcast_glonass_record_view(term: GlonassRecordTuple) -> NifResult<GlonassViewTerm> {
    let record = decode_glonass_record(&term).map_err(refused)?;
    Ok(GlonassViewTerm {
        healthy: record.is_healthy(),
        health_flags_word: record.health_flags_word(),
        status_flags_word: record.status_flags_word(),
        l1_l2_group_delay_s: record.l1_l2_group_delay_s(),
        single_frequency_group_delay_s: record.single_frequency_group_delay_s(),
        toe_gpst_j2000_s: record.toe_gpst_j2000_s(),
    })
}

/// A number the BEAM can hold, or the error that names an overflow.
fn finite_result(value: f64) -> NifResult<f64> {
    if value.is_finite() {
        Ok(value)
    } else {
        Err(Error::Term(Box::new(atoms::non_finite_result())))
    }
}

#[rustler::nif]
fn broadcast_glonass_record_clock_bias(term: GlonassRecordTuple, t_j2000_s: f64) -> NifResult<f64> {
    let record = decode_glonass_record(&term).map_err(refused)?;
    finite_result(record.clock_bias_s(t_j2000_s))
}

/// The FDMA channels of the held records, by slot.
#[rustler::nif]
fn broadcast_glonass_frequency_channels(handle: ResourceArc<BroadcastResource>) -> Vec<(u8, i8)> {
    handle
        .store
        .glonass_frequency_channels()
        .into_iter()
        .collect()
}

#[derive(Debug, Clone, rustler::NifMap)]
pub(crate) struct SbasRecordTerm {
    satellite_id: String,
    epoch: NavEpochTerm,
    af0_s: f64,
    af1_s_s: f64,
    message_frame_time_s: Option<f64>,
    position_m: Vec3Tuple,
    velocity_m_s: Vec3Tuple,
    acceleration_m_s2: Vec3Tuple,
    health: f64,
    ura_m: Option<f64>,
    iodn: Option<f64>,
}

pub(crate) fn sbas_record_term(record: &SbasRecord) -> SbasRecordTerm {
    let vec3 = |[x, y, z]: [f64; 3]| (x, y, z);
    SbasRecordTerm {
        satellite_id: record.satellite_id.to_string(),
        epoch: nav_epoch_term(&record.epoch),
        af0_s: record.af0_s,
        af1_s_s: record.af1_s_s,
        message_frame_time_s: record.message_frame_time_s,
        position_m: vec3(record.pos_m),
        velocity_m_s: vec3(record.vel_m_s),
        acceleration_m_s2: vec3(record.acc_m_s2),
        health: record.health,
        ura_m: record.ura_m,
        iodn: record.iodn,
    }
}

pub(crate) fn decode_sbas_record(term: &SbasRecordTerm) -> Result<SbasRecord, String> {
    let vec3 = |(x, y, z): Vec3Tuple| [x, y, z];
    Ok(SbasRecord {
        satellite_id: term
            .satellite_id
            .parse::<GnssSatelliteId>()
            .map_err(|_| format!("invalid GNSS satellite token {:?}", term.satellite_id))?,
        epoch: decode_nav_epoch(&term.epoch),
        af0_s: term.af0_s,
        af1_s_s: term.af1_s_s,
        message_frame_time_s: term.message_frame_time_s,
        pos_m: vec3(term.position_m),
        vel_m_s: vec3(term.velocity_m_s),
        acc_m_s2: vec3(term.acceleration_m_s2),
        health: term.health,
        ura_m: term.ura_m,
        iodn: term.iodn,
    })
}

#[rustler::nif(schedule = "DirtyCpu")]
fn broadcast_sbas_records(handle: ResourceArc<BroadcastResource>) -> Vec<SbasRecordTerm> {
    handle
        .store
        .sbas_records()
        .iter()
        .map(sbas_record_term)
        .collect()
}

#[rustler::nif(schedule = "DirtyCpu")]
fn rinex_nav_parse_sbas_records<'a>(env: Env<'a>, text: String) -> Term<'a> {
    match parse_sbas(&text) {
        Ok(records) => (
            atoms::ok(),
            records.iter().map(sbas_record_term).collect::<Vec<_>>(),
        )
            .encode(env),
        Err(err) => (atoms::error(), err.to_string()).encode(env),
    }
}

/// `{t0_j2000_s, known_message_frame_time_s}` of an SBAS record.
#[rustler::nif]
fn broadcast_sbas_record_times(term: SbasRecordTerm) -> NifResult<(f64, Option<f64>)> {
    let record = decode_sbas_record(&term).map_err(refused)?;
    Ok((record.t0_j2000_s(), record.known_message_frame_time_s()))
}

#[rustler::nif]
fn broadcast_sbas_record_position_clock(
    term: SbasRecordTerm,
    t_j2000_s: f64,
) -> NifResult<(f64, f64, f64, f64)> {
    let record = decode_sbas_record(&term).map_err(refused)?;
    let ([x, y, z], clock_s) = record.position_clock_at_j2000_s(t_j2000_s);
    Ok((
        finite_result(x)?,
        finite_result(y)?,
        finite_result(z)?,
        finite_result(clock_s)?,
    ))
}

fn message_from_label(label: &str) -> Result<NavMessage, String> {
    match label {
        "gps_lnav" => Ok(NavMessage::GpsLnav),
        "gps_cnav" => Ok(NavMessage::GpsCnav),
        "gps_cnav2" => Ok(NavMessage::GpsCnav2),
        "qzss_lnav" => Ok(NavMessage::QzssLnav),
        "qzss_cnav" => Ok(NavMessage::QzssCnav),
        "qzss_cnav2" => Ok(NavMessage::QzssCnav2),
        "galileo_inav" => Ok(NavMessage::GalileoInav),
        "galileo_fnav" => Ok(NavMessage::GalileoFnav),
        "galileo_unclassified" => Ok(NavMessage::GalileoUnclassified),
        "beidou_d1" => Ok(NavMessage::BeidouD1),
        "beidou_d2" => Ok(NavMessage::BeidouD2),
        "navic_lnav" => Ok(NavMessage::NavicLnav),
        _ => Err(format!("unknown navigation message {label:?}")),
    }
}

fn time_scale_from_label(label: &str) -> Result<TimeScale, String> {
    match label {
        "UTC" => Ok(TimeScale::Utc),
        "TAI" => Ok(TimeScale::Tai),
        "TT" => Ok(TimeScale::Tt),
        "TCG" => Ok(TimeScale::Tcg),
        "TDB" => Ok(TimeScale::Tdb),
        "TCB" => Ok(TimeScale::Tcb),
        "GPST" => Ok(TimeScale::Gpst),
        "GST" => Ok(TimeScale::Gst),
        "BDT" => Ok(TimeScale::Bdt),
        "GLONASST" => Ok(TimeScale::Glonasst),
        "QZSST" => Ok(TimeScale::Qzsst),
        _ => Err(format!("unknown navigation time scale {label:?}")),
    }
}

pub(crate) fn decode_week_tow(term: &WeekTowTerm) -> Result<GnssWeekTow, String> {
    Ok(GnssWeekTow {
        system: time_scale_from_label(&term.system)?,
        week: term.week,
        tow_s: term.tow_s,
    })
}

fn decode_group_delays(term: &GroupDelaysTerm) -> BroadcastGroupDelays {
    BroadcastGroupDelays {
        gps_tgd_s: term.gps_tgd_s,
        galileo_bgd_e5a_e1_s: term.galileo_bgd_e5a_e1_s,
        galileo_bgd_e5b_e1_s: term.galileo_bgd_e5b_e1_s,
        beidou_tgd1_s: term.beidou_tgd1_s,
        beidou_tgd2_s: term.beidou_tgd2_s,
        cnav_isc_l1ca_s: term.cnav_isc_l1ca_s,
        cnav_isc_l2c_s: term.cnav_isc_l2c_s,
        cnav_isc_l5i5_s: term.cnav_isc_l5i5_s,
        cnav_isc_l5q5_s: term.cnav_isc_l5q5_s,
        cnav_isc_l1cd_s: term.cnav_isc_l1cd_s,
        cnav_isc_l1cp_s: term.cnav_isc_l1cp_s,
    }
}

fn decode_elements(values: &[f64]) -> Result<KeplerianElements, String> {
    if values.len() != 16 {
        return Err(format!(
            "broadcast record elements must contain 16 values, got {}",
            values.len()
        ));
    }
    Ok(KeplerianElements {
        sqrt_a: values[0],
        e: values[1],
        m0: values[2],
        delta_n: values[3],
        omega0: values[4],
        i0: values[5],
        omega: values[6],
        omega_dot: values[7],
        idot: values[8],
        cuc: values[9],
        cus: values[10],
        crc: values[11],
        crs: values[12],
        cic: values[13],
        cis: values[14],
        toe_sow: values[15],
    })
}

fn decode_cnav(term: &CnavTerm) -> Result<CnavParameters, String> {
    Ok(CnavParameters {
        adot_m_s: term.adot_m_s,
        delta_n0_dot_rad_s2: term.delta_n0_dot_rad_s2,
        top: decode_week_tow(&term.top)?,
        ura_ed_index: i8::try_from(term.ura_ed_index)
            .map_err(|_| "cnav ura_ed_index is outside i8 range".to_string())?,
        ura_ned0_index: i8::try_from(term.ura_ned0_index)
            .map_err(|_| "cnav ura_ned0_index is outside i8 range".to_string())?,
        ura_ned1_index: u8::try_from(term.ura_ned1_index)
            .map_err(|_| "cnav ura_ned1_index is outside u8 range".to_string())?,
        ura_ned2_index: u8::try_from(term.ura_ned2_index)
            .map_err(|_| "cnav ura_ned2_index is outside u8 range".to_string())?,
        transmission_time_sow: term.transmission_time_sow,
        flags: term.flags,
    })
}

pub(crate) fn decode_record_detail(
    term: BroadcastRecordDetailTerm,
) -> Result<BroadcastRecord, String> {
    let satellite_id = term
        .satellite_id
        .parse::<GnssSatelliteId>()
        .map_err(|_| format!("invalid GNSS satellite token {:?}", term.satellite_id))?;
    let message = message_from_label(&term.message)?;
    let issue_of_data = match &term.issue_of_data {
        Some(issue) => Some(BroadcastIssue {
            issue: issue.issue,
            message: message_from_label(&issue.message)?,
        }),
        None => None,
    };

    Ok(BroadcastRecord {
        satellite_id,
        message,
        issue_of_data,
        week: term.week,
        toe: decode_week_tow(&term.toe)?,
        toc: decode_week_tow(&term.toc)?,
        elements: decode_elements(&term.elements)?,
        clock: ClockPolynomial {
            af0: term.clock.0,
            af1: term.clock.1,
            af2: term.clock.2,
            toc_sow: term.clock.3,
        },
        group_delays: decode_group_delays(&term.group_delays),
        cnav: term.cnav.as_ref().map(decode_cnav).transpose()?,
        sv_health: term.sv_health,
        sv_accuracy_m: term.sv_accuracy_m,
        fit_interval_s: term.fit_interval_s,
        stated: decode_stated(&term.stated),
    })
}

/// Parse raw supported RINEX NAV records without the broadcast-store policy.
#[rustler::nif(schedule = "DirtyCpu")]
fn rinex_nav_parse_records<'a>(env: Env<'a>, text: String) -> Term<'a> {
    match parse_nav(&text) {
        Ok(records) => (
            atoms::ok(),
            records.iter().map(record_detail_term).collect::<Vec<_>>(),
        )
            .encode(env),
        Err(err) => (atoms::error(), err.to_string()).encode(env),
    }
}

/// Parse RINEX NAV records while retaining core skipped-block diagnostics.
#[rustler::nif(schedule = "DirtyCpu")]
fn rinex_nav_parse_lenient<'a>(env: Env<'a>, text: String) -> Term<'a> {
    match parse_nav_lenient(&text) {
        Ok(parsed) => (
            atoms::ok(),
            RinexNavParseTerm {
                records: parsed.records.iter().map(record_detail_term).collect(),
                skipped: parsed.skipped.iter().map(skipped_block_term).collect(),
                departures: parsed.departures.iter().map(nav_diagnostic_term).collect(),
                other: parsed.other.iter().map(other_block_term).collect(),
            },
        )
            .encode(env),
        Err(err) => (atoms::error(), err.to_string()).encode(env),
    }
}

/// Encode a caller-supplied list of full broadcast records through core.
#[rustler::nif(schedule = "DirtyCpu")]
fn rinex_nav_encode<'a>(env: Env<'a>, terms: Vec<BroadcastRecordDetailTerm>) -> Term<'a> {
    let records = terms
        .into_iter()
        .map(decode_record_detail)
        .collect::<Result<Vec<_>, _>>();

    match records
        .and_then(|records| BroadcastEphemeris::new(records).map_err(|err| err.to_string()))
    {
        Ok(store) => encode_nav_result(env, encode_nav(store.records())),
        Err(err) => (atoms::error(), err).encode(env),
    }
}

/// Parse all raw GLONASS state-vector records without the healthy-record filter.
#[rustler::nif(schedule = "DirtyCpu")]
fn rinex_nav_parse_glonass_records<'a>(env: Env<'a>, text: String) -> Term<'a> {
    match parse_glonass(&text) {
        Ok(records) => (
            atoms::ok(),
            records.iter().map(glonass_record_term).collect::<Vec<_>>(),
        )
            .encode(env),
        Err(err) => (atoms::error(), err.to_string()).encode(env),
    }
}

/// Parse raw GLONASS state-vector records while retaining skipped slot identities.
#[rustler::nif(schedule = "DirtyCpu")]
fn rinex_nav_parse_glonass_lenient<'a>(env: Env<'a>, text: String) -> Term<'a> {
    match parse_glonass_lenient(&text) {
        Ok(parsed) => (
            atoms::ok(),
            GlonassParseTerm {
                records: parsed.records.iter().map(glonass_record_term).collect(),
                skipped: parsed
                    .skipped
                    .into_iter()
                    .map(|record| SkippedGlonassTerm {
                        token: record.token,
                        line: record.line as u64,
                    })
                    .collect(),
                invalid: parsed.invalid.iter().map(skipped_block_term).collect(),
                departures: parsed.departures.iter().map(nav_diagnostic_term).collect(),
            },
        )
            .encode(env),
        Err(err) => (atoms::error(), err.to_string()).encode(env),
    }
}

fn alpha_beta_tuple(coeffs: KlobucharAlphaBeta) -> KlobucharTuple {
    (coeffs.alpha.to_vec(), coeffs.beta.to_vec())
}

/// Parse RINEX 3.x/4.xx navigation text into a broadcast-ephemeris resource handle.
///
/// Dirty-CPU: parsing a full daily multi-GNSS file is unbounded relative to the
/// 1 ms NIF budget. On a malformed file returns the parser's error as a term.
fn selection_policy_label(policy: BroadcastSelectionPolicy) -> &'static str {
    match policy {
        BroadcastSelectionPolicy::RtklibNearestReference => "rtklib_nearest_reference",
        BroadcastSelectionPolicy::LatestUsable => "latest_usable",
        _ => "rtklib_nearest_reference",
    }
}

fn selection_policy_from_str(label: &str) -> NifResult<BroadcastSelectionPolicy> {
    match label {
        "rtklib_nearest_reference" => Ok(BroadcastSelectionPolicy::RtklibNearestReference),
        "latest_usable" => Ok(BroadcastSelectionPolicy::LatestUsable),
        _ => Err(Error::Term(Box::new("invalid broadcast selection policy"))),
    }
}

fn beidou_spp_signal_label(signal: BeidouSppSignal) -> &'static str {
    match signal {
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

fn beidou_spp_signal_from_str(label: &str) -> NifResult<BeidouSppSignal> {
    match label {
        "b1i" => Ok(BeidouSppSignal::B1i),
        "b2i" => Ok(BeidouSppSignal::B2i),
        "b3i" => Ok(BeidouSppSignal::B3i),
        "b1c" => Ok(BeidouSppSignal::B1c),
        "b1c_data" => Ok(BeidouSppSignal::B1cData),
        "b1c_pilot" => Ok(BeidouSppSignal::B1cPilot),
        "b2a_data" => Ok(BeidouSppSignal::B2aData),
        "b2a_pilot" => Ok(BeidouSppSignal::B2aPilot),
        "b2b_i" => Ok(BeidouSppSignal::B2bI),
        _ => Err(Error::Term(Box::new("invalid BeiDou SPP signal"))),
    }
}

fn is_modern_beidou_signal(signal: BeidouSppSignal) -> bool {
    matches!(
        signal,
        BeidouSppSignal::B1cData
            | BeidouSppSignal::B1cPilot
            | BeidouSppSignal::B2aData
            | BeidouSppSignal::B2aPilot
            | BeidouSppSignal::B2bI
    )
}

fn build_broadcast_resource(
    text: Option<&str>,
    preference: NavMessagePreference,
    policy: BroadcastSelectionPolicy,
    beidou_signals: (BeidouSppSignal, BeidouSppSignal),
) -> NifResult<ResourceArc<BroadcastResource>> {
    let (mut store, leap_seconds) = match text {
        Some(text) => {
            let store = BroadcastEphemeris::from_nav(text)
                .map_err(|e| Error::Term(Box::new(e.to_string())))?;
            let leap = parse_leap_seconds(text).map_err(crate::errors::invalid_input)?;
            (store, leap)
        }
        None => {
            let store = BroadcastEphemeris::new(Vec::new())
                .map_err(|e| Error::Term(Box::new(e.to_string())))?;
            (store, None)
        }
    };
    store.set_message_preference(preference);
    store.set_selection_policy(policy);
    store
        .set_beidou_spp_signals(beidou_signals.0, beidou_signals.1)
        .map_err(|e| Error::Term(Box::new((atoms::invalid_input(), e.to_string()))))?;
    Ok(ResourceArc::new(BroadcastResource {
        store,
        leap_seconds,
        beidou_spp_signals: beidou_signals,
    }))
}

/// A store with the records and settings of `from`, changed by `change`.
fn changed_store<E>(
    from: &BroadcastResource,
    change: impl FnOnce(&mut BroadcastResource) -> Result<(), E>,
) -> Result<ResourceArc<BroadcastResource>, E> {
    let mut copy = BroadcastResource {
        store: from.store.clone(),
        leap_seconds: from.leap_seconds,
        beidou_spp_signals: from.beidou_spp_signals,
    };
    change(&mut copy)?;
    Ok(ResourceArc::new(copy))
}

#[rustler::nif(schedule = "DirtyCpu")]
fn broadcast_parse(text: String) -> NifResult<ResourceArc<BroadcastResource>> {
    build_broadcast_resource(
        Some(&text),
        NavMessagePreference::PreferLegacy,
        BroadcastSelectionPolicy::default(),
        (BeidouSppSignal::B1i, BeidouSppSignal::B3i),
    )
}

/// Parse RINEX navigation text and choose the GPS/QZSS mixed-store preference.
#[rustler::nif(schedule = "DirtyCpu")]
fn broadcast_parse_with_preference(
    text: String,
    message_preference: String,
) -> NifResult<ResourceArc<BroadcastResource>> {
    let preference = nav_message_preference(&message_preference)?;
    build_broadcast_resource(
        Some(&text),
        preference,
        BroadcastSelectionPolicy::default(),
        (BeidouSppSignal::B1i, BeidouSppSignal::B3i),
    )
}

/// Parse RINEX navigation text with explicit preference, selection policy, and BeiDou SPP signals.
#[rustler::nif(schedule = "DirtyCpu")]
fn broadcast_parse_with_options(
    text: String,
    message_preference: String,
    selection_policy: String,
    beidou_first: String,
    beidou_second: String,
) -> NifResult<ResourceArc<BroadcastResource>> {
    let preference = nav_message_preference(&message_preference)?;
    let policy = selection_policy_from_str(&selection_policy)?;
    let first = beidou_spp_signal_from_str(&beidou_first)?;
    let second = beidou_spp_signal_from_str(&beidou_second)?;
    build_broadcast_resource(Some(&text), preference, policy, (first, second))
}

#[rustler::nif]
fn broadcast_new_empty(
    message_preference: String,
    selection_policy: String,
    beidou_first: String,
    beidou_second: String,
) -> NifResult<ResourceArc<BroadcastResource>> {
    let preference = nav_message_preference(&message_preference)?;
    let policy = selection_policy_from_str(&selection_policy)?;
    let first = beidou_spp_signal_from_str(&beidou_first)?;
    let second = beidou_spp_signal_from_str(&beidou_second)?;
    build_broadcast_resource(None, preference, policy, (first, second))
}

#[rustler::nif(schedule = "DirtyCpu")]
fn broadcast_with_message_preference(
    handle: ResourceArc<BroadcastResource>,
    preference: String,
) -> NifResult<ResourceArc<BroadcastResource>> {
    let preference = nav_message_preference(&preference)?;
    changed_store(&handle, |copy| {
        copy.store.set_message_preference(preference);
        Ok(())
    })
}

#[rustler::nif]
fn broadcast_selection_policy(handle: ResourceArc<BroadcastResource>) -> &'static str {
    selection_policy_label(handle.store.selection_policy())
}

#[rustler::nif(schedule = "DirtyCpu")]
fn broadcast_with_selection_policy(
    handle: ResourceArc<BroadcastResource>,
    policy: String,
) -> NifResult<ResourceArc<BroadcastResource>> {
    let policy = selection_policy_from_str(&policy)?;
    changed_store(&handle, |copy| {
        copy.store.set_selection_policy(policy);
        Ok(())
    })
}

#[rustler::nif]
fn broadcast_beidou_spp_signals(
    handle: ResourceArc<BroadcastResource>,
) -> (&'static str, &'static str) {
    (
        beidou_spp_signal_label(handle.beidou_spp_signals.0),
        beidou_spp_signal_label(handle.beidou_spp_signals.1),
    )
}

#[rustler::nif(schedule = "DirtyCpu")]
fn broadcast_with_beidou_spp_signals(
    handle: ResourceArc<BroadcastResource>,
    first: String,
    second: String,
) -> NifResult<ResourceArc<BroadcastResource>> {
    let first = beidou_spp_signal_from_str(&first)?;
    let second = beidou_spp_signal_from_str(&second)?;
    changed_store(&handle, |copy| {
        copy.store
            .set_beidou_spp_signals(first, second)
            .map_err(|e| Error::Term(Box::new((atoms::invalid_input(), e.to_string()))))?;
        copy.beidou_spp_signals = (first, second);
        Ok(())
    })
}

#[rustler::nif]
fn broadcast_beidou_spp_signal_frequency_hz(signal: String) -> NifResult<f64> {
    Ok(beidou_spp_signal_from_str(&signal)?.frequency_hz())
}

#[rustler::nif]
fn broadcast_group_delays_beidou_code_delay_m(
    delays: GroupDelaysTerm,
    signal: String,
) -> NifResult<f64> {
    let signal = beidou_spp_signal_from_str(&signal)?;
    let delays = decode_group_delays(&delays);
    if is_modern_beidou_signal(signal) {
        if let Err(CoreError::MissingBroadcastGroupDelay(msg)) =
            delays.try_beidou_code_delay_m(signal)
        {
            return Err(Error::Term(Box::new((
                atoms::missing_broadcast_group_delay(),
                msg,
            ))));
        }
    }
    let active_s = match signal {
        BeidouSppSignal::B1i => delays.beidou_tgd1_s,
        BeidouSppSignal::B2i => delays.beidou_tgd2_s,
        _ => None,
    };
    if let Some(v) = active_s {
        if !v.is_finite() {
            return Err(Error::Term(Box::new(atoms::non_finite_input())));
        }
    }
    let delay_m = delays.beidou_code_delay_m(signal);
    if !delay_m.is_finite() {
        return Err(Error::Term(Box::new(atoms::non_finite_result())));
    }
    Ok(delay_m)
}

#[rustler::nif]
fn broadcast_group_delays_try_beidou_code_delay_m<'a>(
    env: Env<'a>,
    delays: GroupDelaysTerm,
    signal: String,
) -> NifResult<Term<'a>> {
    let signal = beidou_spp_signal_from_str(&signal)?;
    let delays = decode_group_delays(&delays);
    let active_s = match signal {
        BeidouSppSignal::B1i => delays.beidou_tgd1_s,
        BeidouSppSignal::B2i => delays.beidou_tgd2_s,
        _ => None,
    };
    if let Some(v) = active_s {
        if !v.is_finite() {
            return Ok((atoms::error(), atoms::non_finite_input()).encode(env));
        }
        if !(v * sidereon_core::constants::C_M_S).is_finite() {
            return Ok((atoms::error(), atoms::non_finite_result()).encode(env));
        }
    }
    match delays.try_beidou_code_delay_m(signal) {
        Ok(value) => Ok((atoms::ok(), value).encode(env)),
        Err(CoreError::MissingBroadcastGroupDelay(msg)) => Ok((
            atoms::error(),
            (atoms::missing_broadcast_group_delay(), msg),
        )
            .encode(env)),
        Err(other) => Ok((atoms::error(), (atoms::invalid_input(), other.to_string())).encode(env)),
    }
}

#[rustler::nif]
fn broadcast_group_delays_beidou_if_delay_m(
    delays: GroupDelaysTerm,
    first: String,
    second: String,
) -> NifResult<Option<f64>> {
    let first = beidou_spp_signal_from_str(&first)?;
    let second = beidou_spp_signal_from_str(&second)?;
    let delays = decode_group_delays(&delays);
    for sig in [first, second] {
        if is_modern_beidou_signal(sig) {
            if let Err(CoreError::MissingBroadcastGroupDelay(msg)) =
                delays.try_beidou_code_delay_m(sig)
            {
                return Err(Error::Term(Box::new((
                    atoms::missing_broadcast_group_delay(),
                    msg,
                ))));
            }
        }
        let active_s = match sig {
            BeidouSppSignal::B1i => delays.beidou_tgd1_s,
            BeidouSppSignal::B2i => delays.beidou_tgd2_s,
            _ => None,
        };
        if let Some(v) = active_s {
            if !v.is_finite() {
                return Err(Error::Term(Box::new(atoms::non_finite_input())));
            }
        }
    }
    if first.frequency_hz() == second.frequency_hz() {
        return Ok(None);
    }
    match delays.beidou_ionosphere_free_delay_m(first, second) {
        Some(value) if value.is_finite() => Ok(Some(value)),
        _ => Err(Error::Term(Box::new(atoms::non_finite_result()))),
    }
}

#[rustler::nif]
fn broadcast_group_delays_beidou_if_code_m(
    delays: GroupDelaysTerm,
    first: String,
    second: String,
    p1_m: f64,
    p2_m: f64,
) -> NifResult<Option<f64>> {
    if !p1_m.is_finite() || !p2_m.is_finite() {
        return Err(Error::Term(Box::new(atoms::non_finite_input())));
    }
    let first = beidou_spp_signal_from_str(&first)?;
    let second = beidou_spp_signal_from_str(&second)?;
    let delays = decode_group_delays(&delays);
    for sig in [first, second] {
        if is_modern_beidou_signal(sig) {
            if let Err(CoreError::MissingBroadcastGroupDelay(msg)) =
                delays.try_beidou_code_delay_m(sig)
            {
                return Err(Error::Term(Box::new((
                    atoms::missing_broadcast_group_delay(),
                    msg,
                ))));
            }
        }
        let active_s = match sig {
            BeidouSppSignal::B1i => delays.beidou_tgd1_s,
            BeidouSppSignal::B2i => delays.beidou_tgd2_s,
            _ => None,
        };
        if let Some(v) = active_s {
            if !v.is_finite() {
                return Err(Error::Term(Box::new(atoms::non_finite_input())));
            }
        }
    }
    if first.frequency_hz() == second.frequency_hz() {
        return Ok(None);
    }
    match delays.beidou_ionosphere_free_code_m(first, second, p1_m, p2_m) {
        Some(value) if value.is_finite() => Ok(Some(value)),
        _ => Err(Error::Term(Box::new(atoms::non_finite_result()))),
    }
}

#[rustler::nif]
fn broadcast_beidou_if_code_at(
    handle: ResourceArc<BroadcastResource>,
    system_letter: String,
    Int(prn): Int<u8>,
    receive_epoch: ResourceArc<RtklibEpochResource>,
    first_m: f64,
    second_m: f64,
) -> NifResult<Option<f64>> {
    if !first_m.is_finite() || !second_m.is_finite() {
        return Err(Error::Term(Box::new(atoms::non_finite_input())));
    }
    let system = system_from_letter(&system_letter)?;
    let sat = GnssSatelliteId::new(system, prn).map_err(crate::errors::invalid_input)?;
    let (sig1, sig2) = handle.beidou_spp_signals;
    let value =
        handle
            .store
            .beidou_ionosphere_free_code_at(sat, receive_epoch.epoch, first_m, second_m);
    if let Some(v) = value {
        if !v.is_finite() {
            return Err(Error::Term(Box::new(atoms::non_finite_result())));
        }
    } else if sig1.frequency_hz() != sig2.frequency_hz()
        && handle
            .store
            .beidou_ionosphere_free_code_at(sat, receive_epoch.epoch, 0.0, 0.0)
            .is_some()
    {
        return Err(Error::Term(Box::new(atoms::non_finite_result())));
    }
    Ok(value)
}

/// Number of usable GPS, Galileo, and BeiDou records held by the parsed product.
#[rustler::nif]
fn broadcast_record_count(handle: ResourceArc<BroadcastResource>) -> u64 {
    handle.store.records().len() as u64
}

/// Serialize the held Keplerian broadcast records to RINEX navigation text:
/// `{:ok, text}`, or `{:error, {:not_representable, line, reason}}` for a record
/// set the writer refuses. Pure delegation to `rinex::nav::encode_nav` over the
/// records the store already holds; no serialization grammar lives here.
#[rustler::nif(schedule = "DirtyCpu")]
fn broadcast_encode_nav<'a>(env: Env<'a>, handle: ResourceArc<BroadcastResource>) -> Term<'a> {
    encode_nav_result(env, encode_nav(handle.store.records()))
}

/// Blocks `BroadcastEphemeris::from_nav` could not read, with line and reason.
#[rustler::nif(schedule = "DirtyCpu")]
fn broadcast_skipped(handle: ResourceArc<BroadcastResource>) -> Vec<SkippedNavBlockTerm> {
    handle
        .store
        .skipped()
        .iter()
        .map(skipped_block_term)
        .collect()
}

/// Departures from the format `BroadcastEphemeris::from_nav` read through.
#[rustler::nif(schedule = "DirtyCpu")]
fn broadcast_departures(handle: ResourceArc<BroadcastResource>) -> Vec<NavDiagnosticTerm> {
    handle
        .store
        .departures()
        .iter()
        .map(nav_diagnostic_term)
        .collect()
}

/// Number of healthy GLONASS state-vector records held by the parsed product.
#[rustler::nif]
fn broadcast_glonass_record_count(handle: ResourceArc<BroadcastResource>) -> u64 {
    handle.store.glonass_records().len() as u64
}

/// Usable GPS, Galileo, and BeiDou broadcast records in file order.
#[rustler::nif(schedule = "DirtyCpu")]
fn broadcast_records(handle: ResourceArc<BroadcastResource>) -> Vec<BroadcastRecordTuple> {
    handle
        .store
        .records()
        .iter()
        .map(|record| {
            let clock = record.clock;
            (
                record.satellite_id.to_string(),
                nav_message_label(record.message),
                record.week,
                elements_list(record),
                (clock.af0, clock.af1, clock.af2, clock.toc_sow),
                (
                    record.broadcast_clock_group_delay_s(),
                    record.sv_health,
                    record.sv_accuracy_m,
                    record.fit_interval_s,
                ),
            )
        })
        .collect()
}

/// Usable GPS, Galileo, BeiDou, and CNAV-family broadcast records with every
/// core field the binding exposes.
#[rustler::nif(schedule = "DirtyCpu")]
fn broadcast_records_detailed(
    handle: ResourceArc<BroadcastResource>,
) -> Vec<BroadcastRecordDetailTerm> {
    handle
        .store
        .records()
        .iter()
        .map(record_detail_term)
        .collect()
}

/// The GPS/QZSS legacy-vs-CNAV selection preference active on this handle.
#[rustler::nif]
fn broadcast_message_preference(handle: ResourceArc<BroadcastResource>) -> &'static str {
    nav_message_preference_label(handle.store.message_preference())
}

/// Healthy GLONASS state-vector broadcast records in file order.
#[rustler::nif(schedule = "DirtyCpu")]
fn broadcast_glonass_records(handle: ResourceArc<BroadcastResource>) -> Vec<GlonassRecordTuple> {
    handle
        .store
        .glonass_records()
        .iter()
        .map(glonass_record_term)
        .collect()
}

pub(crate) fn iono_corrections_term(iono: IonoCorrections) -> IonoCorrectionsTerm {
    IonoCorrectionsTerm {
        gps: iono.gps.map(alpha_beta_tuple),
        beidou: iono.beidou.map(alpha_beta_tuple),
        qzss: iono.qzss.map(alpha_beta_tuple),
        navic: iono.navic.map(alpha_beta_tuple),
        galileo: iono.galileo.map(|c| (c.ai0, c.ai1, c.ai2)),
        galileo_disturbance_flags: iono.galileo_disturbance_flags,
        beidou_bdgim: iono.beidou_bdgim.map(|alpha| alpha.to_vec()),
    }
}

pub(crate) fn decode_iono_corrections(
    term: &IonoCorrectionsTerm,
) -> Result<IonoCorrections, String> {
    fn array<const N: usize>(values: &[f64]) -> Result<[f64; N], String> {
        values
            .try_into()
            .map_err(|_| format!("an ionosphere coefficient set has {N} values"))
    }
    let klobuchar = |set: &Option<KlobucharTuple>| {
        set.as_ref()
            .map(|(alpha, beta)| {
                Ok::<_, String>(KlobucharAlphaBeta {
                    alpha: array(alpha)?,
                    beta: array(beta)?,
                })
            })
            .transpose()
    };
    Ok(IonoCorrections {
        gps: klobuchar(&term.gps)?,
        beidou: klobuchar(&term.beidou)?,
        galileo: term
            .galileo
            .map(|(ai0, ai1, ai2)| GalileoNequickCoeffs { ai0, ai1, ai2 }),
        galileo_disturbance_flags: term.galileo_disturbance_flags,
        qzss: klobuchar(&term.qzss)?,
        navic: klobuchar(&term.navic)?,
        beidou_bdgim: term.beidou_bdgim.as_deref().map(array).transpose()?,
    })
}

/// Broadcast ionosphere coefficients over the whole file: each set is the one of
/// its system and model transmitted latest, from the header or a RINEX 4 frame.
#[rustler::nif]
fn broadcast_iono_corrections(handle: ResourceArc<BroadcastResource>) -> IonoCorrectionsTerm {
    iono_corrections_term(handle.store.iono_corrections())
}

/// Broadcast ionosphere coefficients in effect at `t_j2000_s`: each set is the
/// one of its system and model transmitted latest at or before that instant.
#[rustler::nif]
fn broadcast_iono_corrections_at(
    handle: ResourceArc<BroadcastResource>,
    t_j2000_s: f64,
) -> IonoCorrectionsTerm {
    iono_corrections_term(handle.store.iono_corrections_at(t_j2000_s))
}

/// Nominal CNAV URA meters for a URA ED/NED0 index.
#[rustler::nif]
fn broadcast_cnav_ura_nominal(index: i64) -> Option<f64> {
    i8::try_from(index).ok().and_then(cnav_ura_nominal_m)
}

/// Time-dependent CNAV URA_NED bound in meters at the supplied week/TOW.
#[rustler::nif]
fn broadcast_cnav_ura_ned(cnav: CnavTerm, system: String, week: u32, tow_s: f64) -> Option<f64> {
    let scale = match system.as_str() {
        "GPST" => TimeScale::Gpst,
        "GST" => TimeScale::Gst,
        "BDT" => TimeScale::Bdt,
        "QZSST" => TimeScale::Qzsst,
        _ => return None,
    };
    let params = CnavParameters {
        adot_m_s: cnav.adot_m_s,
        delta_n0_dot_rad_s2: cnav.delta_n0_dot_rad_s2,
        top: GnssWeekTow {
            system: scale,
            week: cnav.top.week,
            tow_s: cnav.top.tow_s,
        },
        ura_ed_index: i8::try_from(cnav.ura_ed_index).ok()?,
        ura_ned0_index: i8::try_from(cnav.ura_ned0_index).ok()?,
        ura_ned1_index: u8::try_from(cnav.ura_ned1_index).ok()?,
        ura_ned2_index: u8::try_from(cnav.ura_ned2_index).ok()?,
        transmission_time_sow: cnav.transmission_time_sow,
        flags: cnav.flags,
    };
    cnav_ura_ned_m(
        &params,
        GnssWeekTow {
            system: scale,
            week,
            tow_s,
        },
    )
}

/// GPS minus UTC leap seconds from the NAV header, if present.
#[rustler::nif]
fn broadcast_leap_seconds(handle: ResourceArc<BroadcastResource>) -> Option<f64> {
    handle.leap_seconds
}

/// Evaluate `sat`'s broadcast orbit and clock at `t_j2000_s` against a loaded
/// handle.
///
/// `t_j2000_s` is the query instant as a continuous second-of-J2000 in the
/// GPST-aligned scale the crate's [`EphemerisSource`] contract expects (it maps
/// that onto each system's own time: BDT for BeiDou, UTC-referenced for GLONASS
/// internally). Returns `{x_m, y_m, z_m, clock_s}`: ECEF meters and the
/// satellite clock offset in seconds, or the atom `nil` when the product has no
/// usable ephemeris for that satellite at that instant (the crate returns
/// `None`). The miss is encoded as an atom rather than a tuple of NaNs, which the
/// BEAM cannot represent. Pure glue over
/// [`EphemerisSource::position_clock_at_j2000_s`]; no orbit math or file I/O
/// lives here.
#[rustler::nif]
fn broadcast_position<'a>(
    env: Env<'a>,
    handle: ResourceArc<BroadcastResource>,
    system_letter: String,
    Int(prn): Int<u8>,
    t_j2000_s: f64,
) -> NifResult<Term<'a>> {
    let system = system_from_letter(&system_letter)?;
    let sat = GnssSatelliteId::new(system, prn).map_err(crate::errors::invalid_input)?;

    match handle.store.position_clock_at_j2000_s(sat, t_j2000_s) {
        Some(([x_m, y_m, z_m], clock_s)) => Ok((x_m, y_m, z_m, clock_s).encode(env)),
        None => Ok(rustler::types::atom::nil().encode(env)),
    }
}

#[rustler::nif]
fn broadcast_query_time_scale(handle: ResourceArc<BroadcastResource>) -> Option<String> {
    handle
        .store
        .query_time_scale()
        .map(|scale| scale.abbrev().to_string())
}

#[rustler::nif]
fn broadcast_velocity_selected_at_epoch_query<'a>(
    env: Env<'a>,
    handle: ResourceArc<BroadcastResource>,
    system_letter: String,
    Int(prn): Int<u8>,
    epoch: ResourceArc<ExactEpochQueryResource>,
    selection_j2000_s: f64,
) -> NifResult<Term<'a>> {
    let system = system_from_letter(&system_letter)?;
    let sat = GnssSatelliteId::new(system, prn).map_err(crate::errors::invalid_input)?;
    match handle
        .store
        .velocity_selected_at_epoch_query(sat, &epoch.query, selection_j2000_s)
    {
        Ok([vx, vy, vz]) => Ok((atoms::ok(), (vx, vy, vz)).encode(env)),
        Err(error) => Ok((
            atoms::error(),
            crate::observables::detailed_observables_error_term(env, &error),
        )
            .encode(env)),
    }
}

#[rustler::nif]
fn broadcast_record_velocity_at_epoch_query<'a>(
    env: Env<'a>,
    handle: ResourceArc<BroadcastResource>,
    system_letter: String,
    Int(prn): Int<u8>,
    iode: Option<Int<u8>>,
    epoch: ResourceArc<ExactEpochQueryResource>,
    selection: ResourceArc<ExactEpochQueryResource>,
) -> NifResult<Term<'a>> {
    let iode = iode.map(|Int(value)| value);
    let system = system_from_letter(&system_letter)?;
    let sat = GnssSatelliteId::new(system, prn).map_err(crate::errors::invalid_input)?;
    match handle
        .store
        .record_velocity_at_epoch_query(sat, iode, &epoch.query, &selection.query)
    {
        Ok([vx, vy, vz]) => Ok((atoms::ok(), (vx, vy, vz)).encode(env)),
        Err(error) => Ok((
            atoms::error(),
            crate::observables::detailed_observables_error_term(env, &error),
        )
            .encode(env)),
    }
}

// ---------------------------------------------------------------------------
// Modern BeiDou-3 CNAV (CNV1/CNV2/CNV3) and NavIC L1 (L1NV) records
// ---------------------------------------------------------------------------

#[derive(Debug, Clone, rustler::NifMap)]
pub(crate) struct NavEpochTerm {
    year: i32,
    month: Int<u8>,
    day: Int<u8>,
    hour: Int<u8>,
    minute: Int<u8>,
    second: f64,
}

pub(crate) fn nav_epoch_term(epoch: &NavEpoch) -> NavEpochTerm {
    NavEpochTerm {
        year: epoch.year,
        month: Int(epoch.month),
        day: Int(epoch.day),
        hour: Int(epoch.hour),
        minute: Int(epoch.minute),
        second: epoch.second,
    }
}

pub(crate) fn decode_nav_epoch(term: &NavEpochTerm) -> NavEpoch {
    NavEpoch {
        year: term.year,
        month: term.month.0,
        day: term.day.0,
        hour: term.hour.0,
        minute: term.minute.0,
        second: term.second,
    }
}

/// The four accuracy indices of a CNAV record of BeiDou.
type SisaiTerm = (
    Option<Int<i8>>,
    Option<Int<i8>>,
    Option<Int<i8>>,
    Option<Int<i8>>,
);

#[derive(Debug, Clone, rustler::NifMap)]
struct BeidouCnavFieldsTerm {
    satellite_type: Option<String>,
    top_sow: Option<f64>,
    sisai: SisaiTerm,
    sismai: Option<Int<i8>>,
    integrity: Option<Int<u8>>,
    isc_b1cd_s: Option<f64>,
    isc_b2ad_s: Option<f64>,
    tgd_b1cp_s: Option<f64>,
    tgd_b2ap_s: Option<f64>,
    tgd_b2bi_s: Option<f64>,
    iode: Option<Int<u8>>,
    iodc: Option<Int<u16>>,
}

#[derive(Debug, Clone, rustler::NifMap)]
struct NavicL1FieldsTerm {
    iodec: Option<Int<u8>>,
    urai: Option<Int<i8>>,
    rsf: Option<Int<u8>>,
    tgd_l1p_l5_s: Option<f64>,
    tgd_s_l5_s: Option<f64>,
    isc_s_l1p_s: Option<f64>,
    isc_l1d_l1p_s: Option<f64>,
    isc_l1p_s_s: Option<f64>,
    isc_l1d_s_s: Option<f64>,
}

#[derive(Debug, Clone, rustler::NifMap)]
pub(crate) struct ModernBroadcastRecordTerm {
    satellite_id: String,
    message: String,
    clock_epoch: NavEpochTerm,
    toc: WeekTowTerm,
    toe: WeekTowTerm,
    elements: ElementsList,
    clock: ClockTuple,
    adot_m_s: Option<f64>,
    delta_n_dot_rad_s2: Option<f64>,
    health: Option<Int<u8>>,
    stated_transmission_time_sow: Option<f64>,
    parameters_kind: String,
    beidou: Option<BeidouCnavFieldsTerm>,
    navic: Option<NavicL1FieldsTerm>,
}

#[derive(Debug, Clone, rustler::NifMap)]
struct ModernEvalTerm {
    position_m: Vec3Tuple,
    velocity_m_s: Vec3Tuple,
    clock_poly_s: f64,
    clock_rel_s: f64,
    clock_total_s: f64,
}

fn modern_message_label(msg: ModernNavMessage) -> &'static str {
    match msg {
        ModernNavMessage::BeidouCnav1 => "beidou_cnav1",
        ModernNavMessage::BeidouCnav2 => "beidou_cnav2",
        ModernNavMessage::BeidouCnav3 => "beidou_cnav3",
        ModernNavMessage::NavicL1 => "navic_l1",
        _ => "beidou_cnav1",
    }
}

fn modern_message_from_label(label: &str) -> Result<ModernNavMessage, String> {
    match label {
        "beidou_cnav1" => Ok(ModernNavMessage::BeidouCnav1),
        "beidou_cnav2" => Ok(ModernNavMessage::BeidouCnav2),
        "beidou_cnav3" => Ok(ModernNavMessage::BeidouCnav3),
        "navic_l1" => Ok(ModernNavMessage::NavicL1),
        other => Err(format!("unknown modern navigation message {other:?}")),
    }
}

fn beidou_sat_type_label(sat_type: BeidouSatelliteType) -> &'static str {
    match sat_type {
        BeidouSatelliteType::Geo => "geo",
        BeidouSatelliteType::Igso => "igso",
        BeidouSatelliteType::Meo => "meo",
        _ => "meo",
    }
}

fn beidou_sat_type_from_label(label: &str) -> Result<BeidouSatelliteType, String> {
    match label {
        "geo" => Ok(BeidouSatelliteType::Geo),
        "igso" => Ok(BeidouSatelliteType::Igso),
        "meo" => Ok(BeidouSatelliteType::Meo),
        other => Err(format!("unknown BeiDou satellite type {other:?}")),
    }
}

pub(crate) fn encode_nav_parse_error<'a>(env: Env<'a>, err: NavParseError) -> Term<'a> {
    match err {
        NavParseError::UnsupportedHeader(s) => {
            (atoms::error(), (atoms::unsupported_header(), s)).encode(env)
        }
        NavParseError::MissingHeaderEnd => {
            (atoms::error(), atoms::missing_header_end()).encode(env)
        }
        NavParseError::TruncatedRecord(s) => {
            (atoms::error(), (atoms::truncated_record(), s)).encode(env)
        }
        NavParseError::BadField { satellite, field } => {
            (atoms::error(), (atoms::bad_field(), satellite, field)).encode(env)
        }
        NavParseError::BadHeaderField { field } => {
            (atoms::error(), (atoms::bad_header_field(), field)).encode(env)
        }
        NavParseError::UnexpectedLine { line } => {
            (atoms::error(), (atoms::unexpected_line(), line as u64)).encode(env)
        }
        NavParseError::ExtraRecordLines { satellite } => {
            (atoms::error(), (atoms::extra_record_lines(), satellite)).encode(env)
        }
    }
}

fn encode_core_modern_error<'a>(env: Env<'a>, err: CoreError) -> Term<'a> {
    match err {
        CoreError::MissingBroadcastGroupDelay(msg) => (
            atoms::error(),
            (atoms::missing_broadcast_group_delay(), msg),
        )
            .encode(env),
        CoreError::InvalidInput(msg) => (atoms::error(), (atoms::invalid_input(), msg)).encode(env),
        other => (atoms::error(), (atoms::invalid_input(), other.to_string())).encode(env),
    }
}

fn elements_to_list(elements: KeplerianElements) -> ElementsList {
    vec![
        elements.sqrt_a,
        elements.e,
        elements.m0,
        elements.delta_n,
        elements.omega0,
        elements.i0,
        elements.omega,
        elements.omega_dot,
        elements.idot,
        elements.cuc,
        elements.cus,
        elements.crc,
        elements.crs,
        elements.cic,
        elements.cis,
        elements.toe_sow,
    ]
}

pub(crate) fn modern_record_to_term(record: &ModernBroadcastRecord) -> ModernBroadcastRecordTerm {
    let (parameters_kind, beidou, navic) = match record.parameters {
        ModernNavParameters::Beidou(f) => (
            "beidou".to_string(),
            Some(BeidouCnavFieldsTerm {
                satellite_type: f
                    .satellite_type
                    .map(|t| beidou_sat_type_label(t).to_string()),
                top_sow: f.top_sow,
                sisai: (
                    f.sisai[0].map(Int),
                    f.sisai[1].map(Int),
                    f.sisai[2].map(Int),
                    f.sisai[3].map(Int),
                ),
                sismai: f.sismai.map(Int),
                integrity: f.integrity.map(Int),
                isc_b1cd_s: f.isc_b1cd_s,
                isc_b2ad_s: f.isc_b2ad_s,
                tgd_b1cp_s: f.tgd_b1cp_s,
                tgd_b2ap_s: f.tgd_b2ap_s,
                tgd_b2bi_s: f.tgd_b2bi_s,
                iode: f.iode.map(Int),
                iodc: f.iodc.map(Int),
            }),
            None,
        ),
        ModernNavParameters::Navic(f) => (
            "navic".to_string(),
            None,
            Some(NavicL1FieldsTerm {
                iodec: f.iodec.map(Int),
                urai: f.urai.map(Int),
                rsf: f.rsf.map(Int),
                tgd_l1p_l5_s: f.tgd_l1p_l5_s,
                tgd_s_l5_s: f.tgd_s_l5_s,
                isc_s_l1p_s: f.isc_s_l1p_s,
                isc_l1d_l1p_s: f.isc_l1d_l1p_s,
                isc_l1p_s_s: f.isc_l1p_s_s,
                isc_l1d_s_s: f.isc_l1d_s_s,
            }),
        ),
        _ => ("beidou".to_string(), None, None),
    };
    ModernBroadcastRecordTerm {
        satellite_id: record.satellite_id.to_string(),
        message: modern_message_label(record.message).to_string(),
        clock_epoch: nav_epoch_term(&record.clock_epoch),
        toc: week_tow_term(record.toc),
        toe: week_tow_term(record.toe),
        elements: elements_to_list(record.elements),
        clock: (
            record.clock.af0,
            record.clock.af1,
            record.clock.af2,
            record.clock.toc_sow,
        ),
        adot_m_s: record.adot_m_s,
        delta_n_dot_rad_s2: record.delta_n_dot_rad_s2,
        health: record.health.map(Int),
        stated_transmission_time_sow: record.stated_transmission_time_sow,
        parameters_kind,
        beidou,
        navic,
    }
}

fn decode_modern_params(term: &ModernBroadcastRecordTerm) -> Result<ModernNavParameters, String> {
    match term.parameters_kind.as_str() {
        "beidou" => {
            let f = term
                .beidou
                .as_ref()
                .ok_or_else(|| "missing beidou parameters".to_string())?;
            let mut out = BeidouCnavFields::new();
            out.satellite_type = f
                .satellite_type
                .as_deref()
                .map(beidou_sat_type_from_label)
                .transpose()?;
            out.top_sow = f.top_sow;
            out.sisai = [
                optional(f.sisai.0),
                optional(f.sisai.1),
                optional(f.sisai.2),
                optional(f.sisai.3),
            ];
            out.sismai = optional(f.sismai);
            out.integrity = optional(f.integrity);
            out.isc_b1cd_s = f.isc_b1cd_s;
            out.isc_b2ad_s = f.isc_b2ad_s;
            out.tgd_b1cp_s = f.tgd_b1cp_s;
            out.tgd_b2ap_s = f.tgd_b2ap_s;
            out.tgd_b2bi_s = f.tgd_b2bi_s;
            out.iode = optional(f.iode);
            out.iodc = optional(f.iodc);
            Ok(ModernNavParameters::Beidou(out))
        }
        "navic" => {
            let f = term
                .navic
                .as_ref()
                .ok_or_else(|| "missing navic parameters".to_string())?;
            let mut out = NavicL1Fields::new();
            out.iodec = optional(f.iodec);
            out.urai = optional(f.urai);
            out.rsf = optional(f.rsf);
            out.tgd_l1p_l5_s = f.tgd_l1p_l5_s;
            out.tgd_s_l5_s = f.tgd_s_l5_s;
            out.isc_s_l1p_s = f.isc_s_l1p_s;
            out.isc_l1d_l1p_s = f.isc_l1d_l1p_s;
            out.isc_l1p_s_s = f.isc_l1p_s_s;
            out.isc_l1d_s_s = f.isc_l1d_s_s;
            Ok(ModernNavParameters::Navic(out))
        }
        other => Err(format!("unknown modern parameters kind {other:?}")),
    }
}

fn decode_modern_record_strict(
    term: &ModernBroadcastRecordTerm,
) -> Result<ModernBroadcastRecord, CoreError> {
    let satellite_id = term.satellite_id.parse::<GnssSatelliteId>().map_err(|_| {
        CoreError::InvalidInput(format!("invalid satellite_id {:?}", term.satellite_id))
    })?;
    let message = modern_message_from_label(&term.message).map_err(CoreError::InvalidInput)?;
    let clock_epoch = decode_nav_epoch(&term.clock_epoch);
    let toc = decode_week_tow(&term.toc).map_err(CoreError::InvalidInput)?;
    let toe = decode_week_tow(&term.toe).map_err(CoreError::InvalidInput)?;
    let elements = decode_elements(&term.elements).map_err(CoreError::InvalidInput)?;
    let clock = ClockPolynomial {
        af0: term.clock.0,
        af1: term.clock.1,
        af2: term.clock.2,
        toc_sow: term.clock.3,
    };
    let parameters = decode_modern_params(term).map_err(CoreError::InvalidInput)?;
    let mut record = ModernBroadcastRecord::new(
        satellite_id,
        message,
        clock_epoch,
        toc,
        toe,
        elements,
        clock,
        parameters,
    )?;
    record.adot_m_s = term.adot_m_s;
    record.delta_n_dot_rad_s2 = term.delta_n_dot_rad_s2;
    record.health = optional(term.health);
    record.stated_transmission_time_sow = term.stated_transmission_time_sow;
    // Validate optional fields (adot_m_s, delta_n_dot_rad_s2, health, stated_transmission_time_sow)
    // through BroadcastStore::extend_modern_records, which calls record.validate().
    let mut check_store = BroadcastEphemeris::new(Vec::new())?;
    check_store.extend_modern_records([record.clone()])?;
    Ok(record)
}

/// Construct a `ModernBroadcastRecord` holding arbitrary field values from an Elixir struct
/// so methods such as `to_rinex()`, `is_usable()`, and `evaluate()` run the engine's exact
/// refusal checks on mutated records.
pub(crate) fn decode_modern_record_raw(
    term: &ModernBroadcastRecordTerm,
) -> Result<ModernBroadcastRecord, String> {
    if let Ok(strict) = decode_modern_record_strict(term) {
        return Ok(strict);
    }
    let satellite_id = term
        .satellite_id
        .parse::<GnssSatelliteId>()
        .map_err(|_| format!("invalid satellite_id {:?}", term.satellite_id))?;
    let message = modern_message_from_label(&term.message)?;
    let clock_epoch = decode_nav_epoch(&term.clock_epoch);
    let toc = decode_week_tow(&term.toc)?;
    let toe = decode_week_tow(&term.toe)?;
    let elements = decode_elements(&term.elements)?;
    let clock = ClockPolynomial {
        af0: term.clock.0,
        af1: term.clock.1,
        af2: term.clock.2,
        toc_sow: term.clock.3,
    };
    let parameters = decode_modern_params(term)?;

    let seed_sat = GnssSatelliteId::new(GnssSystem::BeiDou, 19).expect("C19");
    let seed_toc = GnssWeekTow::new(TimeScale::Bdt, 1044, 0.0).expect("seed toc");
    let seed_epoch = NavEpoch {
        year: 2026,
        month: 1,
        day: 4,
        hour: 0,
        minute: 0,
        second: 0.0,
    };
    let seed_elements = KeplerianElements {
        sqrt_a: BeidouSatelliteType::Meo.reference_axis_m().sqrt(),
        e: 0.001,
        i0: 0.96,
        omega0: 0.0,
        omega: 0.0,
        m0: 0.0,
        delta_n: 0.0,
        idot: 0.0,
        omega_dot: 0.0,
        cuc: 0.0,
        cus: 0.0,
        crc: 0.0,
        crs: 0.0,
        cic: 0.0,
        cis: 0.0,
        toe_sow: 0.0,
    };
    let seed_clock = ClockPolynomial {
        af0: 0.0,
        af1: 0.0,
        af2: 0.0,
        toc_sow: 0.0,
    };
    let mut record = ModernBroadcastRecord::new(
        seed_sat,
        ModernNavMessage::BeidouCnav1,
        seed_epoch,
        seed_toc,
        seed_toc,
        seed_elements,
        seed_clock,
        ModernNavParameters::Beidou(BeidouCnavFields::new()),
    )
    .expect("valid seed record");
    record.satellite_id = satellite_id;
    record.message = message;
    record.clock_epoch = clock_epoch;
    record.toc = toc;
    record.toe = toe;
    record.elements = elements;
    record.clock = clock;
    record.adot_m_s = term.adot_m_s;
    record.delta_n_dot_rad_s2 = term.delta_n_dot_rad_s2;
    record.health = optional(term.health);
    record.stated_transmission_time_sow = term.stated_transmission_time_sow;
    record.parameters = parameters;
    Ok(record)
}

#[rustler::nif]
fn broadcast_modern_nav_message_from_rinex(
    system_letter: String,
    token: String,
) -> NifResult<Option<&'static str>> {
    let system = system_from_letter(&system_letter)?;
    Ok(ModernNavMessage::from_rinex(system, &token).map(modern_message_label))
}

#[rustler::nif]
fn broadcast_modern_nav_message_rinex_token(message: String) -> NifResult<&'static str> {
    let msg = modern_message_from_label(&message).map_err(|e| Error::Term(Box::new(e)))?;
    Ok(msg.rinex_token())
}

#[rustler::nif]
fn broadcast_beidou_satellite_type_from_code(Int(code): Int<u8>) -> Option<&'static str> {
    BeidouSatelliteType::from_code(code).map(beidou_sat_type_label)
}

#[rustler::nif]
fn broadcast_beidou_satellite_type_reference_axis_m(sat_type: String) -> NifResult<f64> {
    let kind = beidou_sat_type_from_label(&sat_type).map_err(|e| Error::Term(Box::new(e)))?;
    Ok(kind.reference_axis_m())
}

#[rustler::nif]
fn broadcast_modern_record_new<'a>(env: Env<'a>, term: ModernBroadcastRecordTerm) -> Term<'a> {
    match decode_modern_record_strict(&term) {
        Ok(record) => (atoms::ok(), modern_record_to_term(&record)).encode(env),
        Err(err) => encode_core_modern_error(env, err),
    }
}

#[rustler::nif]
fn broadcast_modern_record_from_rinex<'a>(env: Env<'a>, frame: String) -> Term<'a> {
    match ModernBroadcastRecord::from_rinex(&frame) {
        Ok(record) => (atoms::ok(), modern_record_to_term(&record)).encode(env),
        Err(err) => encode_nav_parse_error(env, err),
    }
}

#[rustler::nif]
fn broadcast_modern_record_to_rinex<'a>(env: Env<'a>, term: ModernBroadcastRecordTerm) -> Term<'a> {
    match decode_modern_record_raw(&term) {
        Ok(record) => encode_nav_result(env, record.to_rinex()),
        Err(msg) => (atoms::error(), (atoms::invalid_input(), msg)).encode(env),
    }
}

#[rustler::nif]
fn broadcast_modern_record_beidou_code_delay_s<'a>(
    env: Env<'a>,
    term: ModernBroadcastRecordTerm,
    signal: String,
) -> NifResult<Term<'a>> {
    let signal = beidou_spp_signal_from_str(&signal)?;
    match decode_modern_record_raw(&term) {
        Ok(record) => match record.beidou_code_delay_s(signal) {
            Ok(v) => Ok((atoms::ok(), v).encode(env)),
            Err(err) => Ok(encode_core_modern_error(env, err)),
        },
        Err(msg) => Ok((atoms::error(), (atoms::invalid_input(), msg)).encode(env)),
    }
}

#[rustler::nif]
fn broadcast_modern_record_beidou_if_delay_s<'a>(
    env: Env<'a>,
    term: ModernBroadcastRecordTerm,
    first: String,
    second: String,
) -> NifResult<Term<'a>> {
    let first = beidou_spp_signal_from_str(&first)?;
    let second = beidou_spp_signal_from_str(&second)?;
    match decode_modern_record_raw(&term) {
        Ok(record) => match record.beidou_ionosphere_free_delay_s(first, second) {
            Ok(v) => Ok((atoms::ok(), v).encode(env)),
            Err(err) => Ok(encode_core_modern_error(env, err)),
        },
        Err(msg) => Ok((atoms::error(), (atoms::invalid_input(), msg)).encode(env)),
    }
}

#[rustler::nif]
fn broadcast_modern_record_navic_l1_code_delay_s<'a>(
    env: Env<'a>,
    term: ModernBroadcastRecordTerm,
    data: bool,
) -> Term<'a> {
    match decode_modern_record_raw(&term) {
        Ok(record) => match record.navic_l1_code_delay_s(data) {
            Ok(v) => (atoms::ok(), v).encode(env),
            Err(err) => encode_core_modern_error(env, err),
        },
        Err(msg) => (atoms::error(), (atoms::invalid_input(), msg)).encode(env),
    }
}

#[rustler::nif]
fn broadcast_modern_record_navic_l5_code_delay_s<'a>(
    env: Env<'a>,
    term: ModernBroadcastRecordTerm,
) -> Term<'a> {
    match decode_modern_record_raw(&term) {
        Ok(record) => match record.navic_l5_code_delay_s() {
            Ok(v) => (atoms::ok(), v).encode(env),
            Err(err) => encode_core_modern_error(env, err),
        },
        Err(msg) => (atoms::error(), (atoms::invalid_input(), msg)).encode(env),
    }
}

#[rustler::nif]
fn broadcast_modern_record_issue<'a>(env: Env<'a>, term: ModernBroadcastRecordTerm) -> Term<'a> {
    match decode_modern_record_raw(&term) {
        Ok(record) => (atoms::ok(), record.issue()).encode(env),
        Err(msg) => (atoms::error(), (atoms::invalid_input(), msg)).encode(env),
    }
}

#[rustler::nif]
fn broadcast_modern_record_validity_limit_s<'a>(
    env: Env<'a>,
    term: ModernBroadcastRecordTerm,
) -> Term<'a> {
    match decode_modern_record_raw(&term) {
        Ok(record) => match record.validity_limit_s() {
            Some(v) if !v.is_finite() => (atoms::error(), atoms::non_finite_result()).encode(env),
            other => (atoms::ok(), other).encode(env),
        },
        Err(msg) => (atoms::error(), (atoms::invalid_input(), msg)).encode(env),
    }
}

#[rustler::nif]
fn broadcast_modern_record_is_usable<'a>(
    env: Env<'a>,
    term: ModernBroadcastRecordTerm,
) -> Term<'a> {
    match decode_modern_record_raw(&term) {
        Ok(record) => (atoms::ok(), record.is_usable()).encode(env),
        Err(msg) => (atoms::error(), (atoms::invalid_input(), msg)).encode(env),
    }
}

#[rustler::nif]
fn broadcast_modern_record_delta_a_m<'a>(
    env: Env<'a>,
    term: ModernBroadcastRecordTerm,
) -> Term<'a> {
    match decode_modern_record_raw(&term) {
        Ok(record) => match record.delta_a_m() {
            Some(v) if !v.is_finite() => (atoms::error(), atoms::non_finite_result()).encode(env),
            other => (atoms::ok(), other).encode(env),
        },
        Err(msg) => (atoms::error(), (atoms::invalid_input(), msg)).encode(env),
    }
}

#[rustler::nif]
fn broadcast_modern_record_transmission_time_sow<'a>(
    env: Env<'a>,
    term: ModernBroadcastRecordTerm,
) -> Term<'a> {
    match decode_modern_record_raw(&term) {
        Ok(record) => match record.transmission_time_sow() {
            Some(v) if !v.is_finite() => (atoms::error(), atoms::non_finite_result()).encode(env),
            other => (atoms::ok(), other).encode(env),
        },
        Err(msg) => (atoms::error(), (atoms::invalid_input(), msg)).encode(env),
    }
}

#[rustler::nif]
fn broadcast_modern_record_evaluate<'a>(
    env: Env<'a>,
    term: ModernBroadcastRecordTerm,
    toe_offset_s: f64,
    toc_offset_s: f64,
) -> Term<'a> {
    if !toe_offset_s.is_finite() || !toc_offset_s.is_finite() {
        return (atoms::error(), atoms::non_finite_input()).encode(env);
    }
    match decode_modern_record_raw(&term) {
        Ok(record) => match record.evaluate(toe_offset_s, toc_offset_s) {
            Ok((state, velocity)) => {
                let Ok(pos) = state.orbit.position() else {
                    return (atoms::error(), atoms::non_finite_result()).encode(env);
                };
                let [x, y, z] = pos.as_array();
                let [vx, vy, vz] = velocity;
                if ![
                    x,
                    y,
                    z,
                    vx,
                    vy,
                    vz,
                    state.clock.dt_clock_poly_s,
                    state.clock.dt_rel_s,
                    state.clock.dt_clock_total_s,
                ]
                .into_iter()
                .all(f64::is_finite)
                {
                    return (atoms::error(), atoms::non_finite_result()).encode(env);
                }
                (
                    atoms::ok(),
                    ModernEvalTerm {
                        position_m: (x, y, z),
                        velocity_m_s: (vx, vy, vz),
                        clock_poly_s: state.clock.dt_clock_poly_s,
                        clock_rel_s: state.clock.dt_rel_s,
                        clock_total_s: state.clock.dt_clock_total_s,
                    },
                )
                    .encode(env)
            }
            Err(err) => encode_core_modern_error(env, err),
        },
        Err(msg) => (atoms::error(), (atoms::invalid_input(), msg)).encode(env),
    }
}

#[rustler::nif(schedule = "DirtyCpu")]
fn rinex_nav_parse_modern_records<'a>(env: Env<'a>, text: String) -> Term<'a> {
    match parse_nav_file(&text) {
        Ok(file) => match file.modern_ephemerides().collect::<Result<Vec<_>, _>>() {
            Ok(records) => (
                atoms::ok(),
                records
                    .iter()
                    .map(modern_record_to_term)
                    .collect::<Vec<_>>(),
            )
                .encode(env),
            Err(err) => encode_nav_parse_error(env, err),
        },
        Err(err) => encode_nav_parse_error(env, err),
    }
}

#[rustler::nif(schedule = "DirtyCpu")]
fn rinex_nav_encode_modern<'a>(
    env: Env<'a>,
    terms: Vec<ModernBroadcastRecordTerm>,
    Int(major): Int<u8>,
    Int(minor): Int<u8>,
) -> Term<'a> {
    let mut header = NavHeader::new(NavVersion::new(major, minor));
    header.program = Some(sidereon_core::rinex::observations::PgmRunByDate {
        program: "sidereon".to_string(),
        run_by: String::new(),
        date: String::new(),
    });
    let mut file = NavFile::new(header);
    for term in &terms {
        let record = match decode_modern_record_raw(term) {
            Ok(rec) => rec,
            Err(msg) => return (atoms::error(), (atoms::invalid_input(), msg)).encode(env),
        };
        let entry = match NavEntry::from_modern_ephemeris(&record) {
            Ok(entry) => entry,
            Err(err) => return encode_nav_result(env, Err(err)),
        };
        file.entries.push(entry);
    }
    encode_nav_result(env, encode_nav_file(&file))
}

#[rustler::nif(schedule = "DirtyCpu")]
fn broadcast_modern_records(
    handle: ResourceArc<BroadcastResource>,
) -> Vec<ModernBroadcastRecordTerm> {
    handle
        .store
        .modern_records()
        .iter()
        .map(modern_record_to_term)
        .collect()
}

#[rustler::nif(schedule = "DirtyCpu")]
fn broadcast_extend_modern_records<'a>(
    env: Env<'a>,
    handle: ResourceArc<BroadcastResource>,
    terms: Vec<ModernBroadcastRecordTerm>,
) -> Term<'a> {
    let mut incoming = Vec::with_capacity(terms.len());
    for term in &terms {
        match decode_modern_record_strict(term) {
            Ok(record) => incoming.push(record),
            Err(err) => return encode_core_modern_error(env, err),
        }
    }
    match changed_store(&handle, |copy| copy.store.extend_modern_records(incoming)) {
        Ok(store) => (atoms::ok(), store).encode(env),
        Err(err) => encode_core_modern_error(env, err),
    }
}

#[rustler::nif]
fn broadcast_select_modern_record_at(
    handle: ResourceArc<BroadcastResource>,
    system_letter: String,
    Int(prn): Int<u8>,
    t_j2000_s: f64,
) -> NifResult<Option<ModernBroadcastRecordTerm>> {
    if !t_j2000_s.is_finite() {
        return Err(Error::Term(Box::new(atoms::non_finite_input())));
    }
    let system = system_from_letter(&system_letter)?;
    let sat = GnssSatelliteId::new(system, prn).map_err(crate::errors::invalid_input)?;
    Ok(handle
        .store
        .select_modern_record_at(sat, t_j2000_s)
        .map(modern_record_to_term))
}

#[rustler::nif]
fn broadcast_select_modern_by_issue_at(
    handle: ResourceArc<BroadcastResource>,
    system_letter: String,
    Int(prn): Int<u8>,
    message: String,
    Int(issue): Int<u8>,
    t_j2000_s: f64,
) -> NifResult<Option<ModernBroadcastRecordTerm>> {
    if !t_j2000_s.is_finite() {
        return Err(Error::Term(Box::new(atoms::non_finite_input())));
    }
    let system = system_from_letter(&system_letter)?;
    let sat = GnssSatelliteId::new(system, prn).map_err(crate::errors::invalid_input)?;
    let msg = modern_message_from_label(&message).map_err(|e| Error::Term(Box::new(e)))?;
    Ok(handle
        .store
        .select_modern_by_issue_at(sat, msg, issue, t_j2000_s)
        .map(modern_record_to_term))
}

// ---------------------------------------------------------------------------
// Records of a store: selection and the caller's own choice
// ---------------------------------------------------------------------------

/// The records a predicate of the caller is asked about, in the order the store asks.
#[rustler::nif(schedule = "DirtyCpu")]
fn broadcast_retain_candidates(
    handle: ResourceArc<BroadcastResource>,
) -> Vec<BroadcastRecordDetailTerm> {
    let mut asked = Vec::new();
    handle.store.clone().retain(|record| {
        asked.push(record_detail_term(record));
        true
    });
    asked
}

/// A store with the records whose answer is true. `answers` has one for each record of
/// `broadcast_retain_candidates`, in its order.
#[rustler::nif(schedule = "DirtyCpu")]
fn broadcast_retain(
    handle: ResourceArc<BroadcastResource>,
    answers: Vec<bool>,
) -> NifResult<ResourceArc<BroadcastResource>> {
    let mut answers = answers.into_iter();
    let mut short = false;
    let store = changed_store(&handle, |copy| {
        copy.store.retain(|_| {
            answers.next().unwrap_or_else(|| {
                short = true;
                false
            })
        });
        Ok::<_, Error>(())
    })?;
    if short || answers.next().is_some() {
        return Err(refused("one answer for each record is required"));
    }
    Ok(store)
}

#[rustler::nif]
fn broadcast_is_beidou_geo(satellite: String) -> NifResult<bool> {
    Ok(is_beidou_geo(parse_satellite(&satellite)?))
}

fn parse_satellite(token: &str) -> NifResult<GnssSatelliteId> {
    token
        .parse::<GnssSatelliteId>()
        .map_err(|_| refused(format!("invalid satellite {token:?}")))
}

#[rustler::nif]
fn broadcast_select_record_at(
    handle: ResourceArc<BroadcastResource>,
    satellite: String,
    t_j2000_s: f64,
) -> NifResult<Option<BroadcastRecordDetailTerm>> {
    let satellite = parse_satellite(&satellite)?;
    Ok(handle
        .store
        .select_record_at(satellite, t_j2000_s)
        .map(record_detail_term))
}

#[rustler::nif]
fn broadcast_select_by_issue_at(
    handle: ResourceArc<BroadcastResource>,
    satellite: String,
    message: String,
    issue: u32,
    t_j2000_s: f64,
) -> NifResult<Option<BroadcastRecordDetailTerm>> {
    let satellite = parse_satellite(&satellite)?;
    let message = message_from_label(&message).map_err(refused)?;
    Ok(handle
        .store
        .select_by_issue_at(
            satellite,
            BroadcastIssue { issue, message },
            message,
            t_j2000_s,
        )
        .map(record_detail_term))
}

#[rustler::nif]
fn broadcast_state_by_iode_at(
    handle: ResourceArc<BroadcastResource>,
    satellite: String,
    Int(iode): Int<u8>,
    t_j2000_s: f64,
) -> NifResult<Option<(f64, f64, f64, f64)>> {
    let satellite = parse_satellite(&satellite)?;
    Ok(handle
        .store
        .state_by_iode_at(satellite, iode, t_j2000_s)
        .map(|([x, y, z], clock_s)| (x, y, z, clock_s)))
}

#[rustler::nif]
fn broadcast_transmit_epoch_clock(
    handle: ResourceArc<BroadcastResource>,
    satellite: String,
    t_j2000_s: f64,
    selection_j2000_s: f64,
) -> NifResult<Option<f64>> {
    let satellite = parse_satellite(&satellite)?;
    Ok(handle
        .store
        .transmit_epoch_clock_s(satellite, t_j2000_s, selection_j2000_s))
}

// ---------------------------------------------------------------------------
// Orbit and clock of parameters outside a store
// ---------------------------------------------------------------------------

#[derive(Debug, Clone, rustler::NifMap)]
struct OrbitStateTerm {
    a: f64,
    n0: f64,
    n: f64,
    tk: f64,
    mk: f64,
    eccentric_anomaly: f64,
    kepler_iterations: u64,
    sin_e: f64,
    cos_e: f64,
    nu: f64,
    phi: f64,
    s2: f64,
    c2: f64,
    du: f64,
    dr: f64,
    di: f64,
    u: f64,
    r: f64,
    i: f64,
    xp: f64,
    yp: f64,
    omega_k: f64,
    x_m: f64,
    y_m: f64,
    z_m: f64,
}

#[derive(Debug, Clone, rustler::NifMap)]
struct ClockOffsetTerm {
    polynomial_s: f64,
    relativistic_s: f64,
    group_delay_s: f64,
    total_s: f64,
}

fn orbit_state_term(state: &OrbitState) -> OrbitStateTerm {
    OrbitStateTerm {
        a: state.a,
        n0: state.n0,
        n: state.n,
        tk: state.tk,
        mk: state.mk,
        eccentric_anomaly: state.eccentric_anomaly,
        kepler_iterations: state.kepler_iterations as u64,
        sin_e: state.sin_e,
        cos_e: state.cos_e,
        nu: state.nu,
        phi: state.phi,
        s2: state.s2,
        c2: state.c2,
        du: state.du,
        dr: state.dr,
        di: state.di,
        u: state.u,
        r: state.r,
        i: state.i,
        xp: state.xp,
        yp: state.yp,
        omega_k: state.omega_k,
        x_m: state.x_m,
        y_m: state.y_m,
        z_m: state.z_m,
    }
}

fn clock_offset_term(clock: &ClockOffset) -> ClockOffsetTerm {
    ClockOffsetTerm {
        polynomial_s: clock.dt_clock_poly_s,
        relativistic_s: clock.dt_rel_s,
        group_delay_s: clock.tgd_s,
        total_s: clock.dt_clock_total_s,
    }
}

fn constants_from_label(label: &str) -> NifResult<ConstellationConstants> {
    match label {
        "gps" => Ok(ConstellationConstants::GPS),
        "galileo" => Ok(ConstellationConstants::GALILEO),
        "beidou" => Ok(ConstellationConstants::BEIDOU),
        _ => Err(refused(format!("unknown constants {label:?}"))),
    }
}

fn clock_from_tuple(clock: ClockTuple) -> ClockPolynomial {
    ClockPolynomial {
        af0: clock.0,
        af1: clock.1,
        af2: clock.2,
        toc_sow: clock.3,
    }
}

fn cnav_rates(rates: (f64, f64)) -> CnavRates {
    CnavRates {
        adot_m_s: rates.0,
        delta_n0_dot_rad_s2: rates.1,
    }
}

#[rustler::nif]
fn broadcast_evaluate_orbit(
    elements: ElementsList,
    constants: String,
    t_sow_s: f64,
    geostationary: bool,
    rates: Option<(f64, f64)>,
) -> NifResult<OrbitStateTerm> {
    let elements = decode_elements(&elements).map_err(refused)?;
    let constants = constants_from_label(&constants)?;
    match rates {
        Some(rates) => {
            satellite_position_ecef_cnav(&elements, &cnav_rates(rates), &constants, t_sow_s)
        }
        None => satellite_position_ecef(&elements, &constants, t_sow_s, geostationary),
    }
    .map(|state| orbit_state_term(&state))
    .map_err(refused)
}

#[rustler::nif]
fn broadcast_evaluate_clock(
    clock: ClockTuple,
    elements: ElementsList,
    constants: String,
    t_sow_s: f64,
    group_delay_s: f64,
    rates: Option<(f64, f64)>,
) -> NifResult<ClockOffsetTerm> {
    let clock = clock_from_tuple(clock);
    let elements = decode_elements(&elements).map_err(refused)?;
    let constants = constants_from_label(&constants)?;
    match rates {
        Some(rates) => satellite_state_cnav(
            &elements,
            &cnav_rates(rates),
            &clock,
            &constants,
            t_sow_s,
            group_delay_s,
        ),
        // The anomaly, and with it the clock, is the same for a geostationary orbit.
        None => satellite_state(&elements, &clock, &constants, t_sow_s, group_delay_s, false),
    }
    .map(|state| clock_offset_term(&state.clock))
    .map_err(refused)
}

#[rustler::nif]
fn broadcast_evaluate_record(
    record: BroadcastRecordDetailTerm,
    t_sow_s: f64,
) -> NifResult<(OrbitStateTerm, ClockOffsetTerm)> {
    let record = decode_record_detail(record).map_err(refused)?;
    let group_delay_s = record.broadcast_clock_group_delay_s();
    let state = match record.cnav {
        Some(cnav) => satellite_state_cnav(
            &record.elements,
            &cnav_rates((cnav.adot_m_s, cnav.delta_n0_dot_rad_s2)),
            &record.clock,
            &record.constants(),
            t_sow_s,
            group_delay_s,
        ),
        None => satellite_state(
            &record.elements,
            &record.clock,
            &record.constants(),
            t_sow_s,
            group_delay_s,
            is_beidou_geo(record.satellite_id),
        ),
    }
    .map_err(refused)?;
    Ok((
        orbit_state_term(&state.orbit),
        clock_offset_term(&state.clock),
    ))
}

#[rustler::nif]
fn broadcast_clock_bias(clock: ClockTuple, t_sv_sow_s: f64) -> NifResult<f64> {
    satellite_clock_bias_s(&clock_from_tuple(clock), t_sv_sow_s).map_err(refused)
}

/// `{eccentric_anomaly_rad, iterations}`.
#[rustler::nif]
fn broadcast_eccentric_anomaly(mean_anomaly_rad: f64, eccentricity: f64) -> NifResult<(f64, u64)> {
    eccentric_anomaly(mean_anomaly_rad, eccentricity)
        .map(|solved| (solved.value, solved.iterations as u64))
        .map_err(refused)
}

#[rustler::nif]
fn broadcast_relativistic_clock_correction(
    constants: String,
    eccentricity: f64,
    sqrt_a: f64,
    sin_e: f64,
) -> NifResult<f64> {
    let constants = constants_from_label(&constants)?;
    relativistic_clock_correction_s(constants.dtr_f, eccentricity, sqrt_a, sin_e).map_err(refused)
}

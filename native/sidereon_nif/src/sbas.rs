use crate::narrow::{ints, values, Int};
use rustler::{Binary, Encoder, Env, Error, NifResult, ResourceArc, Term};
use sidereon_core::astro::time::model::{GnssWeekTow, TimeScale};
use sidereon_core::ephemeris::EphemerisSource;
use sidereon_core::observables::ObservableEphemerisSource;
use sidereon_core::sbas::{
    give_variance_m2_for_givei, parse_ems_lines, parse_ems_log, parse_rtklib_lines,
    parse_rtklib_log, sat_to_sbas_prn, sbas_prn_to_sat, udre_variance_m2_for_udrei, SbasBlock,
    SbasCorrectedEphemeris, SbasCorrectionStore, SbasDeparture, SbasDoNotUse, SbasEncodeError,
    SbasFastCorrections, SbasFastDegradation, SbasGeoAlmanac, SbasGeoNav, SbasGeoState, SbasIgp,
    SbasIgpDelay, SbasIgpMask, SbasIgpUnavailableReason, SbasIntegrity, SbasIonoDelays,
    SbasIonoGrid, SbasIonoVarianceModel, SbasLineRefusal, SbasLog, SbasLogBlock, SbasLogOptions,
    SbasLongTermCorrections, SbasLongTermHalf, SbasLongTermRecord, SbasMessage,
    SbasMixedCorrections, SbasMixedFastCorrections, SbasNetworkTime, SbasPolicy, SbasPrnMask,
    SbasSkippedLineKind, SbasSolveMode, SbasUnsupported, SbasWireForm, SpareBits,
};
use sidereon_core::sbas_pl::{
    sbas_obliquity_factor, sbas_protection_levels, sigma_air_multipath_m, sigma_flt_m_for_udrei,
    sigma_tropo_m, AirborneModel, DegradationParams, ProtectionGeometry, SbasErrorModel,
    SbasKMultipliers, SbasPlError, SbasProtection, SbasSisError as SbasPlSisError,
};
use sidereon_core::staleness::StalenessPolicy;
use sidereon_core::{GnssSatelliteId, Wgs84Geodetic};

use crate::broadcast::BroadcastResource;
use crate::errors;
use crate::time::{ExactEpochQueryResource, ExactEpochResource};

pub struct SbasStoreResource {
    pub store: SbasCorrectionStore,
}

#[rustler::resource_impl]
impl rustler::Resource for SbasStoreResource {}

pub struct SbasIonoGridResource {
    pub grid: SbasIonoGrid,
}

#[rustler::resource_impl]
impl rustler::Resource for SbasIonoGridResource {}

type Vec3 = (f64, f64, f64);
type SbasPlKTerm = (f64, f64);
type SbasPlSisTerm = (String, f64, f64, f64, f64);
type SbasPlAirborneTerm = f64;
type SbasPlDegradationTerm = (f64, f64, f64, f64, f64, f64, bool);

#[derive(Debug, Clone, rustler::NifMap)]
struct SbasEncodeErrorFields {
    variant: String,
    message_type: Option<i64>,
    field: Option<String>,
    index: Option<u64>,
    value: Option<String>,
    width: Option<i64>,
    signed: Option<bool>,
    preamble: Option<i64>,
    bytes: Option<u64>,
    bits_past_payload: Option<bool>,
    part: Option<String>,
    expected: Option<Vec<i64>>,
    found: Option<Vec<i64>>,
    expected_count: Option<u64>,
    found_count: Option<u64>,
    half: Option<u64>,
    velocity_code: Option<bool>,
    record: Option<u64>,
    reason: Option<String>,
}

fn sbas_encode_error_fields(error: &SbasEncodeError) -> SbasEncodeErrorFields {
    let mut fields = SbasEncodeErrorFields {
        variant: String::new(),
        message_type: None,
        field: None,
        index: None,
        value: None,
        width: None,
        signed: None,
        preamble: None,
        bytes: None,
        bits_past_payload: None,
        part: None,
        expected: None,
        found: None,
        expected_count: None,
        found_count: None,
        half: None,
        velocity_code: None,
        record: None,
        reason: None,
    };
    match error {
        SbasEncodeError::FieldOutOfRange {
            message_type,
            field,
            index,
            value,
            width,
            signed,
        } => {
            fields.variant = "field_out_of_range".into();
            fields.message_type = Some(i64::from(*message_type));
            fields.field = Some((*field).into());
            fields.index = index.map(|index| index as u64);
            fields.value = Some(value.to_string());
            fields.width = Some(i64::from(*width));
            fields.signed = Some(*signed);
        }
        SbasEncodeError::UnrecognizedPreamble { preamble } => {
            fields.variant = "unrecognized_preamble".into();
            fields.preamble = Some(i64::from(*preamble));
        }
        SbasEncodeError::MessageType {
            message_type,
            reason,
        } => {
            fields.variant = "message_type".into();
            fields.message_type = Some(i64::from(*message_type));
            fields.reason = Some((*reason).into());
        }
        SbasEncodeError::RawPayload {
            message_type,
            bytes,
            bits_past_payload,
        } => {
            fields.variant = "raw_payload".into();
            fields.message_type = Some(i64::from(*message_type));
            fields.bytes = Some(*bytes as u64);
            fields.bits_past_payload = Some(*bits_past_payload);
        }
        SbasEncodeError::ReservedLayout {
            message_type,
            part,
            expected,
            found,
        } => {
            fields.variant = "reserved_layout".into();
            fields.message_type = Some(i64::from(*message_type));
            fields.part = Some((*part).into());
            fields.expected = Some(expected.iter().map(|value| i64::from(*value)).collect());
            fields.found = Some(found.iter().map(|value| i64::from(*value)).collect());
        }
        SbasEncodeError::LongTermRecordCount {
            message_type,
            half,
            velocity_code,
            expected,
            found,
        } => {
            fields.variant = "long_term_record_count".into();
            fields.message_type = Some(i64::from(*message_type));
            fields.half = Some(*half as u64);
            fields.velocity_code = Some(*velocity_code);
            fields.expected_count = Some(*expected as u64);
            fields.found_count = Some(*found as u64);
        }
        SbasEncodeError::LongTermFieldNotCarried {
            message_type,
            half,
            record,
            field,
        } => {
            fields.variant = "long_term_field_not_carried".into();
            fields.message_type = Some(i64::from(*message_type));
            fields.half = Some(*half as u64);
            fields.record = Some(*record as u64);
            fields.field = Some((*field).into());
        }
        SbasEncodeError::LongTermMissingTimeOfDay { message_type, half } => {
            fields.variant = "long_term_missing_time_of_day".into();
            fields.message_type = Some(i64::from(*message_type));
            fields.half = Some(*half as u64);
        }
        SbasEncodeError::PadBits { value } => {
            fields.variant = "pad_bits".into();
            fields.value = Some(i128::from(*value).to_string());
        }
        _ => fields.variant = "unrecognized_sbas_encode_error".into(),
    }
    fields
}

mod atoms {
    rustler::atoms! {
        ok,
        error,
        invalid_input,
        not_found,
        insufficient_geometry,
        numerical_failure,
        invalid_error_model,
        unrecognized_preamble,
        declared_message_type,
        other,
        ambiguous_week,
        checksum_mismatch,
        sbas_encode_error,
        rtklib_age_scaled,
        do229,
        invalid_field,
        missing_field,
        not_representable
    }
}

#[derive(Debug, Clone, rustler::NifMap)]
#[rustler(encode)]
struct SbasBlockTerm {
    satellite_id: String,
    epoch_scale: String,
    week: i64,
    tow_s: f64,
    form: String,
    bytes: Vec<u8>,
    declared_message_type: Option<i64>,
    pad_bits: i64,
    message: SbasMessageTerm,
}

#[derive(Debug, Clone, rustler::NifMap)]
struct SbasMessageTerm {
    kind: String,
    message_type: i64,
    preamble: i64,
    details: String,
    payload: SbasPayloadTerm,
}

#[derive(Debug, Clone, rustler::NifMap)]
struct SbasPayloadTerm {
    data: Option<Vec<Int<u8>>>,
    iodp: Option<i64>,
    iodf: Option<i64>,
    iodf_by_block: Option<Vec<i64>>,
    mask: Option<Vec<bool>>,
    prc: Option<Vec<i64>>,
    udrei: Option<Vec<i64>>,
    system_latency_s: Option<i64>,
    ai: Option<Vec<i64>>,
    time_of_day_s: Option<i64>,
    ura: Option<i64>,
    x_m: Option<i64>,
    y_m: Option<i64>,
    z_m: Option<i64>,
    x_rate_m_s: Option<i64>,
    y_rate_m_s: Option<i64>,
    z_rate_m_s: Option<i64>,
    x_accel_m_s2: Option<i64>,
    y_accel_m_s2: Option<i64>,
    z_accel_m_s2: Option<i64>,
    a_gf0_s: Option<i64>,
    a_gf1_s_s: Option<i64>,
    band_number: Option<i64>,
    block_id: Option<i64>,
    iodi: Option<i64>,
    mixed_fast: Option<SbasMixedFastTerm>,
    long_term: Option<SbasLongHalfTerm>,
    halves: Option<Vec<SbasLongHalfTerm>>,
    entries: Option<Vec<SbasIgpDelayTerm>>,
    reserved: Vec<(i64, i64)>,
}

#[derive(Debug, Clone, rustler::NifMap)]
struct SbasMixedFastTerm {
    iodf: i64,
    iodp: i64,
    block_id: i64,
    prc: Vec<i64>,
    udrei: Vec<i64>,
    reserved: Vec<(i64, i64)>,
}

#[derive(Debug, Clone, rustler::NifMap)]
struct SbasLongHalfTerm {
    velocity_code: bool,
    iodp: i64,
    records: Vec<SbasLongRecordTerm>,
    reserved: Vec<(i64, i64)>,
}

#[derive(Debug, Clone, rustler::NifMap)]
struct SbasLongRecordTerm {
    monitored_index: i64,
    iode: i64,
    delta_x: i64,
    delta_y: i64,
    delta_z: i64,
    delta_x_rate: i64,
    delta_y_rate: i64,
    delta_z_rate: i64,
    delta_a_f0: i64,
    delta_a_f1: i64,
    time_of_day_s: Option<i64>,
}

#[derive(Debug, Clone, rustler::NifMap)]
struct SbasIgpDelayTerm {
    vertical_delay: i64,
    givei: i64,
}

#[derive(Debug, Clone, rustler::NifMap)]
struct SbasFastTerm {
    prc_m: f64,
    rrc_m_s: f64,
    udrei: i64,
    t_of_j2000_s: f64,
    iodf: i64,
}

#[derive(Debug, Clone, rustler::NifMap)]
struct SbasLongTerm {
    iode: i64,
    delta_ecef_m: Vec3,
    delta_ecef_rate_m_s: Vec3,
    delta_af0_s: f64,
    delta_af1_s_s: f64,
    t0_j2000_s: f64,
}

#[derive(Debug, Clone, rustler::NifMap)]
struct SbasIgpTerm {
    latitude_deg: f64,
    longitude_deg: f64,
    vertical_delay_m: f64,
    give_variance_m2: Option<f64>,
    t0_j2000_s: f64,
}

#[derive(Debug, Clone, rustler::NifMap)]
#[rustler(encode)]
struct SbasIonoGridTerm {
    iodi: i64,
    variance_model: rustler::Atom,
    igps: Vec<SbasIgpTerm>,
    unavailable_igps: Vec<SbasUnavailableIgpTerm>,
}

#[derive(Debug, Clone, rustler::NifMap)]
#[rustler(encode)]
struct SbasUnavailableIgpTerm {
    latitude_deg: f64,
    longitude_deg: f64,
    vertical_delay: u16,
    givei: u8,
    reason: IgpUnavailableTerm,
}

#[derive(Debug, Clone, Copy, rustler::NifUnitEnum)]
enum IgpUnavailableTerm {
    DoNotUse,
    NotMonitored,
}

#[derive(Debug, Clone, rustler::NifMap)]
struct SbasGeoNavTerm {
    position_ecef_m: Vec3,
    velocity_ecef_m_s: Vec3,
    acceleration_ecef_m_s2: Vec3,
    clock_offset_s: f64,
    clock_drift_s_s: f64,
    t0_j2000_s: f64,
    ura_index: Int<u8>,
}

#[derive(Debug, Clone, rustler::NifMap)]
struct SbasPlProtectionTerm {
    hpl_m: f64,
    vpl_m: f64,
    d_major_m: f64,
    sigma_u_m: f64,
    d_east_m: f64,
    d_north_m: f64,
    d_en_m2: f64,
}

#[derive(Debug, Clone, rustler::NifMap)]
struct SbasPlSisTermOut {
    id: String,
    sigma_flt_m: f64,
    sigma_uire_m: f64,
    sigma_air_m: f64,
    sigma_tropo_m: f64,
}

fn parse_time_scale(value: &str) -> NifResult<TimeScale> {
    Ok(match value {
        "GPST" => TimeScale::Gpst,
        "GST" => TimeScale::Gst,
        "BDT" => TimeScale::Bdt,
        "UTC" => TimeScale::Utc,
        _ => return Err(Error::Term(Box::new("unknown time scale"))),
    })
}

fn week_tow(scale: String, week: u32, tow_s: f64) -> NifResult<GnssWeekTow> {
    GnssWeekTow::new(parse_time_scale(&scale)?, week, tow_s)
        .map_err(crate::tropo::time_model_error_detail)
}

fn wire_form(value: &str) -> NifResult<SbasWireForm> {
    Ok(match value {
        "framed_250" | "framed250" => SbasWireForm::Framed250,
        "body_226" | "body226" => SbasWireForm::Body226,
        _ => return Err(Error::Term(Box::new("unknown SBAS wire form"))),
    })
}

fn wire_form_label(form: SbasWireForm) -> String {
    match form {
        SbasWireForm::Framed250 => "framed_250",
        SbasWireForm::Body226 => "body_226",
    }
    .to_string()
}

fn solve_mode(value: &str) -> NifResult<SbasSolveMode> {
    Ok(match value {
        "mixed" | "mixed_augmentation" => SbasSolveMode::MixedAugmentation,
        "sbas_only" => SbasSolveMode::SbasOnly,
        _ => return Err(Error::Term(Box::new("unknown SBAS solve mode"))),
    })
}

fn sat_id(token: &str) -> NifResult<GnssSatelliteId> {
    if token.len() < 2 {
        return Err(Error::Term(Box::new("invalid satellite id")));
    }
    let (system, prn) = token.split_at(1);
    let system = crate::sp3::system_from_letter(system)?;
    let prn: u8 = prn
        .parse()
        .map_err(|_| Error::Term(Box::new("invalid satellite prn")))?;
    GnssSatelliteId::new(system, prn).map_err(errors::invalid_input)
}

pub(crate) fn sbas_geo(token: &str) -> NifResult<GnssSatelliteId> {
    if let Some(rest) = token.strip_prefix('S') {
        let prn: u16 = rest
            .parse()
            .map_err(|_| Error::Term(Box::new("invalid SBAS GEO id")))?;
        // The PRN of the broadcast, or the number of the satellite in RINEX and SP3.
        let prn = if prn < 100 { prn + 100 } else { prn };
        sbas_prn_to_sat(prn).ok_or_else(|| Error::Term(Box::new("invalid SBAS GEO prn")))
    } else {
        sat_id(token)
    }
}

fn sbas_pl_k((k_h, k_v): SbasPlKTerm) -> SbasKMultipliers {
    SbasKMultipliers { k_h, k_v }
}

fn sbas_pl_k_term(k: SbasKMultipliers) -> SbasPlKTerm {
    (k.k_h, k.k_v)
}

fn sbas_pl_airborne(sigma_noise_divergence_m: SbasPlAirborneTerm) -> AirborneModel {
    AirborneModel::new(sigma_noise_divergence_m)
}

fn sbas_pl_degradation(
    (
        delta_udre,
        eps_fc_m,
        eps_rrc_m,
        eps_ltc_m,
        eps_er_m,
        eps_iono_m,
        rss_udre,
    ): SbasPlDegradationTerm,
) -> DegradationParams {
    DegradationParams {
        delta_udre,
        eps_fc_m,
        eps_rrc_m,
        eps_ltc_m,
        eps_er_m,
        eps_iono_m,
        rss_udre,
    }
}

fn sbas_pl_degradation_term(value: DegradationParams) -> SbasPlDegradationTerm {
    (
        value.delta_udre,
        value.eps_fc_m,
        value.eps_rrc_m,
        value.eps_ltc_m,
        value.eps_er_m,
        value.eps_iono_m,
        value.rss_udre,
    )
}

fn sbas_pl_geometry(
    rows: Vec<crate::araim::RowTerm>,
    receiver: crate::araim::ReceiverTerm,
    clock_systems: Vec<String>,
) -> NifResult<ProtectionGeometry> {
    Ok(ProtectionGeometry {
        rows: rows
            .into_iter()
            .map(crate::araim::decode_row)
            .collect::<NifResult<_>>()?,
        receiver: crate::araim::decode_receiver(receiver)?,
        clock_systems: clock_systems
            .iter()
            .map(|system| crate::araim::system_from_term(system))
            .collect::<NifResult<_>>()?,
        // Rows supplied by the caller were formed without evaluating an
        // ephemeris source here, so no UT1 departure was accepted for them.
        ut1_degraded: None,
    })
}

fn sbas_pl_sis(
    (id, sigma_flt_m, sigma_uire_m, sigma_air_m, sigma_tropo_m): SbasPlSisTerm,
) -> NifResult<SbasPlSisError> {
    Ok(SbasPlSisError {
        id: sat_id(&id)?,
        sigma_flt_m,
        sigma_uire_m,
        sigma_air_m,
        sigma_tropo_m,
    })
}

fn sbas_pl_sis_term(value: SbasPlSisError) -> SbasPlSisTermOut {
    SbasPlSisTermOut {
        id: value.id.to_string(),
        sigma_flt_m: value.sigma_flt_m,
        sigma_uire_m: value.sigma_uire_m,
        sigma_air_m: value.sigma_air_m,
        sigma_tropo_m: value.sigma_tropo_m,
    }
}

fn sbas_pl_error_model(rows: Vec<SbasPlSisTerm>) -> NifResult<SbasErrorModel> {
    Ok(SbasErrorModel::new(
        rows.into_iter()
            .map(sbas_pl_sis)
            .collect::<NifResult<_>>()?,
    ))
}

fn sbas_pl_protection_term(value: SbasProtection) -> SbasPlProtectionTerm {
    SbasPlProtectionTerm {
        hpl_m: value.hpl_m,
        vpl_m: value.vpl_m,
        d_major_m: value.d_major_m,
        sigma_u_m: value.sigma_u_m,
        d_east_m: value.d_east_m,
        d_north_m: value.d_north_m,
        d_en_m2: value.d_en_m2,
    }
}

fn sbas_pl_error_term<'a>(env: Env<'a>, error: SbasPlError) -> Term<'a> {
    match error {
        SbasPlError::InsufficientGeometry => atoms::insufficient_geometry().encode(env),
        SbasPlError::NumericalFailure => atoms::numerical_failure().encode(env),
        SbasPlError::InvalidErrorModel => atoms::invalid_error_model().encode(env),
        SbasPlError::Ut1OutsideCoverage(reason) => errors::ut1_outside_coverage_term(env, reason),
    }
}

fn parse_policy(label: &str) -> NifResult<SbasPolicy> {
    match label {
        "strict" => Ok(SbasPolicy::Strict),
        "lenient" => Ok(SbasPolicy::Lenient),
        _ => Err(Error::Term(Box::new("unknown SBAS policy"))),
    }
}

/// `{:unrecognized_preamble, preamble}` or
/// `{:declared_message_type, declared, carried}`.
fn departure_term<'a>(env: Env<'a>, departure: &SbasDeparture) -> Term<'a> {
    match departure {
        SbasDeparture::UnrecognizedPreamble { preamble } => {
            (atoms::unrecognized_preamble(), i64::from(*preamble)).encode(env)
        }
        SbasDeparture::DeclaredMessageType { declared, carried } => (
            atoms::declared_message_type(),
            i64::from(*declared),
            i64::from(*carried),
        )
            .encode(env),
        other => (atoms::other(), other.to_string()).encode(env),
    }
}

fn refusal_term<'a>(env: Env<'a>, refusal: &SbasLineRefusal) -> Term<'a> {
    match refusal {
        SbasLineRefusal::AmbiguousWeek { week } => {
            (atoms::ambiguous_week(), i64::from(*week)).encode(env)
        }
        SbasLineRefusal::ChecksumMismatch { written, computed } => (
            atoms::checksum_mismatch(),
            written.map(i64::from),
            i64::from(*computed),
        )
            .encode(env),
        other => (atoms::other(), format!("{other:?}")).encode(env),
    }
}

fn skipped_line_kind(kind: SbasSkippedLineKind) -> &'static str {
    match kind {
        SbasSkippedLineKind::Blank => "blank",
        SbasSkippedLineKind::Comment => "comment",
        SbasSkippedLineKind::NonRecord => "non_record",
    }
}

/// `{blocks, skipped_lines, refused_lines, departures}`: skipped lines as
/// `{line, kind}`, refused lines as `{line, reason}`, departures as
/// `{line, departure}`.
fn log_term<'a>(env: Env<'a>, log: SbasLog, policy: SbasPolicy) -> NifResult<Term<'a>> {
    let blocks = log
        .blocks
        .into_iter()
        .map(|block| block_term(block, policy))
        .collect::<NifResult<Vec<_>>>()?;
    let skipped: Vec<(u64, &'static str)> = log
        .skipped_lines
        .iter()
        .map(|line| (line.line as u64, skipped_line_kind(line.kind)))
        .collect();
    let refused: Vec<Term<'a>> = log
        .refused_lines
        .iter()
        .map(|line| (line.line as u64, refusal_term(env, &line.reason)).encode(env))
        .collect();
    let departures: Vec<Term<'a>> = log
        .departures
        .iter()
        .map(|line| (line.line as u64, departure_term(env, &line.departure)).encode(env))
        .collect();
    Ok((blocks, skipped, refused, departures).encode(env))
}

fn block_from_terms(
    bytes: &[u8],
    form: &str,
    geo: &str,
    scale: String,
    week: u32,
    tow_s: f64,
) -> NifResult<(GnssSatelliteId, GnssWeekTow, SbasBlock)> {
    let block = SbasBlock::decode(bytes, wire_form(form)?)
        .map_err(|e| Error::Term(Box::new(e.to_string())))?;
    Ok((sbas_geo(geo)?, week_tow(scale, week, tow_s)?, block))
}

fn message_kind(message: &SbasMessage) -> &'static str {
    match message {
        SbasMessage::DoNotUse(_) => "do_not_use",
        SbasMessage::PrnMask(_) => "prn_mask",
        SbasMessage::FastCorrections(_) => "fast_corrections",
        SbasMessage::Integrity(_) => "integrity",
        SbasMessage::FastDegradation(_) => "fast_degradation",
        SbasMessage::GeoNav(_) => "geo_nav",
        SbasMessage::NetworkTime(_) => "network_time",
        SbasMessage::GeoAlmanac(_) => "geo_almanac",
        SbasMessage::IgpMask(_) => "igp_mask",
        SbasMessage::MixedCorrections(_) => "mixed_corrections",
        SbasMessage::LongTermCorrections(_) => "long_term_corrections",
        SbasMessage::IonoDelays(_) => "iono_delays",
        SbasMessage::Unsupported(_) => "unsupported",
    }
}

fn message_preamble(message: &SbasMessage) -> u8 {
    match message {
        SbasMessage::DoNotUse(m) => m.preamble,
        SbasMessage::PrnMask(m) => m.preamble,
        SbasMessage::FastCorrections(m) => m.preamble,
        SbasMessage::Integrity(m) => m.preamble,
        SbasMessage::FastDegradation(m) => m.preamble,
        SbasMessage::GeoNav(m) => m.preamble,
        SbasMessage::NetworkTime(m) => m.preamble,
        SbasMessage::GeoAlmanac(m) => m.preamble,
        SbasMessage::IgpMask(m) => m.preamble,
        SbasMessage::MixedCorrections(m) => m.preamble,
        SbasMessage::LongTermCorrections(m) => m.preamble,
        SbasMessage::IonoDelays(m) => m.preamble,
        SbasMessage::Unsupported(m) => m.preamble,
    }
}

fn spare_bits(bits: &SpareBits) -> Vec<(i64, i64)> {
    bits.0
        .iter()
        .map(|&(value, width)| (value as i64, i64::from(width)))
        .collect()
}

fn i16_vec<const N: usize>(values: &[i16; N]) -> Vec<i64> {
    values.iter().map(|&value| i64::from(value)).collect()
}

fn u8_vec<const N: usize>(values: &[u8; N]) -> Vec<i64> {
    values.iter().map(|&value| i64::from(value)).collect()
}

fn long_record_term(record: &sidereon_core::sbas::SbasLongTermRecord) -> SbasLongRecordTerm {
    SbasLongRecordTerm {
        monitored_index: i64::from(record.monitored_index),
        iode: i64::from(record.iode),
        delta_x: i64::from(record.delta_x),
        delta_y: i64::from(record.delta_y),
        delta_z: i64::from(record.delta_z),
        delta_x_rate: i64::from(record.delta_x_rate),
        delta_y_rate: i64::from(record.delta_y_rate),
        delta_z_rate: i64::from(record.delta_z_rate),
        delta_a_f0: i64::from(record.delta_a_f0),
        delta_a_f1: i64::from(record.delta_a_f1),
        time_of_day_s: record.time_of_day_s.map(i64::from),
    }
}

fn long_half_term(half: &SbasLongTermHalf) -> SbasLongHalfTerm {
    SbasLongHalfTerm {
        velocity_code: half.velocity_code,
        iodp: i64::from(half.iodp),
        records: half.records.iter().map(long_record_term).collect(),
        reserved: spare_bits(&half.reserved),
    }
}

fn mixed_fast_term(fast: &SbasMixedFastCorrections) -> SbasMixedFastTerm {
    SbasMixedFastTerm {
        iodf: i64::from(fast.iodf),
        iodp: i64::from(fast.iodp),
        block_id: i64::from(fast.block_id),
        prc: i16_vec(&fast.prc),
        udrei: u8_vec(&fast.udrei),
        reserved: spare_bits(&fast.reserved),
    }
}

fn igp_delay_terms(delays: &SbasIonoDelays) -> Vec<SbasIgpDelayTerm> {
    delays
        .entries
        .iter()
        .map(|entry| SbasIgpDelayTerm {
            vertical_delay: i64::from(entry.vertical_delay),
            givei: i64::from(entry.givei),
        })
        .collect()
}

fn empty_payload() -> SbasPayloadTerm {
    SbasPayloadTerm {
        data: None,
        iodp: None,
        iodf: None,
        iodf_by_block: None,
        mask: None,
        prc: None,
        udrei: None,
        system_latency_s: None,
        ai: None,
        time_of_day_s: None,
        ura: None,
        x_m: None,
        y_m: None,
        z_m: None,
        x_rate_m_s: None,
        y_rate_m_s: None,
        z_rate_m_s: None,
        x_accel_m_s2: None,
        y_accel_m_s2: None,
        z_accel_m_s2: None,
        a_gf0_s: None,
        a_gf1_s_s: None,
        band_number: None,
        block_id: None,
        iodi: None,
        mixed_fast: None,
        long_term: None,
        halves: None,
        entries: None,
        reserved: Vec::new(),
    }
}

fn message_payload(message: &SbasMessage) -> SbasPayloadTerm {
    let mut payload = empty_payload();
    match message {
        SbasMessage::DoNotUse(m) => {
            payload.data = Some(ints(m.data.clone()));
        }
        SbasMessage::PrnMask(m) => {
            payload.iodp = Some(i64::from(m.iodp));
            payload.mask = Some(m.mask.to_vec());
            payload.reserved = spare_bits(&m.reserved);
        }
        SbasMessage::FastCorrections(m) => {
            payload.iodf = Some(i64::from(m.iodf));
            payload.iodp = Some(i64::from(m.iodp));
            payload.prc = Some(i16_vec(&m.prc));
            payload.udrei = Some(u8_vec(&m.udrei));
            payload.reserved = spare_bits(&m.reserved);
        }
        SbasMessage::Integrity(m) => {
            payload.iodf_by_block = Some(u8_vec(&m.iodf));
            payload.udrei = Some(u8_vec(&m.udrei));
            payload.reserved = spare_bits(&m.reserved);
        }
        SbasMessage::FastDegradation(m) => {
            payload.system_latency_s = Some(i64::from(m.system_latency_s));
            payload.iodp = Some(i64::from(m.iodp));
            payload.ai = Some(u8_vec(&m.ai));
            payload.reserved = spare_bits(&m.reserved);
        }
        SbasMessage::GeoNav(m) => {
            payload.time_of_day_s = Some(i64::from(m.time_of_day_s));
            payload.ura = Some(i64::from(m.ura));
            payload.x_m = Some(i64::from(m.x_m));
            payload.y_m = Some(i64::from(m.y_m));
            payload.z_m = Some(i64::from(m.z_m));
            payload.x_rate_m_s = Some(i64::from(m.x_rate_m_s));
            payload.y_rate_m_s = Some(i64::from(m.y_rate_m_s));
            payload.z_rate_m_s = Some(i64::from(m.z_rate_m_s));
            payload.x_accel_m_s2 = Some(i64::from(m.x_accel_m_s2));
            payload.y_accel_m_s2 = Some(i64::from(m.y_accel_m_s2));
            payload.z_accel_m_s2 = Some(i64::from(m.z_accel_m_s2));
            payload.a_gf0_s = Some(i64::from(m.a_gf0_s));
            payload.a_gf1_s_s = Some(i64::from(m.a_gf1_s_s));
            payload.reserved = spare_bits(&m.reserved);
        }
        SbasMessage::NetworkTime(m) => {
            payload.data = Some(ints(m.data.clone()));
        }
        SbasMessage::GeoAlmanac(m) => {
            payload.data = Some(ints(m.data.clone()));
        }
        SbasMessage::IgpMask(m) => {
            payload.band_number = Some(i64::from(m.band_number));
            payload.iodi = Some(i64::from(m.iodi));
            payload.mask = Some(m.mask.to_vec());
            payload.reserved = spare_bits(&m.reserved);
        }
        SbasMessage::MixedCorrections(m) => {
            payload.mixed_fast = Some(mixed_fast_term(&m.fast));
            payload.long_term = Some(long_half_term(&m.long_term));
        }
        SbasMessage::LongTermCorrections(m) => {
            payload.halves = Some(m.halves.iter().map(long_half_term).collect());
        }
        SbasMessage::IonoDelays(m) => {
            payload.band_number = Some(i64::from(m.band_number));
            payload.block_id = Some(i64::from(m.block_id));
            payload.iodi = Some(i64::from(m.iodi));
            payload.entries = Some(igp_delay_terms(m));
            payload.reserved = spare_bits(&m.reserved);
        }
        SbasMessage::Unsupported(m) => {
            payload.data = Some(ints(m.data.clone()));
        }
    }
    payload
}

fn field_error(reason: rustler::Atom, field: &'static str) -> Error {
    Error::Term(Box::new((reason, field)))
}

/// A stated value in the type that the core has for the field.
fn narrow<T: TryFrom<i64>>(value: i64, field: &'static str) -> NifResult<T> {
    T::try_from(value).map_err(|_| field_error(atoms::invalid_field(), field))
}

fn narrow_all<T: TryFrom<i64>, const N: usize>(
    values: Vec<i64>,
    field: &'static str,
) -> NifResult<[T; N]> {
    let values = values
        .into_iter()
        .map(|value| narrow(value, field))
        .collect::<NifResult<Vec<T>>>()?;
    all(values, field)
}

/// The values of a field that has exactly `N`.
fn all<T, const N: usize>(values: Vec<T>, field: &'static str) -> NifResult<[T; N]> {
    values
        .try_into()
        .map_err(|_| field_error(atoms::invalid_field(), field))
}

fn spare_bits_from(reserved: Vec<(i64, i64)>) -> NifResult<SpareBits> {
    reserved
        .into_iter()
        .map(|(value, width)| Ok((narrow(value, "reserved")?, narrow(width, "reserved")?)))
        .collect::<NifResult<_>>()
        .map(SpareBits)
}

fn long_half_from(half: SbasLongHalfTerm) -> NifResult<SbasLongTermHalf> {
    let records = half
        .records
        .into_iter()
        .map(|record| {
            Ok(SbasLongTermRecord {
                monitored_index: narrow(record.monitored_index, "monitored_index")?,
                iode: narrow(record.iode, "iode")?,
                delta_x: narrow(record.delta_x, "delta_x")?,
                delta_y: narrow(record.delta_y, "delta_y")?,
                delta_z: narrow(record.delta_z, "delta_z")?,
                delta_x_rate: narrow(record.delta_x_rate, "delta_x_rate")?,
                delta_y_rate: narrow(record.delta_y_rate, "delta_y_rate")?,
                delta_z_rate: narrow(record.delta_z_rate, "delta_z_rate")?,
                delta_a_f0: narrow(record.delta_a_f0, "delta_a_f0")?,
                delta_a_f1: narrow(record.delta_a_f1, "delta_a_f1")?,
                time_of_day_s: record
                    .time_of_day_s
                    .map(|value| narrow(value, "time_of_day_s"))
                    .transpose()?,
            })
        })
        .collect::<NifResult<_>>()?;
    Ok(SbasLongTermHalf {
        velocity_code: half.velocity_code,
        iodp: narrow(half.iodp, "iodp")?,
        records,
        reserved: spare_bits_from(half.reserved)?,
    })
}

fn mixed_fast_from(fast: SbasMixedFastTerm) -> NifResult<SbasMixedFastCorrections> {
    Ok(SbasMixedFastCorrections {
        iodf: narrow(fast.iodf, "iodf")?,
        iodp: narrow(fast.iodp, "iodp")?,
        block_id: narrow(fast.block_id, "block_id")?,
        prc: narrow_all(fast.prc, "prc")?,
        udrei: narrow_all(fast.udrei, "udrei")?,
        reserved: spare_bits_from(fast.reserved)?,
    })
}

/// The message with the fields of its payload, the inverse of [`message_payload`]. Every
/// field is taken out of the payload once, and what is left was stated for nothing.
fn message_from_payload(
    kind: &str,
    message_type: i64,
    preamble: u8,
    mut payload: SbasPayloadTerm,
) -> NifResult<SbasMessage> {
    macro_rules! take {
        ($field:ident) => {
            payload
                .$field
                .take()
                .ok_or_else(|| field_error(atoms::missing_field(), stringify!($field)))?
        };
    }
    macro_rules! number {
        ($field:ident) => {
            narrow(take!($field), stringify!($field))?
        };
    }
    macro_rules! numbers {
        ($field:ident) => {
            narrow_all(take!($field), stringify!($field))?
        };
    }
    macro_rules! reserved {
        () => {
            spare_bits_from(std::mem::take(&mut payload.reserved))?
        };
    }
    let message = match kind {
        "do_not_use" => SbasMessage::DoNotUse(SbasDoNotUse {
            preamble,
            data: values(take!(data)),
        }),
        "prn_mask" => SbasMessage::PrnMask(SbasPrnMask {
            preamble,
            iodp: number!(iodp),
            mask: all(take!(mask), "mask")?,
            reserved: reserved!(),
        }),
        "fast_corrections" => SbasMessage::FastCorrections(SbasFastCorrections {
            preamble,
            message_type: narrow(message_type, "message_type")?,
            iodf: number!(iodf),
            iodp: number!(iodp),
            prc: numbers!(prc),
            udrei: numbers!(udrei),
            reserved: reserved!(),
        }),
        "integrity" => SbasMessage::Integrity(SbasIntegrity {
            preamble,
            iodf: numbers!(iodf_by_block),
            udrei: numbers!(udrei),
            reserved: reserved!(),
        }),
        "fast_degradation" => SbasMessage::FastDegradation(SbasFastDegradation {
            preamble,
            system_latency_s: number!(system_latency_s),
            iodp: number!(iodp),
            ai: numbers!(ai),
            reserved: reserved!(),
        }),
        "geo_nav" => SbasMessage::GeoNav(SbasGeoNav {
            preamble,
            time_of_day_s: number!(time_of_day_s),
            ura: number!(ura),
            x_m: number!(x_m),
            y_m: number!(y_m),
            z_m: number!(z_m),
            x_rate_m_s: number!(x_rate_m_s),
            y_rate_m_s: number!(y_rate_m_s),
            z_rate_m_s: number!(z_rate_m_s),
            x_accel_m_s2: number!(x_accel_m_s2),
            y_accel_m_s2: number!(y_accel_m_s2),
            z_accel_m_s2: number!(z_accel_m_s2),
            a_gf0_s: number!(a_gf0_s),
            a_gf1_s_s: number!(a_gf1_s_s),
            reserved: reserved!(),
        }),
        "network_time" => SbasMessage::NetworkTime(SbasNetworkTime {
            preamble,
            data: values(take!(data)),
        }),
        "geo_almanac" => SbasMessage::GeoAlmanac(SbasGeoAlmanac {
            preamble,
            data: values(take!(data)),
        }),
        "igp_mask" => SbasMessage::IgpMask(SbasIgpMask {
            preamble,
            band_number: number!(band_number),
            iodi: number!(iodi),
            mask: all(take!(mask), "mask")?,
            reserved: reserved!(),
        }),
        "mixed_corrections" => SbasMessage::MixedCorrections(SbasMixedCorrections {
            preamble,
            fast: mixed_fast_from(take!(mixed_fast))?,
            long_term: long_half_from(take!(long_term))?,
        }),
        "long_term_corrections" => {
            let halves = take!(halves)
                .into_iter()
                .map(long_half_from)
                .collect::<NifResult<Vec<_>>>()?;
            SbasMessage::LongTermCorrections(SbasLongTermCorrections {
                preamble,
                halves: all(halves, "halves")?,
            })
        }
        "iono_delays" => {
            let entries = take!(entries)
                .into_iter()
                .map(|entry| {
                    Ok(SbasIgpDelay {
                        vertical_delay: narrow(entry.vertical_delay, "vertical_delay")?,
                        givei: narrow(entry.givei, "givei")?,
                    })
                })
                .collect::<NifResult<Vec<_>>>()?;
            SbasMessage::IonoDelays(SbasIonoDelays {
                preamble,
                band_number: number!(band_number),
                block_id: number!(block_id),
                iodi: number!(iodi),
                entries: all(entries, "entries")?,
                reserved: reserved!(),
            })
        }
        "unsupported" => SbasMessage::Unsupported(SbasUnsupported {
            preamble,
            message_type: narrow(message_type, "message_type")?,
            data: values(take!(data)),
        }),
        _ => return Err(field_error(atoms::invalid_field(), "kind")),
    };
    if i64::from(message.message_type()) != message_type {
        return Err(field_error(atoms::invalid_field(), "message_type"));
    }
    match payload.stated() {
        Some(field) => Err(field_error(atoms::invalid_field(), field)),
        None => Ok(message),
    }
}

impl SbasPayloadTerm {
    /// The first field with a value.
    fn stated(&self) -> Option<&'static str> {
        macro_rules! first {
            ($($field:ident),*) => {
                [$((stringify!($field), self.$field.is_some())),*]
                    .into_iter()
                    .find_map(|(name, stated)| stated.then_some(name))
            };
        }
        first!(
            data,
            iodp,
            iodf,
            iodf_by_block,
            mask,
            prc,
            udrei,
            system_latency_s,
            ai,
            time_of_day_s,
            ura,
            x_m,
            y_m,
            z_m,
            x_rate_m_s,
            y_rate_m_s,
            z_rate_m_s,
            x_accel_m_s2,
            y_accel_m_s2,
            z_accel_m_s2,
            a_gf0_s,
            a_gf1_s_s,
            band_number,
            block_id,
            iodi,
            mixed_fast,
            long_term,
            halves,
            entries
        )
        .or_else(|| (!self.reserved.is_empty()).then_some("reserved"))
    }
}

fn message_term(message: &SbasMessage) -> SbasMessageTerm {
    SbasMessageTerm {
        kind: message_kind(message).to_string(),
        message_type: i64::from(message.message_type()),
        preamble: i64::from(message_preamble(message)),
        details: format!("{message:?}"),
        payload: message_payload(message),
    }
}

fn block_term(block: SbasLogBlock, policy: SbasPolicy) -> NifResult<SbasBlockTerm> {
    let (decoded, _) = SbasBlock::decode_with_policy(&block.bytes, block.form, policy)
        .map_err(|e| Error::Term(Box::new(e.to_string())))?;
    let scale = match block.epoch.system {
        TimeScale::Gpst => "GPST",
        TimeScale::Gst => "GST",
        TimeScale::Bdt => "BDT",
        TimeScale::Utc => "UTC",
        _ => "unknown",
    };
    Ok(SbasBlockTerm {
        satellite_id: block.satellite_id.to_string(),
        epoch_scale: scale.to_string(),
        week: i64::from(block.epoch.week),
        tow_s: block.epoch.tow_s,
        form: wire_form_label(block.form),
        bytes: block.bytes,
        declared_message_type: block.declared_message_type.map(i64::from),
        pad_bits: i64::from(decoded.pad_bits),
        message: message_term(&decoded.message),
    })
}

fn correction_store(max_staleness_s: Option<f64>, allow_partial: bool) -> SbasCorrectionStore {
    let store = SbasCorrectionStore::new().allow_partial(allow_partial);
    match max_staleness_s {
        Some(seconds) => store.with_policy(StalenessPolicy::seconds(seconds)),
        None => store,
    }
}

fn ingest_blocks(
    blocks: Vec<SbasLogBlock>,
    max_staleness_s: Option<f64>,
    allow_partial: bool,
) -> NifResult<SbasCorrectionStore> {
    let mut store = correction_store(max_staleness_s, allow_partial);
    for block in blocks {
        let decoded = SbasBlock::decode(&block.bytes, block.form)
            .map_err(|e| Error::Term(Box::new(e.to_string())))?;
        store
            .ingest(&decoded.message, block.satellite_id, block.epoch)
            .map_err(|e| Error::Term(Box::new(e.to_string())))?;
    }
    Ok(store)
}

fn decode_iono_variance_model(term: Term<'_>) -> NifResult<SbasIonoVarianceModel> {
    if let Ok(atom) = term.decode::<rustler::Atom>() {
        if atom == atoms::rtklib_age_scaled() {
            return Ok(SbasIonoVarianceModel::RtklibAgeScaled);
        }
        if atom == atoms::do229() {
            return Ok(SbasIonoVarianceModel::Do229);
        }
    }
    Err(errors::invalid_input(
        "unknown SBAS ionosphere variance model; expected :rtklib_age_scaled or :do229",
    ))
}

pub(crate) fn decode_optional_iono_variance_model(
    term: Term<'_>,
) -> NifResult<Option<SbasIonoVarianceModel>> {
    if term
        .decode::<rustler::Atom>()
        .is_ok_and(|atom| atom == rustler::types::atom::nil())
    {
        return Ok(None);
    }
    decode_iono_variance_model(term).map(Some)
}

fn encode_iono_variance_model(model: SbasIonoVarianceModel) -> rustler::Atom {
    match model {
        SbasIonoVarianceModel::RtklibAgeScaled => atoms::rtklib_age_scaled(),
        SbasIonoVarianceModel::Do229 => atoms::do229(),
        _ => atoms::rtklib_age_scaled(),
    }
}

fn iono_grid_term(grid: &SbasIonoGrid) -> SbasIonoGridTerm {
    SbasIonoGridTerm {
        iodi: i64::from(grid.iodi),
        variance_model: encode_iono_variance_model(grid.variance_model()),
        igps: grid
            .igps()
            .iter()
            .map(|igp| SbasIgpTerm {
                latitude_deg: igp.lat_deg,
                longitude_deg: igp.lon_deg,
                vertical_delay_m: igp.vertical_delay_m,
                give_variance_m2: igp.give_variance_m2,
                t0_j2000_s: igp.t0_j2000_s,
            })
            .collect(),
        unavailable_igps: grid
            .unavailable_igps()
            .iter()
            .map(|igp| SbasUnavailableIgpTerm {
                latitude_deg: igp.lat_deg,
                longitude_deg: igp.lon_deg,
                vertical_delay: igp.vertical_delay,
                givei: igp.givei,
                reason: match igp.reason {
                    SbasIgpUnavailableReason::DoNotUse => IgpUnavailableTerm::DoNotUse,
                    SbasIgpUnavailableReason::NotMonitored => IgpUnavailableTerm::NotMonitored,
                },
            })
            .collect(),
    }
}

#[rustler::nif]
fn sbas_give_variance_m2_for_givei(Int(givei): Int<u8>) -> Option<f64> {
    give_variance_m2_for_givei(givei)
}

#[rustler::nif]
fn sbas_udre_variance_m2_for_udrei(Int(udrei): Int<u8>) -> Option<f64> {
    udre_variance_m2_for_udrei(udrei)
}

/// Whether the terms are inside the domain of the error model.
#[rustler::nif]
fn sbas_pl_degradation_is_valid(degradation: SbasPlDegradationTerm) -> bool {
    sbas_pl_degradation(degradation).is_valid()
}

/// The error of the fast and long-term corrections with a UDREI, one sigma in metres.
#[rustler::nif]
fn sbas_pl_sigma_flt_m(Int(udrei): Int<u8>, degradation: SbasPlDegradationTerm) -> Option<f64> {
    sigma_flt_m_for_udrei(udrei, &sbas_pl_degradation(degradation))
}

/// The errors that follow from the elevation alone, one sigma in metres.
#[rustler::nif]
fn sbas_pl_sigma_tropo_m(elevation_rad: f64) -> Option<f64> {
    sigma_tropo_m(elevation_rad)
}

#[rustler::nif]
fn sbas_pl_sigma_air_multipath_m(elevation_rad: f64) -> Option<f64> {
    sigma_air_multipath_m(elevation_rad)
}

#[rustler::nif]
fn sbas_pl_obliquity_factor(elevation_rad: f64) -> Option<f64> {
    sbas_obliquity_factor(elevation_rad)
}

/// The variance of the vertical delay at a pierce point of the grid.
#[rustler::nif]
fn sbas_iono_grid_variance_at_ipp(
    grid: ResourceArc<SbasIonoGridResource>,
    latitude_deg: f64,
    longitude_deg: f64,
) -> Option<f64> {
    grid.grid.variance_at_ipp(latitude_deg, longitude_deg)
}

#[rustler::nif]
fn sbas_iono_grid_new(
    igps: Vec<(f64, f64, f64, Option<f64>, f64)>,
    Int(iodi): Int<u8>,
    variance_model: Term<'_>,
) -> NifResult<ResourceArc<SbasIonoGridResource>> {
    let model = decode_optional_iono_variance_model(variance_model)?.unwrap_or_default();
    let points = igps
        .into_iter()
        .map(
            |(lat_deg, lon_deg, vertical_delay_m, give_variance_m2, t0_j2000_s)| SbasIgp {
                lat_deg,
                lon_deg,
                vertical_delay_m,
                give_variance_m2,
                t0_j2000_s,
            },
        )
        .collect();
    let grid = SbasIonoGrid::new(points, iodi).with_variance_model(model);
    Ok(ResourceArc::new(SbasIonoGridResource { grid }))
}

#[rustler::nif]
fn sbas_iono_grid_from_store<'a>(
    env: Env<'a>,
    handle: ResourceArc<SbasStoreResource>,
    geo_id: String,
) -> NifResult<Term<'a>> {
    let geo = sbas_geo(&geo_id)?;
    Ok(match handle.store.iono_grid(geo) {
        Some(grid) => (
            atoms::ok(),
            ResourceArc::new(SbasIonoGridResource { grid: grid.clone() }),
        )
            .encode(env),
        None => (atoms::error(), atoms::not_found()).encode(env),
    })
}

#[rustler::nif]
fn sbas_iono_grid_info(grid: ResourceArc<SbasIonoGridResource>) -> SbasIonoGridTerm {
    iono_grid_term(&grid.grid)
}

#[rustler::nif]
fn sbas_iono_grid_variance_model(grid: ResourceArc<SbasIonoGridResource>) -> rustler::Atom {
    encode_iono_variance_model(grid.grid.variance_model())
}

#[rustler::nif]
fn sbas_iono_grid_with_variance_model(
    grid: ResourceArc<SbasIonoGridResource>,
    variance_model: Term<'_>,
) -> NifResult<ResourceArc<SbasIonoGridResource>> {
    let model = decode_iono_variance_model(variance_model)?;
    Ok(ResourceArc::new(SbasIonoGridResource {
        grid: grid.grid.clone().with_variance_model(model),
    }))
}

fn check_finite_sbas_opt(value: Option<f64>) -> NifResult<Option<f64>> {
    match value {
        Some(v) if !v.is_finite() => Err(errors::invalid_input("non-finite SBAS slant result")),
        other => Ok(other),
    }
}

#[rustler::nif]
fn sbas_iono_grid_slant_delay_m(
    grid: ResourceArc<SbasIonoGridResource>,
    receiver_deg: (f64, f64, f64),
    elevation_deg: f64,
    azimuth_deg: f64,
    frequency_hz: f64,
) -> NifResult<Option<f64>> {
    let receiver = Wgs84Geodetic::new(
        receiver_deg.0.to_radians(),
        receiver_deg.1.to_radians(),
        receiver_deg.2,
    )
    .map_err(errors::invalid_input)?;
    check_finite_sbas_opt(grid.grid.slant_delay_m(
        receiver,
        elevation_deg.to_radians(),
        azimuth_deg.to_radians(),
        frequency_hz,
    ))
}

#[rustler::nif]
fn sbas_iono_grid_slant_variance_m2(
    grid: ResourceArc<SbasIonoGridResource>,
    receiver_deg: (f64, f64, f64),
    elevation_deg: f64,
    azimuth_deg: f64,
    frequency_hz: f64,
    t_j2000_s: f64,
) -> NifResult<Option<f64>> {
    let receiver = Wgs84Geodetic::new(
        receiver_deg.0.to_radians(),
        receiver_deg.1.to_radians(),
        receiver_deg.2,
    )
    .map_err(errors::invalid_input)?;
    check_finite_sbas_opt(grid.grid.slant_variance_m2(
        receiver,
        elevation_deg.to_radians(),
        azimuth_deg.to_radians(),
        frequency_hz,
        t_j2000_s,
    ))
}

#[rustler::nif]
fn sbas_iono_grid_slant_variance_do229_m2(
    grid: ResourceArc<SbasIonoGridResource>,
    receiver_deg: (f64, f64, f64),
    elevation_deg: f64,
    azimuth_deg: f64,
    frequency_hz: f64,
) -> NifResult<Option<f64>> {
    let receiver = Wgs84Geodetic::new(
        receiver_deg.0.to_radians(),
        receiver_deg.1.to_radians(),
        receiver_deg.2,
    )
    .map_err(errors::invalid_input)?;
    check_finite_sbas_opt(grid.grid.slant_variance_do229_m2(
        receiver,
        elevation_deg.to_radians(),
        azimuth_deg.to_radians(),
        frequency_hz,
    ))
}

#[rustler::nif]
fn sbas_iono_grid_slant_variance_m2_with_model(
    grid: ResourceArc<SbasIonoGridResource>,
    receiver_deg: (f64, f64, f64),
    elevation_deg: f64,
    azimuth_deg: f64,
    frequency_hz: f64,
    t_j2000_s: f64,
    variance_model: Term<'_>,
) -> NifResult<Option<f64>> {
    let receiver = Wgs84Geodetic::new(
        receiver_deg.0.to_radians(),
        receiver_deg.1.to_radians(),
        receiver_deg.2,
    )
    .map_err(errors::invalid_input)?;
    let model = decode_iono_variance_model(variance_model)?;
    check_finite_sbas_opt(grid.grid.slant_variance_m2_with_model(
        receiver,
        elevation_deg.to_radians(),
        azimuth_deg.to_radians(),
        frequency_hz,
        t_j2000_s,
        model,
    ))
}

#[rustler::nif]
fn sbas_pl_k_precision_approach() -> SbasPlKTerm {
    sbas_pl_k_term(SbasKMultipliers::PRECISION_APPROACH)
}

#[rustler::nif]
fn sbas_pl_k_en_route_npa() -> SbasPlKTerm {
    sbas_pl_k_term(SbasKMultipliers::EN_ROUTE_NPA)
}

#[rustler::nif]
fn sbas_pl_airborne_aad_a() -> SbasPlAirborneTerm {
    AirborneModel::aad_a().sigma_noise_divergence_m
}

#[rustler::nif]
fn sbas_pl_degradation_default() -> SbasPlDegradationTerm {
    sbas_pl_degradation_term(DegradationParams::default())
}

#[rustler::nif]
fn sbas_pl_degradation_none() -> SbasPlDegradationTerm {
    sbas_pl_degradation_term(DegradationParams::none())
}

#[rustler::nif(schedule = "DirtyCpu")]
fn sbas_pl_protection_levels<'a>(
    env: Env<'a>,
    rows: Vec<crate::araim::RowTerm>,
    receiver: crate::araim::ReceiverTerm,
    clock_systems: Vec<String>,
    error_rows: Vec<SbasPlSisTerm>,
    k: SbasPlKTerm,
) -> NifResult<Term<'a>> {
    let geometry = sbas_pl_geometry(rows, receiver, clock_systems)?;
    let model = sbas_pl_error_model(error_rows)?;
    Ok(
        match sbas_protection_levels(&geometry, &model, sbas_pl_k(k)) {
            Ok(value) => (atoms::ok(), sbas_pl_protection_term(value)).encode(env),
            Err(error) => (atoms::error(), sbas_pl_error_term(env, error)).encode(env),
        },
    )
}

#[rustler::nif(schedule = "DirtyCpu")]
#[allow(clippy::too_many_arguments)]
fn sbas_pl_error_model_from_store<'a>(
    env: Env<'a>,
    store: ResourceArc<SbasStoreResource>,
    geo_id: String,
    rows: Vec<crate::araim::RowTerm>,
    receiver: crate::araim::ReceiverTerm,
    clock_systems: Vec<String>,
    airborne: SbasPlAirborneTerm,
    epoch_j2000_s: f64,
    degradation: SbasPlDegradationTerm,
) -> NifResult<Term<'a>> {
    let geometry = sbas_pl_geometry(rows, receiver, clock_systems)?;
    let geo = sbas_geo(&geo_id)?;
    let airborne = sbas_pl_airborne(airborne);
    let degradation = sbas_pl_degradation(degradation);
    Ok(
        match SbasErrorModel::from_store(
            &store.store,
            geo,
            &geometry,
            &airborne,
            epoch_j2000_s,
            &degradation,
        ) {
            Ok(model) => (
                atoms::ok(),
                model
                    .rows
                    .into_iter()
                    .map(sbas_pl_sis_term)
                    .collect::<Vec<_>>(),
            )
                .encode(env),
            Err(error) => (atoms::error(), sbas_pl_error_term(env, error)).encode(env),
        },
    )
}

#[rustler::nif]
fn sbas_decode<'a>(
    env: Env<'a>,
    bytes: rustler::Binary,
    form: String,
    policy: String,
) -> NifResult<Term<'a>> {
    match SbasBlock::decode_with_policy(bytes.as_slice(), wire_form(&form)?, parse_policy(&policy)?)
    {
        Ok((block, departures)) => {
            let departures: Vec<Term<'a>> = departures
                .iter()
                .map(|departure| departure_term(env, departure))
                .collect();
            Ok((
                atoms::ok(),
                (
                    message_term(&block.message),
                    i64::from(block.pad_bits),
                    departures,
                ),
            )
                .encode(env))
        }
        Err(error) => Ok((atoms::error(), error.to_string()).encode(env)),
    }
}

#[cfg(test)]
mod sbas_encode_error_tests {
    use super::sbas_encode_error_fields;
    use sidereon_core::sbas::SbasEncodeError;

    #[test]
    fn encoder_error_variants_keep_their_payloads() {
        let errors = [
            SbasEncodeError::FieldOutOfRange {
                message_type: 2,
                field: "prc",
                index: Some(3),
                value: 1_000,
                width: 9,
                signed: true,
            },
            SbasEncodeError::UnrecognizedPreamble { preamble: 0x12 },
            SbasEncodeError::MessageType {
                message_type: 1,
                reason: "unsupported variant",
            },
            SbasEncodeError::RawPayload {
                message_type: 63,
                bytes: 26,
                bits_past_payload: true,
            },
            SbasEncodeError::ReservedLayout {
                message_type: 24,
                part: "reserved",
                expected: vec![2, 4],
                found: vec![6],
            },
            SbasEncodeError::LongTermRecordCount {
                message_type: 25,
                half: 1,
                velocity_code: true,
                expected: 1,
                found: 2,
            },
            SbasEncodeError::LongTermFieldNotCarried {
                message_type: 25,
                half: 0,
                record: 1,
                field: "x_rate_m_s",
            },
            SbasEncodeError::LongTermMissingTimeOfDay {
                message_type: 25,
                half: 1,
            },
            SbasEncodeError::PadBits { value: 64 },
        ];
        let expected_variants = [
            "field_out_of_range",
            "unrecognized_preamble",
            "message_type",
            "raw_payload",
            "reserved_layout",
            "long_term_record_count",
            "long_term_field_not_carried",
            "long_term_missing_time_of_day",
            "pad_bits",
        ];

        for (error, expected_variant) in errors.iter().zip(expected_variants) {
            assert_eq!(sbas_encode_error_fields(error).variant, expected_variant);
        }

        let field_error = sbas_encode_error_fields(&errors[0]);
        assert_eq!(field_error.message_type, Some(2));
        assert_eq!(field_error.field.as_deref(), Some("prc"));
        assert_eq!(field_error.index, Some(3));
        assert_eq!(field_error.value.as_deref(), Some("1000"));
        assert_eq!(field_error.width, Some(9));
        assert_eq!(field_error.signed, Some(true));

        let raw_error = sbas_encode_error_fields(&errors[3]);
        assert_eq!(raw_error.bytes, Some(26));
        assert_eq!(raw_error.bits_past_payload, Some(true));

        let reserved_error = sbas_encode_error_fields(&errors[4]);
        assert_eq!(reserved_error.expected, Some(vec![2, 4]));
        assert_eq!(reserved_error.found, Some(vec![6]));

        let count_error = sbas_encode_error_fields(&errors[5]);
        assert_eq!(count_error.expected_count, Some(1));
        assert_eq!(count_error.found_count, Some(2));
        assert_eq!(count_error.velocity_code, Some(true));

        let record_error = sbas_encode_error_fields(&errors[6]);
        assert_eq!(record_error.half, Some(0));
        assert_eq!(record_error.record, Some(1));
        assert_eq!(record_error.field.as_deref(), Some("x_rate_m_s"));

        assert_eq!(sbas_encode_error_fields(&errors[1]).preamble, Some(0x12));
        assert_eq!(
            sbas_encode_error_fields(&errors[2]).reason.as_deref(),
            Some("unsupported variant")
        );
        assert_eq!(sbas_encode_error_fields(&errors[7]).half, Some(1));
        assert_eq!(
            sbas_encode_error_fields(&errors[8]).value.as_deref(),
            Some("64")
        );
    }

    #[test]
    fn usize_payloads_remain_exact_at_the_platform_limit() {
        let maximum = usize::MAX;
        let cases = [
            SbasEncodeError::FieldOutOfRange {
                message_type: 2,
                field: "prc",
                index: Some(maximum),
                value: 0,
                width: 1,
                signed: false,
            },
            SbasEncodeError::RawPayload {
                message_type: 63,
                bytes: maximum,
                bits_past_payload: false,
            },
            SbasEncodeError::LongTermRecordCount {
                message_type: 25,
                half: maximum,
                velocity_code: true,
                expected: maximum,
                found: maximum,
            },
            SbasEncodeError::LongTermFieldNotCarried {
                message_type: 25,
                half: maximum,
                record: maximum,
                field: "x_rate_m_s",
            },
            SbasEncodeError::LongTermMissingTimeOfDay {
                message_type: 25,
                half: maximum,
            },
        ];

        let field_error = sbas_encode_error_fields(&cases[0]);
        assert_eq!(field_error.index, Some(maximum as u64));

        let raw_error = sbas_encode_error_fields(&cases[1]);
        assert_eq!(raw_error.bytes, Some(maximum as u64));

        let count_error = sbas_encode_error_fields(&cases[2]);
        assert_eq!(count_error.half, Some(maximum as u64));
        assert_eq!(count_error.expected_count, Some(maximum as u64));
        assert_eq!(count_error.found_count, Some(maximum as u64));

        let record_error = sbas_encode_error_fields(&cases[3]);
        assert_eq!(record_error.half, Some(maximum as u64));
        assert_eq!(record_error.record, Some(maximum as u64));

        assert_eq!(
            sbas_encode_error_fields(&cases[4]).half,
            Some(maximum as u64)
        );
    }
}

#[rustler::nif]
fn sbas_encode_unsupported<'a>(
    env: Env<'a>,
    Int(preamble): Int<u8>,
    Int(message_type): Int<u8>,
    data: Binary<'_>,
    form: String,
    Int(pad_bits): Int<u8>,
    policy: String,
) -> NifResult<Term<'a>> {
    let message = SbasMessage::Unsupported(SbasUnsupported {
        preamble,
        message_type,
        data: data.as_slice().to_vec(),
    });
    encode_block(env, message, &form, pad_bits, &policy)
}

/// Encode a message from its fields. A field that the message does not have, or that is
/// missing, is an error with its name.
#[rustler::nif]
#[allow(clippy::too_many_arguments)]
fn sbas_encode<'a>(
    env: Env<'a>,
    kind: String,
    message_type: i64,
    Int(preamble): Int<u8>,
    payload: SbasPayloadTerm,
    form: String,
    Int(pad_bits): Int<u8>,
    policy: String,
) -> NifResult<Term<'a>> {
    let message = message_from_payload(&kind, message_type, preamble, payload)?;
    encode_block(env, message, &form, pad_bits, &policy)
}

fn encode_block<'a>(
    env: Env<'a>,
    message: SbasMessage,
    form: &str,
    pad_bits: u8,
    policy: &str,
) -> NifResult<Term<'a>> {
    let block = SbasBlock {
        form: wire_form(form)?,
        message,
        pad_bits,
    };
    match block.encode_with_policy(parse_policy(policy)?) {
        Ok((bytes, departures)) => {
            let departures = departures
                .iter()
                .map(|departure| departure_term(env, departure))
                .collect::<Vec<_>>();
            Ok((atoms::ok(), (bytes, departures)).encode(env))
        }
        Err(sidereon_core::Error::SbasEncode(error)) => Ok((
            atoms::error(),
            (atoms::sbas_encode_error(), sbas_encode_error_fields(&error)),
        )
            .encode(env)),
        Err(error) => Ok((atoms::error(), error.to_string()).encode(env)),
    }
}

#[rustler::nif(schedule = "DirtyCpu")]
fn sbas_parse_ems(text: String) -> NifResult<Vec<SbasBlockTerm>> {
    parse_ems_lines(&text)
        .map_err(|e| Error::Term(Box::new(e.to_string())))?
        .into_iter()
        .map(|block| block_term(block, SbasPolicy::Strict))
        .collect()
}

#[rustler::nif(schedule = "DirtyCpu")]
fn sbas_parse_rtklib(text: String) -> NifResult<Vec<SbasBlockTerm>> {
    parse_rtklib_lines(&text)
        .map_err(|e| Error::Term(Box::new(e.to_string())))?
        .into_iter()
        .map(|block| block_term(block, SbasPolicy::Strict))
        .collect()
}

fn log_options(policy: SbasPolicy, reference_week: Option<u32>) -> SbasLogOptions {
    let options = SbasLogOptions::default().with_policy(policy);
    match reference_week {
        Some(week) => options.with_reference_week(week),
        None => options,
    }
}

/// Read an EMS log under `policy`, keeping every line's disposition.
#[rustler::nif(schedule = "DirtyCpu")]
fn sbas_parse_ems_log<'a>(
    env: Env<'a>,
    text: String,
    policy: String,
    reference_week: Option<u32>,
) -> NifResult<Term<'a>> {
    let policy = parse_policy(&policy)?;
    match parse_ems_log(&text, log_options(policy, reference_week)) {
        Ok(log) => Ok((atoms::ok(), log_term(env, log, policy)?).encode(env)),
        Err(error) => Ok((atoms::error(), error.to_string()).encode(env)),
    }
}

/// Read an RTKLIB SBAS log under `policy`, keeping every line's disposition.
#[rustler::nif(schedule = "DirtyCpu")]
fn sbas_parse_rtklib_log<'a>(
    env: Env<'a>,
    text: String,
    policy: String,
    reference_week: Option<u32>,
) -> NifResult<Term<'a>> {
    let policy = parse_policy(&policy)?;
    match parse_rtklib_log(&text, log_options(policy, reference_week)) {
        Ok(log) => Ok((atoms::ok(), log_term(env, log, policy)?).encode(env)),
        Err(error) => Ok((atoms::error(), error.to_string()).encode(env)),
    }
}

#[rustler::nif]
fn sbas_store_new(
    max_staleness_s: Option<f64>,
    allow_partial: bool,
) -> ResourceArc<SbasStoreResource> {
    ResourceArc::new(SbasStoreResource {
        store: correction_store(max_staleness_s, allow_partial),
    })
}

#[rustler::nif(schedule = "DirtyCpu")]
fn sbas_store_from_ems(
    text: String,
    max_staleness_s: Option<f64>,
    allow_partial: bool,
) -> NifResult<ResourceArc<SbasStoreResource>> {
    let blocks = parse_ems_lines(&text).map_err(|e| Error::Term(Box::new(e.to_string())))?;
    Ok(ResourceArc::new(SbasStoreResource {
        store: ingest_blocks(blocks, max_staleness_s, allow_partial)?,
    }))
}

#[rustler::nif(schedule = "DirtyCpu")]
fn sbas_store_from_rtklib(
    text: String,
    max_staleness_s: Option<f64>,
    allow_partial: bool,
) -> NifResult<ResourceArc<SbasStoreResource>> {
    let blocks = parse_rtklib_lines(&text).map_err(|e| Error::Term(Box::new(e.to_string())))?;
    Ok(ResourceArc::new(SbasStoreResource {
        store: ingest_blocks(blocks, max_staleness_s, allow_partial)?,
    }))
}

/// The bytes of a message, their form, the satellite, the time scale, the week and its second.
type StoreMessageTerm = (Vec<Int<u8>>, String, String, String, u32, f64);

#[rustler::nif(schedule = "DirtyCpu")]
#[allow(clippy::too_many_arguments)]
fn sbas_store_from_messages(
    messages: Vec<StoreMessageTerm>,
    max_staleness_s: Option<f64>,
    allow_partial: bool,
) -> NifResult<ResourceArc<SbasStoreResource>> {
    let mut store = correction_store(max_staleness_s, allow_partial);
    for (bytes, form, geo, scale, week, tow_s) in messages {
        let (geo, epoch, block) =
            block_from_terms(&values(bytes), &form, &geo, scale, week, tow_s)?;
        store
            .ingest(&block.message, geo, epoch)
            .map_err(|e| Error::Term(Box::new(e.to_string())))?;
    }
    Ok(ResourceArc::new(SbasStoreResource { store }))
}

#[rustler::nif]
fn sbas_ready_geos(handle: ResourceArc<SbasStoreResource>, t_j2000_s: f64) -> Vec<String> {
    handle
        .store
        .ready_geos(t_j2000_s)
        .into_iter()
        .map(|sat| sat_to_sbas_prn(sat).map_or_else(|| sat.to_string(), |prn| format!("S{prn}")))
        .collect()
}

/// Corrections a source GEO addressed to active PRN-mask bits that name no
/// satellite, counted per 1-based PRN mask number, as `{:ok, [{mask_number,
/// count}]}` in ascending mask-number order, or `{:error, :not_found}` when the
/// GEO has no partition.
#[rustler::nif]
fn sbas_unassigned_mask_corrections<'a>(
    env: Env<'a>,
    handle: ResourceArc<SbasStoreResource>,
    geo_id: String,
) -> NifResult<Term<'a>> {
    let geo = sbas_geo(&geo_id)?;
    Ok(match handle.store.unassigned_mask_corrections(geo) {
        Some(counts) => (
            atoms::ok(),
            counts
                .iter()
                .map(|(mask_number, count)| (*mask_number, *count))
                .collect::<Vec<(u8, u64)>>(),
        )
            .encode(env),
        None => (atoms::error(), atoms::not_found()).encode(env),
    })
}

#[rustler::nif]
fn sbas_fast<'a>(
    env: Env<'a>,
    handle: ResourceArc<SbasStoreResource>,
    geo_id: String,
    satellite_id: String,
) -> NifResult<Term<'a>> {
    let geo = sbas_geo(&geo_id)?;
    let sat = sat_id(&satellite_id)?;
    Ok(match handle.store.fast(geo, sat) {
        Some(fast) => (
            atoms::ok(),
            SbasFastTerm {
                prc_m: fast.prc_m,
                rrc_m_s: fast.rrc_m_s,
                udrei: i64::from(fast.udrei),
                t_of_j2000_s: fast.t_of_j2000_s,
                iodf: i64::from(fast.iodf),
            },
        )
            .encode(env),
        None => (atoms::error(), atoms::not_found()).encode(env),
    })
}

#[rustler::nif]
fn sbas_long_term<'a>(
    env: Env<'a>,
    handle: ResourceArc<SbasStoreResource>,
    geo_id: String,
    satellite_id: String,
) -> NifResult<Term<'a>> {
    let geo = sbas_geo(&geo_id)?;
    let sat = sat_id(&satellite_id)?;
    Ok(match handle.store.long_term(geo, sat) {
        Some(long) => (
            atoms::ok(),
            SbasLongTerm {
                iode: i64::from(long.iode),
                delta_ecef_m: (
                    long.delta_ecef_m[0],
                    long.delta_ecef_m[1],
                    long.delta_ecef_m[2],
                ),
                delta_ecef_rate_m_s: (
                    long.delta_ecef_rate_m_s[0],
                    long.delta_ecef_rate_m_s[1],
                    long.delta_ecef_rate_m_s[2],
                ),
                delta_af0_s: long.delta_af0_s,
                delta_af1_s_s: long.delta_af1_s_s,
                t0_j2000_s: long.t0_j2000_s,
            },
        )
            .encode(env),
        None => (atoms::error(), atoms::not_found()).encode(env),
    })
}

#[rustler::nif]
fn sbas_iono_grid<'a>(
    env: Env<'a>,
    handle: ResourceArc<SbasStoreResource>,
    geo_id: String,
) -> NifResult<Term<'a>> {
    let geo = sbas_geo(&geo_id)?;
    Ok(match handle.store.iono_grid(geo) {
        Some(grid) => (atoms::ok(), iono_grid_term(grid)).encode(env),
        None => (atoms::error(), atoms::not_found()).encode(env),
    })
}

#[rustler::nif]
fn sbas_geo_nav<'a>(
    env: Env<'a>,
    handle: ResourceArc<SbasStoreResource>,
    geo_id: String,
) -> NifResult<Term<'a>> {
    let geo = sbas_geo(&geo_id)?;
    Ok(match handle.store.geo_nav(geo) {
        Some(nav) => (
            atoms::ok(),
            SbasGeoNavTerm {
                position_ecef_m: (
                    nav.position_ecef_m[0],
                    nav.position_ecef_m[1],
                    nav.position_ecef_m[2],
                ),
                velocity_ecef_m_s: (
                    nav.velocity_ecef_m_s[0],
                    nav.velocity_ecef_m_s[1],
                    nav.velocity_ecef_m_s[2],
                ),
                acceleration_ecef_m_s2: (
                    nav.acceleration_ecef_m_s2[0],
                    nav.acceleration_ecef_m_s2[1],
                    nav.acceleration_ecef_m_s2[2],
                ),
                clock_offset_s: nav.clock_offset_s,
                clock_drift_s_s: nav.clock_drift_s_s,
                t0_j2000_s: nav.t0_j2000_s,
                ura_index: Int(nav.ura_index),
            },
        )
            .encode(env),
        None => (atoms::error(), atoms::not_found()).encode(env),
    })
}

/// The time at which the state of a GEO is asked for.
#[derive(rustler::NifUntaggedEnum)]
enum GeoStateEpochTerm {
    J2000Seconds(f64),
    Exact(ResourceArc<ExactEpochResource>),
    Query(ResourceArc<ExactEpochQueryResource>),
}

/// The position and the clock of a GEO at an epoch by its navigation message.
#[rustler::nif]
fn sbas_geo_state<'a>(env: Env<'a>, nav: SbasGeoNavTerm, epoch: GeoStateEpochTerm) -> Term<'a> {
    let state = SbasGeoState {
        position_ecef_m: nav.position_ecef_m.into(),
        velocity_ecef_m_s: nav.velocity_ecef_m_s.into(),
        acceleration_ecef_m_s2: nav.acceleration_ecef_m_s2.into(),
        clock_offset_s: nav.clock_offset_s,
        clock_drift_s_s: nav.clock_drift_s_s,
        t0_j2000_s: nav.t0_j2000_s,
        ura_index: nav.ura_index.0,
    };
    let at_epoch = match epoch {
        GeoStateEpochTerm::J2000Seconds(t_j2000_s) => Some(state.state_at(t_j2000_s)),
        GeoStateEpochTerm::Exact(epoch) => state.state_at_exact_epoch(epoch.epoch),
        GeoStateEpochTerm::Query(query) => state.state_at_epoch_query(&query.query),
    };
    match at_epoch.filter(|(position, clock_s)| {
        clock_s.is_finite() && position.iter().all(|value| value.is_finite())
    }) {
        Some((position, clock_s)) => (atoms::ok(), (<Vec3>::from(position), clock_s)).encode(env),
        None => (atoms::error(), atoms::not_representable()).encode(env),
    }
}

/// The satellite of a broadcast PRN from 120 to 158, as `"S20"` to `"S58"`.
#[rustler::nif]
fn sbas_satellite_of_prn(Int(prn): Int<u16>) -> Option<String> {
    sbas_prn_to_sat(prn).map(|satellite| satellite.to_string())
}

/// The broadcast PRN of a satellite, for the slots that have one.
#[rustler::nif]
fn sbas_prn_of_satellite(satellite: String) -> Option<u16> {
    sat_to_sbas_prn(satellite.parse::<GnssSatelliteId>().ok()?)
}

pub(crate) fn corrected_source<'a>(
    broadcast: &'a BroadcastResource,
    store: &'a SbasStoreResource,
    geo: GnssSatelliteId,
    mode: &str,
) -> NifResult<SbasCorrectedEphemeris<'a>> {
    Ok(
        SbasCorrectedEphemeris::new(&broadcast.store, &store.store, geo)
            .with_mode(solve_mode(mode)?),
    )
}

#[rustler::nif]
fn sbas_corrected_position<'a>(
    env: Env<'a>,
    broadcast: ResourceArc<BroadcastResource>,
    store: ResourceArc<SbasStoreResource>,
    geo_id: String,
    satellite_id: String,
    t_j2000_s: f64,
    mode: String,
) -> NifResult<Term<'a>> {
    let geo = sbas_geo(&geo_id)?;
    let sat = sat_id(&satellite_id)?;
    let source = corrected_source(&broadcast, &store, geo, &mode)?;
    Ok(match source.position_clock_at_j2000_s(sat, t_j2000_s) {
        Some((position, clock_s)) => (
            atoms::ok(),
            ((position[0], position[1], position[2]), clock_s),
        )
            .encode(env),
        None => (atoms::error(), atoms::not_found()).encode(env),
    })
}

/// Keeps the established Elixir positional call contract intact.
#[rustler::nif]
#[allow(clippy::too_many_arguments)]
fn sbas_corrected_position_at_epoch_query<'a>(
    env: Env<'a>,
    broadcast: ResourceArc<BroadcastResource>,
    store: ResourceArc<SbasStoreResource>,
    geo_id: String,
    satellite_id: String,
    epoch: ResourceArc<ExactEpochQueryResource>,
    selection_epoch: ResourceArc<ExactEpochQueryResource>,
    mode: String,
) -> NifResult<Term<'a>> {
    let geo = sbas_geo(&geo_id)?;
    let sat = sat_id(&satellite_id)?;
    let source = corrected_source(&broadcast, &store, geo, &mode)?;
    match source.try_position_clock_group_delay_selected_at_epoch_query(
        sat,
        &epoch.query,
        &selection_epoch.query,
    ) {
        Ok(Some(checked)) => {
            let (position, clock_s, _) = checked.value;
            Ok((
                atoms::ok(),
                ((position[0], position[1], position[2]), clock_s),
            )
                .encode(env))
        }
        Ok(None) => Ok((atoms::error(), atoms::not_found()).encode(env)),
        Err(sidereon_core::Error::Ut1OutsideCoverage(reason)) => {
            Err(errors::ut1_outside_coverage(reason))
        }
        Err(error) => Err(errors::invalid_input(error)),
    }
}

/// Keeps the established Elixir positional call contract intact.
#[rustler::nif]
#[allow(clippy::too_many_arguments)]
fn sbas_source_exact_epoch_hook<'a>(
    env: Env<'a>,
    broadcast: ResourceArc<BroadcastResource>,
    store: ResourceArc<SbasStoreResource>,
    geo_id: String,
    satellite_id: String,
    state_epoch: ResourceArc<ExactEpochQueryResource>,
    selection_epoch: ResourceArc<ExactEpochQueryResource>,
    mode: String,
    hook: String,
    position_m: Option<Vec3>,
) -> NifResult<Term<'a>> {
    let geo = sbas_geo(&geo_id)?;
    let satellite = sat_id(&satellite_id)?;
    let source = corrected_source(&broadcast, &store, geo, &mode)?;
    let position =
        position_m.map(|(position_x, position_y, position_z)| [position_x, position_y, position_z]);
    if hook == "clock_relativity" && position.is_none() {
        return Err(Error::Term(Box::new(
            "state position is required for clock relativity",
        )));
    }
    Ok(crate::observable_states::source_hook_result(
        env,
        &source,
        satellite,
        &state_epoch.query,
        &selection_epoch.query,
        &hook,
        position,
    ))
}

#[rustler::nif]
fn sbas_query_time_scale(
    broadcast: ResourceArc<BroadcastResource>,
    store: ResourceArc<SbasStoreResource>,
    geo_id: String,
    mode: String,
) -> NifResult<Option<String>> {
    let geo = sbas_geo(&geo_id)?;
    let source = corrected_source(&broadcast, &store, geo, &mode)?;
    Ok(source
        .query_time_scale()
        .map(|scale| scale.abbrev().to_string()))
}

#[rustler::nif]
#[allow(clippy::too_many_arguments)]
fn sbas_velocity_selected_at_epoch_query<'a>(
    env: Env<'a>,
    broadcast: ResourceArc<BroadcastResource>,
    store: ResourceArc<SbasStoreResource>,
    geo_id: String,
    satellite_id: String,
    epoch: ResourceArc<ExactEpochQueryResource>,
    selection_j2000_s: f64,
    mode: String,
) -> NifResult<Term<'a>> {
    let geo = sbas_geo(&geo_id)?;
    let satellite = sat_id(&satellite_id)?;
    let source = corrected_source(&broadcast, &store, geo, &mode)?;
    match source.velocity_selected_at_epoch_query(satellite, &epoch.query, selection_j2000_s) {
        Ok([vx, vy, vz]) => Ok((atoms::ok(), (vx, vy, vz)).encode(env)),
        Err(error) => Ok((
            atoms::error(),
            crate::observables::detailed_observables_error_term(env, &error),
        )
            .encode(env)),
    }
}

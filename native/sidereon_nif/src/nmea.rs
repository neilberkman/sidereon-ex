//! Rustler boundary for NMEA 0183 parsing, epoch accumulation, and GGA writing.
//!
//! The core owns checksums, field validation, stream buffering, epoch grouping,
//! and formatting. This module only maps core structs to BEAM maps and keeps the
//! accumulator as a resource between chunk calls.

use rustler::{Atom, Binary, Encoder, Env, ResourceArc, Term};
use sidereon_core::astro::time::civil;
use sidereon_core::nmea::{
    group_epochs, parse_message_with_options, parse_messages_with_options, parse_nmea_str,
    parse_sentence, write_gga, write_gns, write_gst, write_hdt, write_proprietary, write_rot,
    write_ths, write_vtg, Diagnostics, EpochSnapshot, FieldError, Gga, GgaQuality, Gll, Gns,
    GnsMode, Gsa, GsaEntry, GsaFixMode, GsaSelectionMode, Gst, Gsv, GsvGroup, GsvSatellite, Hdt,
    NmeaAccumulator, NmeaBody, NmeaChecksumState, NmeaChunkOutput, NmeaCoordinate, NmeaDate,
    NmeaError, NmeaMessage, NmeaMessageBody, NmeaParseOptions, NmeaSatNumber, NmeaSentence,
    NmeaSignalId, NmeaTalker, NmeaTime, ProprietarySentence, RecordRef, Rmc, RmcStatus, Rot,
    SkipReason, Ths, ThsMode, Vtg, WarningKind, Zda,
};
use sidereon_core::GnssSystem;
use std::sync::Mutex;

mod atoms {
    rustler::atoms! {
        ok,
        error,
        infinity,
        neg_infinity,
        nan,
        valid,
        missing,
        other,
        no_fix,
        autonomous,
        differential,
        precise,
        rtk_fixed,
        rtk_float,
        estimated,
        manual,
        simulator,
        invalid,
    }
}

pub struct NmeaAccumulatorResource {
    pub accumulator: Mutex<NmeaAccumulator>,
}

#[rustler::resource_impl]
impl rustler::Resource for NmeaAccumulatorResource {}

#[derive(Debug, Clone, rustler::NifMap)]
pub(crate) struct RecordRefTerm {
    line: Option<u64>,
    record_index: Option<u64>,
    satellite: Option<String>,
}

#[derive(Debug, Clone, rustler::NifMap)]
pub(crate) struct SkipTerm {
    at: RecordRefTerm,
    reason: String,
    detail: Option<String>,
    reason_kind: String,
    record_type: Option<String>,
    unit: Option<String>,
    block: Option<String>,
    inconsistent_reason: Option<String>,
    cause: Option<FieldErrorTerm>,
}

#[derive(Debug, Clone, rustler::NifMap)]
pub(crate) struct FieldErrorTerm {
    kind: String,
    field: String,
    min: Option<f64>,
    max: Option<f64>,
    upper_inclusive: Option<bool>,
    value: Option<String>,
    year: Option<i64>,
    month: Option<i64>,
    day: Option<i64>,
    hour: Option<i64>,
    minute: Option<i64>,
    second: Option<f64>,
}

#[derive(Debug, Clone, rustler::NifMap)]
pub(crate) struct WarningTerm {
    at: RecordRefTerm,
    kind: String,
}

#[derive(Debug, Clone, rustler::NifMap)]
pub(crate) struct DiagnosticsTerm {
    skips: Vec<SkipTerm>,
    warnings: Vec<WarningTerm>,
}

#[derive(Debug, Clone, rustler::NifMap)]
struct TimeTerm {
    hour: i64,
    minute: i64,
    second: i64,
    nanos: i64,
    decimals: i64,
    seconds_of_day: f64,
}

#[derive(Debug, Clone, rustler::NifMap)]
struct DateTerm {
    year: i64,
    month: i64,
    day: i64,
}

#[derive(Debug, Clone, rustler::NifMap)]
struct CoordinateTerm {
    degrees: i64,
    minutes_scaled: i64,
    decimals: i64,
    negative: bool,
    degrees_float: f64,
    radians: f64,
}

#[derive(Debug, Clone, rustler::NifMap)]
struct SatNumberTerm {
    raw: i64,
    satellite_id: Option<String>,
}

#[derive(Debug, Clone, rustler::NifMap)]
struct SignalTerm {
    system: Option<String>,
    id: i64,
}

#[derive(Debug, Clone, rustler::NifMap)]
struct GgaTerm {
    time: Option<TimeTerm>,
    latitude: Option<CoordinateTerm>,
    longitude: Option<CoordinateTerm>,
    quality: Option<i64>,
    satellites_used: Option<i64>,
    hdop: Option<f64>,
    altitude_msl_m: Option<f64>,
    geoid_separation_m: Option<f64>,
    differential_age_s: Option<f64>,
    differential_station_id: Option<i64>,
}

#[derive(Debug, Clone, rustler::NifMap)]
struct RmcTerm {
    time: Option<TimeTerm>,
    status: Option<String>,
    latitude: Option<CoordinateTerm>,
    longitude: Option<CoordinateTerm>,
    speed_over_ground_kn: Option<f64>,
    course_over_ground_deg: Option<f64>,
    date: Option<DateTerm>,
    magnetic_variation_deg: Option<f64>,
    faa_mode: Option<String>,
    navigational_status: Option<String>,
}

#[derive(Debug, Clone, rustler::NifMap)]
struct GsaTerm {
    selection_mode: Option<String>,
    fix_mode: Option<String>,
    satellites: Vec<SatNumberTerm>,
    pdop: Option<f64>,
    hdop: Option<f64>,
    vdop: Option<f64>,
    system_id: Option<i64>,
    system: Option<String>,
}

#[derive(Debug, Clone, rustler::NifMap)]
struct GsvSatelliteTerm {
    sat_number: Option<SatNumberTerm>,
    elevation_deg: Option<i64>,
    azimuth_deg: Option<i64>,
    cn0_db_hz: Option<i64>,
}

#[derive(Debug, Clone, rustler::NifMap)]
struct GsvTerm {
    total_messages: i64,
    message_number: i64,
    satellites_in_view: Option<i64>,
    satellites: Vec<GsvSatelliteTerm>,
    signal: Option<SignalTerm>,
}

#[derive(Debug, Clone, rustler::NifMap)]
struct GstTerm {
    time: Option<TimeTerm>,
    rms_range_residual_m: Option<f64>,
    semi_major_error_m: Option<f64>,
    semi_minor_error_m: Option<f64>,
    orientation_deg: Option<f64>,
    latitude_sigma_m: Option<f64>,
    longitude_sigma_m: Option<f64>,
    altitude_sigma_m: Option<f64>,
}

#[derive(Debug, Clone, rustler::NifMap)]
struct VtgTerm {
    course_true_deg: Option<f64>,
    course_magnetic_deg: Option<f64>,
    speed_kn: Option<f64>,
    speed_kmh: Option<f64>,
    faa_mode: Option<String>,
}

#[derive(Debug, Clone, rustler::NifMap)]
struct GllTerm {
    latitude: Option<CoordinateTerm>,
    longitude: Option<CoordinateTerm>,
    time: Option<TimeTerm>,
    status: Option<String>,
    faa_mode: Option<String>,
}

#[derive(Debug, Clone, rustler::NifMap)]
struct ZdaTerm {
    time: Option<TimeTerm>,
    date: Option<DateTerm>,
    local_zone_hours: Option<i64>,
    local_zone_minutes: Option<i64>,
}

#[derive(Debug, Clone, rustler::NifMap)]
struct SentenceTerm {
    talker: String,
    system: Option<String>,
    kind: String,
    gga: Option<GgaTerm>,
    rmc: Option<RmcTerm>,
    gsa: Option<GsaTerm>,
    gsv: Option<GsvTerm>,
    gst: Option<GstTerm>,
    vtg: Option<VtgTerm>,
    gll: Option<GllTerm>,
    zda: Option<ZdaTerm>,
}

#[derive(Debug, Clone, rustler::NifMap)]
struct GsaEntryTerm {
    system: Option<String>,
    gsa: GsaTerm,
}

#[derive(Debug, Clone, rustler::NifMap)]
struct GsvGroupTerm {
    talker: String,
    system: Option<String>,
    signal: Option<SignalTerm>,
    claimed_in_view: Option<i64>,
    satellites: Vec<GsvSatelliteTerm>,
    complete: bool,
}

#[derive(Debug, Clone, rustler::NifMap)]
struct SnapshotTerm {
    time_of_day: Option<TimeTerm>,
    date: Option<DateTerm>,
    gga: Option<GgaTerm>,
    rmc: Option<RmcTerm>,
    gll: Option<GllTerm>,
    gst: Option<GstTerm>,
    vtg: Option<VtgTerm>,
    zda: Option<ZdaTerm>,
    gsa: Vec<GsaEntryTerm>,
    gsv: Vec<GsvGroupTerm>,
    sentence_count: i64,
    diagnostics: DiagnosticsTerm,
    position_geodetic: Option<(f64, f64, f64)>,
    pdop: Option<f64>,
    hdop: Option<f64>,
    vdop: Option<f64>,
    used_satellites: Vec<SatNumberTerm>,
    satellites_in_view: i64,
}

#[derive(Debug, Clone, rustler::NifMap)]
struct ParsedSentenceTerm {
    sentence: SentenceTerm,
    diagnostics: DiagnosticsTerm,
}

#[derive(Debug, Clone, rustler::NifMap)]
struct ParsedLogTerm {
    sentences: Vec<SentenceTerm>,
    diagnostics: DiagnosticsTerm,
}

#[derive(Debug, Clone, rustler::NifMap)]
struct EpochLogTerm {
    sentences: Vec<SentenceTerm>,
    epochs: Vec<SnapshotTerm>,
    diagnostics: DiagnosticsTerm,
}

#[derive(Debug, Clone, rustler::NifMap)]
struct ChunkOutputTerm {
    snapshots: Vec<SnapshotTerm>,
    sentences: Vec<SentenceTerm>,
    diagnostics: DiagnosticsTerm,
}

#[derive(Debug, Clone, rustler::NifMap)]
struct GgaWriteTerm {
    talker: String,
    time_seconds_of_day: Option<f64>,
    latitude_deg: Option<f64>,
    longitude_deg: Option<f64>,
    coordinate_decimals: i64,
    quality: Option<i64>,
    satellites_used: Option<i64>,
    hdop: Option<f64>,
    altitude_msl_m: Option<f64>,
    geoid_separation_m: Option<f64>,
    differential_age_s: Option<f64>,
    differential_station_id: Option<i64>,
}

fn record_ref_term(at: RecordRef) -> RecordRefTerm {
    RecordRefTerm {
        line: at.line.map(|value| value as u64),
        record_index: at.record_index.map(|value| value as u64),
        satellite: at.satellite,
    }
}

#[cfg(test)]
mod diagnostic_mapping_tests {
    use super::*;

    #[test]
    fn record_reference_indices_remain_lossless_u64_values() {
        let mapped = record_ref_term(RecordRef {
            line: Some(usize::MAX),
            record_index: Some(usize::MAX),
            satellite: None,
        });
        assert_eq!(mapped.line, Some(usize::MAX as u64));
        assert_eq!(mapped.record_index, Some(usize::MAX as u64));
    }

    #[test]
    fn every_field_error_variant_retains_its_typed_values() {
        let cases = [
            FieldError::Missing { field: "missing" },
            FieldError::NonFinite { field: "finite" },
            FieldError::NotPositive { field: "positive" },
            FieldError::Negative {
                field: "nonnegative",
            },
            FieldError::OutOfRange {
                field: "range",
                min: 1.0,
                max: 4.0,
                upper_inclusive: false,
            },
            FieldError::FloatParse {
                field: "float",
                value: "nan-token".to_string(),
            },
            FieldError::IntParse {
                field: "integer",
                value: "wide-token".to_string(),
            },
            FieldError::InvalidCivilDate {
                field: "date",
                year: i64::MAX,
                month: i64::MIN,
                day: 9_007_199_254_740_993,
            },
            FieldError::InvalidCivilTime {
                field: "time",
                hour: 25,
                minute: 61,
                second: 62.5,
            },
        ];
        let mapped: Vec<_> = cases.into_iter().map(field_error_term).collect();
        assert_eq!(
            mapped
                .iter()
                .map(|error| error.kind.as_str())
                .collect::<Vec<_>>(),
            vec![
                "missing",
                "non_finite",
                "not_positive",
                "negative",
                "out_of_range",
                "float_parse",
                "int_parse",
                "invalid_civil_date",
                "invalid_civil_time",
            ]
        );
        assert_eq!(mapped[4].min, Some(1.0));
        assert_eq!(mapped[4].max, Some(4.0));
        assert_eq!(mapped[4].upper_inclusive, Some(false));
        assert_eq!(mapped[5].value.as_deref(), Some("nan-token"));
        assert_eq!(mapped[6].value.as_deref(), Some("wide-token"));
        assert_eq!(mapped[7].year, Some(i64::MAX));
        assert_eq!(mapped[7].month, Some(i64::MIN));
        assert_eq!(mapped[7].day, Some(9_007_199_254_740_993));
        assert_eq!(mapped[8].hour, Some(25));
        assert_eq!(mapped[8].minute, Some(61));
        assert_eq!(mapped[8].second, Some(62.5));

        let non_finite_bounds = field_error_term(FieldError::OutOfRange {
            field: "non-finite bounds",
            min: f64::NAN,
            max: f64::INFINITY,
            upper_inclusive: false,
        });
        assert!(non_finite_bounds.min.unwrap().is_nan());
        assert!(non_finite_bounds.max.unwrap().is_infinite());
    }

    #[test]
    fn every_skip_reason_retains_its_variant_and_payload() {
        let cases = [
            SkipReason::UnrepresentableSatellite,
            SkipReason::UnsupportedRecordType("unsupported sentence"),
            SkipReason::MalformedField(FieldError::Missing { field: "required" }),
            SkipReason::OutOfRangeEpoch,
            SkipReason::Truncated,
            SkipReason::UnsupportedUnit("furlongs".to_string()),
            SkipReason::UnknownBlock("custom block".to_string()),
            SkipReason::InconsistentRecord("invalid input"),
        ];
        let mapped: Vec<_> = cases.into_iter().map(skip_reason).collect();
        assert_eq!(
            mapped
                .iter()
                .map(|entry| entry.reason_kind.as_str())
                .collect::<Vec<_>>(),
            vec![
                "unrepresentable_satellite",
                "unsupported_record_type",
                "malformed_field",
                "out_of_range_epoch",
                "truncated",
                "unsupported_unit",
                "unknown_block",
                "inconsistent_record",
            ]
        );
        assert_eq!(
            mapped[1].record_type.as_deref(),
            Some("unsupported sentence")
        );
        assert_eq!(
            mapped[2].cause.as_ref().map(|cause| cause.field.as_str()),
            Some("required")
        );
        assert_eq!(mapped[5].unit.as_deref(), Some("furlongs"));
        assert_eq!(mapped[6].block.as_deref(), Some("custom block"));
        assert_eq!(
            mapped[7].inconsistent_reason.as_deref(),
            Some("invalid input")
        );
    }
}

fn field_error_term(error: FieldError) -> FieldErrorTerm {
    let mut term = FieldErrorTerm {
        kind: String::new(),
        field: String::new(),
        min: None,
        max: None,
        upper_inclusive: None,
        value: None,
        year: None,
        month: None,
        day: None,
        hour: None,
        minute: None,
        second: None,
    };
    match error {
        FieldError::Missing { field } => {
            term.kind = "missing".to_string();
            term.field = field.to_string();
        }
        FieldError::NonFinite { field } => {
            term.kind = "non_finite".to_string();
            term.field = field.to_string();
        }
        FieldError::NotPositive { field } => {
            term.kind = "not_positive".to_string();
            term.field = field.to_string();
        }
        FieldError::Negative { field } => {
            term.kind = "negative".to_string();
            term.field = field.to_string();
        }
        FieldError::OutOfRange {
            field,
            min,
            max,
            upper_inclusive,
        } => {
            term.kind = "out_of_range".to_string();
            term.field = field.to_string();
            term.min = Some(min);
            term.max = Some(max);
            term.upper_inclusive = Some(upper_inclusive);
        }
        FieldError::FloatParse { field, value } => {
            term.kind = "float_parse".to_string();
            term.field = field.to_string();
            term.value = Some(value);
        }
        FieldError::IntParse { field, value } => {
            term.kind = "int_parse".to_string();
            term.field = field.to_string();
            term.value = Some(value);
        }
        FieldError::InvalidCivilDate {
            field,
            year,
            month,
            day,
        } => {
            term.kind = "invalid_civil_date".to_string();
            term.field = field.to_string();
            term.year = Some(year);
            term.month = Some(month);
            term.day = Some(day);
        }
        FieldError::InvalidCivilTime {
            field,
            hour,
            minute,
            second,
        } => {
            term.kind = "invalid_civil_time".to_string();
            term.field = field.to_string();
            term.hour = Some(hour);
            term.minute = Some(minute);
            term.second = Some(second);
        }
    }
    term
}

struct SkipReasonTerms {
    reason: String,
    detail: Option<String>,
    reason_kind: String,
    record_type: Option<String>,
    unit: Option<String>,
    block: Option<String>,
    inconsistent_reason: Option<String>,
    cause: Option<FieldErrorTerm>,
}

fn skip_reason(reason: SkipReason) -> SkipReasonTerms {
    match reason {
        SkipReason::UnrepresentableSatellite => SkipReasonTerms {
            reason: "unrepresentable_satellite".to_string(),
            detail: None,
            reason_kind: "unrepresentable_satellite".to_string(),
            record_type: None,
            unit: None,
            block: None,
            inconsistent_reason: None,
            cause: None,
        },
        SkipReason::UnsupportedRecordType(kind) => SkipReasonTerms {
            reason: "unsupported_record_type".to_string(),
            detail: Some(kind.to_string()),
            reason_kind: "unsupported_record_type".to_string(),
            record_type: Some(kind.to_string()),
            unit: None,
            block: None,
            inconsistent_reason: None,
            cause: None,
        },
        SkipReason::MalformedField(error) => {
            let detail = Some(format!("{}: {}", error.field(), error.reason()));
            let cause = field_error_term(error);
            SkipReasonTerms {
                reason: "malformed_field".to_string(),
                detail,
                reason_kind: "malformed_field".to_string(),
                record_type: None,
                unit: None,
                block: None,
                inconsistent_reason: None,
                cause: Some(cause),
            }
        }
        SkipReason::OutOfRangeEpoch => SkipReasonTerms {
            reason: "out_of_range_epoch".to_string(),
            detail: None,
            reason_kind: "out_of_range_epoch".to_string(),
            record_type: None,
            unit: None,
            block: None,
            inconsistent_reason: None,
            cause: None,
        },
        SkipReason::Truncated => SkipReasonTerms {
            reason: "truncated".to_string(),
            detail: None,
            reason_kind: "truncated".to_string(),
            record_type: None,
            unit: None,
            block: None,
            inconsistent_reason: None,
            cause: None,
        },
        SkipReason::UnsupportedUnit(unit) => SkipReasonTerms {
            reason: "unsupported_unit".to_string(),
            detail: Some(unit.clone()),
            reason_kind: "unsupported_unit".to_string(),
            record_type: None,
            unit: Some(unit),
            block: None,
            inconsistent_reason: None,
            cause: None,
        },
        SkipReason::UnknownBlock(block) => SkipReasonTerms {
            reason: "unknown_block".to_string(),
            detail: Some(block.clone()),
            reason_kind: "unknown_block".to_string(),
            record_type: None,
            unit: None,
            block: Some(block),
            inconsistent_reason: None,
            cause: None,
        },
        SkipReason::InconsistentRecord(reason) => SkipReasonTerms {
            reason: "inconsistent_record".to_string(),
            detail: Some(reason.to_string()),
            reason_kind: "inconsistent_record".to_string(),
            record_type: None,
            unit: None,
            block: None,
            inconsistent_reason: Some(reason.to_string()),
            cause: None,
        },
    }
}

fn warning_kind(kind: WarningKind) -> String {
    match kind {
        WarningKind::Checksum => "checksum",
        WarningKind::Clamped => "clamped",
        WarningKind::Degraded => "degraded",
        WarningKind::Mismatch => "mismatch",
        WarningKind::Overlap => "overlap",
        WarningKind::MissingMetadata => "missing_metadata",
    }
    .to_string()
}

pub(crate) fn diagnostics_term(diagnostics: Diagnostics) -> DiagnosticsTerm {
    DiagnosticsTerm {
        skips: diagnostics
            .skips
            .into_iter()
            .map(|skip| {
                let mapped = skip_reason(skip.reason);
                SkipTerm {
                    at: record_ref_term(skip.at),
                    reason: mapped.reason,
                    detail: mapped.detail,
                    reason_kind: mapped.reason_kind,
                    record_type: mapped.record_type,
                    unit: mapped.unit,
                    block: mapped.block,
                    inconsistent_reason: mapped.inconsistent_reason,
                    cause: mapped.cause,
                }
            })
            .collect(),
        warnings: diagnostics
            .warnings
            .into_iter()
            .map(|warning| WarningTerm {
                at: record_ref_term(warning.at),
                kind: warning_kind(warning.kind),
            })
            .collect(),
    }
}

fn system_term(system: GnssSystem) -> String {
    system.letter().to_string()
}

fn talker_term(talker: NmeaTalker) -> String {
    talker
        .code()
        .map(|code| String::from_utf8_lossy(&code).into_owned())
        .unwrap_or_else(|_| "??".to_string())
}

fn time_term(time: NmeaTime) -> TimeTerm {
    let seconds_of_day = civil::second_of_day(
        i32::from(time.hour),
        i32::from(time.minute),
        f64::from(time.second),
    ) + f64::from(time.nanos) * 1.0e-9;
    TimeTerm {
        hour: i64::from(time.hour),
        minute: i64::from(time.minute),
        second: i64::from(time.second),
        nanos: i64::from(time.nanos),
        decimals: i64::from(time.decimals),
        seconds_of_day,
    }
}

fn date_term(date: NmeaDate) -> DateTerm {
    DateTerm {
        year: i64::from(date.year),
        month: i64::from(date.month),
        day: i64::from(date.day),
    }
}

fn coordinate_term(coordinate: NmeaCoordinate) -> CoordinateTerm {
    CoordinateTerm {
        degrees: i64::from(coordinate.degrees),
        minutes_scaled: coordinate.minutes_scaled as i64,
        decimals: i64::from(coordinate.decimals),
        negative: coordinate.negative,
        degrees_float: coordinate.degrees_f64(),
        radians: coordinate.radians(),
    }
}

fn sat_number_term(sat: NmeaSatNumber) -> SatNumberTerm {
    SatNumberTerm {
        raw: i64::from(sat.raw),
        satellite_id: sat.resolved.map(|id| id.to_string()),
    }
}

fn signal_term(signal: NmeaSignalId) -> SignalTerm {
    SignalTerm {
        system: signal.system.map(system_term),
        id: i64::from(signal.id),
    }
}

fn char_term(value: char) -> String {
    value.to_string()
}

fn rmc_status(status: RmcStatus) -> String {
    match status {
        RmcStatus::Valid => "valid".to_string(),
        RmcStatus::Warning => "warning".to_string(),
        RmcStatus::Other(value) => format!("other:{value}"),
    }
}

fn gsa_selection_mode(mode: GsaSelectionMode) -> String {
    match mode {
        GsaSelectionMode::Manual => "manual".to_string(),
        GsaSelectionMode::Automatic => "automatic".to_string(),
        GsaSelectionMode::Other(value) => format!("other:{value}"),
    }
}

fn gsa_fix_mode(mode: GsaFixMode) -> String {
    match mode {
        GsaFixMode::None => "none".to_string(),
        GsaFixMode::TwoD => "two_d".to_string(),
        GsaFixMode::ThreeD => "three_d".to_string(),
        GsaFixMode::Other(value) => format!("other:{value}"),
    }
}

fn gga_term(gga: Gga) -> GgaTerm {
    GgaTerm {
        time: gga.time.map(time_term),
        latitude: gga.latitude.map(coordinate_term),
        longitude: gga.longitude.map(coordinate_term),
        quality: gga.quality.map(|quality| i64::from(quality.value())),
        satellites_used: gga.satellites_used.map(i64::from),
        hdop: gga.hdop,
        altitude_msl_m: gga.altitude_msl_m,
        geoid_separation_m: gga.geoid_separation_m,
        differential_age_s: gga.differential_age_s,
        differential_station_id: gga.differential_station_id.map(i64::from),
    }
}

fn rmc_term(rmc: Rmc) -> RmcTerm {
    RmcTerm {
        time: rmc.time.map(time_term),
        status: rmc.status.map(rmc_status),
        latitude: rmc.latitude.map(coordinate_term),
        longitude: rmc.longitude.map(coordinate_term),
        speed_over_ground_kn: rmc.speed_over_ground_kn,
        course_over_ground_deg: rmc.course_over_ground_deg,
        date: rmc.date.map(date_term),
        magnetic_variation_deg: rmc.magnetic_variation_deg,
        faa_mode: rmc.faa_mode.map(char_term),
        navigational_status: rmc.navigational_status.map(char_term),
    }
}

fn gsa_term(gsa: Gsa) -> GsaTerm {
    GsaTerm {
        selection_mode: gsa.selection_mode.map(gsa_selection_mode),
        fix_mode: gsa.fix_mode.map(gsa_fix_mode),
        satellites: gsa.satellites.into_iter().map(sat_number_term).collect(),
        pdop: gsa.pdop,
        hdop: gsa.hdop,
        vdop: gsa.vdop,
        system_id: gsa.system_id.map(i64::from),
        system: gsa.system.map(system_term),
    }
}

fn gsv_satellite_term(satellite: GsvSatellite) -> GsvSatelliteTerm {
    GsvSatelliteTerm {
        sat_number: satellite.sat_number.map(sat_number_term),
        elevation_deg: satellite.elevation_deg.map(i64::from),
        azimuth_deg: satellite.azimuth_deg.map(i64::from),
        cn0_db_hz: satellite.cn0_db_hz.map(i64::from),
    }
}

fn gsv_term(gsv: Gsv) -> GsvTerm {
    GsvTerm {
        total_messages: i64::from(gsv.total_messages),
        message_number: i64::from(gsv.message_number),
        satellites_in_view: gsv.satellites_in_view.map(i64::from),
        satellites: gsv.satellites.into_iter().map(gsv_satellite_term).collect(),
        signal: gsv.signal.map(signal_term),
    }
}

fn gst_term(gst: Gst) -> GstTerm {
    GstTerm {
        time: gst.time.map(time_term),
        rms_range_residual_m: gst.rms_range_residual_m,
        semi_major_error_m: gst.semi_major_error_m,
        semi_minor_error_m: gst.semi_minor_error_m,
        orientation_deg: gst.orientation_deg,
        latitude_sigma_m: gst.latitude_sigma_m,
        longitude_sigma_m: gst.longitude_sigma_m,
        altitude_sigma_m: gst.altitude_sigma_m,
    }
}

fn vtg_term(vtg: Vtg) -> VtgTerm {
    VtgTerm {
        course_true_deg: vtg.course_true_deg,
        course_magnetic_deg: vtg.course_magnetic_deg,
        speed_kn: vtg.speed_kn,
        speed_kmh: vtg.speed_kmh,
        faa_mode: vtg.faa_mode.map(char_term),
    }
}

fn gll_term(gll: Gll) -> GllTerm {
    GllTerm {
        latitude: gll.latitude.map(coordinate_term),
        longitude: gll.longitude.map(coordinate_term),
        time: gll.time.map(time_term),
        status: gll.status.map(rmc_status),
        faa_mode: gll.faa_mode.map(char_term),
    }
}

fn zda_term(zda: Zda) -> ZdaTerm {
    ZdaTerm {
        time: zda.time.map(time_term),
        date: zda.date.map(date_term),
        local_zone_hours: zda.local_zone_hours.map(i64::from),
        local_zone_minutes: zda.local_zone_minutes.map(i64::from),
    }
}

fn sentence_term(sentence: NmeaSentence) -> SentenceTerm {
    let talker = sentence.talker;
    let system = talker.system().map(system_term);
    match sentence.body {
        NmeaBody::Gga(gga) => SentenceTerm {
            talker: talker_term(talker),
            system,
            kind: "gga".to_string(),
            gga: Some(gga_term(gga)),
            rmc: None,
            gsa: None,
            gsv: None,
            gst: None,
            vtg: None,
            gll: None,
            zda: None,
        },
        NmeaBody::Rmc(rmc) => SentenceTerm {
            talker: talker_term(talker),
            system,
            kind: "rmc".to_string(),
            gga: None,
            rmc: Some(rmc_term(rmc)),
            gsa: None,
            gsv: None,
            gst: None,
            vtg: None,
            gll: None,
            zda: None,
        },
        NmeaBody::Gsa(gsa) => SentenceTerm {
            talker: talker_term(talker),
            system,
            kind: "gsa".to_string(),
            gga: None,
            rmc: None,
            gsa: Some(gsa_term(gsa)),
            gsv: None,
            gst: None,
            vtg: None,
            gll: None,
            zda: None,
        },
        NmeaBody::Gsv(gsv) => SentenceTerm {
            talker: talker_term(talker),
            system,
            kind: "gsv".to_string(),
            gga: None,
            rmc: None,
            gsa: None,
            gsv: Some(gsv_term(gsv)),
            gst: None,
            vtg: None,
            gll: None,
            zda: None,
        },
        NmeaBody::Gst(gst) => SentenceTerm {
            talker: talker_term(talker),
            system,
            kind: "gst".to_string(),
            gga: None,
            rmc: None,
            gsa: None,
            gsv: None,
            gst: Some(gst_term(gst)),
            vtg: None,
            gll: None,
            zda: None,
        },
        NmeaBody::Vtg(vtg) => SentenceTerm {
            talker: talker_term(talker),
            system,
            kind: "vtg".to_string(),
            gga: None,
            rmc: None,
            gsa: None,
            gsv: None,
            gst: None,
            vtg: Some(vtg_term(vtg)),
            gll: None,
            zda: None,
        },
        NmeaBody::Gll(gll) => SentenceTerm {
            talker: talker_term(talker),
            system,
            kind: "gll".to_string(),
            gga: None,
            rmc: None,
            gsa: None,
            gsv: None,
            gst: None,
            vtg: None,
            gll: Some(gll_term(gll)),
            zda: None,
        },
        NmeaBody::Zda(zda) => SentenceTerm {
            talker: talker_term(talker),
            system,
            kind: "zda".to_string(),
            gga: None,
            rmc: None,
            gsa: None,
            gsv: None,
            gst: None,
            vtg: None,
            gll: None,
            zda: Some(zda_term(zda)),
        },
    }
}

fn gsa_entry_term(entry: GsaEntry) -> GsaEntryTerm {
    GsaEntryTerm {
        system: entry.system.map(system_term),
        gsa: gsa_term(entry.gsa),
    }
}

fn gsv_group_term(group: GsvGroup) -> GsvGroupTerm {
    GsvGroupTerm {
        talker: talker_term(group.talker),
        system: group.talker.system().map(system_term),
        signal: group.signal.map(signal_term),
        claimed_in_view: group.claimed_in_view.map(i64::from),
        satellites: group
            .satellites
            .into_iter()
            .map(gsv_satellite_term)
            .collect(),
        complete: group.complete,
    }
}

fn snapshot_term(snapshot: EpochSnapshot) -> SnapshotTerm {
    let position_geodetic = snapshot
        .position()
        .map(|position| (position.lat_rad, position.lon_rad, position.height_m));
    let pdop = snapshot.pdop();
    let hdop = snapshot.hdop();
    let vdop = snapshot.vdop();
    let used_satellites = snapshot
        .used_satellites()
        .copied()
        .map(sat_number_term)
        .collect();
    let satellites_in_view = snapshot.satellites_in_view() as i64;

    SnapshotTerm {
        time_of_day: snapshot.time_of_day.map(time_term),
        date: snapshot.date.map(date_term),
        gga: snapshot.gga.map(gga_term),
        rmc: snapshot.rmc.map(rmc_term),
        gll: snapshot.gll.map(gll_term),
        gst: snapshot.gst.map(gst_term),
        vtg: snapshot.vtg.map(vtg_term),
        zda: snapshot.zda.map(zda_term),
        gsa: snapshot.gsa.into_iter().map(gsa_entry_term).collect(),
        gsv: snapshot.gsv.into_iter().map(gsv_group_term).collect(),
        sentence_count: snapshot.sentence_count as i64,
        diagnostics: diagnostics_term(snapshot.diagnostics),
        position_geodetic,
        pdop,
        hdop,
        vdop,
        used_satellites,
        satellites_in_view,
    }
}

fn chunk_output_term(output: NmeaChunkOutput) -> ChunkOutputTerm {
    ChunkOutputTerm {
        snapshots: output.snapshots.into_iter().map(snapshot_term).collect(),
        sentences: output.sentences.into_iter().map(sentence_term).collect(),
        diagnostics: diagnostics_term(output.diagnostics),
    }
}

fn gga_quality(value: i64) -> Result<GgaQuality, NmeaError> {
    if !(0..=255).contains(&value) {
        return Err(NmeaError::InvalidInput {
            field: "quality",
            reason: "must fit in u8",
        });
    }
    Ok(match value as u8 {
        0 => GgaQuality::Invalid,
        1 => GgaQuality::GpsSps,
        2 => GgaQuality::Differential,
        3 => GgaQuality::Pps,
        4 => GgaQuality::RtkFixed,
        5 => GgaQuality::RtkFloat,
        6 => GgaQuality::Estimated,
        7 => GgaQuality::Manual,
        8 => GgaQuality::Simulator,
        other => GgaQuality::Other(other),
    })
}

fn option_u8(value: Option<i64>, field: &'static str) -> Result<Option<u8>, NmeaError> {
    value
        .map(|value| {
            u8::try_from(value).map_err(|_| NmeaError::InvalidInput {
                field,
                reason: "must fit in u8",
            })
        })
        .transpose()
}

fn option_u16(value: Option<i64>, field: &'static str) -> Result<Option<u16>, NmeaError> {
    value
        .map(|value| {
            u16::try_from(value).map_err(|_| NmeaError::InvalidInput {
                field,
                reason: "must fit in u16",
            })
        })
        .transpose()
}

fn build_gga(term: GgaWriteTerm) -> Result<(NmeaTalker, Gga), NmeaError> {
    if term.talker.len() != 2 || !term.talker.is_ascii() {
        return Err(NmeaError::InvalidInput {
            field: "talker",
            reason: "must be a two-character ASCII talker",
        });
    }
    let coordinate_decimals =
        u8::try_from(term.coordinate_decimals).map_err(|_| NmeaError::InvalidInput {
            field: "coordinate_decimals",
            reason: "must fit in u8",
        })?;
    let latitude = term
        .latitude_deg
        .map(|value| NmeaCoordinate::from_degrees(value, true, coordinate_decimals))
        .transpose()?;
    let longitude = term
        .longitude_deg
        .map(|value| NmeaCoordinate::from_degrees(value, false, coordinate_decimals))
        .transpose()?;
    let quality = term.quality.map(gga_quality).transpose()?;

    Ok((
        NmeaTalker::parse(&term.talker),
        Gga {
            time: term
                .time_seconds_of_day
                .map(NmeaTime::from_seconds_of_day_floor_centis)
                .transpose()?,
            latitude,
            longitude,
            quality,
            satellites_used: option_u8(term.satellites_used, "satellites_used")?,
            hdop: term.hdop,
            altitude_msl_m: term.altitude_msl_m,
            geoid_separation_m: term.geoid_separation_m,
            differential_age_s: term.differential_age_s,
            differential_station_id: option_u16(
                term.differential_station_id,
                "differential_station_id",
            )?,
        },
    ))
}

#[rustler::nif]
fn nmea_parse_sentence<'a>(env: Env<'a>, line: String) -> Term<'a> {
    match parse_sentence(&line) {
        Ok(parsed) => (
            atoms::ok(),
            ParsedSentenceTerm {
                sentence: sentence_term(parsed.value),
                diagnostics: diagnostics_term(parsed.diagnostics),
            },
        )
            .encode(env),
        Err(error) => (atoms::error(), error.to_string()).encode(env),
    }
}

#[rustler::nif(schedule = "DirtyCpu")]
fn nmea_parse<'a>(env: Env<'a>, text: String) -> Term<'a> {
    let parsed = parse_nmea_str(&text);
    (
        atoms::ok(),
        ParsedLogTerm {
            sentences: parsed
                .value
                .sentences
                .into_iter()
                .map(sentence_term)
                .collect(),
            diagnostics: diagnostics_term(parsed.diagnostics),
        },
    )
        .encode(env)
}

#[rustler::nif(schedule = "DirtyCpu")]
fn nmea_group_epochs<'a>(env: Env<'a>, text: String) -> Term<'a> {
    let parsed = parse_nmea_str(&text);
    let epochs = group_epochs(&parsed.value);
    (
        atoms::ok(),
        EpochLogTerm {
            sentences: parsed
                .value
                .sentences
                .into_iter()
                .map(sentence_term)
                .collect(),
            epochs: epochs.into_iter().map(snapshot_term).collect(),
            diagnostics: diagnostics_term(parsed.diagnostics),
        },
    )
        .encode(env)
}

#[rustler::nif]
fn nmea_accumulator_new<'a>(
    env: Env<'a>,
    date: Option<(i64, i64, i64)>,
    max_sentences_per_epoch: i64,
) -> Term<'a> {
    let accumulator = match date {
        Some((year, month, day)) => {
            let year = match u16::try_from(year) {
                Ok(value) => value,
                Err(_) => return (atoms::error(), "invalid NMEA date").encode(env),
            };
            let month = match u8::try_from(month) {
                Ok(value) => value,
                Err(_) => return (atoms::error(), "invalid NMEA date").encode(env),
            };
            let day = match u8::try_from(day) {
                Ok(value) => value,
                Err(_) => return (atoms::error(), "invalid NMEA date").encode(env),
            };
            match NmeaDate::new(year, month, day) {
                Ok(date) => NmeaAccumulator::with_date(date),
                Err(error) => return (atoms::error(), error.to_string()).encode(env),
            }
        }
        None => NmeaAccumulator::new(),
    };

    let accumulator = if max_sentences_per_epoch > 0 {
        accumulator.with_max_sentences_per_epoch(max_sentences_per_epoch as usize)
    } else {
        accumulator
    };

    (
        atoms::ok(),
        ResourceArc::new(NmeaAccumulatorResource {
            accumulator: Mutex::new(accumulator),
        }),
    )
        .encode(env)
}

#[rustler::nif(schedule = "DirtyCpu")]
fn nmea_accumulator_push<'a>(
    env: Env<'a>,
    handle: ResourceArc<NmeaAccumulatorResource>,
    bytes: Binary<'a>,
) -> Term<'a> {
    match handle.accumulator.lock() {
        Ok(mut accumulator) => {
            let output = accumulator.push_bytes(bytes.as_slice());
            (atoms::ok(), chunk_output_term(output)).encode(env)
        }
        Err(_) => (atoms::error(), "NMEA accumulator lock poisoned").encode(env),
    }
}

#[rustler::nif(schedule = "DirtyCpu")]
fn nmea_accumulator_finish<'a>(
    env: Env<'a>,
    handle: ResourceArc<NmeaAccumulatorResource>,
) -> Term<'a> {
    match handle.accumulator.lock() {
        Ok(mut accumulator) => {
            let snapshot = accumulator.finish().map(snapshot_term);
            (atoms::ok(), snapshot).encode(env)
        }
        Err(_) => (atoms::error(), "NMEA accumulator lock poisoned").encode(env),
    }
}

#[rustler::nif(schedule = "DirtyCpu")]
fn nmea_accumulator_finish_with_output<'a>(
    env: Env<'a>,
    handle: ResourceArc<NmeaAccumulatorResource>,
) -> Term<'a> {
    match handle.accumulator.lock() {
        Ok(mut accumulator) => {
            let output = accumulator.finish_with_output();
            (atoms::ok(), chunk_output_term(output)).encode(env)
        }
        Err(_) => (atoms::error(), "NMEA accumulator lock poisoned").encode(env),
    }
}

#[rustler::nif]
fn nmea_accumulator_retained_len(handle: ResourceArc<NmeaAccumulatorResource>) -> usize {
    handle
        .accumulator
        .lock()
        .map(|accumulator| accumulator.retained_len())
        .unwrap_or(0)
}

#[rustler::nif]
fn nmea_write_gga<'a>(env: Env<'a>, term: GgaWriteTerm) -> Term<'a> {
    match build_gga(term).and_then(|(talker, gga)| write_gga(talker, &gga)) {
        Ok(sentence) => (atoms::ok(), sentence).encode(env),
        Err(error) => (atoms::error(), error.to_string()).encode(env),
    }
}

// --- 4.7 NMEA extended message parsing and sentence writing -----------------

#[derive(Debug, Clone, rustler::NifMap)]
#[rustler(encode)]
struct GnsTerm<'a> {
    time: Option<TimeTerm>,
    latitude: Option<CoordinateTerm>,
    longitude: Option<CoordinateTerm>,
    mode_indicator: Vec<Term<'a>>,
    satellites_used: Option<i64>,
    hdop: Option<f64>,
    altitude_msl_m: Option<f64>,
    geoid_separation_m: Option<f64>,
    differential_age_s: Option<f64>,
    differential_station_id: Option<i64>,
    navigational_status: Option<String>,
}

#[derive(Debug, Clone, rustler::NifMap)]
#[rustler(encode)]
struct HdtTerm {
    heading_true_deg: Option<f64>,
}

#[derive(Debug, Clone, rustler::NifMap)]
#[rustler(encode)]
struct ThsTerm<'a> {
    heading_true_deg: Option<f64>,
    mode: Option<Term<'a>>,
}

#[derive(Debug, Clone, rustler::NifMap)]
#[rustler(encode)]
struct RotTerm {
    rate_of_turn_deg_min: Option<f64>,
    status: Option<String>,
}

#[derive(Debug, Clone, rustler::NifMap)]
#[rustler(encode)]
struct ProprietaryTerm<'a> {
    talker: String,
    fields: Vec<String>,
    checksum: Term<'a>,
    manufacturer_id: Option<String>,
    sentence_code: String,
}

#[derive(Debug, Clone, rustler::NifMap)]
#[rustler(encode)]
struct MessageTerm<'a> {
    talker: Option<String>,
    system: Option<String>,
    checksum: Term<'a>,
    kind: String,
    gga: Option<GgaTerm>,
    rmc: Option<RmcTerm>,
    gsa: Option<GsaTerm>,
    gsv: Option<GsvTerm>,
    gst: Option<GstTerm>,
    vtg: Option<VtgTerm>,
    gll: Option<GllTerm>,
    zda: Option<ZdaTerm>,
    gns: Option<GnsTerm<'a>>,
    hdt: Option<HdtTerm>,
    ths: Option<ThsTerm<'a>>,
    rot: Option<RotTerm>,
    proprietary: Option<ProprietaryTerm<'a>>,
}

#[derive(Debug, Clone, rustler::NifMap)]
#[rustler(encode)]
struct ParsedMessageTerm<'a> {
    message: MessageTerm<'a>,
    diagnostics: DiagnosticsTerm,
}

#[derive(Debug, Clone, rustler::NifMap)]
#[rustler(encode)]
struct ParsedMessageLogTerm<'a> {
    messages: Vec<MessageTerm<'a>>,
    diagnostics: DiagnosticsTerm,
}

fn encode_checksum<'a>(env: Env<'a>, checksum: NmeaChecksumState) -> Term<'a> {
    match checksum {
        NmeaChecksumState::Valid(byte) => (atoms::valid(), u64::from(byte)).encode(env),
        NmeaChecksumState::Missing { computed } => {
            (atoms::missing(), u64::from(computed)).encode(env)
        }
        other => (atoms::missing(), u64::from(other.checksum_byte())).encode(env),
    }
}

fn encode_gns_mode<'a>(env: Env<'a>, mode: GnsMode) -> Term<'a> {
    match mode {
        GnsMode::NoFix => atoms::no_fix().encode(env),
        GnsMode::Autonomous => atoms::autonomous().encode(env),
        GnsMode::Differential => atoms::differential().encode(env),
        GnsMode::Precise => atoms::precise().encode(env),
        GnsMode::RtkFixed => atoms::rtk_fixed().encode(env),
        GnsMode::RtkFloat => atoms::rtk_float().encode(env),
        GnsMode::Estimated => atoms::estimated().encode(env),
        GnsMode::Manual => atoms::manual().encode(env),
        GnsMode::Simulator => atoms::simulator().encode(env),
        GnsMode::Other(ch) => (atoms::other(), ch.to_string()).encode(env),
        other => (atoms::other(), other.as_char().to_string()).encode(env),
    }
}

fn encode_ths_mode<'a>(env: Env<'a>, mode: ThsMode) -> Term<'a> {
    match mode {
        ThsMode::Autonomous => atoms::autonomous().encode(env),
        ThsMode::Estimated => atoms::estimated().encode(env),
        ThsMode::Manual => atoms::manual().encode(env),
        ThsMode::Simulator => atoms::simulator().encode(env),
        ThsMode::Invalid => atoms::invalid().encode(env),
        ThsMode::Other(ch) => (atoms::other(), ch.to_string()).encode(env),
        other => (atoms::other(), other.as_char().to_string()).encode(env),
    }
}

fn gns_term<'a>(env: Env<'a>, gns: Gns) -> GnsTerm<'a> {
    GnsTerm {
        time: gns.time.map(time_term),
        latitude: gns.latitude.map(coordinate_term),
        longitude: gns.longitude.map(coordinate_term),
        mode_indicator: gns
            .mode_indicator
            .into_iter()
            .map(|mode| encode_gns_mode(env, mode))
            .collect(),
        satellites_used: gns.satellites_used.map(i64::from),
        hdop: gns.hdop,
        altitude_msl_m: gns.altitude_msl_m,
        geoid_separation_m: gns.geoid_separation_m,
        differential_age_s: gns.differential_age_s,
        differential_station_id: gns.differential_station_id.map(i64::from),
        navigational_status: gns.navigational_status.map(char_term),
    }
}

fn hdt_term(hdt: Hdt) -> HdtTerm {
    HdtTerm {
        heading_true_deg: hdt.heading_true_deg,
    }
}

fn ths_term<'a>(env: Env<'a>, ths: Ths) -> ThsTerm<'a> {
    ThsTerm {
        heading_true_deg: ths.heading_true_deg,
        mode: ths.mode.map(|m| encode_ths_mode(env, m)),
    }
}

fn rot_term(rot: Rot) -> RotTerm {
    RotTerm {
        rate_of_turn_deg_min: rot.rate_of_turn_deg_min,
        status: rot.status.map(rmc_status),
    }
}

fn proprietary_term<'a>(env: Env<'a>, prop: ProprietarySentence) -> ProprietaryTerm<'a> {
    let manufacturer_id = prop.manufacturer_id().map(str::to_string);
    let sentence_code = prop.sentence_code().to_string();
    let checksum = encode_checksum(env, prop.checksum);
    ProprietaryTerm {
        talker: prop.talker,
        fields: prop.fields,
        checksum,
        manufacturer_id,
        sentence_code,
    }
}

fn message_term<'a>(env: Env<'a>, message: NmeaMessage) -> MessageTerm<'a> {
    let talker = message.talker.map(talker_term);
    let system = message.talker.and_then(NmeaTalker::system).map(system_term);
    let checksum = encode_checksum(env, message.checksum);
    let mut term = MessageTerm {
        talker,
        system,
        checksum,
        kind: String::new(),
        gga: None,
        rmc: None,
        gsa: None,
        gsv: None,
        gst: None,
        vtg: None,
        gll: None,
        zda: None,
        gns: None,
        hdt: None,
        ths: None,
        rot: None,
        proprietary: None,
    };
    match message.body {
        NmeaMessageBody::Gga(v) => {
            term.kind = "gga".to_string();
            term.gga = Some(gga_term(v));
        }
        NmeaMessageBody::Rmc(v) => {
            term.kind = "rmc".to_string();
            term.rmc = Some(rmc_term(v));
        }
        NmeaMessageBody::Gsa(v) => {
            term.kind = "gsa".to_string();
            term.gsa = Some(gsa_term(v));
        }
        NmeaMessageBody::Gsv(v) => {
            term.kind = "gsv".to_string();
            term.gsv = Some(gsv_term(v));
        }
        NmeaMessageBody::Gst(v) => {
            term.kind = "gst".to_string();
            term.gst = Some(gst_term(v));
        }
        NmeaMessageBody::Vtg(v) => {
            term.kind = "vtg".to_string();
            term.vtg = Some(vtg_term(v));
        }
        NmeaMessageBody::Gll(v) => {
            term.kind = "gll".to_string();
            term.gll = Some(gll_term(v));
        }
        NmeaMessageBody::Zda(v) => {
            term.kind = "zda".to_string();
            term.zda = Some(zda_term(v));
        }
        NmeaMessageBody::Gns(v) => {
            term.kind = "gns".to_string();
            term.gns = Some(gns_term(env, v));
        }
        NmeaMessageBody::Hdt(v) => {
            term.kind = "hdt".to_string();
            term.hdt = Some(hdt_term(v));
        }
        NmeaMessageBody::Ths(v) => {
            term.kind = "ths".to_string();
            term.ths = Some(ths_term(env, v));
        }
        NmeaMessageBody::Rot(v) => {
            term.kind = "rot".to_string();
            term.rot = Some(rot_term(v));
        }
        NmeaMessageBody::Proprietary(v) => {
            term.kind = "proprietary".to_string();
            term.proprietary = Some(proprietary_term(env, v));
        }
        _ => {
            term.kind = "unknown".to_string();
        }
    }
    term
}

fn is_nil(term: Term<'_>) -> bool {
    term.decode::<Atom>()
        .is_ok_and(|atom| atom == rustler::types::atom::nil())
}

fn decode_opt_f64(term: Term<'_>, field: &'static str) -> Result<Option<f64>, NmeaError> {
    if is_nil(term) {
        return Ok(None);
    }
    if let Ok(v) = term.decode::<f64>() {
        return Ok(Some(v));
    }
    if let Ok(v) = term.decode::<i64>() {
        return Ok(Some(v as f64));
    }
    if let Ok(atom) = term.decode::<Atom>() {
        if atom == atoms::infinity() {
            return Ok(Some(f64::INFINITY));
        }
        if atom == atoms::neg_infinity() {
            return Ok(Some(f64::NEG_INFINITY));
        }
        if atom == atoms::nan() {
            return Ok(Some(f64::NAN));
        }
    }
    Err(NmeaError::InvalidInput {
        field,
        reason: "must be a number or nil",
    })
}

fn decode_talker(talker: &str) -> Result<NmeaTalker, NmeaError> {
    if talker.len() != 2 || !talker.is_ascii() {
        return Err(NmeaError::InvalidInput {
            field: "talker",
            reason: "must be a two-character ASCII talker",
        });
    }
    Ok(NmeaTalker::parse(talker))
}

fn decode_opt_char(value: Option<String>, field: &'static str) -> Result<Option<char>, NmeaError> {
    match value {
        None => Ok(None),
        Some(text) => {
            let mut chars = text.chars();
            match (chars.next(), chars.next()) {
                (Some(ch), None) => Ok(Some(ch)),
                _ => Err(NmeaError::InvalidInput {
                    field,
                    reason: "must be a single character",
                }),
            }
        }
    }
}

fn decode_opt_rmc_status(value: Option<String>) -> Result<Option<RmcStatus>, NmeaError> {
    match value {
        None => Ok(None),
        Some(text) => match text.as_str() {
            "valid" | "A" => Ok(Some(RmcStatus::Valid)),
            "warning" | "V" => Ok(Some(RmcStatus::Warning)),
            rest => {
                let raw = rest.strip_prefix("other:").unwrap_or(rest);
                let mut chars = raw.chars();
                match (chars.next(), chars.next()) {
                    (Some(ch), None) => Ok(Some(RmcStatus::Other(ch))),
                    _ => Err(NmeaError::InvalidInput {
                        field: "status",
                        reason: "must be valid, warning, or a single character",
                    }),
                }
            }
        },
    }
}

fn decode_gns_mode_term(term: Term<'_>) -> Result<GnsMode, NmeaError> {
    if let Ok(atom) = term.decode::<Atom>() {
        if atom == atoms::no_fix() {
            return Ok(GnsMode::NoFix);
        }
        if atom == atoms::autonomous() {
            return Ok(GnsMode::Autonomous);
        }
        if atom == atoms::differential() {
            return Ok(GnsMode::Differential);
        }
        if atom == atoms::precise() {
            return Ok(GnsMode::Precise);
        }
        if atom == atoms::rtk_fixed() {
            return Ok(GnsMode::RtkFixed);
        }
        if atom == atoms::rtk_float() {
            return Ok(GnsMode::RtkFloat);
        }
        if atom == atoms::estimated() {
            return Ok(GnsMode::Estimated);
        }
        if atom == atoms::manual() {
            return Ok(GnsMode::Manual);
        }
        if atom == atoms::simulator() {
            return Ok(GnsMode::Simulator);
        }
    }
    if let Ok((tag, text)) = term.decode::<(Atom, String)>() {
        if tag == atoms::other() {
            let mut chars = text.chars();
            if let (Some(ch), None) = (chars.next(), chars.next()) {
                return Ok(GnsMode::Other(ch));
            }
        }
    }
    if let Ok(text) = term.decode::<String>() {
        let mut chars = text.chars();
        if let (Some(ch), None) = (chars.next(), chars.next()) {
            return Ok(GnsMode::from_char(ch));
        }
    }
    Err(NmeaError::InvalidInput {
        field: "mode_indicator",
        reason: "invalid GNS mode indicator",
    })
}

fn decode_opt_ths_mode_term(term: Term<'_>) -> Result<Option<ThsMode>, NmeaError> {
    if is_nil(term) {
        return Ok(None);
    }
    if let Ok(atom) = term.decode::<Atom>() {
        if atom == atoms::autonomous() {
            return Ok(Some(ThsMode::Autonomous));
        }
        if atom == atoms::estimated() {
            return Ok(Some(ThsMode::Estimated));
        }
        if atom == atoms::manual() {
            return Ok(Some(ThsMode::Manual));
        }
        if atom == atoms::simulator() {
            return Ok(Some(ThsMode::Simulator));
        }
        if atom == atoms::invalid() {
            return Ok(Some(ThsMode::Invalid));
        }
    }
    if let Ok((tag, text)) = term.decode::<(Atom, String)>() {
        if tag == atoms::other() {
            let mut chars = text.chars();
            if let (Some(ch), None) = (chars.next(), chars.next()) {
                return Ok(Some(ThsMode::Other(ch)));
            }
        }
    }
    if let Ok(text) = term.decode::<String>() {
        let mut chars = text.chars();
        if let (Some(ch), None) = (chars.next(), chars.next()) {
            return Ok(Some(ThsMode::from_char(ch)));
        }
    }
    Err(NmeaError::InvalidInput {
        field: "mode",
        reason: "invalid THS mode",
    })
}

#[derive(Debug, Clone, rustler::NifMap)]
struct TimeInputTerm {
    hour: i64,
    minute: i64,
    second: i64,
    nanos: i64,
    decimals: i64,
}

#[derive(Debug, Clone, rustler::NifMap)]
struct CoordinateInputTerm {
    degrees: i64,
    minutes_scaled: i64,
    decimals: i64,
    negative: bool,
}

fn decode_opt_time(
    time_term: Term<'_>,
    time_seconds_of_day: Term<'_>,
) -> Result<Option<NmeaTime>, NmeaError> {
    if !is_nil(time_term) {
        if let Ok(token) = time_term.decode::<String>() {
            return Ok(Some(NmeaTime::parse(&token)?));
        }
        if let Ok(input) = time_term.decode::<TimeInputTerm>() {
            let hour = u8::try_from(input.hour).map_err(|_| NmeaError::InvalidInput {
                field: "time",
                reason: "hour must fit in u8",
            })?;
            let minute = u8::try_from(input.minute).map_err(|_| NmeaError::InvalidInput {
                field: "time",
                reason: "minute must fit in u8",
            })?;
            let second = u8::try_from(input.second).map_err(|_| NmeaError::InvalidInput {
                field: "time",
                reason: "second must fit in u8",
            })?;
            let nanos = u32::try_from(input.nanos).map_err(|_| NmeaError::InvalidInput {
                field: "time",
                reason: "nanos must fit in u32",
            })?;
            let decimals = u8::try_from(input.decimals).map_err(|_| NmeaError::InvalidInput {
                field: "time",
                reason: "decimals must fit in u8",
            })?;
            return Ok(Some(NmeaTime {
                hour,
                minute,
                second,
                nanos,
                decimals,
            }));
        }
        return Err(NmeaError::InvalidInput {
            field: "time",
            reason: "must be an NMEA time map, HHMMSS[.ss] string, or nil",
        });
    }
    decode_opt_f64(time_seconds_of_day, "time_seconds_of_day")?
        .map(NmeaTime::from_seconds_of_day_floor_centis)
        .transpose()
}

fn decode_opt_coord(
    coord_term: Term<'_>,
    deg_term: Term<'_>,
    is_latitude: bool,
    coordinate_decimals: i64,
) -> Result<Option<NmeaCoordinate>, NmeaError> {
    if !is_nil(coord_term) {
        let input =
            coord_term
                .decode::<CoordinateInputTerm>()
                .map_err(|_| NmeaError::InvalidInput {
                    field: if is_latitude { "latitude" } else { "longitude" },
                    reason: "must be an NMEA coordinate map or nil",
                })?;
        let degrees = u16::try_from(input.degrees).map_err(|_| NmeaError::InvalidInput {
            field: "coordinate",
            reason: "degrees must fit in u16",
        })?;
        let minutes_scaled =
            u64::try_from(input.minutes_scaled).map_err(|_| NmeaError::InvalidInput {
                field: "coordinate",
                reason: "minutes_scaled must fit in u64",
            })?;
        let decimals = u8::try_from(input.decimals).map_err(|_| NmeaError::InvalidInput {
            field: "coordinate",
            reason: "decimals must fit in u8",
        })?;
        return Ok(Some(NmeaCoordinate {
            degrees,
            minutes_scaled,
            decimals,
            negative: input.negative,
        }));
    }
    let decimals = u8::try_from(coordinate_decimals).map_err(|_| NmeaError::InvalidInput {
        field: "coordinate_decimals",
        reason: "must fit in u8",
    })?;
    decode_opt_f64(
        deg_term,
        if is_latitude {
            "latitude_deg"
        } else {
            "longitude_deg"
        },
    )?
    .map(|deg| NmeaCoordinate::from_degrees(deg, is_latitude, decimals))
    .transpose()
}

#[derive(rustler::NifMap)]
struct GnsWriteTerm<'a> {
    talker: String,
    time: Term<'a>,
    time_seconds_of_day: Term<'a>,
    latitude: Term<'a>,
    latitude_deg: Term<'a>,
    longitude: Term<'a>,
    longitude_deg: Term<'a>,
    coordinate_decimals: i64,
    mode_indicator: Vec<Term<'a>>,
    satellites_used: Option<i64>,
    hdop: Term<'a>,
    altitude_msl_m: Term<'a>,
    geoid_separation_m: Term<'a>,
    differential_age_s: Term<'a>,
    differential_station_id: Option<i64>,
    navigational_status: Option<String>,
}

#[derive(rustler::NifMap)]
struct HdtWriteTerm<'a> {
    talker: String,
    heading_true_deg: Term<'a>,
}

#[derive(rustler::NifMap)]
struct ThsWriteTerm<'a> {
    talker: String,
    heading_true_deg: Term<'a>,
    mode: Term<'a>,
}

#[derive(rustler::NifMap)]
struct RotWriteTerm<'a> {
    talker: String,
    rate_of_turn_deg_min: Term<'a>,
    status: Option<String>,
}

#[derive(rustler::NifMap)]
struct VtgWriteTerm<'a> {
    talker: String,
    course_true_deg: Term<'a>,
    course_magnetic_deg: Term<'a>,
    speed_kn: Term<'a>,
    speed_kmh: Term<'a>,
    faa_mode: Option<String>,
}

#[derive(rustler::NifMap)]
struct GstWriteTerm<'a> {
    talker: String,
    time: Term<'a>,
    time_seconds_of_day: Term<'a>,
    rms_range_residual_m: Term<'a>,
    semi_major_error_m: Term<'a>,
    semi_minor_error_m: Term<'a>,
    orientation_deg: Term<'a>,
    latitude_sigma_m: Term<'a>,
    longitude_sigma_m: Term<'a>,
    altitude_sigma_m: Term<'a>,
}

#[derive(rustler::NifMap)]
struct ProprietaryWriteTerm<'a> {
    talker: String,
    fields: Vec<String>,
    checksum: Term<'a>,
}

#[rustler::nif]
fn nmea_parse_message_with_options<'a>(
    env: Env<'a>,
    line: String,
    allow_proprietary: bool,
    require_checksum: bool,
) -> Term<'a> {
    let options = NmeaParseOptions::new()
        .with_proprietary(allow_proprietary)
        .with_require_checksum(require_checksum);
    match parse_message_with_options(&line, options) {
        Ok(parsed) => (
            atoms::ok(),
            ParsedMessageTerm {
                message: message_term(env, parsed.value),
                diagnostics: diagnostics_term(parsed.diagnostics),
            },
        )
            .encode(env),
        Err(error) => (atoms::error(), error.to_string()).encode(env),
    }
}

#[rustler::nif(schedule = "DirtyCpu")]
fn nmea_parse_messages_with_options<'a>(
    env: Env<'a>,
    bytes: Binary<'a>,
    allow_proprietary: bool,
    require_checksum: bool,
) -> Term<'a> {
    let options = NmeaParseOptions::new()
        .with_proprietary(allow_proprietary)
        .with_require_checksum(require_checksum);
    let parsed = parse_messages_with_options(bytes.as_slice(), options);
    (
        atoms::ok(),
        ParsedMessageLogTerm {
            messages: parsed
                .value
                .messages
                .into_iter()
                .map(|msg| message_term(env, msg))
                .collect(),
            diagnostics: diagnostics_term(parsed.diagnostics),
        },
    )
        .encode(env)
}

#[rustler::nif]
fn nmea_write_gns<'a>(env: Env<'a>, term: GnsWriteTerm<'a>) -> Term<'a> {
    let result = (|| -> Result<String, NmeaError> {
        let talker = decode_talker(&term.talker)?;
        let mut gns = Gns::new();
        gns.time = decode_opt_time(term.time, term.time_seconds_of_day)?;
        gns.latitude = decode_opt_coord(
            term.latitude,
            term.latitude_deg,
            true,
            term.coordinate_decimals,
        )?;
        gns.longitude = decode_opt_coord(
            term.longitude,
            term.longitude_deg,
            false,
            term.coordinate_decimals,
        )?;
        gns.mode_indicator = term
            .mode_indicator
            .into_iter()
            .map(decode_gns_mode_term)
            .collect::<Result<Vec<_>, _>>()?;
        gns.satellites_used = option_u8(term.satellites_used, "satellites_used")?;
        gns.hdop = decode_opt_f64(term.hdop, "hdop")?;
        gns.altitude_msl_m = decode_opt_f64(term.altitude_msl_m, "altitude_msl_m")?;
        gns.geoid_separation_m = decode_opt_f64(term.geoid_separation_m, "geoid_separation_m")?;
        gns.differential_age_s = decode_opt_f64(term.differential_age_s, "differential_age_s")?;
        gns.differential_station_id =
            option_u16(term.differential_station_id, "differential_station_id")?;
        gns.navigational_status = decode_opt_char(term.navigational_status, "navigational_status")?;
        write_gns(talker, &gns)
    })();
    match result {
        Ok(sentence) => (atoms::ok(), sentence).encode(env),
        Err(error) => (atoms::error(), error.to_string()).encode(env),
    }
}

#[rustler::nif]
fn nmea_write_hdt<'a>(env: Env<'a>, term: HdtWriteTerm<'a>) -> Term<'a> {
    let result = (|| -> Result<String, NmeaError> {
        let talker = decode_talker(&term.talker)?;
        let heading = decode_opt_f64(term.heading_true_deg, "heading_true_deg")?;
        let hdt = Hdt::new(heading)?;
        write_hdt(talker, &hdt)
    })();
    match result {
        Ok(sentence) => (atoms::ok(), sentence).encode(env),
        Err(error) => (atoms::error(), error.to_string()).encode(env),
    }
}

#[rustler::nif]
fn nmea_write_ths<'a>(env: Env<'a>, term: ThsWriteTerm<'a>) -> Term<'a> {
    let result = (|| -> Result<String, NmeaError> {
        let talker = decode_talker(&term.talker)?;
        let heading = decode_opt_f64(term.heading_true_deg, "heading_true_deg")?;
        let mode = decode_opt_ths_mode_term(term.mode)?;
        let ths = Ths::new(heading, mode)?;
        write_ths(talker, &ths)
    })();
    match result {
        Ok(sentence) => (atoms::ok(), sentence).encode(env),
        Err(error) => (atoms::error(), error.to_string()).encode(env),
    }
}

#[rustler::nif]
fn nmea_write_rot<'a>(env: Env<'a>, term: RotWriteTerm<'a>) -> Term<'a> {
    let result = (|| -> Result<String, NmeaError> {
        let talker = decode_talker(&term.talker)?;
        let rate = decode_opt_f64(term.rate_of_turn_deg_min, "rate_of_turn_deg_min")?;
        let status = decode_opt_rmc_status(term.status)?;
        let rot = Rot::new(rate, status)?;
        write_rot(talker, &rot)
    })();
    match result {
        Ok(sentence) => (atoms::ok(), sentence).encode(env),
        Err(error) => (atoms::error(), error.to_string()).encode(env),
    }
}

#[rustler::nif]
fn nmea_write_vtg<'a>(env: Env<'a>, term: VtgWriteTerm<'a>) -> Term<'a> {
    let result = (|| -> Result<String, NmeaError> {
        let talker = decode_talker(&term.talker)?;
        let vtg = Vtg {
            course_true_deg: decode_opt_f64(term.course_true_deg, "course_true_deg")?,
            course_magnetic_deg: decode_opt_f64(term.course_magnetic_deg, "course_magnetic_deg")?,
            speed_kn: decode_opt_f64(term.speed_kn, "speed_kn")?,
            speed_kmh: decode_opt_f64(term.speed_kmh, "speed_kmh")?,
            faa_mode: decode_opt_char(term.faa_mode, "faa_mode")?,
        };
        write_vtg(talker, &vtg)
    })();
    match result {
        Ok(sentence) => (atoms::ok(), sentence).encode(env),
        Err(error) => (atoms::error(), error.to_string()).encode(env),
    }
}

#[rustler::nif]
fn nmea_write_gst<'a>(env: Env<'a>, term: GstWriteTerm<'a>) -> Term<'a> {
    let result = (|| -> Result<String, NmeaError> {
        let talker = decode_talker(&term.talker)?;
        let gst = Gst {
            time: decode_opt_time(term.time, term.time_seconds_of_day)?,
            rms_range_residual_m: decode_opt_f64(
                term.rms_range_residual_m,
                "rms_range_residual_m",
            )?,
            semi_major_error_m: decode_opt_f64(term.semi_major_error_m, "semi_major_error_m")?,
            semi_minor_error_m: decode_opt_f64(term.semi_minor_error_m, "semi_minor_error_m")?,
            orientation_deg: decode_opt_f64(term.orientation_deg, "orientation_deg")?,
            latitude_sigma_m: decode_opt_f64(term.latitude_sigma_m, "latitude_sigma_m")?,
            longitude_sigma_m: decode_opt_f64(term.longitude_sigma_m, "longitude_sigma_m")?,
            altitude_sigma_m: decode_opt_f64(term.altitude_sigma_m, "altitude_sigma_m")?,
        };
        write_gst(talker, &gst)
    })();
    match result {
        Ok(sentence) => (atoms::ok(), sentence).encode(env),
        Err(error) => (atoms::error(), error.to_string()).encode(env),
    }
}

#[rustler::nif]
fn nmea_write_proprietary<'a>(env: Env<'a>, term: ProprietaryWriteTerm<'a>) -> Term<'a> {
    let result = (|| -> Result<String, NmeaError> {
        let sentence = if is_nil(term.checksum) {
            ProprietarySentence::new(term.talker, term.fields)?
        } else if let Ok(atom) = term.checksum.decode::<Atom>() {
            if atom == atoms::valid() {
                ProprietarySentence::new(term.talker, term.fields)?
            } else if atom == atoms::missing() {
                ProprietarySentence::without_checksum(term.talker, term.fields)?
            } else {
                return Err(NmeaError::InvalidInput {
                    field: "checksum",
                    reason: "invalid checksum option",
                });
            }
        } else if let Ok((tag, byte)) = term.checksum.decode::<(Atom, i64)>() {
            let byte = u8::try_from(byte).map_err(|_| NmeaError::InvalidInput {
                field: "checksum",
                reason: "checksum byte must fit in u8",
            })?;
            if tag == atoms::valid() {
                let mut prop = ProprietarySentence::new(term.talker, term.fields)?;
                prop.checksum = NmeaChecksumState::Valid(byte);
                prop
            } else if tag == atoms::missing() {
                let mut prop = ProprietarySentence::without_checksum(term.talker, term.fields)?;
                prop.checksum = NmeaChecksumState::Missing { computed: byte };
                prop
            } else {
                return Err(NmeaError::InvalidInput {
                    field: "checksum",
                    reason: "invalid checksum tuple",
                });
            }
        } else {
            return Err(NmeaError::InvalidInput {
                field: "checksum",
                reason: "invalid checksum option",
            });
        };
        write_proprietary(&sentence)
    })();
    match result {
        Ok(sentence) => (atoms::ok(), sentence).encode(env),
        Err(error) => (atoms::error(), error.to_string()).encode(env),
    }
}

//! Rustler boundary for ISO 8601 / RFC 3339, GPS coordinate seconds/days,
//! split Modified Julian Date, and CCSDS CDS/CUC binary time codes.

use crate::earth_orientation::time_error;
use crate::eop::TimeScalesTerm;
use crate::narrow::Int;
use crate::time::{
    conversion_as_model_error, decode_f64_or_non_finite, decode_instant_term, encode_instant_term,
    parse_time_scale_all,
};
use rustler::{Atom, Binary, Encoder, Env, NifMap, OwnedBinary, Term};
use sidereon_core::astro::time::{
    decode_ccsds_cds, decode_ccsds_cuc, encode_ccsds_cds, encode_ccsds_cuc, instant_from_mjd_split,
    CcsdsCdsPField, CcsdsCdsTime, CcsdsCucPField, CcsdsCucTime, CcsdsTimeError, CdsDayWidth,
    CdsEpoch, CdsSubmillis, CdsSubmillisResolution, CucEpoch, GpsCoordDays, GpsCoordSeconds,
    Instant, Iso8601DateFormat, Iso8601DateTime, Iso8601Error, Iso8601FormatOptions,
    Iso8601Options, Iso8601Precision, Iso8601Separator, Iso8601UtcSuffix, ModifiedJulianDateSplit,
    TimeModelError, TimeScale, CCSDS_AGENCY_1950_EPOCH_MJD, CCSDS_EPOCH_JD, CCSDS_EPOCH_MJD,
    GPS_EPOCH_JD, GPS_EPOCH_JDN, GPS_EPOCH_MJD, ISO8601_GUARANTEED_FRACTIONAL_DIGITS,
    ISO8601_LEAP_SECOND_GUARANTEED_FRACTIONAL_DIGITS, ISO8601_MAX_FIXED_FRACTIONAL_DIGITS,
};

mod atoms {
    rustler::atoms! {
        ok,
        error,
        // ISO 8601 options
        calendar,
        ordinal,
        t,
        space,
        fixed,
        full,
        auto,
        none,
        // ISO 8601 errors
        unexpected_end,
        unexpected_syntax,
        trailing_characters,
        invalid_date,
        invalid_time,
        invalid_offset,
        offset_requires_utc,
        missing_utc_designator,
        unformattable_instant,
        invalid_precision,
        invalid_input,
        // CCSDS enums
        standard_1958,
        standard_1958_tai,
        agency,
        bits_16,
        bits_24,
        microseconds,
        picoseconds,
        // CCSDS errors
        empty_input,
        truncated,
        trailing_bytes,
        unsupported_code_id,
        unsupported_extension,
        reserved_submillis_code,
        missing_agency_epoch,
        invalid_counter,
        invalid_format,
        unsupported_scale,
        invalid_leap_second,
        out_of_range
    }
}

fn is_nil(term: Term<'_>) -> bool {
    term.decode::<Atom>()
        .map(|a| a == rustler::types::atom::nil())
        .unwrap_or(false)
}

fn vec_to_binary<'a>(env: Env<'a>, bytes: &[u8]) -> Term<'a> {
    let mut bin = OwnedBinary::new(bytes.len()).expect("allocate binary");
    bin.as_mut_slice().copy_from_slice(bytes);
    bin.release(env).encode(env)
}

// ===========================================================================
// ISO 8601 / RFC 3339
// ===========================================================================

#[derive(NifMap)]
#[rustler(encode)]
struct Iso8601ErrorTerm {
    kind: Atom,
    position: Option<usize>,
    expected: Option<String>,
    reason: Option<String>,
    scale: Option<String>,
    digits: Option<u8>,
    max: Option<u8>,
    message: String,
}

fn iso8601_error_term(err: &Iso8601Error) -> Iso8601ErrorTerm {
    let message = err.to_string();
    let position = err.position();
    let mut out = Iso8601ErrorTerm {
        kind: atoms::invalid_input(),
        position,
        expected: None,
        reason: None,
        scale: None,
        digits: None,
        max: None,
        message,
    };
    match *err {
        Iso8601Error::UnexpectedEnd { expected, .. } => {
            out.kind = atoms::unexpected_end();
            out.expected = Some(expected.to_owned());
        }
        Iso8601Error::UnexpectedSyntax { expected, .. } => {
            out.kind = atoms::unexpected_syntax();
            out.expected = Some(expected.to_owned());
        }
        Iso8601Error::TrailingCharacters { .. } => {
            out.kind = atoms::trailing_characters();
        }
        Iso8601Error::InvalidDate { reason, .. } => {
            out.kind = atoms::invalid_date();
            out.reason = Some(reason.to_owned());
        }
        Iso8601Error::InvalidTime { reason, .. } => {
            out.kind = atoms::invalid_time();
            out.reason = Some(reason.to_owned());
        }
        Iso8601Error::InvalidOffset { reason, .. } => {
            out.kind = atoms::invalid_offset();
            out.reason = Some(reason.to_owned());
        }
        Iso8601Error::OffsetRequiresUtc { scale, .. } => {
            out.kind = atoms::offset_requires_utc();
            out.scale = Some(scale.abbrev().to_owned());
        }
        Iso8601Error::MissingUtcDesignator { .. } => {
            out.kind = atoms::missing_utc_designator();
        }
        Iso8601Error::UnformattableInstant { reason } => {
            out.kind = atoms::unformattable_instant();
            out.reason = Some(reason.to_owned());
        }
        Iso8601Error::InvalidPrecision { digits, max } => {
            out.kind = atoms::invalid_precision();
            out.digits = Some(digits);
            out.max = Some(max);
        }
        _ => {
            out.kind = atoms::invalid_input();
        }
    }
    out
}

fn iso8601_invalid_input(reason: &str) -> Iso8601ErrorTerm {
    Iso8601ErrorTerm {
        kind: atoms::invalid_input(),
        position: None,
        expected: None,
        reason: Some(reason.to_owned()),
        scale: None,
        digits: None,
        max: None,
        message: reason.to_owned(),
    }
}

fn build_iso8601_options(
    allow_24_hour: bool,
    require_utc_designator: bool,
    allow_space_separator: bool,
    allow_ordinal_date: bool,
    allow_lowercase: bool,
) -> Iso8601Options {
    Iso8601Options::new()
        .with_allow_24_hour(allow_24_hour)
        .with_require_utc_designator(require_utc_designator)
        .with_allow_space_separator(allow_space_separator)
        .with_allow_ordinal_date(allow_ordinal_date)
        .with_allow_lowercase(allow_lowercase)
}

#[derive(NifMap)]
#[rustler(encode)]
struct Iso8601DateTimeTerm<'a> {
    scale: String,
    year: i32,
    month: u8,
    day: u8,
    hour: u8,
    minute: u8,
    second: u8,
    attosecond: u64,
    offset_minutes: Option<i16>,
    was_ordinal: bool,
    was_end_of_day: bool,
    day_of_year: u16,
    instant: Term<'a>,
    time_scales_result: Term<'a>,
}

#[rustler::nif]
fn iso8601_constants() -> (u8, u8, u8) {
    (
        ISO8601_GUARANTEED_FRACTIONAL_DIGITS,
        ISO8601_LEAP_SECOND_GUARANTEED_FRACTIONAL_DIGITS,
        ISO8601_MAX_FIXED_FRACTIONAL_DIGITS,
    )
}

#[rustler::nif]
#[allow(clippy::too_many_arguments)]
fn iso8601_parse_datetime<'a>(
    env: Env<'a>,
    text: String,
    scale_str: String,
    allow_24_hour: bool,
    require_utc_designator: bool,
    allow_space_separator: bool,
    allow_ordinal_date: bool,
    allow_lowercase: bool,
) -> Term<'a> {
    let Some(scale) = parse_time_scale_all(&scale_str) else {
        return (atoms::error(), iso8601_invalid_input("unknown time scale")).encode(env);
    };
    let options = build_iso8601_options(
        allow_24_hour,
        require_utc_designator,
        allow_space_separator,
        allow_ordinal_date,
        allow_lowercase,
    );
    match Iso8601DateTime::parse(&text, scale, options) {
        Ok(dt) => {
            let ts_term = match dt.to_time_scales() {
                Ok(ts) => (atoms::ok(), TimeScalesTerm::from(ts)).encode(env),
                Err(err) => (atoms::error(), time_error(env, err)).encode(env),
            };
            let term = Iso8601DateTimeTerm {
                scale: dt.scale.abbrev().to_owned(),
                year: dt.year,
                month: dt.month,
                day: dt.day,
                hour: dt.hour,
                minute: dt.minute,
                second: dt.second,
                attosecond: dt.attosecond,
                offset_minutes: dt.offset_minutes,
                was_ordinal: dt.was_ordinal,
                was_end_of_day: dt.was_end_of_day,
                day_of_year: dt.day_of_year(),
                instant: encode_instant_term(env, dt.to_instant()),
                time_scales_result: ts_term,
            };
            (atoms::ok(), term).encode(env)
        }
        Err(err) => (atoms::error(), iso8601_error_term(&err)).encode(env),
    }
}

#[rustler::nif]
#[allow(clippy::too_many_arguments)]
fn iso8601_parse_instant<'a>(
    env: Env<'a>,
    text: String,
    scale_str: String,
    allow_24_hour: bool,
    require_utc_designator: bool,
    allow_space_separator: bool,
    allow_ordinal_date: bool,
    allow_lowercase: bool,
) -> Term<'a> {
    let Some(scale) = parse_time_scale_all(&scale_str) else {
        return (atoms::error(), iso8601_invalid_input("unknown time scale")).encode(env);
    };
    let options = build_iso8601_options(
        allow_24_hour,
        require_utc_designator,
        allow_space_separator,
        allow_ordinal_date,
        allow_lowercase,
    );
    match Instant::parse_iso8601(&text, scale, options) {
        Ok(instant) => (atoms::ok(), encode_instant_term(env, instant)).encode(env),
        Err(err) => (atoms::error(), iso8601_error_term(&err)).encode(env),
    }
}

#[rustler::nif]
fn iso8601_format_fixed<'a>(
    env: Env<'a>,
    instant_term: Term<'a>,
    Int(fractional_digits): Int<u8>,
) -> Term<'a> {
    let instant = match decode_instant_term(instant_term) {
        Ok(i) => i,
        Err((_, reason)) => return (atoms::error(), iso8601_invalid_input(reason)).encode(env),
    };
    match instant.to_iso8601(fractional_digits) {
        Ok(formatted) => (atoms::ok(), formatted).encode(env),
        Err(err) => (atoms::error(), iso8601_error_term(&err)).encode(env),
    }
}

#[rustler::nif]
fn iso8601_format_full<'a>(env: Env<'a>, instant_term: Term<'a>) -> Term<'a> {
    let instant = match decode_instant_term(instant_term) {
        Ok(i) => i,
        Err((_, reason)) => return (atoms::error(), iso8601_invalid_input(reason)).encode(env),
    };
    match instant.to_iso8601_full_precision() {
        Ok(formatted) => (atoms::ok(), formatted).encode(env),
        Err(err) => (atoms::error(), iso8601_error_term(&err)).encode(env),
    }
}

#[rustler::nif]
fn iso8601_format_with_options<'a>(
    env: Env<'a>,
    instant_term: Term<'a>,
    date_format_atom: Atom,
    separator_atom: Atom,
    precision_term: Term<'a>,
    utc_suffix_atom: Atom,
) -> Term<'a> {
    let instant = match decode_instant_term(instant_term) {
        Ok(i) => i,
        Err((_, reason)) => return (atoms::error(), iso8601_invalid_input(reason)).encode(env),
    };
    let date_format = if date_format_atom == atoms::calendar() {
        Iso8601DateFormat::Calendar
    } else if date_format_atom == atoms::ordinal() {
        Iso8601DateFormat::Ordinal
    } else {
        return (
            atoms::error(),
            iso8601_invalid_input("date_format must be :calendar or :ordinal"),
        )
            .encode(env);
    };
    let separator = if separator_atom == atoms::t() {
        Iso8601Separator::T
    } else if separator_atom == atoms::space() {
        Iso8601Separator::Space
    } else {
        return (
            atoms::error(),
            iso8601_invalid_input("separator must be :t or :space"),
        )
            .encode(env);
    };
    let precision = if let Ok(atom) = precision_term.decode::<Atom>() {
        if atom == atoms::full() {
            Iso8601Precision::Full
        } else {
            return (
                atoms::error(),
                iso8601_invalid_input("precision must be :full or {:fixed, digits}"),
            )
                .encode(env);
        }
    } else if let Ok((tag, Int(digits))) = precision_term.decode::<(Atom, Int<u8>)>() {
        if tag == atoms::fixed() {
            Iso8601Precision::Fixed(digits)
        } else {
            return (
                atoms::error(),
                iso8601_invalid_input("precision must be :full or {:fixed, digits}"),
            )
                .encode(env);
        }
    } else {
        return (
            atoms::error(),
            iso8601_invalid_input("precision must be :full or {:fixed, digits}"),
        )
            .encode(env);
    };
    let utc_suffix = if utc_suffix_atom == atoms::auto() {
        Iso8601UtcSuffix::Auto
    } else if utc_suffix_atom == atoms::none() {
        Iso8601UtcSuffix::None
    } else {
        return (
            atoms::error(),
            iso8601_invalid_input("utc_suffix must be :auto or :none"),
        )
            .encode(env);
    };

    let options = Iso8601FormatOptions::full()
        .with_date_format(date_format)
        .with_separator(separator)
        .with_precision(precision)
        .with_utc_suffix(utc_suffix);
    match instant.to_iso8601_with_options(options) {
        Ok(formatted) => (atoms::ok(), formatted).encode(env),
        Err(err) => (atoms::error(), iso8601_error_term(&err)).encode(env),
    }
}

// ===========================================================================
// GPS Coordinate Seconds / Days & Split MJD
// ===========================================================================

#[derive(NifMap)]
struct TimeModelErrorTerm {
    field: String,
    reason: String,
    message: String,
}

fn time_model_error_term(err: TimeModelError) -> TimeModelErrorTerm {
    let message = err.to_string();
    match err {
        TimeModelError::InvalidInput { field, reason } => TimeModelErrorTerm {
            field: field.to_owned(),
            reason: reason.to_owned(),
            message,
        },
    }
}

fn time_model_invalid(field: &str, reason: &str) -> TimeModelErrorTerm {
    TimeModelErrorTerm {
        field: field.to_owned(),
        reason: reason.to_owned(),
        message: format!("invalid time model input {field}: {reason}"),
    }
}

#[rustler::nif]
fn gps_coord_constants() -> (f64, i32, i64) {
    (GPS_EPOCH_JD, GPS_EPOCH_MJD, GPS_EPOCH_JDN)
}

#[rustler::nif]
fn gps_coord_seconds_new<'a>(
    env: Env<'a>,
    scale_str: String,
    whole_s: i64,
    frac_s_term: Term<'a>,
) -> Term<'a> {
    let Some(scale) = parse_time_scale_all(&scale_str) else {
        return (
            atoms::error(),
            time_model_invalid("scale", "unknown time scale"),
        )
            .encode(env);
    };
    let Some(frac_s) = decode_f64_or_non_finite(frac_s_term) else {
        return (
            atoms::error(),
            time_model_invalid("frac_s", "must be a number"),
        )
            .encode(env);
    };
    match GpsCoordSeconds::new(scale, whole_s, frac_s) {
        Ok(coord) => (
            atoms::ok(),
            (coord.scale.abbrev(), coord.whole_s, coord.frac_s),
        )
            .encode(env),
        Err(err) => (atoms::error(), time_model_error_term(err)).encode(env),
    }
}

#[rustler::nif]
fn gps_coord_seconds_from_seconds<'a>(
    env: Env<'a>,
    scale_str: String,
    seconds_term: Term<'a>,
) -> Term<'a> {
    let Some(scale) = parse_time_scale_all(&scale_str) else {
        return (
            atoms::error(),
            time_model_invalid("scale", "unknown time scale"),
        )
            .encode(env);
    };
    let Some(seconds) = decode_f64_or_non_finite(seconds_term) else {
        return (
            atoms::error(),
            time_model_invalid("seconds", "must be a number"),
        )
            .encode(env);
    };
    match GpsCoordSeconds::from_seconds(scale, seconds) {
        Ok(coord) => (
            atoms::ok(),
            (coord.scale.abbrev(), coord.whole_s, coord.frac_s),
        )
            .encode(env),
        Err(err) => (atoms::error(), time_model_error_term(err)).encode(env),
    }
}

#[rustler::nif]
fn gps_coord_seconds_to_seconds<'a>(
    env: Env<'a>,
    scale_str: String,
    whole_s: i64,
    frac_s_term: Term<'a>,
) -> Term<'a> {
    let Some(scale) = parse_time_scale_all(&scale_str) else {
        return (
            atoms::error(),
            time_model_invalid("scale", "unknown time scale"),
        )
            .encode(env);
    };
    let Some(frac_s) = decode_f64_or_non_finite(frac_s_term) else {
        return (
            atoms::error(),
            time_model_invalid("frac_s", "must be a number"),
        )
            .encode(env);
    };
    match GpsCoordSeconds::new(scale, whole_s, frac_s) {
        Ok(coord) => (atoms::ok(), coord.to_seconds()).encode(env),
        Err(err) => (atoms::error(), time_model_error_term(err)).encode(env),
    }
}

#[rustler::nif]
fn gps_coord_seconds_to_instant<'a>(
    env: Env<'a>,
    scale_str: String,
    whole_s: i64,
    frac_s_term: Term<'a>,
) -> Term<'a> {
    let Some(scale) = parse_time_scale_all(&scale_str) else {
        return (
            atoms::error(),
            time_model_invalid("scale", "unknown time scale"),
        )
            .encode(env);
    };
    let Some(frac_s) = decode_f64_or_non_finite(frac_s_term) else {
        return (
            atoms::error(),
            time_model_invalid("frac_s", "must be a number"),
        )
            .encode(env);
    };
    match GpsCoordSeconds::new(scale, whole_s, frac_s)
        .and_then(Instant::from_gps_coord_seconds_split)
    {
        Ok(instant) => (atoms::ok(), encode_instant_term(env, instant)).encode(env),
        Err(err) => (atoms::error(), time_model_error_term(err)).encode(env),
    }
}

#[rustler::nif]
fn gps_coord_seconds_from_instant<'a>(env: Env<'a>, instant_term: Term<'a>) -> Term<'a> {
    let instant = match decode_instant_term(instant_term) {
        Ok(i) => i,
        Err((field, reason)) => {
            return (atoms::error(), time_model_invalid(field, reason)).encode(env)
        }
    };
    match instant.gps_coord_seconds_split() {
        Ok(coord) => (
            atoms::ok(),
            (coord.scale.abbrev(), coord.whole_s, coord.frac_s),
        )
            .encode(env),
        Err(err) => (atoms::error(), time_model_error_term(err)).encode(env),
    }
}

#[rustler::nif]
fn instant_from_gps_coord_seconds<'a>(
    env: Env<'a>,
    scale_str: String,
    seconds_term: Term<'a>,
) -> Term<'a> {
    let Some(scale) = parse_time_scale_all(&scale_str) else {
        return (
            atoms::error(),
            time_model_invalid("scale", "unknown time scale"),
        )
            .encode(env);
    };
    let Some(seconds) = decode_f64_or_non_finite(seconds_term) else {
        return (
            atoms::error(),
            time_model_invalid("seconds", "must be a number"),
        )
            .encode(env);
    };
    match Instant::from_gps_coord_seconds(scale, seconds) {
        Ok(instant) => (atoms::ok(), encode_instant_term(env, instant)).encode(env),
        Err(err) => (atoms::error(), time_model_error_term(err)).encode(env),
    }
}

#[rustler::nif]
fn instant_to_gps_coord_seconds<'a>(env: Env<'a>, instant_term: Term<'a>) -> Term<'a> {
    let instant = match decode_instant_term(instant_term) {
        Ok(i) => i,
        Err((field, reason)) => {
            return (atoms::error(), time_model_invalid(field, reason)).encode(env)
        }
    };
    match instant.gps_coord_seconds() {
        Ok(seconds) => (atoms::ok(), seconds).encode(env),
        Err(err) => (atoms::error(), time_model_error_term(err)).encode(env),
    }
}

#[rustler::nif]
fn gps_coord_days_new<'a>(
    env: Env<'a>,
    scale_str: String,
    days: i64,
    fraction_term: Term<'a>,
) -> Term<'a> {
    let Some(scale) = parse_time_scale_all(&scale_str) else {
        return (
            atoms::error(),
            time_model_invalid("scale", "unknown time scale"),
        )
            .encode(env);
    };
    let Some(fraction) = decode_f64_or_non_finite(fraction_term) else {
        return (
            atoms::error(),
            time_model_invalid("fraction", "must be a number"),
        )
            .encode(env);
    };
    match GpsCoordDays::new(scale, days, fraction) {
        Ok(coord) => (
            atoms::ok(),
            (coord.scale.abbrev(), coord.days, coord.fraction),
        )
            .encode(env),
        Err(err) => (atoms::error(), time_model_error_term(err)).encode(env),
    }
}

#[rustler::nif]
fn gps_coord_days_to_days<'a>(
    env: Env<'a>,
    scale_str: String,
    days: i64,
    fraction_term: Term<'a>,
) -> Term<'a> {
    let Some(scale) = parse_time_scale_all(&scale_str) else {
        return (
            atoms::error(),
            time_model_invalid("scale", "unknown time scale"),
        )
            .encode(env);
    };
    let Some(fraction) = decode_f64_or_non_finite(fraction_term) else {
        return (
            atoms::error(),
            time_model_invalid("fraction", "must be a number"),
        )
            .encode(env);
    };
    match GpsCoordDays::new(scale, days, fraction) {
        Ok(coord) => (atoms::ok(), coord.to_days()).encode(env),
        Err(err) => (atoms::error(), time_model_error_term(err)).encode(env),
    }
}

#[rustler::nif]
fn gps_coord_days_to_instant<'a>(
    env: Env<'a>,
    scale_str: String,
    days: i64,
    fraction_term: Term<'a>,
) -> Term<'a> {
    let Some(scale) = parse_time_scale_all(&scale_str) else {
        return (
            atoms::error(),
            time_model_invalid("scale", "unknown time scale"),
        )
            .encode(env);
    };
    let Some(fraction) = decode_f64_or_non_finite(fraction_term) else {
        return (
            atoms::error(),
            time_model_invalid("fraction", "must be a number"),
        )
            .encode(env);
    };
    match GpsCoordDays::new(scale, days, fraction).and_then(Instant::from_gps_coord_days) {
        Ok(instant) => (atoms::ok(), encode_instant_term(env, instant)).encode(env),
        Err(err) => (atoms::error(), time_model_error_term(err)).encode(env),
    }
}

#[rustler::nif]
fn gps_coord_days_from_instant<'a>(env: Env<'a>, instant_term: Term<'a>) -> Term<'a> {
    let instant = match decode_instant_term(instant_term) {
        Ok(i) => i,
        Err((field, reason)) => {
            return (atoms::error(), time_model_invalid(field, reason)).encode(env)
        }
    };
    match instant.gps_coord_days() {
        Ok(coord) => (
            atoms::ok(),
            (coord.scale.abbrev(), coord.days, coord.fraction),
        )
            .encode(env),
        Err(err) => (atoms::error(), time_model_error_term(err)).encode(env),
    }
}

#[rustler::nif]
fn mjd_split_new<'a>(
    env: Env<'a>,
    scale_str: String,
    mjd_whole_term: Term<'a>,
    fraction_term: Term<'a>,
) -> Term<'a> {
    let Some(scale) = parse_time_scale_all(&scale_str) else {
        return (
            atoms::error(),
            time_model_invalid("scale", "unknown time scale"),
        )
            .encode(env);
    };
    let Some(mjd_whole) = decode_f64_or_non_finite(mjd_whole_term) else {
        return (
            atoms::error(),
            time_model_invalid("mjd_whole", "must be a number"),
        )
            .encode(env);
    };
    let Some(fraction) = decode_f64_or_non_finite(fraction_term) else {
        return (
            atoms::error(),
            time_model_invalid("fraction", "must be a number"),
        )
            .encode(env);
    };
    match ModifiedJulianDateSplit::new(scale, mjd_whole, fraction) {
        Ok(mjd) => (
            atoms::ok(),
            (mjd.scale.abbrev(), mjd.mjd_whole, mjd.fraction),
        )
            .encode(env),
        Err(err) => (atoms::error(), time_model_error_term(err)).encode(env),
    }
}

#[rustler::nif]
fn mjd_split_to_mjd<'a>(
    env: Env<'a>,
    scale_str: String,
    mjd_whole_term: Term<'a>,
    fraction_term: Term<'a>,
) -> Term<'a> {
    let Some(scale) = parse_time_scale_all(&scale_str) else {
        return (
            atoms::error(),
            time_model_invalid("scale", "unknown time scale"),
        )
            .encode(env);
    };
    let Some(mjd_whole) = decode_f64_or_non_finite(mjd_whole_term) else {
        return (
            atoms::error(),
            time_model_invalid("mjd_whole", "must be a number"),
        )
            .encode(env);
    };
    let Some(fraction) = decode_f64_or_non_finite(fraction_term) else {
        return (
            atoms::error(),
            time_model_invalid("fraction", "must be a number"),
        )
            .encode(env);
    };
    match ModifiedJulianDateSplit::new(scale, mjd_whole, fraction) {
        Ok(mjd) => (atoms::ok(), mjd.to_mjd()).encode(env),
        Err(err) => (atoms::error(), time_model_error_term(err)).encode(env),
    }
}

#[rustler::nif]
fn mjd_split_to_instant<'a>(
    env: Env<'a>,
    scale_str: String,
    mjd_whole_term: Term<'a>,
    fraction_term: Term<'a>,
) -> Term<'a> {
    let Some(scale) = parse_time_scale_all(&scale_str) else {
        return (
            atoms::error(),
            time_model_invalid("scale", "unknown time scale"),
        )
            .encode(env);
    };
    let Some(mjd_whole) = decode_f64_or_non_finite(mjd_whole_term) else {
        return (
            atoms::error(),
            time_model_invalid("mjd_whole", "must be a number"),
        )
            .encode(env);
    };
    let Some(fraction) = decode_f64_or_non_finite(fraction_term) else {
        return (
            atoms::error(),
            time_model_invalid("fraction", "must be a number"),
        )
            .encode(env);
    };
    let instant = ModifiedJulianDateSplit::new(scale, mjd_whole, fraction).and_then(|mjd| {
        instant_from_mjd_split(mjd.scale, mjd.mjd_whole, mjd.fraction)
            .map_err(conversion_as_model_error)
    });
    match instant {
        Ok(instant) => (atoms::ok(), encode_instant_term(env, instant)).encode(env),
        Err(err) => (atoms::error(), time_model_error_term(err)).encode(env),
    }
}

#[rustler::nif]
fn mjd_split_from_instant<'a>(env: Env<'a>, instant_term: Term<'a>) -> Term<'a> {
    let instant = match decode_instant_term(instant_term) {
        Ok(i) => i,
        Err((field, reason)) => {
            return (atoms::error(), time_model_invalid(field, reason)).encode(env)
        }
    };
    match instant.mjd_split() {
        Ok(mjd) => (
            atoms::ok(),
            (mjd.scale.abbrev(), mjd.mjd_whole, mjd.fraction),
        )
            .encode(env),
        Err(err) => (atoms::error(), time_model_error_term(err)).encode(env),
    }
}

// ===========================================================================
// CCSDS CDS & CUC Binary Time Codes
// ===========================================================================

#[derive(NifMap)]
#[rustler(encode)]
struct CcsdsTimeErrorTerm {
    kind: Atom,
    expected: Option<String>,
    actual: Option<String>,
    expected_bytes: Option<usize>,
    actual_bytes: Option<usize>,
    code_id: Option<u8>,
    field: Option<String>,
    value: Option<u64>,
    max: Option<u64>,
    reason: Option<String>,
    mjd: Option<i64>,
    millis_of_day: Option<u32>,
    message: String,
}

fn ccsds_error_term(err: &CcsdsTimeError) -> CcsdsTimeErrorTerm {
    let message = err.to_string();
    let mut out = CcsdsTimeErrorTerm {
        kind: atoms::invalid_format(),
        expected: None,
        actual: None,
        expected_bytes: None,
        actual_bytes: None,
        code_id: None,
        field: None,
        value: None,
        max: None,
        reason: None,
        mjd: None,
        millis_of_day: None,
        message,
    };
    match *err {
        CcsdsTimeError::EmptyInput => out.kind = atoms::empty_input(),
        CcsdsTimeError::Truncated { expected, actual } => {
            out.kind = atoms::truncated();
            out.expected_bytes = Some(expected);
            out.actual_bytes = Some(actual);
        }
        CcsdsTimeError::TrailingBytes { expected, actual } => {
            out.kind = atoms::trailing_bytes();
            out.expected_bytes = Some(expected);
            out.actual_bytes = Some(actual);
        }
        CcsdsTimeError::UnsupportedCodeId { code_id } => {
            out.kind = atoms::unsupported_code_id();
            out.code_id = Some(code_id);
        }
        CcsdsTimeError::UnsupportedExtension => out.kind = atoms::unsupported_extension(),
        CcsdsTimeError::ReservedSubmillisCode => out.kind = atoms::reserved_submillis_code(),
        CcsdsTimeError::MissingAgencyEpoch => out.kind = atoms::missing_agency_epoch(),
        CcsdsTimeError::InvalidCounter { field, value, max } => {
            out.kind = atoms::invalid_counter();
            out.field = Some(field.to_owned());
            out.value = Some(value);
            out.max = Some(max);
        }
        CcsdsTimeError::InvalidFormat { field, reason } => {
            out.kind = atoms::invalid_format();
            out.field = Some(field.to_owned());
            out.reason = Some(reason.to_owned());
        }
        CcsdsTimeError::UnsupportedScale { expected, actual } => {
            out.kind = atoms::unsupported_scale();
            out.expected = Some(expected.to_owned());
            out.actual = Some(actual.abbrev().to_owned());
        }
        CcsdsTimeError::InvalidLeapSecond { mjd, millis_of_day } => {
            out.kind = atoms::invalid_leap_second();
            out.mjd = Some(mjd);
            out.millis_of_day = Some(millis_of_day);
        }
        CcsdsTimeError::OutOfRange { reason } => {
            out.kind = atoms::out_of_range();
            out.reason = Some(reason.to_owned());
        }
        _ => out.kind = atoms::invalid_format(),
    }
    out
}

fn ccsds_invalid_format(field: &'static str, reason: &'static str) -> CcsdsTimeErrorTerm {
    ccsds_error_term(&CcsdsTimeError::InvalidFormat { field, reason })
}

fn decode_cds_epoch(term: Term<'_>) -> Result<CdsEpoch, CcsdsTimeError> {
    if let Ok(atom) = term.decode::<Atom>() {
        if atom == atoms::standard_1958() {
            return Ok(CdsEpoch::Standard1958);
        }
    }
    if let Ok((tag, mjd)) = term.decode::<(Atom, i32)>() {
        if tag == atoms::agency() {
            return Ok(CdsEpoch::Agency { mjd });
        }
    }
    Err(CcsdsTimeError::InvalidFormat {
        field: "epoch",
        reason: "expected :standard_1958 or {:agency, mjd}",
    })
}

fn encode_cds_epoch<'a>(env: Env<'a>, epoch: CdsEpoch) -> Term<'a> {
    match epoch {
        CdsEpoch::Standard1958 => atoms::standard_1958().encode(env),
        CdsEpoch::Agency { mjd } => (atoms::agency(), mjd).encode(env),
        _ => atoms::standard_1958().encode(env),
    }
}

fn decode_cds_day_width(atom: Atom) -> Result<CdsDayWidth, CcsdsTimeError> {
    if atom == atoms::bits_16() {
        Ok(CdsDayWidth::Bits16)
    } else if atom == atoms::bits_24() {
        Ok(CdsDayWidth::Bits24)
    } else {
        Err(CcsdsTimeError::InvalidFormat {
            field: "day_width",
            reason: "expected :bits_16 or :bits_24",
        })
    }
}

fn encode_cds_day_width(w: CdsDayWidth) -> Atom {
    match w {
        CdsDayWidth::Bits16 => atoms::bits_16(),
        CdsDayWidth::Bits24 => atoms::bits_24(),
        _ => atoms::bits_16(),
    }
}

fn decode_cds_resolution(atom: Atom) -> Result<CdsSubmillisResolution, CcsdsTimeError> {
    if atom == atoms::none() {
        Ok(CdsSubmillisResolution::None)
    } else if atom == atoms::microseconds() {
        Ok(CdsSubmillisResolution::Microseconds)
    } else if atom == atoms::picoseconds() {
        Ok(CdsSubmillisResolution::Picoseconds)
    } else {
        Err(CcsdsTimeError::InvalidFormat {
            field: "submillis_resolution",
            reason: "expected :none, :microseconds, or :picoseconds",
        })
    }
}

fn encode_cds_resolution(r: CdsSubmillisResolution) -> Atom {
    match r {
        CdsSubmillisResolution::None => atoms::none(),
        CdsSubmillisResolution::Microseconds => atoms::microseconds(),
        CdsSubmillisResolution::Picoseconds => atoms::picoseconds(),
        _ => atoms::none(),
    }
}

fn decode_cds_submillis(term: Term<'_>) -> Result<CdsSubmillis, CcsdsTimeError> {
    if let Ok(atom) = term.decode::<Atom>() {
        if atom == atoms::none() {
            return Ok(CdsSubmillis::None);
        }
    }
    if let Ok((tag, Int(us))) = term.decode::<(Atom, Int<u16>)>() {
        if tag == atoms::microseconds() {
            return Ok(CdsSubmillis::Microseconds(us));
        }
    }
    if let Ok((tag, ps)) = term.decode::<(Atom, u32)>() {
        if tag == atoms::picoseconds() {
            return Ok(CdsSubmillis::Picoseconds(ps));
        }
    }
    Err(CcsdsTimeError::InvalidFormat {
        field: "sub_millis",
        reason: "expected :none, {:microseconds, u16}, or {:picoseconds, u32}",
    })
}

fn encode_cds_submillis<'a>(env: Env<'a>, s: CdsSubmillis) -> Term<'a> {
    match s {
        CdsSubmillis::None => atoms::none().encode(env),
        CdsSubmillis::Microseconds(us) => (atoms::microseconds(), us).encode(env),
        CdsSubmillis::Picoseconds(ps) => (atoms::picoseconds(), ps).encode(env),
        _ => atoms::none().encode(env),
    }
}

fn encode_cds_p_field<'a>(env: Env<'a>, p: CcsdsCdsPField) -> Term<'a> {
    (
        p.agency_epoch,
        encode_cds_day_width(p.day_width),
        encode_cds_resolution(p.submillis_resolution),
        p.t_field_len(),
    )
        .encode(env)
}

fn encode_cds_time<'a>(env: Env<'a>, cds: CcsdsCdsTime) -> Term<'a> {
    (
        encode_cds_epoch(env, cds.epoch),
        encode_cds_day_width(cds.day_width),
        cds.days,
        cds.millis_of_day,
        encode_cds_submillis(env, cds.sub_millis),
    )
        .encode(env)
}

fn build_cds_time(
    epoch_term: Term<'_>,
    day_width_atom: Atom,
    days: u32,
    millis_of_day: u32,
    sub_millis_term: Term<'_>,
) -> Result<CcsdsCdsTime, CcsdsTimeError> {
    let epoch = decode_cds_epoch(epoch_term)?;
    let day_width = decode_cds_day_width(day_width_atom)?;
    let sub_millis = decode_cds_submillis(sub_millis_term)?;
    CcsdsCdsTime::new(epoch, day_width, days, millis_of_day, sub_millis)
}

fn decode_cuc_epoch(term: Term<'_>) -> Result<CucEpoch, CcsdsTimeError> {
    if let Ok(atom) = term.decode::<Atom>() {
        if atom == atoms::standard_1958_tai() {
            return Ok(CucEpoch::Standard1958Tai);
        }
    }
    if let Ok((tag, scale_str, epoch_mjd)) = term.decode::<(Atom, String, i32)>() {
        if tag == atoms::agency() {
            let Some(scale) = parse_time_scale_all(&scale_str) else {
                return Err(CcsdsTimeError::InvalidFormat {
                    field: "epoch",
                    reason: "unknown time scale",
                });
            };
            return Ok(CucEpoch::Agency { scale, epoch_mjd });
        }
    }
    Err(CcsdsTimeError::InvalidFormat {
        field: "epoch",
        reason: "expected :standard_1958_tai or {:agency, scale, epoch_mjd}",
    })
}

fn encode_cuc_epoch<'a>(env: Env<'a>, epoch: CucEpoch) -> Term<'a> {
    match epoch {
        CucEpoch::Standard1958Tai => atoms::standard_1958_tai().encode(env),
        CucEpoch::Agency { scale, epoch_mjd } => {
            (atoms::agency(), scale.abbrev(), epoch_mjd).encode(env)
        }
        _ => atoms::standard_1958_tai().encode(env),
    }
}

fn encode_cuc_p_field<'a>(env: Env<'a>, p: CcsdsCucPField) -> Term<'a> {
    (
        p.agency_epoch,
        p.coarse_octets,
        p.fine_octets,
        p.agency_reserved_bits,
        p.t_field_len(),
    )
        .encode(env)
}

fn encode_cuc_time<'a>(env: Env<'a>, cuc: CcsdsCucTime) -> Term<'a> {
    (
        encode_cuc_epoch(env, cuc.epoch),
        cuc.coarse_octets,
        cuc.fine_octets,
        cuc.coarse_seconds,
        cuc.fine_fraction as i128,
    )
        .encode(env)
}

fn build_cuc_time(
    epoch_term: Term<'_>,
    coarse_octets: u8,
    fine_octets: u8,
    coarse_seconds: u64,
    fine_fraction: i128,
) -> Result<CcsdsCucTime, CcsdsTimeError> {
    let epoch = decode_cuc_epoch(epoch_term)?;
    let fine_u128 = u128::try_from(fine_fraction).map_err(|_| CcsdsTimeError::InvalidFormat {
        field: "fine_fraction",
        reason: "must be a non-negative integer",
    })?;
    CcsdsCucTime::new(epoch, coarse_octets, fine_octets, coarse_seconds, fine_u128)
}

#[rustler::nif]
fn ccsds_time_constants() -> (i32, f64, i32) {
    (CCSDS_EPOCH_MJD, CCSDS_EPOCH_JD, CCSDS_AGENCY_1950_EPOCH_MJD)
}

#[rustler::nif]
fn ccsds_cds_p_field_new<'a>(
    env: Env<'a>,
    agency_epoch: bool,
    day_width_atom: Atom,
    resolution_atom: Atom,
) -> Term<'a> {
    let day_width = match decode_cds_day_width(day_width_atom) {
        Ok(w) => w,
        Err(err) => return (atoms::error(), ccsds_error_term(&err)).encode(env),
    };
    let resolution = match decode_cds_resolution(resolution_atom) {
        Ok(r) => r,
        Err(err) => return (atoms::error(), ccsds_error_term(&err)).encode(env),
    };
    let p = CcsdsCdsPField::new(agency_epoch, day_width, resolution);
    (atoms::ok(), encode_cds_p_field(env, p)).encode(env)
}

#[rustler::nif]
fn ccsds_cds_p_field_from_byte<'a>(env: Env<'a>, Int(byte): Int<u8>) -> Term<'a> {
    match CcsdsCdsPField::from_byte(byte) {
        Ok(p) => (atoms::ok(), encode_cds_p_field(env, p)).encode(env),
        Err(err) => (atoms::error(), ccsds_error_term(&err)).encode(env),
    }
}

#[rustler::nif]
fn ccsds_cds_p_field_to_byte<'a>(
    env: Env<'a>,
    agency_epoch: bool,
    day_width_atom: Atom,
    resolution_atom: Atom,
) -> Term<'a> {
    let day_width = match decode_cds_day_width(day_width_atom) {
        Ok(w) => w,
        Err(err) => return (atoms::error(), ccsds_error_term(&err)).encode(env),
    };
    let resolution = match decode_cds_resolution(resolution_atom) {
        Ok(r) => r,
        Err(err) => return (atoms::error(), ccsds_error_term(&err)).encode(env),
    };
    let p = CcsdsCdsPField::new(agency_epoch, day_width, resolution);
    (atoms::ok(), p.to_byte()).encode(env)
}

#[rustler::nif]
fn ccsds_cds_new<'a>(
    env: Env<'a>,
    epoch_term: Term<'a>,
    day_width_atom: Atom,
    days: u32,
    millis_of_day: u32,
    sub_millis_term: Term<'a>,
) -> Term<'a> {
    match build_cds_time(
        epoch_term,
        day_width_atom,
        days,
        millis_of_day,
        sub_millis_term,
    ) {
        Ok(cds) => (atoms::ok(), encode_cds_time(env, cds)).encode(env),
        Err(err) => (atoms::error(), ccsds_error_term(&err)).encode(env),
    }
}

#[rustler::nif]
fn ccsds_cds_meta<'a>(
    env: Env<'a>,
    epoch_term: Term<'a>,
    day_width_atom: Atom,
    days: u32,
    millis_of_day: u32,
    sub_millis_term: Term<'a>,
) -> Term<'a> {
    match build_cds_time(
        epoch_term,
        day_width_atom,
        days,
        millis_of_day,
        sub_millis_term,
    ) {
        Ok(cds) => (
            atoms::ok(),
            (
                encode_cds_p_field(env, cds.p_field()),
                cds.p_field_byte(),
                cds.epoch_mjd(),
            ),
        )
            .encode(env),
        Err(err) => (atoms::error(), ccsds_error_term(&err)).encode(env),
    }
}

#[rustler::nif]
fn ccsds_cds_to_instant<'a>(
    env: Env<'a>,
    epoch_term: Term<'a>,
    day_width_atom: Atom,
    days: u32,
    millis_of_day: u32,
    sub_millis_term: Term<'a>,
) -> Term<'a> {
    let cds = match build_cds_time(
        epoch_term,
        day_width_atom,
        days,
        millis_of_day,
        sub_millis_term,
    ) {
        Ok(cds) => cds,
        Err(err) => return (atoms::error(), ccsds_error_term(&err)).encode(env),
    };
    match Instant::from_ccsds_cds(cds) {
        Ok(instant) => (atoms::ok(), encode_instant_term(env, instant)).encode(env),
        Err(err) => (atoms::error(), ccsds_error_term(&err)).encode(env),
    }
}

#[rustler::nif]
fn ccsds_cds_from_instant<'a>(
    env: Env<'a>,
    instant_term: Term<'a>,
    epoch_term: Term<'a>,
    day_width_atom: Atom,
    resolution_atom: Atom,
) -> Term<'a> {
    let instant = match decode_instant_term(instant_term) {
        Ok(i) => i,
        Err((_, reason)) => {
            return (
                atoms::error(),
                ccsds_error_term(&CcsdsTimeError::OutOfRange { reason }),
            )
                .encode(env)
        }
    };
    let epoch = match decode_cds_epoch(epoch_term) {
        Ok(e) => e,
        Err(err) => return (atoms::error(), ccsds_error_term(&err)).encode(env),
    };
    let day_width = match decode_cds_day_width(day_width_atom) {
        Ok(w) => w,
        Err(err) => return (atoms::error(), ccsds_error_term(&err)).encode(env),
    };
    let resolution = match decode_cds_resolution(resolution_atom) {
        Ok(r) => r,
        Err(err) => return (atoms::error(), ccsds_error_term(&err)).encode(env),
    };
    match instant.to_ccsds_cds(epoch, day_width, resolution) {
        Ok(cds) => (atoms::ok(), encode_cds_time(env, cds)).encode(env),
        Err(err) => (atoms::error(), ccsds_error_term(&err)).encode(env),
    }
}

#[rustler::nif]
fn ccsds_cds_decode<'a>(
    env: Env<'a>,
    bytes: Binary<'a>,
    implicit_p_field_term: Term<'a>,
    agency_epoch_mjd_term: Term<'a>,
) -> Term<'a> {
    let implicit_p_field = if is_nil(implicit_p_field_term) {
        None
    } else {
        match implicit_p_field_term.decode::<Int<u8>>() {
            Ok(Int(b)) => Some(b),
            Err(_) => {
                return (
                    atoms::error(),
                    ccsds_invalid_format("implicit_p_field", "expected nil or u8"),
                )
                    .encode(env)
            }
        }
    };
    let agency_epoch_mjd = if is_nil(agency_epoch_mjd_term) {
        None
    } else {
        match agency_epoch_mjd_term.decode::<i32>() {
            Ok(m) => Some(m),
            Err(_) => {
                return (
                    atoms::error(),
                    ccsds_invalid_format("agency_epoch_mjd", "expected nil or i32"),
                )
                    .encode(env)
            }
        }
    };
    match decode_ccsds_cds(bytes.as_slice(), implicit_p_field, agency_epoch_mjd) {
        Ok(cds) => (atoms::ok(), encode_cds_time(env, cds)).encode(env),
        Err(err) => (atoms::error(), ccsds_error_term(&err)).encode(env),
    }
}

#[rustler::nif]
fn ccsds_cds_encode<'a>(
    env: Env<'a>,
    epoch_term: Term<'a>,
    day_width_atom: Atom,
    days: u32,
    millis_of_day: u32,
    sub_millis_term: Term<'a>,
    include_p_field: bool,
) -> Term<'a> {
    let cds = match build_cds_time(
        epoch_term,
        day_width_atom,
        days,
        millis_of_day,
        sub_millis_term,
    ) {
        Ok(cds) => cds,
        Err(err) => return (atoms::error(), ccsds_error_term(&err)).encode(env),
    };
    match encode_ccsds_cds(cds, include_p_field) {
        Ok(wire) => (atoms::ok(), vec_to_binary(env, &wire)).encode(env),
        Err(err) => (atoms::error(), ccsds_error_term(&err)).encode(env),
    }
}

#[rustler::nif]
fn ccsds_cuc_p_field_new<'a>(
    env: Env<'a>,
    agency_epoch: bool,
    Int(coarse_octets): Int<u8>,
    Int(fine_octets): Int<u8>,
    Int(agency_reserved_bits): Int<u8>,
) -> Term<'a> {
    match CcsdsCucPField::new(agency_epoch, coarse_octets, fine_octets) {
        Ok(mut p) => {
            p.agency_reserved_bits = agency_reserved_bits;
            // Validate agency_reserved_bits via to_bytes()
            if let Err(err) = p.to_bytes() {
                return (atoms::error(), ccsds_error_term(&err)).encode(env);
            }
            (atoms::ok(), encode_cuc_p_field(env, p)).encode(env)
        }
        Err(err) => (atoms::error(), ccsds_error_term(&err)).encode(env),
    }
}

#[rustler::nif]
fn ccsds_cuc_p_field_from_bytes<'a>(env: Env<'a>, bytes: Binary<'a>) -> Term<'a> {
    match CcsdsCucPField::from_bytes(bytes.as_slice()) {
        Ok((p, len)) => (atoms::ok(), (encode_cuc_p_field(env, p), len)).encode(env),
        Err(err) => (atoms::error(), ccsds_error_term(&err)).encode(env),
    }
}

#[rustler::nif]
fn ccsds_cuc_p_field_to_bytes<'a>(
    env: Env<'a>,
    agency_epoch: bool,
    Int(coarse_octets): Int<u8>,
    Int(fine_octets): Int<u8>,
    Int(agency_reserved_bits): Int<u8>,
) -> Term<'a> {
    let mut p = match CcsdsCucPField::new(agency_epoch, coarse_octets, fine_octets) {
        Ok(p) => p,
        Err(err) => return (atoms::error(), ccsds_error_term(&err)).encode(env),
    };
    p.agency_reserved_bits = agency_reserved_bits;
    match p.to_bytes() {
        Ok(wire) => (atoms::ok(), vec_to_binary(env, &wire)).encode(env),
        Err(err) => (atoms::error(), ccsds_error_term(&err)).encode(env),
    }
}

#[rustler::nif]
fn ccsds_cuc_new<'a>(
    env: Env<'a>,
    epoch_term: Term<'a>,
    Int(coarse_octets): Int<u8>,
    Int(fine_octets): Int<u8>,
    coarse_seconds: u64,
    fine_fraction: i128,
) -> Term<'a> {
    match build_cuc_time(
        epoch_term,
        coarse_octets,
        fine_octets,
        coarse_seconds,
        fine_fraction,
    ) {
        Ok(cuc) => (atoms::ok(), encode_cuc_time(env, cuc)).encode(env),
        Err(err) => (atoms::error(), ccsds_error_term(&err)).encode(env),
    }
}

#[rustler::nif]
fn ccsds_cuc_p_field<'a>(
    env: Env<'a>,
    epoch_term: Term<'a>,
    Int(coarse_octets): Int<u8>,
    Int(fine_octets): Int<u8>,
    coarse_seconds: u64,
    fine_fraction: i128,
) -> Term<'a> {
    let cuc = match build_cuc_time(
        epoch_term,
        coarse_octets,
        fine_octets,
        coarse_seconds,
        fine_fraction,
    ) {
        Ok(cuc) => cuc,
        Err(err) => return (atoms::error(), ccsds_error_term(&err)).encode(env),
    };
    match cuc.p_field() {
        Ok(p) => (atoms::ok(), encode_cuc_p_field(env, p)).encode(env),
        Err(err) => (atoms::error(), ccsds_error_term(&err)).encode(env),
    }
}

#[rustler::nif]
fn ccsds_cuc_to_instant<'a>(
    env: Env<'a>,
    epoch_term: Term<'a>,
    Int(coarse_octets): Int<u8>,
    Int(fine_octets): Int<u8>,
    coarse_seconds: u64,
    fine_fraction: i128,
) -> Term<'a> {
    let cuc = match build_cuc_time(
        epoch_term,
        coarse_octets,
        fine_octets,
        coarse_seconds,
        fine_fraction,
    ) {
        Ok(cuc) => cuc,
        Err(err) => return (atoms::error(), ccsds_error_term(&err)).encode(env),
    };
    match Instant::from_ccsds_cuc(cuc) {
        Ok(instant) => (atoms::ok(), encode_instant_term(env, instant)).encode(env),
        Err(err) => (atoms::error(), ccsds_error_term(&err)).encode(env),
    }
}

#[rustler::nif]
fn ccsds_cuc_from_instant<'a>(
    env: Env<'a>,
    instant_term: Term<'a>,
    epoch_term: Term<'a>,
    Int(coarse_octets): Int<u8>,
    Int(fine_octets): Int<u8>,
) -> Term<'a> {
    let instant = match decode_instant_term(instant_term) {
        Ok(i) => i,
        Err((_, reason)) => {
            return (
                atoms::error(),
                ccsds_error_term(&CcsdsTimeError::OutOfRange { reason }),
            )
                .encode(env)
        }
    };
    let epoch = match decode_cuc_epoch(epoch_term) {
        Ok(e) => e,
        Err(err) => return (atoms::error(), ccsds_error_term(&err)).encode(env),
    };
    match instant.to_ccsds_cuc(epoch, coarse_octets, fine_octets) {
        Ok(cuc) => (atoms::ok(), encode_cuc_time(env, cuc)).encode(env),
        Err(err) => (atoms::error(), ccsds_error_term(&err)).encode(env),
    }
}

#[rustler::nif]
fn ccsds_cuc_decode<'a>(
    env: Env<'a>,
    bytes: Binary<'a>,
    implicit_p_field_term: Term<'a>,
    agency_epoch_term: Term<'a>,
) -> Term<'a> {
    let implicit_p_field = if is_nil(implicit_p_field_term) {
        None
    } else {
        match implicit_p_field_term.decode::<(bool, Int<u8>, Int<u8>, Int<u8>)>() {
            Ok((agency_epoch, Int(coarse_octets), Int(fine_octets), Int(reserved))) => {
                match CcsdsCucPField::new(agency_epoch, coarse_octets, fine_octets) {
                    Ok(mut p) => {
                        p.agency_reserved_bits = reserved;
                        Some(p)
                    }
                    Err(err) => return (atoms::error(), ccsds_error_term(&err)).encode(env),
                }
            }
            Err(_) => {
                return (
                    atoms::error(),
                    ccsds_invalid_format(
                        "implicit_p_field",
                        "expected nil or {agency_epoch, coarse_octets, fine_octets, agency_reserved_bits}",
                    ),
                )
                    .encode(env)
            }
        }
    };
    let agency_epoch: Option<(TimeScale, i32)> = if is_nil(agency_epoch_term) {
        None
    } else {
        match agency_epoch_term.decode::<(String, i32)>() {
            Ok((scale_str, mjd)) => match parse_time_scale_all(&scale_str) {
                Some(scale) => Some((scale, mjd)),
                None => {
                    return (
                        atoms::error(),
                        ccsds_invalid_format("agency_epoch", "unknown time scale"),
                    )
                        .encode(env)
                }
            },
            Err(_) => {
                return (
                    atoms::error(),
                    ccsds_invalid_format("agency_epoch", "expected nil or {scale, mjd}"),
                )
                    .encode(env)
            }
        }
    };
    match decode_ccsds_cuc(bytes.as_slice(), implicit_p_field, agency_epoch) {
        Ok(cuc) => (atoms::ok(), encode_cuc_time(env, cuc)).encode(env),
        Err(err) => (atoms::error(), ccsds_error_term(&err)).encode(env),
    }
}

#[rustler::nif]
fn ccsds_cuc_encode<'a>(
    env: Env<'a>,
    epoch_term: Term<'a>,
    Int(coarse_octets): Int<u8>,
    Int(fine_octets): Int<u8>,
    coarse_seconds: u64,
    fine_fraction: i128,
    include_p_field: bool,
) -> Term<'a> {
    let cuc = match build_cuc_time(
        epoch_term,
        coarse_octets,
        fine_octets,
        coarse_seconds,
        fine_fraction,
    ) {
        Ok(cuc) => cuc,
        Err(err) => return (atoms::error(), ccsds_error_term(&err)).encode(env),
    };
    match encode_ccsds_cuc(cuc, include_p_field) {
        Ok(wire) => (atoms::ok(), vec_to_binary(env, &wire)).encode(env),
        Err(err) => (atoms::error(), ccsds_error_term(&err)).encode(env),
    }
}

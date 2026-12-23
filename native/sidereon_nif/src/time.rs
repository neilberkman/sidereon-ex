//! Rustler boundary for GNSS/astronomical time-scale offsets.
//!
//! Pure glue over `sidereon_core::astro::time`: it maps a time-scale
//! abbreviation onto the core [`TimeScale`], calls the relocated offset
//! functions, and encodes `{:ok, seconds}` / `{:error, reason}`. The offset
//! algebra (atomic constants, leap-second resolution) lives in the crate.

use rustler::{Atom, Encoder, Env, NifResult, ResourceArc, Term};
use sidereon_core::astro::time::civil;
use sidereon_core::astro::time::model::{Instant, InstantRepr, JulianDateSplit, TimeScale};
use sidereon_core::astro::time::scales::{
    find_leap_seconds, gps_utc_offset_s as core_gps_utc_offset_s, julian_day_number,
    leap_second_table, tai_utc_offset_s as core_tai_utc_offset_s, ut1_coverage,
};
use sidereon_core::astro::time::{
    instant_from_calendar, instant_from_day_of_year, instant_from_julian_date_split,
    instant_from_unix_microseconds, instant_to_calendar, instant_to_day_of_year,
    instant_to_j2000_seconds, instant_to_julian_date_split, instant_to_rounded_unix_microseconds,
    instant_to_rounded_whole_j2000_seconds, CalendarDateTime, LeapSecondHandling,
    TimeConversionError, TimeModelError, TimeRounding,
};
use sidereon_core::astro::time::{timescale_offset_at_s, timescale_offset_s, TimeOffsetError};
use sidereon_core::astro::time::{ExactEpoch, ExactEpochQuery, RtklibEpoch};

mod atoms {
    rustler::atoms! {
        ok,
        error,
        unknown_time_scale,
        epoch_required,
        unsupported,
        non_finite_epoch,
        invalid_instant,
        invalid_exact_epoch,
        invalid_rtklib_epoch,
        less,
        equal,
        greater,
        julian_date,
        nanos,
        utc_civil,
        infinity,
        neg_infinity,
        nan
    }
}

pub struct RtklibEpochResource {
    pub epoch: RtklibEpoch,
}

#[rustler::resource_impl]
impl rustler::Resource for RtklibEpochResource {}

pub(crate) fn encode_rtklib_epoch<'a>(env: Env<'a>, epoch: RtklibEpoch) -> Term<'a> {
    (atoms::ok(), ResourceArc::new(RtklibEpochResource { epoch })).encode(env)
}

pub(crate) fn parse_time_scale_all(abbrev: &str) -> Option<TimeScale> {
    Some(match abbrev.trim().to_ascii_uppercase().as_str() {
        "UTC" => TimeScale::Utc,
        "TAI" => TimeScale::Tai,
        "TT" => TimeScale::Tt,
        "TCG" => TimeScale::Tcg,
        "TDB" => TimeScale::Tdb,
        "TCB" => TimeScale::Tcb,
        "GPST" | "GPS" => TimeScale::Gpst,
        "GST" | "GALILEO" => TimeScale::Gst,
        "BDT" | "BEIDOU" => TimeScale::Bdt,
        "GLONASST" | "GLONASS" => TimeScale::Glonasst,
        "QZSST" | "QZSS" => TimeScale::Qzsst,
        _ => return None,
    })
}

/// The refusal of a time conversion as the two-field time-model error the
/// boundary reports for an epoch.
pub(crate) fn conversion_as_model_error(error: TimeConversionError) -> TimeModelError {
    let reason = match error {
        TimeConversionError::NotFinite { .. } => "must be finite",
        TimeConversionError::OutOfRange { reason, .. }
        | TimeConversionError::InvalidLeapSecond { reason, .. }
        | TimeConversionError::UnsupportedScale { reason, .. }
        | TimeConversionError::NotWholeUnit { reason, .. } => reason,
        TimeConversionError::BeforeLeapSecondTable { .. } => "precedes the leap-second table",
        _ => "cannot be converted",
    };
    TimeModelError::InvalidInput {
        field: error.field(),
        reason,
    }
}

/// An instant from the two parts of a Julian date in `scale`.
///
/// The parts are checked by [`JulianDateSplit::new`] and carried by
/// [`instant_from_julian_date_split`], which keeps a stored `:60` label.
pub(crate) fn instant_from_split(
    scale: TimeScale,
    jd_whole: f64,
    fraction: f64,
) -> Result<Instant, TimeModelError> {
    let split = JulianDateSplit::new(jd_whole, fraction)?;
    instant_from_julian_date_split(scale, split.jd_whole, split.fraction)
        .map_err(conversion_as_model_error)
}

/// The stored split of an instant, or the split of its nanosecond count.
pub(crate) fn split_of_instant(instant: Instant) -> Result<JulianDateSplit, TimeConversionError> {
    match instant.julian_date() {
        Some(split) => Ok(split),
        None => instant_to_julian_date_split(instant),
    }
}

/// An instant from calendar fields whose second comes with whole microseconds.
/// `None` is a date or time the calendar of `scale` does not have.
pub(crate) fn instant_from_civil_microseconds(
    scale: TimeScale,
    (year, month, day): (i32, i32, i32),
    (hour, minute, second, microsecond): (i32, i32, i32, i32),
) -> Option<Instant> {
    let field = |value: i32| u8::try_from(value).ok();
    instant_from_calendar(
        scale,
        year,
        field(month)?,
        field(day)?,
        field(hour)?,
        field(minute)?,
        f64::from(second) + f64::from(microsecond) / 1.0e6,
    )
    .ok()
}

/// `{{y, m, d}, {h, min, s, us}}`, the calendar fields of the host's date types.
type CalendarTerm = ((i32, i32, i32), (i32, i32, i32, i32));

/// Calendar fields to the nearest microsecond, as `{{y, m, d}, {h, min, s, us}}`.
/// The fields are read as those of a scale without a second 60, which is what
/// the host's date types hold.
pub(crate) fn calendar_to_microseconds(
    (year, month, day): (i32, i32, i32),
    (hour, minute, second): (i32, i32, f64),
) -> Result<CalendarTerm, TimeConversionError> {
    let field = |value: i32, field: &'static str| {
        u8::try_from(value).map_err(|_| TimeConversionError::OutOfRange {
            field,
            reason: "is not a calendar field",
        })
    };
    let unix_us = instant_to_rounded_unix_microseconds(
        instant_from_calendar(
            TimeScale::Gpst,
            year,
            field(month, "month")?,
            field(day, "day")?,
            field(hour, "hour")?,
            field(minute, "minute")?,
            second,
        )?,
        TimeRounding::Nearest,
        LeapSecondHandling::Refuse,
    )?;
    let calendar = instant_to_calendar(instant_from_unix_microseconds(TimeScale::Gpst, unix_us)?)?;
    let whole = calendar.second.trunc();
    Ok((
        (
            calendar.year,
            i32::from(calendar.month),
            i32::from(calendar.day),
        ),
        (
            i32::from(calendar.hour),
            i32::from(calendar.minute),
            whole as i32,
            ((calendar.second - whole) * 1.0e6).round() as i32,
        ),
    ))
}

pub(crate) fn decode_f64_or_non_finite(term: Term<'_>) -> Option<f64> {
    if let Ok(v) = term.decode::<f64>() {
        return Some(v);
    }
    if let Ok(v) = term.decode::<i64>() {
        return Some(v as f64);
    }
    if let Ok(atom) = term.decode::<Atom>() {
        if atom == atoms::infinity() {
            return Some(f64::INFINITY);
        }
        if atom == atoms::neg_infinity() {
            return Some(f64::NEG_INFINITY);
        }
        if atom == atoms::nan() {
            return Some(f64::NAN);
        }
    }
    None
}

pub(crate) fn decode_instant_term(term: Term<'_>) -> Result<Instant, (&'static str, &'static str)> {
    if let Ok((tag, scale, jd_whole, fraction)) = term.decode::<(Atom, String, Term, Term)>() {
        if tag == atoms::julian_date() {
            let scale = parse_time_scale_all(&scale).ok_or(("scale", "unknown time scale"))?;
            let jd_whole =
                decode_f64_or_non_finite(jd_whole).ok_or(("jd_whole", "must be a number"))?;
            let fraction =
                decode_f64_or_non_finite(fraction).ok_or(("fraction", "must be a number"))?;
            return instant_from_split(scale, jd_whole, fraction)
                .map_err(|TimeModelError::InvalidInput { field, reason }| (field, reason));
        }
    }
    if let Ok((tag, scale, nanos)) = term.decode::<(Atom, String, i128)>() {
        if tag == atoms::nanos() {
            let scale = parse_time_scale_all(&scale).ok_or(("scale", "unknown time scale"))?;
            return Ok(Instant::from_nanos(scale, nanos));
        }
    }
    if let Ok((tag, year, month, day, hour, minute, second)) =
        term.decode::<(Atom, i32, i32, i32, i32, i32, Term)>()
    {
        if tag == atoms::utc_civil() {
            let second = decode_f64_or_non_finite(second).ok_or(("second", "must be a number"))?;
            return Instant::from_utc_civil(year, month, day, hour, minute, second)
                .map_err(|TimeModelError::InvalidInput { field, reason }| (field, reason));
        }
    }
    Err((
        "instant",
        "expected {:julian_date, scale, jd_whole, fraction}, {:nanos, scale, nanos}, or {:utc_civil, y, m, d, h, min, s}",
    ))
}

pub(crate) fn encode_instant_term<'a>(env: Env<'a>, instant: Instant) -> Term<'a> {
    let scale = instant.scale.abbrev();
    match instant.repr {
        InstantRepr::JulianDate(split) => {
            (atoms::julian_date(), scale, split.jd_whole, split.fraction).encode(env)
        }
        InstantRepr::Nanos(nanos) => (atoms::nanos(), scale, nanos).encode(env),
    }
}

#[rustler::nif]
fn rtklib_epoch_new<'a>(env: Env<'a>, whole_j2000_s: i64, fraction_s: f64) -> Term<'a> {
    match RtklibEpoch::new(whole_j2000_s, fraction_s) {
        Some(epoch) => encode_rtklib_epoch(env, epoch),
        None => (atoms::error(), atoms::invalid_rtklib_epoch()).encode(env),
    }
}

#[rustler::nif]
fn rtklib_epoch_from_civil<'a>(
    env: Env<'a>,
    year: i32,
    month: i32,
    day: i32,
    hour: i32,
    minute: i32,
    second: f64,
) -> Term<'a> {
    match RtklibEpoch::from_civil(year, month, day, hour, minute, second) {
        Some(epoch) => encode_rtklib_epoch(env, epoch),
        None => (atoms::error(), atoms::invalid_rtklib_epoch()).encode(env),
    }
}

#[rustler::nif]
fn rtklib_epoch_parts(handle: ResourceArc<RtklibEpochResource>) -> (i64, f64) {
    handle.epoch.parts()
}

#[rustler::nif]
fn rtklib_epoch_checked_add_seconds<'a>(
    env: Env<'a>,
    handle: ResourceArc<RtklibEpochResource>,
    delta_s: f64,
) -> Term<'a> {
    match handle.epoch.checked_add_seconds(delta_s) {
        Some(epoch) => encode_rtklib_epoch(env, epoch),
        None => (atoms::error(), atoms::invalid_rtklib_epoch()).encode(env),
    }
}

#[rustler::nif]
fn rtklib_epoch_seconds_since(
    later: ResourceArc<RtklibEpochResource>,
    earlier: ResourceArc<RtklibEpochResource>,
) -> f64 {
    later.epoch.seconds_since(earlier.epoch)
}

#[rustler::nif]
fn rtklib_epoch_equal(
    left: ResourceArc<RtklibEpochResource>,
    right: ResourceArc<RtklibEpochResource>,
) -> bool {
    left.epoch == right.epoch
}

pub struct ExactEpochResource {
    pub epoch: ExactEpoch,
}

#[rustler::resource_impl]
impl rustler::Resource for ExactEpochResource {}

pub struct ExactEpochQueryResource {
    pub query: ExactEpochQuery,
}

#[rustler::resource_impl]
impl rustler::Resource for ExactEpochQueryResource {}

fn encode_exact_epoch<'a>(env: Env<'a>, epoch: ExactEpoch) -> Term<'a> {
    (atoms::ok(), ResourceArc::new(ExactEpochResource { epoch })).encode(env)
}

fn encode_exact_query<'a>(env: Env<'a>, query: ExactEpochQuery) -> Term<'a> {
    (
        atoms::ok(),
        ResourceArc::new(ExactEpochQueryResource { query }),
    )
        .encode(env)
}

#[rustler::nif]
fn exact_epoch_from_civil<'a>(
    env: Env<'a>,
    year: i32,
    month: i32,
    day: i32,
    hour: i32,
    minute: i32,
    second: f64,
) -> Term<'a> {
    match ExactEpoch::from_civil(year, month, day, hour, minute, second) {
        Some(epoch) => encode_exact_epoch(env, epoch),
        None => (atoms::error(), atoms::invalid_exact_epoch()).encode(env),
    }
}

#[rustler::nif]
fn exact_epoch_new<'a>(env: Env<'a>, seconds: i64, attoseconds: u64) -> Term<'a> {
    match ExactEpoch::new(seconds, attoseconds) {
        Some(epoch) => encode_exact_epoch(env, epoch),
        None => (atoms::error(), atoms::invalid_exact_epoch()).encode(env),
    }
}

#[rustler::nif]
fn exact_epoch_from_j2000_seconds<'a>(env: Env<'a>, seconds: f64) -> Term<'a> {
    match ExactEpoch::from_j2000_seconds(seconds) {
        Some(epoch) => encode_exact_epoch(env, epoch),
        None => (atoms::error(), atoms::invalid_exact_epoch()).encode(env),
    }
}

#[rustler::nif]
fn exact_epoch_fields(
    handle: rustler::ResourceArc<ExactEpochResource>,
) -> (i64, u64, (i64, u16), f64) {
    let epoch = handle.epoch;
    (
        epoch.whole_seconds(),
        epoch.attoseconds(),
        epoch.sub_attosecond(),
        epoch.j2000_seconds(),
    )
}

#[rustler::nif]
fn exact_epoch_seconds_since(
    later: rustler::ResourceArc<ExactEpochResource>,
    earlier: rustler::ResourceArc<ExactEpochResource>,
) -> f64 {
    later.epoch.seconds_since(earlier.epoch)
}

#[rustler::nif]
fn exact_epoch_checked_add_seconds<'a>(
    env: Env<'a>,
    handle: rustler::ResourceArc<ExactEpochResource>,
    seconds: f64,
) -> Term<'a> {
    match handle.epoch.checked_add_seconds(seconds) {
        Some(epoch) => encode_exact_epoch(env, epoch),
        None => (atoms::error(), atoms::invalid_exact_epoch()).encode(env),
    }
}

#[rustler::nif]
fn exact_epoch_checked_sub_seconds<'a>(
    env: Env<'a>,
    handle: rustler::ResourceArc<ExactEpochResource>,
    seconds: f64,
) -> Term<'a> {
    match handle.epoch.checked_sub_seconds(seconds) {
        Some(epoch) => encode_exact_epoch(env, epoch),
        None => (atoms::error(), atoms::invalid_exact_epoch()).encode(env),
    }
}

#[rustler::nif]
fn exact_epoch_split_julian_date(handle: rustler::ResourceArc<ExactEpochResource>) -> (f64, f64) {
    handle.epoch.split_julian_date()
}

#[rustler::nif]
fn exact_epoch_compare(
    later: rustler::ResourceArc<ExactEpochResource>,
    earlier: rustler::ResourceArc<ExactEpochResource>,
) -> rustler::Atom {
    match later.epoch.cmp(&earlier.epoch) {
        std::cmp::Ordering::Less => atoms::less(),
        std::cmp::Ordering::Equal => atoms::equal(),
        std::cmp::Ordering::Greater => atoms::greater(),
    }
}

#[rustler::nif]
fn exact_epoch_query(
    handle: rustler::ResourceArc<ExactEpochResource>,
) -> rustler::ResourceArc<ExactEpochQueryResource> {
    rustler::ResourceArc::new(ExactEpochQueryResource {
        query: handle.epoch.query(),
    })
}

#[rustler::nif]
fn exact_epoch_query_from_binary_j2000_seconds<'a>(env: Env<'a>, seconds: f64) -> Term<'a> {
    match ExactEpoch::from_binary_j2000_seconds(seconds) {
        Some(query) => encode_exact_query(env, query),
        None => (atoms::error(), atoms::invalid_exact_epoch()).encode(env),
    }
}

#[rustler::nif]
fn exact_epoch_query_epoch(
    handle: rustler::ResourceArc<ExactEpochQueryResource>,
) -> rustler::ResourceArc<ExactEpochResource> {
    rustler::ResourceArc::new(ExactEpochResource {
        epoch: handle.query.epoch(),
    })
}

#[rustler::nif]
fn exact_epoch_query_add_binary_seconds<'a>(
    env: Env<'a>,
    handle: rustler::ResourceArc<ExactEpochQueryResource>,
    seconds: f64,
) -> Term<'a> {
    match handle.query.clone().checked_add_binary_seconds(seconds) {
        Some(query) => encode_exact_query(env, query),
        None => (atoms::error(), atoms::invalid_exact_epoch()).encode(env),
    }
}

#[rustler::nif]
fn exact_epoch_query_sub_binary_seconds<'a>(
    env: Env<'a>,
    handle: rustler::ResourceArc<ExactEpochQueryResource>,
    seconds: f64,
) -> Term<'a> {
    match handle.query.clone().checked_sub_binary_seconds(seconds) {
        Some(query) => encode_exact_query(env, query),
        None => (atoms::error(), atoms::invalid_exact_epoch()).encode(env),
    }
}

#[rustler::nif]
fn exact_epoch_query_seconds_since(
    query: rustler::ResourceArc<ExactEpochQueryResource>,
    earlier: rustler::ResourceArc<ExactEpochResource>,
) -> f64 {
    query.query.seconds_since(earlier.epoch)
}

#[rustler::nif]
fn exact_epoch_query_seconds_since_query(
    query: rustler::ResourceArc<ExactEpochQueryResource>,
    earlier: rustler::ResourceArc<ExactEpochQueryResource>,
) -> f64 {
    query.query.seconds_since_query(&earlier.query)
}

#[rustler::nif]
fn exact_epoch_query_equal(
    left: rustler::ResourceArc<ExactEpochQueryResource>,
    right: rustler::ResourceArc<ExactEpochQueryResource>,
) -> bool {
    left.query == right.query
}

#[rustler::nif]
fn exact_epoch_query_j2000_seconds(handle: rustler::ResourceArc<ExactEpochQueryResource>) -> f64 {
    handle.query.j2000_seconds()
}

/// Map a time-scale abbreviation onto the core [`TimeScale`]. Covers every
/// scale the core knows, including TCG/TCB and the GNSS scales.
fn scale_from_abbrev(abbrev: &str) -> Option<TimeScale> {
    Some(match abbrev {
        "UTC" => TimeScale::Utc,
        "TAI" => TimeScale::Tai,
        "TT" => TimeScale::Tt,
        "TCG" => TimeScale::Tcg,
        "TDB" => TimeScale::Tdb,
        "TCB" => TimeScale::Tcb,
        "GPST" => TimeScale::Gpst,
        "GST" => TimeScale::Gst,
        "BDT" => TimeScale::Bdt,
        "GLONASST" => TimeScale::Glonasst,
        "QZSST" => TimeScale::Qzsst,
        _ => return None,
    })
}

fn encode_offset_error<'a>(env: Env<'a>, err: TimeOffsetError) -> Term<'a> {
    let reason = match err {
        TimeOffsetError::EpochRequired(scale) => {
            (atoms::epoch_required(), scale.to_string()).encode(env)
        }
        TimeOffsetError::Unsupported(scale) => {
            (atoms::unsupported(), scale.to_string()).encode(env)
        }
        TimeOffsetError::NonFiniteEpoch(scale) => {
            (atoms::non_finite_epoch(), scale.to_string()).encode(env)
        }
    };
    (atoms::error(), reason).encode(env)
}

/// Fixed inter-system offset `to - from` in seconds for atomic scales. Errors
/// for the UTC-based scales (UTC/GLONASST), whose offset is epoch-dependent (use
/// [`timescale_offset_at`]), and for TDB.
#[rustler::nif]
fn timescale_offset<'a>(env: Env<'a>, from: String, to: String) -> Term<'a> {
    let (Some(from), Some(to)) = (scale_from_abbrev(&from), scale_from_abbrev(&to)) else {
        return (atoms::error(), atoms::unknown_time_scale()).encode(env);
    };
    match timescale_offset_s(from, to) {
        Ok(seconds) => (atoms::ok(), seconds).encode(env),
        Err(err) => encode_offset_error(env, err),
    }
}

/// Leap-aware inter-system offset `to - from` in seconds at `utc_jd` (UTC
/// Julian date). `utc_jd` only matters when a scale is UTC-based.
#[rustler::nif]
fn timescale_offset_at<'a>(env: Env<'a>, from: String, to: String, utc_jd: f64) -> Term<'a> {
    let (Some(from), Some(to)) = (scale_from_abbrev(&from), scale_from_abbrev(&to)) else {
        return (atoms::error(), atoms::unknown_time_scale()).encode(env);
    };
    match timescale_offset_at_s(from, to, utc_jd) {
        Ok(seconds) => (atoms::ok(), seconds).encode(env),
        Err(err) => encode_offset_error(env, err),
    }
}

#[rustler::nif]
fn leap_seconds(year: i32, month: i32, day: i32) -> f64 {
    leap_seconds_for_date(year, month, day)
}

fn leap_seconds_for_date(year: i32, month: i32, day: i32) -> f64 {
    let jd_utc_midnight = julian_day_number(year, month, day) as f64 - 0.5;
    find_leap_seconds(jd_utc_midnight)
}

/// GPS - UTC (the GNSS leap-second offset broadcast in the nav message, 18 s
/// from 2017) at UTC midnight on the given date.
#[rustler::nif]
fn gps_utc_offset_s(year: i32, month: i32, day: i32) -> f64 {
    core_gps_utc_offset_s(jd_utc_midnight(year, month, day))
}

/// TAI - UTC (the IERS Bulletin C quantity, 37 s from 2017) at UTC midnight on
/// the given date.
#[rustler::nif]
fn tai_utc_offset_s(year: i32, month: i32, day: i32) -> f64 {
    core_tai_utc_offset_s(jd_utc_midnight(year, month, day))
}

fn jd_utc_midnight(year: i32, month: i32, day: i32) -> f64 {
    julian_day_number(year, month, day) as f64 - 0.5
}

#[rustler::nif(schedule = "DirtyCpu")]
fn leap_seconds_batch(dates: Vec<(i32, i32, i32)>) -> Vec<f64> {
    dates
        .into_iter()
        .map(|(year, month, day)| leap_seconds_for_date(year, month, day))
        .collect()
}

#[rustler::nif]
fn leap_second_table_info() -> (String, i32, i32, u64) {
    let table = leap_second_table();
    (
        table.source.to_string(),
        table.first_mjd,
        table.last_mjd,
        table.entries as u64,
    )
}

#[rustler::nif]
fn ut1_coverage_info() -> (String, i32, i32, f64, f64, u64) {
    let prov = ut1_coverage();
    (
        prov.source.to_string(),
        prov.first_mjd,
        prov.last_mjd,
        prov.first_jd_tt,
        prov.last_jd_tt,
        prov.entries as u64,
    )
}

// ── civil-calendar conversions ────────────────────────────────────────────────
//
// Pure glue over `sidereon_core::astro::time::civil`: the binding marshals its
// `NaiveDateTime` / tuple epoch into civil `(year, month, day, hour, minute,
// second)` fields and these forward to the single core conversion. No calendar
// arithmetic lives on the Elixir side anymore.

/// Split Julian date `{jd_whole, fraction}` for a civil instant. Delegates to
/// [`civil::split_julian_date`].
#[rustler::nif]
fn civil_split_julian_date(
    year: i32,
    month: i32,
    day: i32,
    hour: i32,
    minute: i32,
    second: f64,
) -> (f64, f64) {
    civil::split_julian_date(year, month, day, hour, minute, second)
}

/// Continuous seconds since the J2000 epoch for a civil instant. Delegates to
/// [`civil::j2000_seconds`].
#[rustler::nif]
fn civil_j2000_seconds(
    year: i32,
    month: i32,
    day: i32,
    hour: i32,
    minute: i32,
    second: f64,
) -> f64 {
    civil::j2000_seconds(year, month, day, hour, minute, second)
}

/// Second-of-day in `[0, 86400)` from the clock fields. Delegates to
/// [`civil::second_of_day`].
#[rustler::nif]
fn civil_second_of_day(hour: i32, minute: i32, second: f64) -> f64 {
    civil::second_of_day(hour, minute, second)
}

/// Fractional day-of-year for a civil instant. Delegates to
/// [`civil::day_of_year`].
#[rustler::nif]
fn civil_day_of_year(year: i32, month: i32, day: i32, hour: i32, minute: i32, second: f64) -> f64 {
    civil::day_of_year(year, month, day, hour, minute, second)
}

/// Validated UTC instant from civil fields, returned as the split Julian date
/// `{:ok, {jd_whole, fraction}}`.
///
/// Delegates to [`Instant::from_utc_civil`], the entry the ionosphere/troposphere
/// dispatchers build their `epoch` argument from. Unlike the raw
/// [`civil_split_julian_date`] split, this path runs the core's
/// `JulianDateSplit::new` guard, so an out-of-day clock field is rejected as
/// `{:error, :invalid_instant}` rather than producing an out-of-range fraction.
#[rustler::nif]
fn civil_utc_instant_split<'a>(
    env: Env<'a>,
    year: i32,
    month: i32,
    day: i32,
    hour: i32,
    minute: i32,
    second: f64,
) -> Term<'a> {
    match Instant::from_utc_civil(year, month, day, hour, minute, second)
        .ok()
        .and_then(|instant| instant.julian_date())
    {
        Some(split) => (atoms::ok(), (split.jd_whole, split.fraction)).encode(env),
        None => (atoms::error(), atoms::invalid_instant()).encode(env),
    }
}

/// Typed sibling for callers that need the core TimeModelError fields.
#[rustler::nif]
fn civil_utc_instant_split_detailed<'a>(
    env: Env<'a>,
    year: i32,
    month: i32,
    day: i32,
    hour: i32,
    minute: i32,
    second: f64,
) -> Result<Term<'a>, rustler::Error> {
    let instant = Instant::from_utc_civil(year, month, day, hour, minute, second)
        .map_err(crate::tropo::time_model_error_detail)?;
    let split = instant
        .julian_date()
        .ok_or_else(|| rustler::Error::Term(Box::new(atoms::invalid_instant())))?;
    Ok((atoms::ok(), (split.jd_whole, split.fraction)).encode(env))
}

fn encode_conversion<'a, T: Encoder>(
    env: Env<'a>,
    result: Result<T, TimeConversionError>,
) -> Term<'a> {
    match result {
        Ok(value) => (atoms::ok(), value).encode(env),
        Err(error) => {
            let TimeModelError::InvalidInput { field, reason } = conversion_as_model_error(error);
            (atoms::error(), (field, reason)).encode(env)
        }
    }
}

/// Seconds since J2000 TDB of a UTC calendar time.
#[rustler::nif]
fn utc_to_tdb_j2000_seconds<'a>(
    env: Env<'a>,
    (year, month, day): (i32, u8, u8),
    (hour, minute, second): (u8, u8, f64),
) -> NifResult<Term<'a>> {
    let scales = CalendarDateTime::new(TimeScale::Utc, year, month, day, hour, minute, second)
        .map_err(crate::errors::invalid_input)?
        .to_time_scales()
        .map_err(crate::errors::invalid_input)?;
    Ok(encode_conversion(
        env,
        scales.tdb_instant().and_then(instant_to_j2000_seconds),
    ))
}

/// Seconds since J2000 of a Julian date given as one number, both in TDB.
#[rustler::nif]
fn tdb_jd_to_j2000_seconds(env: Env<'_>, jd: f64) -> Term<'_> {
    encode_conversion(
        env,
        instant_from_julian_date_split(TimeScale::Tdb, jd, 0.0).and_then(instant_to_j2000_seconds),
    )
}

/// Unix microseconds of a UTC calendar time, rounded to the nearest one. A
/// `:60` label gives the same fraction of the second after it.
#[rustler::nif]
fn utc_calendar_to_unix_microseconds<'a>(
    env: Env<'a>,
    (year, month, day): (i32, u8, u8),
    (hour, minute, second): (u8, u8, f64),
) -> Term<'a> {
    encode_conversion(
        env,
        instant_from_calendar(TimeScale::Utc, year, month, day, hour, minute, second).and_then(
            |instant| {
                instant_to_rounded_unix_microseconds(
                    instant,
                    TimeRounding::Nearest,
                    LeapSecondHandling::FollowingSecond,
                )
            },
        ),
    )
}

/// Microseconds since `1970-01-01T00:00:00` in GPS time of a GPS calendar time,
/// rounded to the nearest one. GPS time has no second 60.
#[rustler::nif]
fn gps_calendar_to_unix_microseconds<'a>(
    env: Env<'a>,
    (year, month, day): (i32, u8, u8),
    (hour, minute, second): (u8, u8, f64),
) -> Term<'a> {
    encode_conversion(
        env,
        instant_from_calendar(TimeScale::Gpst, year, month, day, hour, minute, second).and_then(
            |instant| {
                instant_to_rounded_unix_microseconds(
                    instant,
                    TimeRounding::Nearest,
                    LeapSecondHandling::Refuse,
                )
            },
        ),
    )
}

/// Unix microseconds of a TLE epoch, a UTC year and fractional day of the year.
#[rustler::nif]
fn utc_day_of_year_to_unix_microseconds(env: Env<'_>, year: i32, day_of_year: f64) -> Term<'_> {
    encode_conversion(
        env,
        instant_from_day_of_year(TimeScale::Utc, year, day_of_year).and_then(|instant| {
            instant_to_rounded_unix_microseconds(
                instant,
                TimeRounding::Nearest,
                LeapSecondHandling::Refuse,
            )
        }),
    )
}

/// UTC year and fractional day of the year of a count of Unix microseconds.
#[rustler::nif]
fn unix_microseconds_to_utc_day_of_year(env: Env<'_>, unix_us: i64) -> Term<'_> {
    encode_conversion(
        env,
        instant_from_unix_microseconds(TimeScale::Utc, unix_us).and_then(instant_to_day_of_year),
    )
}

/// The split Julian date `{jd_whole, fraction}` of an instant term.
#[rustler::nif]
fn instant_split_julian_date<'a>(env: Env<'a>, instant: Term<'a>) -> Term<'a> {
    match decode_instant_term(instant) {
        Ok(instant) => encode_conversion(
            env,
            split_of_instant(instant).map(|split| (split.jd_whole, split.fraction)),
        ),
        Err(refusal) => (atoms::error(), refusal).encode(env),
    }
}

/// The whole second of an instant term's `f64` seconds since J2000, rounded
/// down. A `:60` label counts as the second after it.
#[rustler::nif]
fn instant_floor_j2000_second<'a>(env: Env<'a>, instant: Term<'a>) -> Term<'a> {
    let instant = match decode_instant_term(instant) {
        Ok(instant) => instant,
        Err(refusal) => return (atoms::error(), refusal).encode(env),
    };
    let second = match instant_to_j2000_seconds(instant) {
        Ok(seconds) => Ok(seconds.floor() as i64),
        Err(_) => instant_to_rounded_whole_j2000_seconds(
            instant,
            TimeRounding::Floor,
            LeapSecondHandling::FollowingSecond,
        ),
    };
    encode_conversion(env, second)
}

/// Whether a split Julian date is the `:60` label of an inserted UTC second.
#[rustler::nif]
fn utc_split_is_leap_label(jd_whole: f64, fraction: f64) -> bool {
    instant_from_split(TimeScale::Utc, jd_whole, fraction)
        .ok()
        .and_then(|instant| instant_to_calendar(instant).ok())
        .is_some_and(|calendar| calendar.second >= 60.0)
}

#[rustler::nif]
fn tdb_minus_tt_seconds(epoch: f64) -> f64 {
    sidereon_core::astro::time::scales::tdb_minus_tt_seconds(epoch)
}

#[rustler::nif]
fn tdb_from_tt_j2000_seconds(epoch: f64) -> f64 {
    sidereon_core::astro::time::scales::tdb_from_tt_j2000_seconds(epoch)
}

#[rustler::nif]
fn tt_from_tdb_j2000_seconds(epoch: f64) -> f64 {
    sidereon_core::astro::time::scales::tt_from_tdb_j2000_seconds(epoch)
}

fn checked_time<T: Encoder>(
    env: Env<'_>,
    value: Result<T, sidereon_core::astro::time::CoverageError>,
) -> Term<'_> {
    match value {
        Ok(value) => (atoms::ok(), value).encode(env),
        Err(error) => (
            atoms::error(),
            crate::earth_orientation::time_error(env, error),
        )
            .encode(env),
    }
}

#[rustler::nif]
fn try_find_leap_seconds(env: Env<'_>, jd: f64) -> Term<'_> {
    checked_time(
        env,
        sidereon_core::astro::time::scales::try_find_leap_seconds(jd),
    )
}

#[rustler::nif]
fn utc_to_tai_jd(env: Env<'_>, parts: (f64, f64)) -> Term<'_> {
    let value = sidereon_core::astro::time::scales::utc_to_tai_jd(parts.into());
    checked_time(env, value.map(|[a, b]| (a, b)))
}

#[rustler::nif]
fn tai_to_utc_jd(env: Env<'_>, parts: (f64, f64)) -> Term<'_> {
    let value = sidereon_core::astro::time::scales::tai_to_utc_jd(parts.into());
    checked_time(env, value.map(|[a, b]| (a, b)))
}

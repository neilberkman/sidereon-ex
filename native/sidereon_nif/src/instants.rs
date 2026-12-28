//! Rustler boundary for conversions of an instant and of Julian dates.
//!
//! Pure glue over `sidereon_core::astro::time`: an instant crosses as the terms
//! of [`decode_instant_term`], and a refusal as the map of
//! `Sidereon.GNSS.Time.ConversionError`.

use crate::earth_orientation::{time_error, Validity};
use crate::eop::{TimeScalesTerm, TimeTablesResource};
use crate::errors::{degrade_reason_atom, detail_map, encode_result, Refusal};
use crate::time::{decode_instant_term, encode_instant_term, parse_time_scale_all};
use rustler::{Atom, Encoder, Env, NifMap, ResourceArc, Term};
use sidereon_core::astro::time::civil;
use sidereon_core::astro::time::eop::check_ut1_coverage;
use sidereon_core::astro::time::gnss;
use sidereon_core::astro::time::model::{GnssWeekTow, Instant, TimeScale};
use sidereon_core::astro::time::scales::{
    julian_day_number, tcb_to_tdb_jd, tcg_to_tt_jd, tdb_to_tcb_jd, tt_to_tcg_jd, ut1_coverage,
    TimeScales, TimeTables,
};
use sidereon_core::astro::time::{
    label_states_time, CalendarDateTime, CoverageError, LeapSecondHandling, TimeConversionError,
    TimeModelError, TimeRounding, Validated,
};

mod atoms {
    rustler::atoms! {
        ok,
        error,
        not_finite,
        out_of_range,
        invalid_leap_second,
        before_leap_second_table,
        unsupported_scale,
        not_whole_unit,
        invalid_input,
        field,
        reason,
        unix_second,
        unix_microsecond,
        unix_nanosecond,
        second,
        microsecond,
        nanosecond
    }
}

type Date = (i32, i32, i32);
type Clock = (i32, i32, f64);

#[derive(NifMap)]
#[rustler(encode)]
struct ConversionErrorTerm {
    kind: Atom,
    field: String,
    scale: Option<&'static str>,
    reason: Option<String>,
    message: String,
}

impl From<TimeConversionError> for ConversionErrorTerm {
    fn from(error: TimeConversionError) -> Self {
        let (kind, scale, reason) = match error {
            TimeConversionError::NotFinite { .. } => (atoms::not_finite(), None, None),
            TimeConversionError::OutOfRange { reason, .. } => {
                (atoms::out_of_range(), None, Some(reason))
            }
            TimeConversionError::InvalidLeapSecond { scale, reason, .. } => (
                atoms::invalid_leap_second(),
                Some(scale.abbrev()),
                Some(reason),
            ),
            TimeConversionError::BeforeLeapSecondTable { earliest, .. } => {
                (atoms::before_leap_second_table(), None, Some(earliest))
            }
            TimeConversionError::UnsupportedScale { scale, reason, .. } => (
                atoms::unsupported_scale(),
                Some(scale.abbrev()),
                Some(reason),
            ),
            TimeConversionError::NotWholeUnit { reason, .. } => {
                (atoms::not_whole_unit(), None, Some(reason))
            }
            _ => (atoms::invalid_input(), None, None),
        };
        Self {
            kind,
            field: error.field().to_string(),
            scale,
            reason: reason.map(str::to_string),
            message: error.to_string(),
        }
    }
}

impl From<TimeModelError> for ConversionErrorTerm {
    fn from(error: TimeModelError) -> Self {
        let TimeModelError::InvalidInput { field, reason } = error;
        invalid(field, reason)
    }
}

fn invalid(field: &str, reason: &str) -> ConversionErrorTerm {
    ConversionErrorTerm {
        kind: atoms::invalid_input(),
        field: field.to_string(),
        scale: None,
        reason: Some(reason.to_string()),
        message: format!("{field} {reason}"),
    }
}

type Conversion<T> = Result<T, ConversionErrorTerm>;

fn answer<T: Encoder>(env: Env<'_>, result: Conversion<T>) -> Term<'_> {
    match result {
        Ok(value) => (atoms::ok(), value).encode(env),
        Err(error) => (atoms::error(), error).encode(env),
    }
}

fn answer_instant(env: Env<'_>, result: Conversion<Instant>) -> Term<'_> {
    answer(env, result.map(|instant| encode_instant_term(env, instant)))
}

fn scale(label: &str) -> Conversion<TimeScale> {
    parse_time_scale_all(label).ok_or_else(|| invalid("scale", "is not a time scale"))
}

/// A civil time in UTC keeps second 60, for the conversions to refuse or to count.
fn instant(term: Term<'_>) -> Conversion<Instant> {
    if let Ok((_, year, month, day, hour, minute, second)) =
        term.decode::<(Atom, i32, i32, i32, i32, i32, f64)>()
    {
        return calendar_instant(TimeScale::Utc, (year, month, day), (hour, minute, second));
    }
    decode_instant_term(term).map_err(|(field, reason)| invalid(field, reason))
}

fn calendar_field(value: i32, field: &str) -> Conversion<u8> {
    u8::try_from(value).map_err(|_| invalid(field, "is not a calendar field"))
}

fn calendar_instant(scale: TimeScale, date: Date, clock: Clock) -> Conversion<Instant> {
    Ok(CalendarDateTime::new(
        scale,
        date.0,
        calendar_field(date.1, "month")?,
        calendar_field(date.2, "day")?,
        calendar_field(clock.0, "hour")?,
        calendar_field(clock.1, "minute")?,
        clock.2,
    )?
    .to_instant()?)
}

#[rustler::nif]
fn instant_from_calendar(env: Env<'_>, label: String, date: Date, clock: Clock) -> Term<'_> {
    answer_instant(
        env,
        scale(&label).and_then(|scale| calendar_instant(scale, date, clock)),
    )
}

#[rustler::nif]
fn instant_to_calendar<'a>(env: Env<'a>, time: Term<'a>) -> Term<'a> {
    answer(
        env,
        (|| {
            let fields = instant(time)?.to_calendar()?;
            Ok((
                fields.scale.abbrev(),
                (fields.year, fields.month, fields.day),
                (fields.hour, fields.minute, fields.second),
            ))
        })(),
    )
}

#[rustler::nif]
fn instant_from_day_of_year(env: Env<'_>, label: String, year: i32, day: f64) -> Term<'_> {
    answer_instant(
        env,
        scale(&label).and_then(|scale| Ok(Instant::from_day_of_year(scale, year, day)?)),
    )
}

#[rustler::nif]
fn instant_to_day_of_year<'a>(env: Env<'a>, time: Term<'a>) -> Term<'a> {
    answer(
        env,
        instant(time).and_then(|instant| Ok(instant.to_day_of_year()?)),
    )
}

#[rustler::nif]
fn instant_from_gnss_week(env: Env<'_>, label: String, week: u32, tow_s: f64) -> Term<'_> {
    answer_instant(
        env,
        scale(&label).and_then(|scale| Ok(GnssWeekTow::new(scale, week, tow_s)?.to_instant()?)),
    )
}

#[rustler::nif]
fn instant_to_gnss_week<'a>(env: Env<'a>, time: Term<'a>) -> Term<'a> {
    answer(
        env,
        instant(time).and_then(|instant| {
            let week = instant.to_gnss_week_tow()?;
            Ok((week.week, week.tow_s))
        }),
    )
}

#[rustler::nif]
fn gnss_week_normalized(env: Env<'_>, label: String, week: u32, tow_s: f64) -> Term<'_> {
    answer(
        env,
        scale(&label).and_then(|system| {
            let week = GnssWeekTow {
                system,
                week,
                tow_s,
            }
            .normalized()?;
            Ok((week.week, week.tow_s))
        }),
    )
}

#[rustler::nif]
fn gnss_week_unrolled(env: Env<'_>, label: String, week: u32, rollovers: u32) -> Term<'_> {
    answer(
        env,
        scale(&label)
            .and_then(|scale| Ok(GnssWeekTow::new(scale, week, 0.0)?.unrolled_week(rollovers)?)),
    )
}

#[rustler::nif]
fn gnss_week_from_calendar(env: Env<'_>, label: String, date: (i64, i64, i64)) -> Term<'_> {
    answer(
        env,
        scale(&label).and_then(|scale| {
            gnss::week_from_calendar(scale, date.0, date.1, date.2)
                .ok_or_else(|| invalid("date", "has no week in this scale"))
        }),
    )
}

#[rustler::nif]
fn gnss_seconds_of_week(env: Env<'_>, date: (i64, i64, i64), clock: (i64, i64, i64)) -> Term<'_> {
    answer(
        env,
        gnss::seconds_of_week_from_calendar(date.0, date.1, date.2, clock.0, clock.1, clock.2)
            .ok_or_else(|| invalid("date", "is not a civil time")),
    )
}

#[rustler::nif]
fn gnss_week_epoch_julian_day_number(env: Env<'_>, label: String) -> Term<'_> {
    answer(
        env,
        scale(&label).and_then(|scale| {
            gnss::week_epoch_julian_day_number(scale)
                .ok_or_else(|| invalid("scale", "has no week count"))
        }),
    )
}

#[rustler::nif]
fn gnss_week_and_seconds(seconds: f64) -> (f64, f64) {
    gnss::week_and_seconds_of_week(seconds)
}

fn rounding(label: Option<String>) -> Conversion<TimeRounding> {
    label.map_or(Ok(TimeRounding::Nearest), |label| {
        TimeRounding::from_label(&label).ok_or_else(|| invalid("rounding", "is not a rounding"))
    })
}

fn leap_second(label: Option<String>) -> Conversion<LeapSecondHandling> {
    label.map_or_else(
        || Ok(LeapSecondHandling::default()),
        |label| {
            LeapSecondHandling::from_label(&label)
                .ok_or_else(|| invalid("leap_second", "is not a handling of a leap second"))
        },
    )
}

#[rustler::nif]
fn instant_from_whole_j2000_seconds(env: Env<'_>, label: String, seconds: i64) -> Term<'_> {
    answer_instant(
        env,
        scale(&label).map(|scale| Instant::from_whole_j2000_seconds(scale, seconds)),
    )
}

#[rustler::nif]
fn instant_from_j2000_seconds(env: Env<'_>, label: String, seconds: f64) -> Term<'_> {
    answer_instant(
        env,
        scale(&label).and_then(|scale| Ok(Instant::from_j2000_seconds(scale, seconds)?)),
    )
}

#[rustler::nif]
fn instant_to_j2000_seconds<'a>(env: Env<'a>, time: Term<'a>) -> Term<'a> {
    answer(
        env,
        instant(time).and_then(|instant| Ok(instant.to_j2000_seconds()?)),
    )
}

/// Whole seconds; without a rounding an instant between two of them is refused.
#[rustler::nif]
fn instant_to_whole_j2000_seconds<'a>(
    env: Env<'a>,
    time: Term<'a>,
    round: Option<String>,
    leap: Option<String>,
) -> Term<'a> {
    answer(
        env,
        (|| {
            let instant = instant(time)?;
            Ok(if round.is_none() && leap.is_none() {
                instant.to_whole_j2000_seconds()?
            } else {
                instant.to_rounded_whole_j2000_seconds(rounding(round)?, leap_second(leap)?)?
            })
        })(),
    )
}

#[rustler::nif]
fn instant_from_normalized_julian_date(
    env: Env<'_>,
    label: String,
    whole: f64,
    fraction: f64,
) -> Term<'_> {
    answer_instant(
        env,
        scale(&label).and_then(|scale| {
            Ok(Instant::from_normalized_julian_date(
                scale, whole, fraction,
            )?)
        }),
    )
}

#[rustler::nif]
fn instant_to_julian_date<'a>(env: Env<'a>, time: Term<'a>) -> Term<'a> {
    answer(
        env,
        instant(time).and_then(|instant| {
            let split = instant.to_julian_date_split()?;
            Ok((split.jd_whole, split.fraction))
        }),
    )
}

/// `utc` counts the seconds of UTC, else those of the scale itself.
#[rustler::nif]
fn instant_from_unix(env: Env<'_>, label: String, unit: Atom, value: i128, utc: bool) -> Term<'_> {
    answer_instant(
        env,
        (|| {
            let scale = scale(&label)?;
            let narrow =
                || i64::try_from(value).map_err(|_| invalid("unix_time", "is out of range"));
            Ok(if unit == atoms::second() {
                if utc {
                    Instant::from_utc_unix_seconds(scale, narrow()?)?
                } else {
                    Instant::from_unix_seconds(scale, narrow()?)?
                }
            } else if unit == atoms::microsecond() {
                if utc {
                    Instant::from_utc_unix_microseconds(scale, narrow()?)?
                } else {
                    Instant::from_unix_microseconds(scale, narrow()?)?
                }
            } else if utc {
                Instant::from_utc_unix_nanoseconds(scale, value)?
            } else {
                Instant::from_unix_nanoseconds(scale, value)?
            })
        })(),
    )
}

/// Without a rounding or a handling of leap seconds the count has to be exact.
#[rustler::nif]
fn instant_to_unix<'a>(
    env: Env<'a>,
    time: Term<'a>,
    unit: Atom,
    utc: bool,
    round: Option<String>,
    leap: Option<String>,
) -> Term<'a> {
    answer(
        env,
        (|| {
            let instant = instant(time)?;
            if unit == atoms::nanosecond() {
                return Ok(if utc {
                    instant.to_utc_unix_nanoseconds()?
                } else {
                    instant.unix_nanoseconds()?
                });
            }
            let seconds = unit == atoms::second();
            let count = if round.is_none() && leap.is_none() {
                match (seconds, utc) {
                    (true, true) => instant.to_utc_unix_seconds()?,
                    (true, false) => instant.unix_seconds()?,
                    (false, true) => instant.to_utc_unix_microseconds()?,
                    (false, false) => instant.unix_microseconds()?,
                }
            } else {
                let (round, leap) = (rounding(round)?, leap_second(leap)?);
                match (seconds, utc) {
                    (true, true) => instant.to_rounded_utc_unix_seconds(round, leap)?,
                    (true, false) => instant.rounded_unix_seconds(round, leap)?,
                    (false, true) => instant.to_rounded_utc_unix_microseconds(round, leap)?,
                    (false, false) => instant.rounded_unix_microseconds(round, leap)?,
                }
            };
            Ok(i128::from(count))
        })(),
    )
}

#[rustler::nif]
fn julian_date_add_seconds(date: (f64, f64), seconds: f64) -> (f64, f64) {
    civil::split_julian_date_add_seconds(date.0, date.1, seconds)
}

#[rustler::nif]
fn seconds_between_julian_dates(later: (f64, f64), earlier: (f64, f64)) -> f64 {
    civil::seconds_between_splits(later.0, later.1, earlier.0, earlier.1)
}

#[rustler::nif]
fn civil_from_julian_date(date: (f64, f64)) -> ((i64, i64, i64), (i64, i64, f64)) {
    let (year, month, day, hour, minute, second) =
        civil::civil_from_split_julian_date(date.0, date.1);
    ((year, month, day), (hour, minute, second))
}

#[rustler::nif]
fn civil_from_j2000_seconds(seconds: i64) -> ((i64, i64, i64), (i64, i64, i64)) {
    let (year, month, day, hour, minute, second) = civil::civil_from_j2000_seconds(seconds);
    ((year, month, day), (hour, minute, second))
}

#[rustler::nif]
fn civil_julian_day_number(year: i32, month: i32, day: i32) -> i64 {
    julian_day_number(year, month, day)
}

#[rustler::nif]
fn civil_from_julian_day_number(number: i64) -> (i64, i64, i64) {
    civil::civil_from_julian_day_number(number)
}

#[rustler::nif]
fn coordinate_scale_jd(from: String, to: String, jd: f64) -> Option<f64> {
    Some(match (from.as_str(), to.as_str()) {
        ("TT", "TCG") => tt_to_tcg_jd(jd),
        ("TCG", "TT") => tcg_to_tt_jd(jd),
        ("TDB", "TCB") => tdb_to_tcb_jd(jd),
        ("TCB", "TDB") => tcb_to_tdb_jd(jd),
        _ => return None,
    })
}

#[rustler::nif]
fn time_label_states_time(label_s: f64, time_s: f64, label: Option<String>) -> bool {
    label_states_time(
        label_s,
        time_s,
        label.as_deref().and_then(parse_time_scale_all),
    )
}

#[rustler::nif]
fn check_ut1_coverage_at<'a>(
    env: Env<'a>,
    jd_tt: f64,
    tables: Option<ResourceArc<TimeTablesResource>>,
    validity: Validity,
) -> Term<'a> {
    let coverage = tables
        .as_ref()
        .map_or_else(ut1_coverage, |tables| tables.as_tables().ut1_coverage());
    encode_result(
        env,
        check_ut1_coverage(&coverage, jd_tt, validity.into())
            .map(|side| side.map(degrade_reason_atom))
            .map_err(|error| time_error(env, error)),
    )
}

fn conversion_refusal(env: Env<'_>, error: ConversionErrorTerm) -> Refusal<'_> {
    Refusal {
        kind: atoms::invalid_input(),
        detail: detail_map(
            env,
            &[
                (atoms::field(), error.field.encode(env)),
                (atoms::reason(), error.reason.encode(env)),
            ],
        ),
        message: error.message,
    }
}

/// The time scales of `{{y, m, d}, {h, min, s, us}}` in UTC, of
/// `{:unix_second | :unix_microsecond | :unix_nanosecond, count}` in UTC, or of
/// an instant in its own scale.
fn time_scales<'a>(
    env: Env<'a>,
    time: Term<'a>,
    tables: TimeTables<'_>,
    validity: Validity,
) -> Result<Validated<TimeScales>, Refusal<'a>> {
    let mode = validity.into();
    let coverage = |error: CoverageError| time_error(env, error);
    if let Ok(((year, month, day), (hour, minute, second, microsecond))) =
        time.decode::<(Date, (i32, i32, i32, i32))>()
    {
        let second = f64::from(second) + f64::from(microsecond) / 1_000_000.0;
        return TimeScales::from_utc_validated_with_tables(
            year, month, day, hour, minute, second, mode, tables,
        )
        .map_err(coverage);
    }
    if let Ok((unit, count)) = time.decode::<(Atom, i128)>() {
        let narrow = || {
            i64::try_from(count)
                .map_err(|_| conversion_refusal(env, invalid("unix_time", "is out of range")))
        };
        return if unit == atoms::unix_second() {
            TimeScales::from_utc_unix_seconds_validated_with_tables(narrow()?, mode, tables)
        } else if unit == atoms::unix_microsecond() {
            TimeScales::from_utc_unix_microseconds_validated_with_tables(narrow()?, mode, tables)
        } else {
            TimeScales::from_utc_unix_nanoseconds_validated_with_tables(count, mode, tables)
        }
        .map_err(coverage);
    }
    instant(time)
        .and_then(|instant| Ok(instant.to_calendar()?))
        .map_err(|error| conversion_refusal(env, error))?
        .to_time_scales_validated_with_tables(mode, tables)
        .map_err(coverage)
}

#[rustler::nif]
fn time_scales_at<'a>(
    env: Env<'a>,
    time: Term<'a>,
    tables: Option<ResourceArc<TimeTablesResource>>,
    validity: Validity,
) -> Term<'a> {
    let source = match &tables {
        Some(tables) => tables.as_tables(),
        None => TimeTables::embedded(),
    };
    encode_result(
        env,
        time_scales(env, time, source, validity).map(|validated| {
            (
                TimeScalesTerm::from(validated.value),
                validated.degraded.map(degrade_reason_atom),
            )
        }),
    )
}

/// The two parts of the Julian date of time scales in one of them.
#[rustler::nif]
fn time_scales_julian_date(
    env: Env<'_>,
    scales: crate::time_frames::TimeScalesInput,
    label: String,
) -> Term<'_> {
    answer(
        env,
        (|| {
            let scales = scales
                .into_core()
                .map_err(|_| invalid("ut1_degraded", "is not a side of the table"))?;
            let split = match label.as_str() {
                "UT1" => scales.ut1_julian_date_split()?,
                "TT" => scales.tt_julian_date_split()?,
                "TDB" => scales.tdb_julian_date_split()?,
                "TCG" => scales.tcg_julian_date_split()?,
                "TCB" => scales.tcb_julian_date_split()?,
                _ => return Err(invalid("scale", "is none of UT1, TT, TDB, TCG and TCB")),
            };
            Ok((split.jd_whole, split.fraction))
        })(),
    )
}

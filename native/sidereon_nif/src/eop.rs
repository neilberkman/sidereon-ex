//! Rustler boundary for `sidereon_core::astro::time::eop`, `TimeTables`, and
//! `PolarMotionSeriesEarthOrientationProvider`.
//!
//! Pure glue: parses IERS `finals2000A.*`, `finals.*`, EOP 20/14 C04,
//! `leap-seconds.list`, `Leap_Second.dat`, and USNO `tai-utc.dat` byte slices,
//! converts tables into `Ut1Entry`, `LeapSecondEntry`, `TimeTables`,
//! `Iers2010EopSample`, `Iers2010EarthOrientationProvider`, `PolarMotionSample`,
//! and `PolarMotionSeriesEarthOrientationProvider`, and drives time-scale and
//! frame-transform evaluations with caller-loaded tables.

use std::sync::Arc;

use rustler::{Atom, Binary, Encoder, Env, NifMap, ResourceArc, Term};
use sidereon_core::astro::data::iers::Ut1Entry;
use sidereon_core::astro::frames::transforms::{
    gcrs_to_itrs_compute, gcrs_to_itrs_matrix, gcrs_to_topocentric_compute,
    greenwich_mean_sidereal_time_radians, itrs_to_gcrs_compute, teme_to_gcrs_compute,
    with_ut1_validity, GeodeticStationKm, TemeStateKm,
};
use sidereon_core::astro::frames::{
    EarthOrientationProvider, PolarMotionSample, PolarMotionSeriesEarthOrientationProvider,
};
use sidereon_core::astro::time::eop::{
    parse_eop_14_c04, parse_eop_20_c04, parse_finals2000a, parse_finals_iau1980,
    parse_iers_leap_second_dat, parse_leap_seconds_list, parse_tai_utc_dat, C04ConversionOptions,
    C04Row, C04Series, C04Table, CelestialPoleConvention, EopFileError, EopFlag,
    FinalsConversionOptions, FinalsRow, FinalsTable, FinalsValueSource, LeapSecondExpirationStatus,
    LeapSecondFile, LeapSecondFileEntry, LeapSecondFileFormat, MissingFieldPolicy,
};
use sidereon_core::astro::time::model::TimeScale;
use sidereon_core::astro::time::scales::{LeapSecondEntry, TimeScales, TimeTables};
use sidereon_core::astro::time::ValidityMode;

use crate::earth_orientation::{
    frame_error, time_error, EarthOrientationResource, IersProvider, Orientation, Validity,
};
use crate::errors::{degrade_reason_atom, detail_map, encode_result, Refusal};
use crate::igs_erp::{Iers2010EopSampleTerm, PolarMotionSampleTerm};
use crate::{vector_tuple, Vec3};

mod atoms {
    rustler::atoms! {
        // Non-finite floats
        infinity,
        neg_infinity,
        nan,

        // Conventions & series
        iau2000a,
        iau1980,
        eop_20_c04,
        eop_14_c04,

        // Flags & sources
        final_flag = "final",
        predicted,
        bulletin_b,
        bulletin_a_final,
        bulletin_a_predicted,

        // Policies
        skip_row,
        zero,

        // Leap second formats & expiration
        leap_seconds_list,
        iers_leap_second_dat,
        usno_tai_utc_dat,
        valid,
        expired,
        unspecified,

        // Error kinds
        not_utf8,
        empty,
        malformed_line,
        non_finite,
        missing_checksum,
        checksum_mismatch,
        non_monotonic_epoch,
        conversion,
        index_out_of_range,
        invalid_input,
        other,

        // Detail keys
        line,
        reason,
        field,
        expected,
        computed,
        expires_mjd,
        days_expired,
        index,
        len,
    }
}

pub struct FinalsTableResource {
    pub table: FinalsTable,
}

#[rustler::resource_impl]
impl rustler::Resource for FinalsTableResource {}

pub struct C04TableResource {
    pub table: C04Table,
}

#[rustler::resource_impl]
impl rustler::Resource for C04TableResource {}

pub struct LeapSecondFileResource {
    pub file: LeapSecondFile,
}

#[rustler::resource_impl]
impl rustler::Resource for LeapSecondFileResource {}

pub struct TimeTablesResource {
    pub leap_seconds: Vec<LeapSecondEntry>,
    pub ut1_utc: Vec<Ut1Entry>,
}

impl TimeTablesResource {
    pub(crate) fn as_tables(&self) -> TimeTables<'_> {
        TimeTables::new(&self.leap_seconds, &self.ut1_utc)
            .expect("TimeTablesResource was validated on construction")
    }
}

#[rustler::resource_impl]
impl rustler::Resource for TimeTablesResource {}

pub struct PolarMotionProviderResource {
    pub provider: Arc<PolarMotionSeriesEarthOrientationProvider>,
}

#[rustler::resource_impl]
impl rustler::Resource for PolarMotionProviderResource {}

fn decode_f64(term: Term<'_>) -> Option<f64> {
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

fn convention_atom(conv: CelestialPoleConvention) -> Atom {
    match conv {
        CelestialPoleConvention::Iau2000A => atoms::iau2000a(),
        CelestialPoleConvention::Iau1980 => atoms::iau1980(),
        _ => atoms::other(),
    }
}

fn c04_series_atom(series: C04Series) -> Atom {
    match series {
        C04Series::Eop20C04 => atoms::eop_20_c04(),
        C04Series::Eop14C04 => atoms::eop_14_c04(),
        _ => atoms::other(),
    }
}

fn flag_atom(flag: EopFlag) -> Atom {
    match flag {
        EopFlag::Final => atoms::final_flag(),
        EopFlag::Predicted => atoms::predicted(),
        _ => atoms::other(),
    }
}

fn source_atom(source: FinalsValueSource) -> Atom {
    match source {
        FinalsValueSource::BulletinB => atoms::bulletin_b(),
        FinalsValueSource::BulletinAFinal => atoms::bulletin_a_final(),
        FinalsValueSource::BulletinAPredicted => atoms::bulletin_a_predicted(),
        _ => atoms::other(),
    }
}

fn leap_format_atom(format: LeapSecondFileFormat) -> Atom {
    match format {
        LeapSecondFileFormat::LeapSecondsList => atoms::leap_seconds_list(),
        LeapSecondFileFormat::IersLeapSecondDat => atoms::iers_leap_second_dat(),
        LeapSecondFileFormat::UsnoTaiUtcDat => atoms::usno_tai_utc_dat(),
        _ => atoms::other(),
    }
}

fn decode_missing_policy(atom: Atom) -> Result<MissingFieldPolicy, EopFileError> {
    if atom == atoms::skip_row() {
        Ok(MissingFieldPolicy::SkipRow)
    } else if atom == atoms::zero() {
        Ok(MissingFieldPolicy::Zero)
    } else {
        Err(EopFileError::Conversion {
            reason: "missing field policy must be :skip_row or :zero".to_string(),
        })
    }
}

fn decode_scale(label: &str) -> Result<TimeScale, &'static str> {
    match label.trim().to_ascii_uppercase().as_str() {
        "UTC" => Ok(TimeScale::Utc),
        "TAI" => Ok(TimeScale::Tai),
        "TT" => Ok(TimeScale::Tt),
        "TCG" => Ok(TimeScale::Tcg),
        "TDB" => Ok(TimeScale::Tdb),
        "TCB" => Ok(TimeScale::Tcb),
        "GPST" | "GPS" => Ok(TimeScale::Gpst),
        "GLONASST" | "GLONASS" => Ok(TimeScale::Glonasst),
        "GST" | "GALILEO" => Ok(TimeScale::Gst),
        "BDT" | "BEIDOU" => Ok(TimeScale::Bdt),
        "QZSST" | "QZSS" => Ok(TimeScale::Qzsst),
        _ => Err("unknown time scale"),
    }
}

fn eop_error<'a>(env: Env<'a>, err: EopFileError) -> Refusal<'a> {
    let message = err.to_string();
    let (kind, detail) = match err {
        EopFileError::NotUtf8 => (atoms::not_utf8(), detail_map(env, &[])),
        EopFileError::Empty => (atoms::empty(), detail_map(env, &[])),
        EopFileError::MalformedLine { line, reason } => (
            atoms::malformed_line(),
            detail_map(
                env,
                &[
                    (atoms::line(), line.encode(env)),
                    (atoms::reason(), reason.encode(env)),
                ],
            ),
        ),
        EopFileError::NonFinite { line, field } => (
            atoms::non_finite(),
            detail_map(
                env,
                &[
                    (atoms::line(), line.encode(env)),
                    (atoms::field(), field.encode(env)),
                ],
            ),
        ),
        EopFileError::MissingChecksum => (atoms::missing_checksum(), detail_map(env, &[])),
        EopFileError::ChecksumMismatch {
            line,
            expected,
            computed,
        } => (
            atoms::checksum_mismatch(),
            detail_map(
                env,
                &[
                    (atoms::line(), line.encode(env)),
                    (atoms::expected(), expected.encode(env)),
                    (atoms::computed(), computed.encode(env)),
                ],
            ),
        ),
        EopFileError::NonMonotonicEpoch { line, reason } => (
            atoms::non_monotonic_epoch(),
            detail_map(
                env,
                &[
                    (atoms::line(), line.encode(env)),
                    (atoms::reason(), reason.encode(env)),
                ],
            ),
        ),
        EopFileError::Conversion { reason } => (
            atoms::conversion(),
            detail_map(env, &[(atoms::reason(), reason.encode(env))]),
        ),
        _ => (atoms::other(), detail_map(env, &[])),
    };
    Refusal {
        kind,
        detail,
        message,
    }
}

fn invalid_handle_eop<'a>(env: Env<'a>, what: &'static str) -> Refusal<'a> {
    let reason = format!("invalid {what} handle");
    Refusal {
        kind: atoms::invalid_input(),
        detail: detail_map(
            env,
            &[
                (atoms::field(), what.encode(env)),
                (atoms::reason(), reason.as_str().encode(env)),
            ],
        ),
        message: reason,
    }
}

fn non_finite_frame_result<'a>(env: Env<'a>) -> Refusal<'a> {
    let reason = "frame transform overflowed to a non-finite value";
    Refusal {
        kind: atoms::invalid_input(),
        detail: detail_map(
            env,
            &[
                (atoms::field(), "result".encode(env)),
                (atoms::reason(), reason.encode(env)),
            ],
        ),
        message: reason.to_string(),
    }
}

fn vec3_finite((x, y, z): Vec3) -> bool {
    x.is_finite() && y.is_finite() && z.is_finite()
}

fn index_error<'a>(env: Env<'a>, index: usize, len: usize) -> Refusal<'a> {
    Refusal {
        kind: atoms::index_out_of_range(),
        detail: detail_map(
            env,
            &[
                (atoms::index(), index.encode(env)),
                (atoms::len(), len.encode(env)),
            ],
        ),
        message: format!("row index {index} out of range for table of length {len}"),
    }
}

#[derive(NifMap)]
#[rustler(encode)]
struct FinalsRowTerm {
    year: i32,
    month: u8,
    day: u8,
    mjd: f64,
    mjd_utc: i32,
    pm_flag_a: Option<Atom>,
    pm_x_a_arcsec: Option<f64>,
    pm_x_a_sigma_arcsec: Option<f64>,
    pm_y_a_arcsec: Option<f64>,
    pm_y_a_sigma_arcsec: Option<f64>,
    ut1_flag_a: Option<Atom>,
    ut1_utc_a_s: Option<f64>,
    ut1_utc_a_sigma_s: Option<f64>,
    lod_a_ms: Option<f64>,
    lod_a_sigma_ms: Option<f64>,
    celestial_flag_a: Option<Atom>,
    dx_a_mas: Option<f64>,
    dx_a_sigma_mas: Option<f64>,
    dy_a_mas: Option<f64>,
    dy_a_sigma_mas: Option<f64>,
    dpsi_a_mas: Option<f64>,
    dpsi_a_sigma_mas: Option<f64>,
    deps_a_mas: Option<f64>,
    deps_a_sigma_mas: Option<f64>,
    pm_x_b_arcsec: Option<f64>,
    pm_y_b_arcsec: Option<f64>,
    ut1_utc_b_s: Option<f64>,
    dx_b_mas: Option<f64>,
    dy_b_mas: Option<f64>,
    dpsi_b_mas: Option<f64>,
    deps_b_mas: Option<f64>,
}

impl From<&FinalsRow> for FinalsRowTerm {
    fn from(r: &FinalsRow) -> Self {
        Self {
            year: r.year,
            month: r.month,
            day: r.day,
            mjd: r.mjd,
            mjd_utc: r.mjd_utc,
            pm_flag_a: r.pm_flag_a.map(flag_atom),
            pm_x_a_arcsec: r.pm_x_a_arcsec,
            pm_x_a_sigma_arcsec: r.pm_x_a_sigma_arcsec,
            pm_y_a_arcsec: r.pm_y_a_arcsec,
            pm_y_a_sigma_arcsec: r.pm_y_a_sigma_arcsec,
            ut1_flag_a: r.ut1_flag_a.map(flag_atom),
            ut1_utc_a_s: r.ut1_utc_a_s,
            ut1_utc_a_sigma_s: r.ut1_utc_a_sigma_s,
            lod_a_ms: r.lod_a_ms,
            lod_a_sigma_ms: r.lod_a_sigma_ms,
            celestial_flag_a: r.celestial_flag_a.map(flag_atom),
            dx_a_mas: r.dx_a_mas,
            dx_a_sigma_mas: r.dx_a_sigma_mas,
            dy_a_mas: r.dy_a_mas,
            dy_a_sigma_mas: r.dy_a_sigma_mas,
            dpsi_a_mas: r.dpsi_a_mas,
            dpsi_a_sigma_mas: r.dpsi_a_sigma_mas,
            deps_a_mas: r.deps_a_mas,
            deps_a_sigma_mas: r.deps_a_sigma_mas,
            pm_x_b_arcsec: r.pm_x_b_arcsec,
            pm_y_b_arcsec: r.pm_y_b_arcsec,
            ut1_utc_b_s: r.ut1_utc_b_s,
            dx_b_mas: r.dx_b_mas,
            dy_b_mas: r.dy_b_mas,
            dpsi_b_mas: r.dpsi_b_mas,
            deps_b_mas: r.deps_b_mas,
        }
    }
}

#[derive(NifMap)]
#[rustler(encode)]
struct C04RowTerm {
    year: i32,
    month: u8,
    day: u8,
    hour: u8,
    mjd: f64,
    mjd_utc: i32,
    pm_x_arcsec: Option<f64>,
    pm_x_sigma_arcsec: Option<f64>,
    pm_y_arcsec: Option<f64>,
    pm_y_sigma_arcsec: Option<f64>,
    ut1_utc_s: Option<f64>,
    ut1_utc_sigma_s: Option<f64>,
    lod_s: Option<f64>,
    lod_sigma_s: Option<f64>,
    dx_arcsec: Option<f64>,
    dx_sigma_arcsec: Option<f64>,
    dy_arcsec: Option<f64>,
    dy_sigma_arcsec: Option<f64>,
    dpsi_arcsec: Option<f64>,
    dpsi_sigma_arcsec: Option<f64>,
    deps_arcsec: Option<f64>,
    deps_sigma_arcsec: Option<f64>,
    pm_x_rate_arcsec_per_day: Option<f64>,
    pm_x_rate_sigma_arcsec_per_day: Option<f64>,
    pm_y_rate_arcsec_per_day: Option<f64>,
    pm_y_rate_sigma_arcsec_per_day: Option<f64>,
}

impl From<&C04Row> for C04RowTerm {
    fn from(r: &C04Row) -> Self {
        Self {
            year: r.year,
            month: r.month,
            day: r.day,
            hour: r.hour,
            mjd: r.mjd,
            mjd_utc: r.mjd_utc,
            pm_x_arcsec: r.pm_x_arcsec,
            pm_x_sigma_arcsec: r.pm_x_sigma_arcsec,
            pm_y_arcsec: r.pm_y_arcsec,
            pm_y_sigma_arcsec: r.pm_y_sigma_arcsec,
            ut1_utc_s: r.ut1_utc_s,
            ut1_utc_sigma_s: r.ut1_utc_sigma_s,
            lod_s: r.lod_s,
            lod_sigma_s: r.lod_sigma_s,
            dx_arcsec: r.dx_arcsec,
            dx_sigma_arcsec: r.dx_sigma_arcsec,
            dy_arcsec: r.dy_arcsec,
            dy_sigma_arcsec: r.dy_sigma_arcsec,
            dpsi_arcsec: r.dpsi_arcsec,
            dpsi_sigma_arcsec: r.dpsi_sigma_arcsec,
            deps_arcsec: r.deps_arcsec,
            deps_sigma_arcsec: r.deps_sigma_arcsec,
            pm_x_rate_arcsec_per_day: r.pm_x_rate_arcsec_per_day,
            pm_x_rate_sigma_arcsec_per_day: r.pm_x_rate_sigma_arcsec_per_day,
            pm_y_rate_arcsec_per_day: r.pm_y_rate_arcsec_per_day,
            pm_y_rate_sigma_arcsec_per_day: r.pm_y_rate_sigma_arcsec_per_day,
        }
    }
}

#[derive(NifMap)]
#[rustler(encode)]
struct LeapSecondFileEntryTerm {
    mjd_utc: i32,
    year: i32,
    month: u8,
    day: u8,
    tai_utc_s: f64,
    ntp_seconds: Option<u64>,
    drift_ref_mjd: Option<f64>,
    drift_rate_s_per_day: Option<f64>,
}

impl From<&LeapSecondFileEntry> for LeapSecondFileEntryTerm {
    fn from(e: &LeapSecondFileEntry) -> Self {
        Self {
            mjd_utc: e.mjd_utc,
            year: e.year,
            month: e.month,
            day: e.day,
            tai_utc_s: e.tai_utc_s,
            ntp_seconds: e.ntp_seconds,
            drift_ref_mjd: e.drift_ref_mjd,
            drift_rate_s_per_day: e.drift_rate_s_per_day,
        }
    }
}

#[derive(NifMap)]
pub(crate) struct Ut1EntryTerm {
    pub mjd: i32,
    pub ut1_utc: f64,
}

impl From<Ut1Entry> for Ut1EntryTerm {
    fn from(e: Ut1Entry) -> Self {
        Self {
            mjd: e.mjd,
            ut1_utc: e.ut1_utc,
        }
    }
}

impl From<Ut1EntryTerm> for Ut1Entry {
    fn from(e: Ut1EntryTerm) -> Self {
        Self {
            mjd: e.mjd,
            ut1_utc: e.ut1_utc,
        }
    }
}

#[derive(NifMap)]
pub(crate) struct LeapSecondEntryTerm {
    pub mjd: i32,
    pub tai_utc: f64,
}

impl From<LeapSecondEntry> for LeapSecondEntryTerm {
    fn from(e: LeapSecondEntry) -> Self {
        Self {
            mjd: e.mjd,
            tai_utc: e.tai_utc,
        }
    }
}

impl From<LeapSecondEntryTerm> for LeapSecondEntry {
    fn from(e: LeapSecondEntryTerm) -> Self {
        Self {
            mjd: e.mjd,
            tai_utc: e.tai_utc,
        }
    }
}

#[derive(NifMap)]
struct FinalsOptionsInput {
    prefer_bulletin_b: bool,
    include_predictions: bool,
    missing_lod: Atom,
    missing_celestial_pole: Atom,
}

impl FinalsOptionsInput {
    fn into_core(self) -> Result<FinalsConversionOptions, EopFileError> {
        Ok(FinalsConversionOptions::new()
            .with_prefer_bulletin_b(self.prefer_bulletin_b)
            .with_include_predictions(self.include_predictions)
            .with_missing_lod(decode_missing_policy(self.missing_lod)?)
            .with_missing_celestial_pole(decode_missing_policy(self.missing_celestial_pole)?))
    }
}

#[derive(NifMap)]
struct C04OptionsInput {
    use_pole_rates: bool,
    missing_lod: Atom,
    missing_celestial_pole: Atom,
}

impl C04OptionsInput {
    fn into_core(self) -> Result<C04ConversionOptions, EopFileError> {
        Ok(C04ConversionOptions::new()
            .with_use_pole_rates(self.use_pole_rates)
            .with_missing_lod(decode_missing_policy(self.missing_lod)?)
            .with_missing_celestial_pole(decode_missing_policy(self.missing_celestial_pole)?))
    }
}

#[derive(NifMap)]
#[rustler(encode)]
pub(crate) struct TimeScalesTerm {
    jd_whole: f64,
    ut1_fraction: f64,
    tt_fraction: f64,
    tdb_fraction: f64,
    jd_ut1: f64,
    jd_tt: f64,
    jd_tdb: f64,
    ut1_degraded: Option<Atom>,
}

impl From<TimeScales> for TimeScalesTerm {
    fn from(ts: TimeScales) -> Self {
        Self {
            jd_whole: ts.jd_whole,
            ut1_fraction: ts.ut1_fraction,
            tt_fraction: ts.tt_fraction,
            tdb_fraction: ts.tdb_fraction,
            jd_ut1: ts.jd_ut1,
            jd_tt: ts.jd_tt,
            jd_tdb: ts.jd_tdb,
            ut1_degraded: ts.ut1_degraded.map(degrade_reason_atom),
        }
    }
}

fn encode_finals_meta<'a>(env: Env<'a>, table: FinalsTable) -> Term<'a> {
    let conv = convention_atom(table.convention);
    let len = table.rows.len();
    let first_predicted = table.first_predicted_mjd();
    let last_bulletin_b = table.last_bulletin_b_mjd();
    let handle = ResourceArc::new(FinalsTableResource { table });
    (handle, conv, len, first_predicted, last_bulletin_b).encode(env)
}

fn encode_c04_meta<'a>(env: Env<'a>, table: C04Table) -> Term<'a> {
    let series = c04_series_atom(table.series);
    let conv = convention_atom(table.convention);
    let len = table.rows.len();
    let handle = ResourceArc::new(C04TableResource { table });
    (handle, series, conv, len).encode(env)
}

fn encode_leap_file<'a>(env: Env<'a>, file: LeapSecondFile) -> Term<'a> {
    let format = leap_format_atom(file.format);
    let entries: Vec<LeapSecondFileEntryTerm> = file
        .entries
        .iter()
        .map(LeapSecondFileEntryTerm::from)
        .collect();
    let updated_ntp_s = file.updated_ntp_s;
    let expires_ntp_s = file.expires_ntp_s;
    let expires_mjd = file.expires_mjd;
    let expires_date = file.expires_date;
    let sha1_digest = file.sha1_digest.map(|w| w.to_vec());
    let handle = ResourceArc::new(LeapSecondFileResource { file });
    (
        (handle, format, entries),
        (
            updated_ntp_s,
            expires_ntp_s,
            expires_mjd,
            expires_date,
            sha1_digest,
        ),
    )
        .encode(env)
}

// --- Parsers ----------------------------------------------------------------

#[rustler::nif(schedule = "DirtyCpu")]
fn eop_parse_finals2000a<'a>(env: Env<'a>, bytes: Binary<'a>) -> Term<'a> {
    let res = parse_finals2000a(bytes.as_slice()).map(|t| encode_finals_meta(env, t));
    encode_result(env, res.map_err(|e| eop_error(env, e)))
}

#[rustler::nif(schedule = "DirtyCpu")]
fn eop_parse_finals_iau1980<'a>(env: Env<'a>, bytes: Binary<'a>) -> Term<'a> {
    let res = parse_finals_iau1980(bytes.as_slice()).map(|t| encode_finals_meta(env, t));
    encode_result(env, res.map_err(|e| eop_error(env, e)))
}

#[rustler::nif(schedule = "DirtyCpu")]
fn eop_parse_eop_20_c04<'a>(env: Env<'a>, bytes: Binary<'a>) -> Term<'a> {
    let res = parse_eop_20_c04(bytes.as_slice()).map(|t| encode_c04_meta(env, t));
    encode_result(env, res.map_err(|e| eop_error(env, e)))
}

#[rustler::nif(schedule = "DirtyCpu")]
fn eop_parse_eop_14_c04<'a>(env: Env<'a>, bytes: Binary<'a>) -> Term<'a> {
    let res = parse_eop_14_c04(bytes.as_slice()).map(|t| encode_c04_meta(env, t));
    encode_result(env, res.map_err(|e| eop_error(env, e)))
}

#[rustler::nif(schedule = "DirtyCpu")]
fn eop_parse_leap_seconds_list<'a>(env: Env<'a>, bytes: Binary<'a>) -> Term<'a> {
    let res = parse_leap_seconds_list(bytes.as_slice()).map(|f| encode_leap_file(env, f));
    encode_result(env, res.map_err(|e| eop_error(env, e)))
}

#[rustler::nif(schedule = "DirtyCpu")]
fn eop_parse_iers_leap_second_dat<'a>(env: Env<'a>, bytes: Binary<'a>) -> Term<'a> {
    let res = parse_iers_leap_second_dat(bytes.as_slice()).map(|f| encode_leap_file(env, f));
    encode_result(env, res.map_err(|e| eop_error(env, e)))
}

#[rustler::nif(schedule = "DirtyCpu")]
fn eop_parse_tai_utc_dat<'a>(env: Env<'a>, bytes: Binary<'a>) -> Term<'a> {
    let res = parse_tai_utc_dat(bytes.as_slice()).map(|f| encode_leap_file(env, f));
    encode_result(env, res.map_err(|e| eop_error(env, e)))
}

// --- FinalsTable queries and conversions ------------------------------------

#[rustler::nif(schedule = "DirtyCpu")]
fn eop_finals_rows<'a>(env: Env<'a>, handle: Term<'a>) -> Term<'a> {
    let Ok(res) = handle.decode::<ResourceArc<FinalsTableResource>>() else {
        return encode_result(
            env,
            Err::<Term<'a>, _>(invalid_handle_eop(env, "finals_table")),
        );
    };
    let rows: Vec<FinalsRowTerm> = res.table.rows.iter().map(FinalsRowTerm::from).collect();
    encode_result(env, Ok(rows))
}

#[rustler::nif]
fn eop_finals_row_at<'a>(env: Env<'a>, handle: Term<'a>, index: usize) -> Term<'a> {
    let Ok(res) = handle.decode::<ResourceArc<FinalsTableResource>>() else {
        return encode_result(
            env,
            Err::<Term<'a>, _>(invalid_handle_eop(env, "finals_table")),
        );
    };
    match res.table.rows.get(index) {
        Some(row) => encode_result(env, Ok(FinalsRowTerm::from(row))),
        None => encode_result(
            env,
            Err::<Term<'a>, _>(index_error(env, index, res.table.rows.len())),
        ),
    }
}

#[rustler::nif]
fn eop_finals_row_resolved<'a>(
    env: Env<'a>,
    handle: Term<'a>,
    index: usize,
    prefer_bulletin_b: bool,
) -> Term<'a> {
    let Ok(res) = handle.decode::<ResourceArc<FinalsTableResource>>() else {
        return encode_result(
            env,
            Err::<Term<'a>, _>(invalid_handle_eop(env, "finals_table")),
        );
    };
    let Some(row) = res.table.rows.get(index) else {
        return encode_result(
            env,
            Err::<Term<'a>, _>(index_error(env, index, res.table.rows.len())),
        );
    };
    let ut1 = row
        .resolved_ut1_utc_s(prefer_bulletin_b)
        .map(|(v, s)| (v, source_atom(s)));
    let pm = row
        .resolved_polar_motion_arcsec(prefer_bulletin_b)
        .map(|([x, y], s)| ((x, y), source_atom(s)));
    let cel2000 = row
        .resolved_celestial_pole_iau2000a_mas(prefer_bulletin_b)
        .map(|([dx, dy], s)| ((dx, dy), source_atom(s)));
    let cel1980 = row
        .resolved_celestial_pole_iau1980_mas(prefer_bulletin_b)
        .map(|([dpsi, deps], s)| ((dpsi, deps), source_atom(s)));
    encode_result(env, Ok((ut1, pm, cel2000, cel1980)))
}

#[rustler::nif(schedule = "DirtyCpu")]
fn eop_finals_to_ut1_entries<'a>(
    env: Env<'a>,
    handle: Term<'a>,
    options: FinalsOptionsInput,
) -> Term<'a> {
    let Ok(res) = handle.decode::<ResourceArc<FinalsTableResource>>() else {
        return encode_result(
            env,
            Err::<Term<'a>, _>(invalid_handle_eop(env, "finals_table")),
        );
    };
    let result = options.into_core().map(|opts| {
        res.table
            .to_ut1_entries(&opts)
            .into_iter()
            .map(Ut1EntryTerm::from)
            .collect::<Vec<_>>()
    });
    encode_result(env, result.map_err(|e| eop_error(env, e)))
}

#[rustler::nif(schedule = "DirtyCpu")]
fn eop_finals_to_iers2010_samples<'a>(
    env: Env<'a>,
    handle: Term<'a>,
    options: FinalsOptionsInput,
) -> Term<'a> {
    let Ok(res) = handle.decode::<ResourceArc<FinalsTableResource>>() else {
        return encode_result(
            env,
            Err::<Term<'a>, _>(invalid_handle_eop(env, "finals_table")),
        );
    };
    let result = options
        .into_core()
        .and_then(|opts| res.table.to_iers2010_samples(&opts))
        .map(|samples| {
            samples
                .into_iter()
                .map(Iers2010EopSampleTerm::from)
                .collect::<Vec<_>>()
        });
    encode_result(env, result.map_err(|e| eop_error(env, e)))
}

#[rustler::nif(schedule = "DirtyCpu")]
fn eop_finals_to_iers2010_provider<'a>(
    env: Env<'a>,
    handle: Term<'a>,
    options: FinalsOptionsInput,
) -> Term<'a> {
    let Ok(res) = handle.decode::<ResourceArc<FinalsTableResource>>() else {
        return encode_result(
            env,
            Err::<Term<'a>, _>(invalid_handle_eop(env, "finals_table")),
        );
    };
    let result = options
        .into_core()
        .and_then(|opts| res.table.to_iers2010_provider(&opts))
        .map(|provider| ResourceArc::new(IersProvider(Arc::new(provider))));
    encode_result(env, result.map_err(|e| eop_error(env, e)))
}

#[rustler::nif(schedule = "DirtyCpu")]
fn eop_finals_to_iers2010_provider_with_leap_seconds<'a>(
    env: Env<'a>,
    handle: Term<'a>,
    leap_seconds: Vec<LeapSecondEntryTerm>,
    options: FinalsOptionsInput,
) -> Term<'a> {
    let Ok(res) = handle.decode::<ResourceArc<FinalsTableResource>>() else {
        return encode_result(
            env,
            Err::<Term<'a>, _>(invalid_handle_eop(env, "finals_table")),
        );
    };
    let leaps: Vec<LeapSecondEntry> = leap_seconds.into_iter().map(Into::into).collect();
    let result = options
        .into_core()
        .and_then(|opts| {
            res.table
                .to_iers2010_provider_with_leap_seconds(leaps, &opts)
        })
        .map(|provider| ResourceArc::new(IersProvider(Arc::new(provider))));
    encode_result(env, result.map_err(|e| eop_error(env, e)))
}

#[rustler::nif(schedule = "DirtyCpu")]
fn eop_finals_to_polar_motion_samples<'a>(
    env: Env<'a>,
    handle: Term<'a>,
    leap_seconds: Vec<LeapSecondEntryTerm>,
    options: FinalsOptionsInput,
) -> Term<'a> {
    let Ok(res) = handle.decode::<ResourceArc<FinalsTableResource>>() else {
        return encode_result(
            env,
            Err::<Term<'a>, _>(invalid_handle_eop(env, "finals_table")),
        );
    };
    let leaps: Vec<LeapSecondEntry> = leap_seconds.into_iter().map(Into::into).collect();
    let result = options
        .into_core()
        .and_then(|opts| res.table.to_polar_motion_samples(&leaps, &opts))
        .map(|samples| {
            samples
                .into_iter()
                .map(PolarMotionSampleTerm::from)
                .collect::<Vec<_>>()
        });
    encode_result(env, result.map_err(|e| eop_error(env, e)))
}

#[rustler::nif(schedule = "DirtyCpu")]
fn eop_finals_to_polar_motion_provider<'a>(
    env: Env<'a>,
    handle: Term<'a>,
    leap_seconds: Vec<LeapSecondEntryTerm>,
    options: FinalsOptionsInput,
) -> Term<'a> {
    let Ok(res) = handle.decode::<ResourceArc<FinalsTableResource>>() else {
        return encode_result(
            env,
            Err::<Term<'a>, _>(invalid_handle_eop(env, "finals_table")),
        );
    };
    let leaps: Vec<LeapSecondEntry> = leap_seconds.into_iter().map(Into::into).collect();
    let result = options
        .into_core()
        .and_then(|opts| res.table.to_polar_motion_provider(leaps, &opts))
        .map(|provider| {
            ResourceArc::new(PolarMotionProviderResource {
                provider: Arc::new(provider),
            })
        });
    encode_result(env, result.map_err(|e| eop_error(env, e)))
}

#[rustler::nif(schedule = "DirtyCpu")]
fn eop_finals_bracket_iers2010_samples<'a>(
    env: Env<'a>,
    handle: Term<'a>,
    mjd_utc: i32,
    options: FinalsOptionsInput,
) -> Term<'a> {
    let Ok(res) = handle.decode::<ResourceArc<FinalsTableResource>>() else {
        return encode_result(
            env,
            Err::<Term<'a>, _>(invalid_handle_eop(env, "finals_table")),
        );
    };
    let result = options
        .into_core()
        .and_then(|opts| res.table.bracket_iers2010_samples(mjd_utc, &opts))
        .map(|(a, b)| {
            (
                Iers2010EopSampleTerm::from(a),
                Iers2010EopSampleTerm::from(b),
            )
        });
    encode_result(env, result.map_err(|e| eop_error(env, e)))
}

// --- C04Table queries and conversions ---------------------------------------

#[rustler::nif(schedule = "DirtyCpu")]
fn eop_c04_rows<'a>(env: Env<'a>, handle: Term<'a>) -> Term<'a> {
    let Ok(res) = handle.decode::<ResourceArc<C04TableResource>>() else {
        return encode_result(
            env,
            Err::<Term<'a>, _>(invalid_handle_eop(env, "c04_table")),
        );
    };
    let rows: Vec<C04RowTerm> = res.table.rows.iter().map(C04RowTerm::from).collect();
    encode_result(env, Ok(rows))
}

#[rustler::nif]
fn eop_c04_row_at<'a>(env: Env<'a>, handle: Term<'a>, index: usize) -> Term<'a> {
    let Ok(res) = handle.decode::<ResourceArc<C04TableResource>>() else {
        return encode_result(
            env,
            Err::<Term<'a>, _>(invalid_handle_eop(env, "c04_table")),
        );
    };
    match res.table.rows.get(index) {
        Some(row) => encode_result(env, Ok(C04RowTerm::from(row))),
        None => encode_result(
            env,
            Err::<Term<'a>, _>(index_error(env, index, res.table.rows.len())),
        ),
    }
}

#[rustler::nif(schedule = "DirtyCpu")]
fn eop_c04_to_ut1_entries<'a>(env: Env<'a>, handle: Term<'a>) -> Term<'a> {
    let Ok(res) = handle.decode::<ResourceArc<C04TableResource>>() else {
        return encode_result(
            env,
            Err::<Term<'a>, _>(invalid_handle_eop(env, "c04_table")),
        );
    };
    let result = res.table.to_ut1_entries().map(|entries| {
        entries
            .into_iter()
            .map(Ut1EntryTerm::from)
            .collect::<Vec<_>>()
    });
    encode_result(env, result.map_err(|e| eop_error(env, e)))
}

#[rustler::nif(schedule = "DirtyCpu")]
fn eop_c04_to_iers2010_samples<'a>(
    env: Env<'a>,
    handle: Term<'a>,
    options: C04OptionsInput,
) -> Term<'a> {
    let Ok(res) = handle.decode::<ResourceArc<C04TableResource>>() else {
        return encode_result(
            env,
            Err::<Term<'a>, _>(invalid_handle_eop(env, "c04_table")),
        );
    };
    let result = options
        .into_core()
        .and_then(|opts| res.table.to_iers2010_samples(&opts))
        .map(|samples| {
            samples
                .into_iter()
                .map(Iers2010EopSampleTerm::from)
                .collect::<Vec<_>>()
        });
    encode_result(env, result.map_err(|e| eop_error(env, e)))
}

#[rustler::nif(schedule = "DirtyCpu")]
fn eop_c04_to_iers2010_provider<'a>(
    env: Env<'a>,
    handle: Term<'a>,
    options: C04OptionsInput,
) -> Term<'a> {
    let Ok(res) = handle.decode::<ResourceArc<C04TableResource>>() else {
        return encode_result(
            env,
            Err::<Term<'a>, _>(invalid_handle_eop(env, "c04_table")),
        );
    };
    let result = options
        .into_core()
        .and_then(|opts| res.table.to_iers2010_provider(&opts))
        .map(|provider| ResourceArc::new(IersProvider(Arc::new(provider))));
    encode_result(env, result.map_err(|e| eop_error(env, e)))
}

#[rustler::nif(schedule = "DirtyCpu")]
fn eop_c04_to_iers2010_provider_with_leap_seconds<'a>(
    env: Env<'a>,
    handle: Term<'a>,
    leap_seconds: Vec<LeapSecondEntryTerm>,
    options: C04OptionsInput,
) -> Term<'a> {
    let Ok(res) = handle.decode::<ResourceArc<C04TableResource>>() else {
        return encode_result(
            env,
            Err::<Term<'a>, _>(invalid_handle_eop(env, "c04_table")),
        );
    };
    let leaps: Vec<LeapSecondEntry> = leap_seconds.into_iter().map(Into::into).collect();
    let result = options
        .into_core()
        .and_then(|opts| {
            res.table
                .to_iers2010_provider_with_leap_seconds(leaps, &opts)
        })
        .map(|provider| ResourceArc::new(IersProvider(Arc::new(provider))));
    encode_result(env, result.map_err(|e| eop_error(env, e)))
}

#[rustler::nif(schedule = "DirtyCpu")]
fn eop_c04_to_polar_motion_samples<'a>(
    env: Env<'a>,
    handle: Term<'a>,
    leap_seconds: Vec<LeapSecondEntryTerm>,
) -> Term<'a> {
    let Ok(res) = handle.decode::<ResourceArc<C04TableResource>>() else {
        return encode_result(
            env,
            Err::<Term<'a>, _>(invalid_handle_eop(env, "c04_table")),
        );
    };
    let leaps: Vec<LeapSecondEntry> = leap_seconds.into_iter().map(Into::into).collect();
    let result = res.table.to_polar_motion_samples(&leaps).map(|samples| {
        samples
            .into_iter()
            .map(PolarMotionSampleTerm::from)
            .collect::<Vec<_>>()
    });
    encode_result(env, result.map_err(|e| eop_error(env, e)))
}

#[rustler::nif(schedule = "DirtyCpu")]
fn eop_c04_to_polar_motion_provider<'a>(
    env: Env<'a>,
    handle: Term<'a>,
    leap_seconds: Vec<LeapSecondEntryTerm>,
) -> Term<'a> {
    let Ok(res) = handle.decode::<ResourceArc<C04TableResource>>() else {
        return encode_result(
            env,
            Err::<Term<'a>, _>(invalid_handle_eop(env, "c04_table")),
        );
    };
    let leaps: Vec<LeapSecondEntry> = leap_seconds.into_iter().map(Into::into).collect();
    let result = res.table.to_polar_motion_provider(leaps).map(|provider| {
        ResourceArc::new(PolarMotionProviderResource {
            provider: Arc::new(provider),
        })
    });
    encode_result(env, result.map_err(|e| eop_error(env, e)))
}

#[rustler::nif(schedule = "DirtyCpu")]
fn eop_c04_bracket_iers2010_samples<'a>(
    env: Env<'a>,
    handle: Term<'a>,
    mjd_utc: i32,
    options: C04OptionsInput,
) -> Term<'a> {
    let Ok(res) = handle.decode::<ResourceArc<C04TableResource>>() else {
        return encode_result(
            env,
            Err::<Term<'a>, _>(invalid_handle_eop(env, "c04_table")),
        );
    };
    let result = options
        .into_core()
        .and_then(|opts| res.table.bracket_iers2010_samples(mjd_utc, &opts))
        .map(|(a, b)| {
            (
                Iers2010EopSampleTerm::from(a),
                Iers2010EopSampleTerm::from(b),
            )
        });
    encode_result(env, result.map_err(|e| eop_error(env, e)))
}

// --- LeapSecondFile queries and conversions ---------------------------------

#[rustler::nif]
fn eop_leap_second_is_expired_at_mjd<'a>(env: Env<'a>, handle: Term<'a>, mjd_utc: i32) -> Term<'a> {
    let Ok(res) = handle.decode::<ResourceArc<LeapSecondFileResource>>() else {
        return encode_result(
            env,
            Err::<Term<'a>, _>(invalid_handle_eop(env, "leap_second_file")),
        );
    };
    encode_result(env, Ok(res.file.is_expired_at_mjd(mjd_utc)))
}

#[rustler::nif]
fn eop_leap_second_is_expired_at_jd<'a>(
    env: Env<'a>,
    handle: Term<'a>,
    jd_utc: Term<'a>,
) -> Term<'a> {
    let Ok(res) = handle.decode::<ResourceArc<LeapSecondFileResource>>() else {
        return encode_result(
            env,
            Err::<Term<'a>, _>(invalid_handle_eop(env, "leap_second_file")),
        );
    };
    let Some(jd) = decode_f64(jd_utc) else {
        return encode_result(
            env,
            Err::<Term<'a>, _>(Refusal {
                kind: atoms::invalid_input(),
                detail: detail_map(
                    env,
                    &[
                        (atoms::field(), "jd_utc".encode(env)),
                        (atoms::reason(), "must be a number".encode(env)),
                    ],
                ),
                message: "jd_utc must be a number".to_string(),
            }),
        );
    };
    encode_result(env, Ok(res.file.is_expired_at_jd(jd)))
}

#[rustler::nif]
fn eop_leap_second_expiration_status_at_mjd<'a>(
    env: Env<'a>,
    handle: Term<'a>,
    mjd_utc: i32,
) -> Term<'a> {
    let Ok(res) = handle.decode::<ResourceArc<LeapSecondFileResource>>() else {
        return encode_result(
            env,
            Err::<Term<'a>, _>(invalid_handle_eop(env, "leap_second_file")),
        );
    };
    let status = match res.file.expiration_status_at_mjd(mjd_utc) {
        LeapSecondExpirationStatus::Valid { expires_mjd } => (
            atoms::valid(),
            detail_map(env, &[(atoms::expires_mjd(), expires_mjd.encode(env))]),
        )
            .encode(env),
        LeapSecondExpirationStatus::Expired {
            expires_mjd,
            days_expired,
        } => (
            atoms::expired(),
            detail_map(
                env,
                &[
                    (atoms::expires_mjd(), expires_mjd.encode(env)),
                    (atoms::days_expired(), days_expired.encode(env)),
                ],
            ),
        )
            .encode(env),
        LeapSecondExpirationStatus::Unspecified => atoms::unspecified().encode(env),
        other => (atoms::other(), format!("{other:?}")).encode(env),
    };
    encode_result(env, Ok(status))
}

#[rustler::nif]
fn eop_leap_second_to_entries<'a>(env: Env<'a>, handle: Term<'a>) -> Term<'a> {
    let Ok(res) = handle.decode::<ResourceArc<LeapSecondFileResource>>() else {
        return encode_result(
            env,
            Err::<Term<'a>, _>(invalid_handle_eop(env, "leap_second_file")),
        );
    };
    let entries: Vec<LeapSecondEntryTerm> = res
        .file
        .to_leap_second_entries()
        .into_iter()
        .map(LeapSecondEntryTerm::from)
        .collect();
    encode_result(env, Ok(entries))
}

#[rustler::nif]
fn eop_leap_second_table<'a>(env: Env<'a>, handle: Term<'a>) -> Term<'a> {
    let Ok(res) = handle.decode::<ResourceArc<LeapSecondFileResource>>() else {
        return encode_result(
            env,
            Err::<Term<'a>, _>(invalid_handle_eop(env, "leap_second_file")),
        );
    };
    let table = res.file.leap_second_table();
    encode_result(
        env,
        Ok((
            table.source.to_string(),
            table.first_mjd,
            table.last_mjd,
            table.entries as u64,
        )),
    )
}

#[rustler::nif]
fn eop_leap_second_tai_minus_utc_at_mjd<'a>(
    env: Env<'a>,
    handle: Term<'a>,
    mjd_utc: Term<'a>,
) -> Term<'a> {
    let Ok(res) = handle.decode::<ResourceArc<LeapSecondFileResource>>() else {
        return encode_result(
            env,
            Err::<Term<'a>, _>(invalid_handle_eop(env, "leap_second_file")),
        );
    };
    let Some(mjd) = decode_f64(mjd_utc) else {
        return encode_result(
            env,
            Err::<Term<'a>, _>(Refusal {
                kind: atoms::invalid_input(),
                detail: detail_map(
                    env,
                    &[
                        (atoms::field(), "mjd_utc".encode(env)),
                        (atoms::reason(), "must be a number".encode(env)),
                    ],
                ),
                message: "mjd_utc must be a number".to_string(),
            }),
        );
    };
    encode_result(env, Ok(res.file.tai_minus_utc_at_mjd(mjd)))
}

// --- TimeTables and time/frame evaluation with loaded tables ----------------

#[rustler::nif(schedule = "DirtyCpu")]
fn eop_time_tables_new<'a>(
    env: Env<'a>,
    leap_seconds: Vec<LeapSecondEntryTerm>,
    ut1_utc: Vec<Ut1EntryTerm>,
) -> Term<'a> {
    let leaps: Vec<LeapSecondEntry> = leap_seconds.into_iter().map(Into::into).collect();
    let ut1: Vec<Ut1Entry> = ut1_utc.into_iter().map(Into::into).collect();
    let res = match TimeTables::new(&leaps, &ut1) {
        Ok(_) => Ok(ResourceArc::new(TimeTablesResource {
            leap_seconds: leaps,
            ut1_utc: ut1,
        })),
        Err(err) => Err(time_error(env, err)),
    };
    encode_result(env, res)
}

fn decode_time_tables<'a>(
    env: Env<'a>,
    term: Term<'a>,
) -> Result<ResourceArc<TimeTablesResource>, Refusal<'a>> {
    term.decode::<ResourceArc<TimeTablesResource>>()
        .map_err(|_| invalid_handle_eop(env, "time_tables"))
}

#[rustler::nif]
#[allow(clippy::too_many_arguments)]
fn eop_time_scales_from_utc_with_tables<'a>(
    env: Env<'a>,
    tables: Term<'a>,
    year: i32,
    month: i32,
    day: i32,
    hour: i32,
    minute: i32,
    second: f64,
    validity: Validity,
) -> Term<'a> {
    let res = decode_time_tables(env, tables).and_then(|res| {
        TimeScales::from_utc_validated_with_tables(
            year,
            month,
            day,
            hour,
            minute,
            second,
            validity.into(),
            res.as_tables(),
        )
        .map(|validated| {
            (
                TimeScalesTerm::from(validated.value),
                validated.degraded.map(degrade_reason_atom),
            )
        })
        .map_err(|err| time_error(env, err))
    });
    encode_result(env, res)
}

#[rustler::nif]
#[allow(clippy::too_many_arguments)]
fn eop_time_scales_from_scale_validated_with_tables<'a>(
    env: Env<'a>,
    tables: Term<'a>,
    scale: String,
    year: i32,
    month: i32,
    day: i32,
    hour: i32,
    minute: i32,
    second: f64,
    validity: Validity,
) -> Term<'a> {
    let res = (|| -> Result<(TimeScalesTerm, Option<Atom>), Refusal<'a>> {
        let tables = decode_time_tables(env, tables)?;
        let scale = decode_scale(&scale).map_err(|reason| Refusal {
            kind: atoms::invalid_input(),
            detail: detail_map(
                env,
                &[
                    (atoms::field(), "scale".encode(env)),
                    (atoms::reason(), reason.encode(env)),
                ],
            ),
            message: reason.to_string(),
        })?;
        let validated = TimeScales::from_scale_validated_with_tables(
            scale,
            year,
            month,
            day,
            hour,
            minute,
            second,
            validity.into(),
            tables.as_tables(),
        )
        .map_err(|err| time_error(env, err))?;
        Ok((
            TimeScalesTerm::from(validated.value),
            validated.degraded.map(degrade_reason_atom),
        ))
    })();
    encode_result(env, res)
}

#[rustler::nif]
fn eop_time_scales_from_tt_split<'a>(env: Env<'a>, jd_whole: f64, tt_fraction: f64) -> Term<'a> {
    let res = TimeScales::from_tt_split(jd_whole, tt_fraction)
        .map(TimeScalesTerm::from)
        .map_err(|err| time_error(env, err));
    encode_result(env, res)
}

#[rustler::nif]
fn eop_time_scales_from_tt_split_validated<'a>(
    env: Env<'a>,
    jd_whole: f64,
    tt_fraction: f64,
    validity: Validity,
) -> Term<'a> {
    let res = TimeScales::from_tt_split_validated(jd_whole, tt_fraction, validity.into())
        .map(|validated| {
            (
                TimeScalesTerm::from(validated.value),
                validated.degraded.map(degrade_reason_atom),
            )
        })
        .map_err(|err| time_error(env, err));
    encode_result(env, res)
}

type DatetimeMicroTuple = ((i32, i32, i32), (i32, i32, i32, i32));

fn time_scales_from_datetime_with_tables<'a>(
    env: Env<'a>,
    tables: &TimeTablesResource,
    datetime: Term<'a>,
    validity: ValidityMode,
) -> Result<TimeScales, Refusal<'a>> {
    let ((year, month, day), (hour, minute, second, microsecond)): DatetimeMicroTuple =
        datetime.decode().map_err(|_| Refusal {
            kind: atoms::invalid_input(),
            detail: detail_map(
                env,
                &[
                    (atoms::field(), "datetime".encode(env)),
                    (atoms::reason(), "invalid datetime tuple".encode(env)),
                ],
            ),
            message: "invalid datetime tuple".to_string(),
        })?;
    if !(0..=60).contains(&second) || !(0..1_000_000).contains(&microsecond) {
        return Err(Refusal {
            kind: atoms::invalid_input(),
            detail: detail_map(
                env,
                &[
                    (atoms::field(), "datetime".encode(env)),
                    (
                        atoms::reason(),
                        "second must be in 0..=60 and microsecond in 0..1_000_000".encode(env),
                    ),
                ],
            ),
            message: "second must be in 0..=60 and microsecond in 0..1_000_000".to_string(),
        });
    }
    let second_with_micro = second as f64 + microsecond as f64 / 1_000_000.0;
    TimeScales::from_utc_validated_with_tables(
        year,
        month,
        day,
        hour,
        minute,
        second_with_micro,
        validity,
        tables.as_tables(),
    )
    .map(|v| v.value)
    .map_err(|err| time_error(env, err))
}

#[rustler::nif]
fn eop_gmst_radians_with_tables<'a>(
    env: Env<'a>,
    tables: Term<'a>,
    datetime: Term<'a>,
    validity: Validity,
) -> Term<'a> {
    let mode: ValidityMode = validity.into();
    let res = (|| -> Result<f64, Refusal<'a>> {
        let tables = decode_time_tables(env, tables)?;
        let ts = time_scales_from_datetime_with_tables(env, &tables, datetime, mode)?;
        let val = with_ut1_validity(&ts, mode, |accepted| {
            greenwich_mean_sidereal_time_radians(accepted)
        })
        .map(|v| v.value)
        .map_err(|err| frame_error(env, err))?;
        if val.is_finite() {
            Ok(val)
        } else {
            Err(non_finite_frame_result(env))
        }
    })();
    encode_result(env, res)
}

#[rustler::nif]
fn eop_gcrs_to_itrs_matrix_with_tables<'a>(
    env: Env<'a>,
    tables: Term<'a>,
    datetime: Term<'a>,
    validity: Validity,
) -> Term<'a> {
    let mode: ValidityMode = validity.into();
    let res = (|| -> Result<Vec<Vec3>, Refusal<'a>> {
        let tables = decode_time_tables(env, tables)?;
        let ts = time_scales_from_datetime_with_tables(env, &tables, datetime, mode)?;
        let rows = with_ut1_validity(&ts, mode, gcrs_to_itrs_matrix)
            .map(|v| v.value.map(vector_tuple).to_vec())
            .map_err(|err| frame_error(env, err))?;
        if rows.iter().copied().all(vec3_finite) {
            Ok(rows)
        } else {
            Err(non_finite_frame_result(env))
        }
    })();
    encode_result(env, res)
}

#[rustler::nif]
#[allow(clippy::too_many_arguments)]
fn eop_teme_to_gcrs_with_tables<'a>(
    env: Env<'a>,
    tables: Term<'a>,
    x: f64,
    y: f64,
    z: f64,
    vx: f64,
    vy: f64,
    vz: f64,
    datetime: Term<'a>,
    validity: Validity,
) -> Term<'a> {
    let mode: ValidityMode = validity.into();
    let res = (|| -> Result<(Vec3, Vec3), Refusal<'a>> {
        let tables = decode_time_tables(env, tables)?;
        let ts = time_scales_from_datetime_with_tables(env, &tables, datetime, mode)?;
        let state = TemeStateKm {
            position_km: [x, y, z],
            velocity_km_s: [vx, vy, vz],
        };
        let (pos, vel) = with_ut1_validity(&ts, mode, |accepted| {
            teme_to_gcrs_compute(&state, accepted, false)
        })
        .map(|v| v.value)
        .map_err(|err| frame_error(env, err))?;
        if vec3_finite(pos) && vec3_finite(vel) {
            Ok((pos, vel))
        } else {
            Err(non_finite_frame_result(env))
        }
    })();
    encode_result(env, res)
}

#[rustler::nif]
fn eop_gcrs_to_itrs_with_tables<'a>(
    env: Env<'a>,
    tables: Term<'a>,
    x: f64,
    y: f64,
    z: f64,
    datetime: Term<'a>,
    validity: Validity,
) -> Term<'a> {
    let mode: ValidityMode = validity.into();
    let res = (|| -> Result<Vec3, Refusal<'a>> {
        let tables = decode_time_tables(env, tables)?;
        let ts = time_scales_from_datetime_with_tables(env, &tables, datetime, mode)?;
        let out = with_ut1_validity(&ts, mode, |accepted| {
            gcrs_to_itrs_compute(x, y, z, accepted, false)
        })
        .map(|v| v.value)
        .map_err(|err| frame_error(env, err))?;
        if vec3_finite(out) {
            Ok(out)
        } else {
            Err(non_finite_frame_result(env))
        }
    })();
    encode_result(env, res)
}

#[rustler::nif]
fn eop_itrs_to_gcrs_with_tables<'a>(
    env: Env<'a>,
    tables: Term<'a>,
    x: f64,
    y: f64,
    z: f64,
    datetime: Term<'a>,
    validity: Validity,
) -> Term<'a> {
    let mode: ValidityMode = validity.into();
    let res = (|| -> Result<Vec3, Refusal<'a>> {
        let tables = decode_time_tables(env, tables)?;
        let ts = time_scales_from_datetime_with_tables(env, &tables, datetime, mode)?;
        let out = with_ut1_validity(&ts, mode, |accepted| {
            itrs_to_gcrs_compute(x, y, z, accepted)
        })
        .map(|v| v.value)
        .map_err(|err| frame_error(env, err))?;
        if vec3_finite(out) {
            Ok(out)
        } else {
            Err(non_finite_frame_result(env))
        }
    })();
    encode_result(env, res)
}

#[rustler::nif]
#[allow(clippy::too_many_arguments)]
fn eop_gcrs_to_topocentric_with_tables<'a>(
    env: Env<'a>,
    tables: Term<'a>,
    x: f64,
    y: f64,
    z: f64,
    lat_deg: f64,
    lon_deg: f64,
    alt_km: f64,
    datetime: Term<'a>,
    validity: Validity,
) -> Term<'a> {
    let mode: ValidityMode = validity.into();
    let res = (|| -> Result<(f64, f64, f64), Refusal<'a>> {
        let tables = decode_time_tables(env, tables)?;
        let ts = time_scales_from_datetime_with_tables(env, &tables, datetime, mode)?;
        let station = GeodeticStationKm {
            latitude_deg: lat_deg,
            longitude_deg: lon_deg,
            altitude_km: alt_km,
        };
        let out = with_ut1_validity(&ts, mode, |accepted| {
            gcrs_to_topocentric_compute([x, y, z], &station, accepted, false)
        })
        .map(|v| v.value)
        .map_err(|err| frame_error(env, err))?;
        if vec3_finite(out) {
            Ok(out)
        } else {
            Err(non_finite_frame_result(env))
        }
    })();
    encode_result(env, res)
}

// --- PolarMotionSeriesEarthOrientationProvider ------------------------------

#[derive(NifMap)]
struct PolarMotionSampleInput {
    epoch_tdb_seconds: f64,
    xp_rad: f64,
    yp_rad: f64,
}

#[rustler::nif(schedule = "DirtyCpu")]
fn polar_motion_provider_new<'a>(env: Env<'a>, samples: Vec<PolarMotionSampleInput>) -> Term<'a> {
    let result = samples
        .into_iter()
        .map(|s| PolarMotionSample::from_radians(s.epoch_tdb_seconds, s.xp_rad, s.yp_rad))
        .collect::<Result<Vec<_>, _>>()
        .and_then(PolarMotionSeriesEarthOrientationProvider::new)
        .map(|provider| {
            ResourceArc::new(PolarMotionProviderResource {
                provider: Arc::new(provider),
            })
        })
        .map_err(|err| frame_error(env, err));
    encode_result(env, result)
}

#[rustler::nif(schedule = "DirtyCpu")]
fn polar_motion_provider_with_validity<'a>(
    env: Env<'a>,
    handle: Term<'a>,
    validity: Validity,
) -> Term<'a> {
    let Ok(res) = handle.decode::<ResourceArc<PolarMotionProviderResource>>() else {
        return encode_result(
            env,
            Err::<Term<'a>, _>(invalid_handle_eop(env, "polar_motion_provider")),
        );
    };
    let next = (*res.provider).clone().with_validity(validity.into());
    encode_result(
        env,
        Ok(ResourceArc::new(PolarMotionProviderResource {
            provider: Arc::new(next),
        })),
    )
}

#[rustler::nif(schedule = "DirtyCpu")]
fn polar_motion_provider_with_time_tables<'a>(
    env: Env<'a>,
    handle: Term<'a>,
    leap_seconds: Vec<LeapSecondEntryTerm>,
    ut1_utc: Vec<Ut1EntryTerm>,
) -> Term<'a> {
    let Ok(res) = handle.decode::<ResourceArc<PolarMotionProviderResource>>() else {
        return encode_result(
            env,
            Err::<Term<'a>, _>(invalid_handle_eop(env, "polar_motion_provider")),
        );
    };
    let leaps: Vec<LeapSecondEntry> = leap_seconds.into_iter().map(Into::into).collect();
    let ut1: Vec<Ut1Entry> = ut1_utc.into_iter().map(Into::into).collect();
    let result = (*res.provider)
        .clone()
        .with_time_tables(leaps, ut1)
        .map(|provider| {
            ResourceArc::new(PolarMotionProviderResource {
                provider: Arc::new(provider),
            })
        })
        .map_err(|err| frame_error(env, err));
    encode_result(env, result)
}

#[rustler::nif(schedule = "DirtyCpu")]
fn polar_motion_provider_equal(
    first: ResourceArc<PolarMotionProviderResource>,
    second: ResourceArc<PolarMotionProviderResource>,
) -> bool {
    *first.provider == *second.provider
}

#[rustler::nif]
fn polar_motion_provider_polar_motion_at_tdb_seconds<'a>(
    env: Env<'a>,
    handle: Term<'a>,
    epoch_tdb_seconds: f64,
) -> Term<'a> {
    let Ok(res) = handle.decode::<ResourceArc<PolarMotionProviderResource>>() else {
        return encode_result(
            env,
            Err::<Term<'a>, _>(invalid_handle_eop(env, "polar_motion_provider")),
        );
    };
    let result = res
        .provider
        .polar_motion_at_tdb_seconds(epoch_tdb_seconds)
        .map(|pm| (pm.xp_rad, pm.yp_rad))
        .map_err(|err| frame_error(env, err));
    encode_result(env, result)
}

#[rustler::nif]
fn polar_motion_provider_orientation_at_tdb_seconds<'a>(
    env: Env<'a>,
    handle: Term<'a>,
    epoch_tdb_seconds: f64,
) -> Term<'a> {
    let Ok(res) = handle.decode::<ResourceArc<PolarMotionProviderResource>>() else {
        return encode_result(
            env,
            Err::<Term<'a>, _>(invalid_handle_eop(env, "polar_motion_provider")),
        );
    };
    let result = res
        .provider
        .orientation_at_tdb_seconds(epoch_tdb_seconds)
        .map(Orientation::from)
        .map_err(|err| frame_error(env, err));
    encode_result(env, result)
}

#[rustler::nif]
fn polar_motion_provider_orientation_handle_at_tdb_seconds<'a>(
    env: Env<'a>,
    handle: Term<'a>,
    epoch_tdb_seconds: f64,
) -> Term<'a> {
    let Ok(res) = handle.decode::<ResourceArc<PolarMotionProviderResource>>() else {
        return encode_result(
            env,
            Err::<Term<'a>, _>(invalid_handle_eop(env, "polar_motion_provider")),
        );
    };
    let result = res
        .provider
        .orientation_at_tdb_seconds(epoch_tdb_seconds)
        .map(EarthOrientationResource)
        .map(ResourceArc::new)
        .map_err(|err| frame_error(env, err));
    encode_result(env, result)
}

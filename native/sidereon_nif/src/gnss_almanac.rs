//! Rustler boundary for `sidereon_core::gnss_almanac`.
//!
//! Pure glue for sans-I/O SEM (`.al3`) and YUMA (`.alm`) GNSS almanac parsing,
//! writing, construction, week-rollover resolution, health decoding, and
//! RTKLIB `alm2pos` state evaluation.

use crate::narrow::{optional, Int};
use rustler::{Atom, Binary, Encoder, Env, NifMap, Term};
use sidereon_core::astro::time::model::{Instant, InstantRepr, TimeScale};
use sidereon_core::gnss_almanac::{
    resolve_week_rollover, AlmanacError, AlmanacFormat, AlmanacHealth, AlmanacParseOptions,
    AlmanacRecord, AlmanacState, AlmanacWriteOptions, GnssAlmanac, GpsAlmanacHealth,
    QzssAlmanacHealth, SEMICIRCLE_TO_RAD, SEM_NOMINAL_INCLINATION_SEMICIRCLES,
};
use sidereon_core::{GnssSatelliteId, GnssSystem};

use crate::errors::{detail_map, encode_result, Refusal};

mod atoms {
    rustler::atoms! {
        // Non-finite floats
        infinity,
        neg_infinity,
        nan,

        // Formats
        sem,
        yuma,

        // Health
        healthy,
        partially_healthy,
        unhealthy,

        // Instant tags
        julian_date,
        nanos,
        utc_civil,

        // Error kinds
        empty_input,
        invalid_utf8,
        malformed_line,
        missing_field,
        malformed_field,
        record_count_mismatch,
        unsupported_prn,
        invalid_reference_time,
        invalid_orbit,
        kepler_did_not_converge,
        invalid_sem_write,
        other,

        // Detail keys
        line,
        reason,
        record,
        field,
        error,
        declared,
        actual,
        prn,
        system,
        satellite,
    }
}

fn decode_f64(term: Term<'_>, field: &'static str) -> Result<f64, AlmanacError> {
    if let Ok(v) = term.decode::<f64>() {
        return Ok(v);
    }
    if let Ok(v) = term.decode::<i64>() {
        return Ok(v as f64);
    }
    if let Ok(atom) = term.decode::<Atom>() {
        if atom == atoms::infinity() {
            return Ok(f64::INFINITY);
        }
        if atom == atoms::neg_infinity() {
            return Ok(f64::NEG_INFINITY);
        }
        if atom == atoms::nan() {
            return Ok(f64::NAN);
        }
    }
    Err(AlmanacError::InvalidOrbit {
        field,
        reason: "must be a number",
    })
}

fn time_scale_from_str(s: &str) -> Result<TimeScale, AlmanacError> {
    match s.trim().to_ascii_uppercase().as_str() {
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
        _ => Err(AlmanacError::InvalidReferenceTime {
            reason: "unknown time scale",
        }),
    }
}

pub(crate) fn decode_instant(term: Term<'_>) -> Result<Instant, AlmanacError> {
    if let Ok((tag, scale, jd_whole, fraction)) = term.decode::<(Atom, String, Term, Term)>() {
        if tag == atoms::julian_date() {
            let scale = time_scale_from_str(&scale)?;
            let jd_whole = decode_f64(jd_whole, "jd_whole").map_err(|_| {
                AlmanacError::InvalidReferenceTime {
                    reason: "jd_whole must be a number",
                }
            })?;
            let fraction = decode_f64(fraction, "jd_fraction").map_err(|_| {
                AlmanacError::InvalidReferenceTime {
                    reason: "jd_fraction must be a number",
                }
            })?;
            return crate::time::instant_from_split(scale, jd_whole, fraction).map_err(|_| {
                AlmanacError::InvalidReferenceTime {
                    reason: "invalid split Julian date",
                }
            });
        }
    }
    if let Ok((tag, scale, nanos)) = term.decode::<(Atom, String, i128)>() {
        if tag == atoms::nanos() {
            let scale = time_scale_from_str(&scale)?;
            return Ok(Instant::from_nanos(scale, nanos));
        }
    }
    if let Ok((tag, year, month, day, hour, minute, second)) =
        term.decode::<(Atom, i32, i32, i32, i32, i32, Term)>()
    {
        if tag == atoms::utc_civil() {
            let second =
                decode_f64(second, "second").map_err(|_| AlmanacError::InvalidReferenceTime {
                    reason: "second must be a number",
                })?;
            return Instant::from_utc_civil(year, month, day, hour, minute, second).map_err(|_| {
                AlmanacError::InvalidReferenceTime {
                    reason: "invalid UTC civil date or time",
                }
            });
        }
    }
    Err(AlmanacError::InvalidReferenceTime {
        reason: "expected {:julian_date, scale, jd_whole, fraction}, {:nanos, scale, nanos}, or {:utc_civil, y, m, d, h, min, s}",
    })
}

pub(crate) fn encode_instant<'a>(env: Env<'a>, instant: Instant) -> Term<'a> {
    let scale = instant.scale.abbrev();
    match instant.repr {
        InstantRepr::JulianDate(split) => {
            (atoms::julian_date(), scale, split.jd_whole, split.fraction).encode(env)
        }
        InstantRepr::Nanos(nanos) => (atoms::nanos(), scale, nanos).encode(env),
    }
}

fn decode_system(token: &str) -> Result<GnssSystem, AlmanacError> {
    let trimmed = token.trim();
    if trimmed.len() == 1 {
        let ch = trimmed.chars().next().unwrap().to_ascii_uppercase();
        if let Some(sys) = GnssSystem::from_letter(ch) {
            return Ok(sys);
        }
    }
    match trimmed.to_ascii_lowercase().as_str() {
        "gps" => Ok(GnssSystem::Gps),
        "glonass" => Ok(GnssSystem::Glonass),
        "galileo" => Ok(GnssSystem::Galileo),
        "beidou" | "bds" => Ok(GnssSystem::BeiDou),
        "qzss" => Ok(GnssSystem::Qzss),
        "navic" | "irnss" => Ok(GnssSystem::Navic),
        "sbas" => Ok(GnssSystem::Sbas),
        _ => Err(AlmanacError::InvalidOrbit {
            field: "default_system",
            reason: "unknown GNSS constellation",
        }),
    }
}

fn decode_satellite(token: &str) -> Result<GnssSatelliteId, AlmanacError> {
    token
        .trim()
        .parse::<GnssSatelliteId>()
        .map_err(|_| AlmanacError::InvalidOrbit {
            field: "satellite",
            reason: "invalid GNSS satellite identifier",
        })
}

fn format_atom(format: AlmanacFormat) -> Atom {
    match format {
        AlmanacFormat::Sem => atoms::sem(),
        AlmanacFormat::Yuma => atoms::yuma(),
        _ => atoms::other(),
    }
}

fn decode_format(atom: Atom) -> Result<AlmanacFormat, AlmanacError> {
    if atom == atoms::sem() {
        Ok(AlmanacFormat::Sem)
    } else if atom == atoms::yuma() {
        Ok(AlmanacFormat::Yuma)
    } else {
        Err(AlmanacError::InvalidOrbit {
            field: "format",
            reason: "must be :sem or :yuma",
        })
    }
}

fn health_atom(health: AlmanacHealth) -> Atom {
    match health {
        AlmanacHealth::Healthy => atoms::healthy(),
        AlmanacHealth::PartiallyHealthy => atoms::partially_healthy(),
        AlmanacHealth::Unhealthy => atoms::unhealthy(),
        _ => atoms::other(),
    }
}

fn almanac_error<'a>(env: Env<'a>, err: AlmanacError) -> Refusal<'a> {
    let message = err.to_string();
    let (kind, detail) = match err {
        AlmanacError::EmptyInput => (atoms::empty_input(), detail_map(env, &[])),
        AlmanacError::InvalidUtf8 => (atoms::invalid_utf8(), detail_map(env, &[])),
        AlmanacError::MalformedLine { line, reason } => (
            atoms::malformed_line(),
            detail_map(
                env,
                &[
                    (atoms::line(), line.encode(env)),
                    (atoms::reason(), reason.encode(env)),
                ],
            ),
        ),
        AlmanacError::MissingField { record, field } => (
            atoms::missing_field(),
            detail_map(
                env,
                &[
                    (atoms::record(), record.encode(env)),
                    (atoms::field(), field.encode(env)),
                ],
            ),
        ),
        AlmanacError::MalformedField { line, error } => (
            atoms::malformed_field(),
            detail_map(
                env,
                &[
                    (atoms::line(), line.encode(env)),
                    (atoms::error(), error.to_string().encode(env)),
                ],
            ),
        ),
        AlmanacError::RecordCountMismatch { declared, actual } => (
            atoms::record_count_mismatch(),
            detail_map(
                env,
                &[
                    (atoms::declared(), declared.encode(env)),
                    (atoms::actual(), actual.encode(env)),
                ],
            ),
        ),
        AlmanacError::UnsupportedPrn { prn, system } => (
            atoms::unsupported_prn(),
            detail_map(
                env,
                &[
                    (atoms::prn(), prn.encode(env)),
                    (atoms::system(), system.letter().to_string().encode(env)),
                ],
            ),
        ),
        AlmanacError::InvalidReferenceTime { reason } => (
            atoms::invalid_reference_time(),
            detail_map(env, &[(atoms::reason(), reason.encode(env))]),
        ),
        AlmanacError::InvalidOrbit { field, reason } => (
            atoms::invalid_orbit(),
            detail_map(
                env,
                &[
                    (atoms::field(), field.encode(env)),
                    (atoms::reason(), reason.encode(env)),
                ],
            ),
        ),
        AlmanacError::KeplerDidNotConverge { satellite } => (
            atoms::kepler_did_not_converge(),
            detail_map(
                env,
                &[(atoms::satellite(), satellite.to_string().encode(env))],
            ),
        ),
        AlmanacError::InvalidSemWrite { reason } => (
            atoms::invalid_sem_write(),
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

#[derive(NifMap)]
struct ParseOptionsInput {
    default_system: String,
    auto_detect_qzss_prns: bool,
    rollover_modulus: u32,
}

impl ParseOptionsInput {
    fn into_core(self) -> Result<AlmanacParseOptions, AlmanacError> {
        let sys = decode_system(&self.default_system)?;
        Ok(AlmanacParseOptions::new()
            .with_default_system(sys)
            .with_auto_detect_qzss_prns(self.auto_detect_qzss_prns)
            .with_rollover_modulus(self.rollover_modulus))
    }
}

#[derive(NifMap)]
struct WriteOptionsInput {
    week_modulo_1024: bool,
}

impl WriteOptionsInput {
    fn into_core(self) -> AlmanacWriteOptions {
        AlmanacWriteOptions::new().with_week_modulo_1024(self.week_modulo_1024)
    }
}

#[derive(NifMap)]
#[rustler(encode)]
struct GpsHealthTerm {
    raw: u8,
    nav_data_health: u8,
    signal_health: u8,
    all_ok: bool,
    satellite_absent: bool,
}

impl From<GpsAlmanacHealth> for GpsHealthTerm {
    fn from(h: GpsAlmanacHealth) -> Self {
        Self {
            raw: h.raw,
            nav_data_health: h.nav_data_health,
            signal_health: h.signal_health,
            all_ok: h.all_ok,
            satellite_absent: h.satellite_absent,
        }
    }
}

#[derive(NifMap)]
#[rustler(encode)]
struct QzssHealthTerm {
    raw: u8,
    l1ca_healthy: bool,
    l2c_healthy: bool,
    l5_healthy: bool,
    l1c_healthy: bool,
    l1cb_healthy: bool,
    any_signal_healthy: bool,
}

impl From<QzssAlmanacHealth> for QzssHealthTerm {
    fn from(h: QzssAlmanacHealth) -> Self {
        Self {
            raw: h.raw,
            l1ca_healthy: h.l1ca_healthy,
            l2c_healthy: h.l2c_healthy,
            l5_healthy: h.l5_healthy,
            l1c_healthy: h.l1c_healthy,
            l1cb_healthy: h.l1cb_healthy,
            any_signal_healthy: h.any_signal_healthy(),
        }
    }
}

#[derive(NifMap)]
#[rustler(encode)]
struct AlmanacRecordOut {
    satellite: String,
    prn: u16,
    svn: Option<u16>,
    ura: Option<u8>,
    health: u8,
    satellite_config: Option<u8>,
    week: u32,
    raw_week: u32,
    toa_s: f64,
    eccentricity: f64,
    inclination_rad: f64,
    omega_dot_rad_s: f64,
    sqrt_a_m_sqrt: f64,
    omega0_rad: f64,
    argument_of_perigee_rad: f64,
    mean_anomaly_rad: f64,
    af0_s: f64,
    af1_s_s: f64,
}

impl From<&AlmanacRecord> for AlmanacRecordOut {
    fn from(r: &AlmanacRecord) -> Self {
        Self {
            satellite: r.satellite.to_string(),
            prn: r.prn,
            svn: r.svn,
            ura: r.ura,
            health: r.health,
            satellite_config: r.satellite_config,
            week: r.week,
            raw_week: r.raw_week,
            toa_s: r.toa_s,
            eccentricity: r.eccentricity,
            inclination_rad: r.inclination_rad,
            omega_dot_rad_s: r.omega_dot_rad_s,
            sqrt_a_m_sqrt: r.sqrt_a_m_sqrt,
            omega0_rad: r.omega0_rad,
            argument_of_perigee_rad: r.argument_of_perigee_rad,
            mean_anomaly_rad: r.mean_anomaly_rad,
            af0_s: r.af0_s,
            af1_s_s: r.af1_s_s,
        }
    }
}

#[derive(NifMap)]
#[rustler(decode)]
struct AlmanacRecordIn<'a> {
    satellite: String,
    prn: Int<u16>,
    svn: Option<Int<u16>>,
    ura: Option<Int<u8>>,
    health: Int<u8>,
    satellite_config: Option<Int<u8>>,
    week: u32,
    raw_week: u32,
    toa_s: Term<'a>,
    eccentricity: Term<'a>,
    inclination_rad: Term<'a>,
    omega_dot_rad_s: Term<'a>,
    sqrt_a_m_sqrt: Term<'a>,
    omega0_rad: Term<'a>,
    argument_of_perigee_rad: Term<'a>,
    mean_anomaly_rad: Term<'a>,
    af0_s: Term<'a>,
    af1_s_s: Term<'a>,
}

impl AlmanacRecordIn<'_> {
    fn into_core(self) -> Result<AlmanacRecord, AlmanacError> {
        let sat = decode_satellite(&self.satellite)?;
        let toa_s = decode_f64(self.toa_s, "toa_s")?;
        let mut rec = AlmanacRecord::new(sat, self.week, toa_s)?;
        rec.prn = self.prn.0;
        rec.svn = optional(self.svn);
        rec.ura = optional(self.ura);
        rec.health = self.health.0;
        rec.satellite_config = optional(self.satellite_config);
        rec.raw_week = self.raw_week;
        rec.eccentricity = decode_f64(self.eccentricity, "eccentricity")?;
        rec.inclination_rad = decode_f64(self.inclination_rad, "inclination_rad")?;
        rec.omega_dot_rad_s = decode_f64(self.omega_dot_rad_s, "omega_dot_rad_s")?;
        rec.sqrt_a_m_sqrt = decode_f64(self.sqrt_a_m_sqrt, "sqrt_a_m_sqrt")?;
        rec.omega0_rad = decode_f64(self.omega0_rad, "omega0_rad")?;
        rec.argument_of_perigee_rad =
            decode_f64(self.argument_of_perigee_rad, "argument_of_perigee_rad")?;
        rec.mean_anomaly_rad = decode_f64(self.mean_anomaly_rad, "mean_anomaly_rad")?;
        rec.af0_s = decode_f64(self.af0_s, "af0_s")?;
        rec.af1_s_s = decode_f64(self.af1_s_s, "af1_s_s")?;
        Ok(rec)
    }
}

#[derive(NifMap)]
#[rustler(encode)]
struct AlmanacOut {
    format: Atom,
    title: Option<String>,
    records: Vec<AlmanacRecordOut>,
}

impl From<&GnssAlmanac> for AlmanacOut {
    fn from(a: &GnssAlmanac) -> Self {
        Self {
            format: format_atom(a.format),
            title: a.title.clone(),
            records: a.records.iter().map(AlmanacRecordOut::from).collect(),
        }
    }
}

#[derive(NifMap)]
#[rustler(decode)]
struct AlmanacIn<'a> {
    format: Atom,
    title: Option<String>,
    records: Vec<AlmanacRecordIn<'a>>,
}

impl AlmanacIn<'_> {
    fn into_core(self) -> Result<GnssAlmanac, AlmanacError> {
        let format = decode_format(self.format)?;
        let records = self
            .records
            .into_iter()
            .map(AlmanacRecordIn::into_core)
            .collect::<Result<Vec<_>, _>>()?;
        let mut almanac = GnssAlmanac::new(format, records);
        if let Some(title) = self.title {
            almanac = almanac.with_title(title);
        }
        Ok(almanac)
    }
}

#[derive(NifMap)]
#[rustler(encode)]
struct AlmanacStateOut {
    position_ecef_m: (f64, f64, f64),
    clock_bias_s: f64,
    tk_s: f64,
}

impl From<AlmanacState> for AlmanacStateOut {
    fn from(s: AlmanacState) -> Self {
        Self {
            position_ecef_m: (
                s.position_ecef_m.x_m,
                s.position_ecef_m.y_m,
                s.position_ecef_m.z_m,
            ),
            clock_bias_s: s.clock_bias_s,
            tk_s: s.tk_s,
        }
    }
}

#[rustler::nif]
fn gnss_almanac_constants() -> (f64, f64) {
    (SEMICIRCLE_TO_RAD, SEM_NOMINAL_INCLINATION_SEMICIRCLES)
}

#[rustler::nif]
fn gnss_almanac_resolve_week_rollover(raw_week: u32, reference_week: u32, modulus: u32) -> u32 {
    resolve_week_rollover(raw_week, reference_week, modulus)
}

#[rustler::nif]
fn gnss_almanac_record_new<'a>(
    env: Env<'a>,
    satellite: String,
    week: u32,
    toa_s: Term<'a>,
) -> Term<'a> {
    let res = (|| -> Result<AlmanacRecordOut, AlmanacError> {
        let sat = decode_satellite(&satellite)?;
        let toa_s = decode_f64(toa_s, "toa_s")?;
        let rec = AlmanacRecord::new(sat, week, toa_s)?;
        Ok(AlmanacRecordOut::from(&rec))
    })();
    encode_result(env, res.map_err(|e| almanac_error(env, e)))
}

#[rustler::nif(schedule = "DirtyCpu")]
fn gnss_almanac_parse_sem<'a>(
    env: Env<'a>,
    bytes: Binary<'a>,
    reference: Term<'a>,
    options: ParseOptionsInput,
) -> Term<'a> {
    let res = (|| -> Result<AlmanacOut, AlmanacError> {
        let text = std::str::from_utf8(bytes.as_slice()).map_err(|_| AlmanacError::InvalidUtf8)?;
        let reference = decode_instant(reference)?;
        let opts = options.into_core()?;
        let almanac = GnssAlmanac::parse_sem_with_options(text, reference, opts)?;
        Ok(AlmanacOut::from(&almanac))
    })();
    encode_result(env, res.map_err(|e| almanac_error(env, e)))
}

#[rustler::nif(schedule = "DirtyCpu")]
fn gnss_almanac_parse_sem_with_reference_week<'a>(
    env: Env<'a>,
    bytes: Binary<'a>,
    reference_week: u32,
    options: ParseOptionsInput,
) -> Term<'a> {
    let res = (|| -> Result<AlmanacOut, AlmanacError> {
        let text = std::str::from_utf8(bytes.as_slice()).map_err(|_| AlmanacError::InvalidUtf8)?;
        let opts = options.into_core()?;
        let almanac = GnssAlmanac::parse_sem_with_reference_week(text, reference_week, opts)?;
        Ok(AlmanacOut::from(&almanac))
    })();
    encode_result(env, res.map_err(|e| almanac_error(env, e)))
}

#[rustler::nif(schedule = "DirtyCpu")]
fn gnss_almanac_parse_yuma<'a>(
    env: Env<'a>,
    bytes: Binary<'a>,
    reference: Term<'a>,
    options: ParseOptionsInput,
) -> Term<'a> {
    let res = (|| -> Result<AlmanacOut, AlmanacError> {
        let text = std::str::from_utf8(bytes.as_slice()).map_err(|_| AlmanacError::InvalidUtf8)?;
        let reference = decode_instant(reference)?;
        let opts = options.into_core()?;
        let almanac = GnssAlmanac::parse_yuma_with_options(text, reference, opts)?;
        Ok(AlmanacOut::from(&almanac))
    })();
    encode_result(env, res.map_err(|e| almanac_error(env, e)))
}

#[rustler::nif(schedule = "DirtyCpu")]
fn gnss_almanac_parse_yuma_with_reference_week<'a>(
    env: Env<'a>,
    bytes: Binary<'a>,
    reference_week: u32,
    options: ParseOptionsInput,
) -> Term<'a> {
    let res = (|| -> Result<AlmanacOut, AlmanacError> {
        let text = std::str::from_utf8(bytes.as_slice()).map_err(|_| AlmanacError::InvalidUtf8)?;
        let opts = options.into_core()?;
        let almanac = GnssAlmanac::parse_yuma_with_reference_week(text, reference_week, opts)?;
        Ok(AlmanacOut::from(&almanac))
    })();
    encode_result(env, res.map_err(|e| almanac_error(env, e)))
}

#[rustler::nif(schedule = "DirtyCpu")]
fn gnss_almanac_to_yuma<'a>(
    env: Env<'a>,
    almanac: AlmanacIn<'a>,
    options: WriteOptionsInput,
) -> Term<'a> {
    let res = (|| -> Result<String, AlmanacError> {
        let core = almanac.into_core()?;
        core.to_yuma_with_options(options.into_core())
    })();
    encode_result(env, res.map_err(|e| almanac_error(env, e)))
}

#[rustler::nif(schedule = "DirtyCpu")]
fn gnss_almanac_to_sem<'a>(
    env: Env<'a>,
    almanac: AlmanacIn<'a>,
    title: String,
    options: WriteOptionsInput,
) -> Term<'a> {
    let res = (|| -> Result<String, AlmanacError> {
        let core = almanac.into_core()?;
        core.to_sem_with_options(&title, options.into_core())
    })();
    encode_result(env, res.map_err(|e| almanac_error(env, e)))
}

#[rustler::nif]
fn gnss_almanac_decode_gps_health(Int(raw): Int<u8>) -> GpsHealthTerm {
    GpsHealthTerm::from(GpsAlmanacHealth::decode(raw))
}

#[rustler::nif]
fn gnss_almanac_decode_qzss_health(Int(raw): Int<u8>) -> QzssHealthTerm {
    QzssHealthTerm::from(QzssAlmanacHealth::decode(raw))
}

#[rustler::nif]
fn gnss_almanac_record_health_status<'a>(env: Env<'a>, record: AlmanacRecordIn<'a>) -> Term<'a> {
    let res = record
        .into_core()
        .map(|rec| health_atom(rec.health_status()));
    encode_result(env, res.map_err(|e| almanac_error(env, e)))
}

#[rustler::nif]
fn gnss_almanac_record_toa_instant<'a>(env: Env<'a>, record: AlmanacRecordIn<'a>) -> Term<'a> {
    let res = record
        .into_core()
        .and_then(|rec| rec.toa_instant())
        .map(|inst| encode_instant(env, inst));
    encode_result(env, res.map_err(|e| almanac_error(env, e)))
}

#[rustler::nif]
fn gnss_almanac_record_satellite_state_at<'a>(
    env: Env<'a>,
    record: AlmanacRecordIn<'a>,
    epoch: Term<'a>,
) -> Term<'a> {
    let res = (|| -> Result<AlmanacStateOut, AlmanacError> {
        let rec = record.into_core()?;
        let instant = decode_instant(epoch)?;
        let state = rec.satellite_state_at(instant)?;
        let out = AlmanacStateOut::from(state);
        if out.position_ecef_m.0.is_finite()
            && out.position_ecef_m.1.is_finite()
            && out.position_ecef_m.2.is_finite()
            && out.clock_bias_s.is_finite()
            && out.tk_s.is_finite()
        {
            Ok(out)
        } else {
            Err(AlmanacError::InvalidOrbit {
                field: "state",
                reason: "evaluated state is not finite",
            })
        }
    })();
    encode_result(env, res.map_err(|e| almanac_error(env, e)))
}

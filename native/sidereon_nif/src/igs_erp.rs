//! Rustler boundary for `sidereon_core::igs_erp`.
//!
//! Pure glue for IGS ERP version 2 parsing, IERS Conventions (2010) Chapter 8
//! zonal-tide restoration, RTKLIB-compatible evaluation, and conversion into
//! `Iers2010EopSample`, `Iers2010EarthOrientationProvider`, and
//! `PolarMotionSample`.

use std::sync::Arc;

use rustler::{Atom, Binary, Encoder, Env, NifMap, ResourceArc, Term};
use sidereon_core::astro::frames::{Iers2010EopSample, PolarMotionSample};
use sidereon_core::astro::time::eop::MissingFieldPolicy;
use sidereon_core::igs_erp::{
    lunisolar_fundamental_arguments, zonal_tide_ut1r_correction, zonal_tide_ut1s_correction,
    ErpCorrelations, ErpError, ErpEvalOptions, ErpLodConvention, ErpNutationOffset,
    ErpOutOfRangePolicy, ErpUt1Convention, ErpValue, ErpZonalTidePolicy, IgsErpFile, IgsErpHeader,
    IgsErpRecord, ZonalTideCorrection, IGS_ERP_ARCSEC_TO_RAD, UT1R_TERM_COUNT, UT1S_TERM_COUNT,
};

use crate::earth_orientation::{frame_error, IersProvider};
use crate::errors::{detail_map, encode_result, Refusal};
use crate::gnss_almanac::decode_instant;

mod atoms {
    rustler::atoms! {
        // Non-finite floats
        infinity,
        neg_infinity,
        nan,

        // UT1 conventions
        ut1_minus_utc,
        ut1_minus_tai,
        ut1r_minus_utc,
        ut1r_minus_tai,
        ut1s_minus_utc,
        ut1s_minus_tai,

        // LOD conventions
        lod,
        lod_r,
        lod_s,

        // Policies
        refuse_regularized,
        restore_iers2010,
        strict,
        extrapolate_rtklib,

        // Nutation offset tags
        dpsi_deps,
        dx_dy,

        // Error kinds
        empty_input,
        invalid_utf8,
        unsupported_version,
        invalid_header,
        mixed_conventions,
        malformed_line,
        malformed_field,
        zonal_tides_removed,
        out_of_coverage,
        invalid_input,
        provider_error,
        other,

        // Detail keys
        line,
        reason,
        error,
        ut1,
        requested_mjd,
        first_mjd,
        last_mjd,
        field,
        dpsi_rad,
        deps_rad,
        dpsi_sigma_rad,
        deps_sigma_rad,
        dx_rad,
        dy_rad,
        dx_sigma_rad,
        dy_sigma_rad,
    }
}

pub struct IgsErpResource {
    pub file: IgsErpFile,
}

#[rustler::resource_impl]
impl rustler::Resource for IgsErpResource {}

fn decode_f64(term: Term<'_>, field: &'static str) -> Result<f64, ErpError> {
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
    Err(ErpError::InvalidInput {
        field,
        reason: "must be a number",
    })
}

fn decode_handle(term: Term<'_>) -> Result<ResourceArc<IgsErpResource>, ErpError> {
    term.decode::<ResourceArc<IgsErpResource>>()
        .map_err(|_| ErpError::InvalidInput {
            field: "erp",
            reason: "invalid IgsErp handle",
        })
}

fn ut1_convention_atom(conv: ErpUt1Convention) -> Atom {
    match conv {
        ErpUt1Convention::Ut1MinusUtc => atoms::ut1_minus_utc(),
        ErpUt1Convention::Ut1MinusTai => atoms::ut1_minus_tai(),
        ErpUt1Convention::Ut1rMinusUtc => atoms::ut1r_minus_utc(),
        ErpUt1Convention::Ut1rMinusTai => atoms::ut1r_minus_tai(),
        ErpUt1Convention::Ut1sMinusUtc => atoms::ut1s_minus_utc(),
        ErpUt1Convention::Ut1sMinusTai => atoms::ut1s_minus_tai(),
        _ => atoms::other(),
    }
}

fn lod_convention_atom(conv: ErpLodConvention) -> Atom {
    match conv {
        ErpLodConvention::Lod => atoms::lod(),
        ErpLodConvention::LodR => atoms::lod_r(),
        ErpLodConvention::LodS => atoms::lod_s(),
        _ => atoms::other(),
    }
}

fn decode_zonal_tide_policy(atom: Atom) -> Result<ErpZonalTidePolicy, ErpError> {
    if atom == atoms::refuse_regularized() {
        Ok(ErpZonalTidePolicy::RefuseRegularized)
    } else if atom == atoms::restore_iers2010() {
        Ok(ErpZonalTidePolicy::RestoreIers2010)
    } else {
        Err(ErpError::InvalidInput {
            field: "zonal_tide_policy",
            reason: "must be :refuse_regularized or :restore_iers2010",
        })
    }
}

fn decode_out_of_range_policy(atom: Atom) -> Result<ErpOutOfRangePolicy, ErpError> {
    if atom == atoms::strict() {
        Ok(ErpOutOfRangePolicy::Strict)
    } else if atom == atoms::extrapolate_rtklib() {
        Ok(ErpOutOfRangePolicy::ExtrapolateRtklib)
    } else {
        Err(ErpError::InvalidInput {
            field: "out_of_range_policy",
            reason: "must be :strict or :extrapolate_rtklib",
        })
    }
}

#[derive(NifMap)]
struct EvalOptionsInput {
    zonal_tide_policy: Atom,
    out_of_range_policy: Atom,
}

impl EvalOptionsInput {
    fn into_core(self) -> Result<ErpEvalOptions, ErpError> {
        let zonal = decode_zonal_tide_policy(self.zonal_tide_policy)?;
        let oor = decode_out_of_range_policy(self.out_of_range_policy)?;
        Ok(ErpEvalOptions::new()
            .with_zonal_tide_policy(zonal)
            .with_out_of_range_policy(oor))
    }
}

#[derive(NifMap)]
#[rustler(encode)]
struct CorrelationsTerm {
    xy: f64,
    x_ut1: f64,
    y_ut1: Option<f64>,
}

impl From<ErpCorrelations> for CorrelationsTerm {
    fn from(c: ErpCorrelations) -> Self {
        Self {
            xy: c.xy,
            x_ut1: c.x_ut1,
            y_ut1: c.y_ut1,
        }
    }
}

fn nutation_term<'a>(env: Env<'a>, nut: ErpNutationOffset) -> Term<'a> {
    match nut {
        ErpNutationOffset::DpsiDeps {
            dpsi_rad,
            deps_rad,
            dpsi_sigma_rad,
            deps_sigma_rad,
        } => (
            atoms::dpsi_deps(),
            detail_map(
                env,
                &[
                    (atoms::dpsi_rad(), dpsi_rad.encode(env)),
                    (atoms::deps_rad(), deps_rad.encode(env)),
                    (atoms::dpsi_sigma_rad(), dpsi_sigma_rad.encode(env)),
                    (atoms::deps_sigma_rad(), deps_sigma_rad.encode(env)),
                ],
            ),
        )
            .encode(env),
        ErpNutationOffset::DxDy {
            dx_rad,
            dy_rad,
            dx_sigma_rad,
            dy_sigma_rad,
        } => (
            atoms::dx_dy(),
            detail_map(
                env,
                &[
                    (atoms::dx_rad(), dx_rad.encode(env)),
                    (atoms::dy_rad(), dy_rad.encode(env)),
                    (atoms::dx_sigma_rad(), dx_sigma_rad.encode(env)),
                    (atoms::dy_sigma_rad(), dy_sigma_rad.encode(env)),
                ],
            ),
        )
            .encode(env),
        other => (atoms::other(), format!("{other:?}")).encode(env),
    }
}

#[derive(NifMap)]
#[rustler(encode)]
struct HeaderTerm {
    version: u8,
    ut1_convention: Atom,
    lod_convention: Atom,
    comments: Vec<String>,
}

impl From<&IgsErpHeader> for HeaderTerm {
    fn from(h: &IgsErpHeader) -> Self {
        Self {
            version: h.version,
            ut1_convention: ut1_convention_atom(h.ut1_convention),
            lod_convention: lod_convention_atom(h.lod_convention),
            comments: h.comments.clone(),
        }
    }
}

#[derive(NifMap)]
#[rustler(encode)]
struct RecordTerm<'a> {
    mjd_utc: f64,
    xp_rad: f64,
    yp_rad: f64,
    xp_arcsec: f64,
    yp_arcsec: f64,
    ut1_s: f64,
    lod_s_d: f64,
    xp_sigma_rad: Option<f64>,
    yp_sigma_rad: Option<f64>,
    ut1_sigma_s: Option<f64>,
    lod_sigma_s_d: Option<f64>,
    nr: Option<u32>,
    nf: Option<u32>,
    nt: Option<u32>,
    xpr_rad_d: Option<f64>,
    ypr_rad_d: Option<f64>,
    xpr_arcsec_d: Option<f64>,
    ypr_arcsec_d: Option<f64>,
    xpr_sigma_rad_d: Option<f64>,
    ypr_sigma_rad_d: Option<f64>,
    correlations: Option<CorrelationsTerm>,
    nutation: Option<Term<'a>>,
    tt_julian_centuries: f64,
}

fn record_term<'a>(env: Env<'a>, r: &IgsErpRecord) -> RecordTerm<'a> {
    RecordTerm {
        mjd_utc: r.mjd_utc,
        xp_rad: r.xp_rad,
        yp_rad: r.yp_rad,
        xp_arcsec: r.xp_arcsec(),
        yp_arcsec: r.yp_arcsec(),
        ut1_s: r.ut1_s,
        lod_s_d: r.lod_s_d,
        xp_sigma_rad: r.xp_sigma_rad,
        yp_sigma_rad: r.yp_sigma_rad,
        ut1_sigma_s: r.ut1_sigma_s,
        lod_sigma_s_d: r.lod_sigma_s_d,
        nr: r.nr,
        nf: r.nf,
        nt: r.nt,
        xpr_rad_d: r.xpr_rad_d,
        ypr_rad_d: r.ypr_rad_d,
        xpr_arcsec_d: r.xpr_arcsec_d(),
        ypr_arcsec_d: r.ypr_arcsec_d(),
        xpr_sigma_rad_d: r.xpr_sigma_rad_d,
        ypr_sigma_rad_d: r.ypr_sigma_rad_d,
        correlations: r.correlations.map(CorrelationsTerm::from),
        nutation: r.nutation.map(|n| nutation_term(env, n)),
        tt_julian_centuries: r.tt_julian_centuries(),
    }
}

#[derive(NifMap)]
#[rustler(encode)]
struct ErpValueTerm {
    mjd_utc: f64,
    xp_rad: f64,
    yp_rad: f64,
    xp_arcsec: f64,
    yp_arcsec: f64,
    ut1_minus_utc_s: f64,
    ut1_minus_tai_s: f64,
    lod_s_d: f64,
    xpr_rad_d: Option<f64>,
    ypr_rad_d: Option<f64>,
    extrapolated: bool,
    zonal_tides_restored: bool,
}

impl From<ErpValue> for ErpValueTerm {
    fn from(v: ErpValue) -> Self {
        Self {
            mjd_utc: v.mjd_utc,
            xp_rad: v.xp_rad,
            yp_rad: v.yp_rad,
            xp_arcsec: v.xp_arcsec(),
            yp_arcsec: v.yp_arcsec(),
            ut1_minus_utc_s: v.ut1_minus_utc_s,
            ut1_minus_tai_s: v.ut1_minus_tai_s,
            lod_s_d: v.lod_s_d,
            xpr_rad_d: v.xpr_rad_d,
            ypr_rad_d: v.ypr_rad_d,
            extrapolated: v.extrapolated,
            zonal_tides_restored: v.zonal_tides_restored,
        }
    }
}

#[derive(NifMap)]
#[rustler(encode)]
struct ZonalTideCorrectionTerm {
    dut1_s: f64,
    dlod_s_d: f64,
    domega_rad_s: f64,
}

impl From<ZonalTideCorrection> for ZonalTideCorrectionTerm {
    fn from(c: ZonalTideCorrection) -> Self {
        Self {
            dut1_s: c.dut1_s,
            dlod_s_d: c.dlod_s_d,
            domega_rad_s: c.domega_rad_s,
        }
    }
}

#[derive(NifMap)]
#[rustler(encode)]
pub(crate) struct Iers2010EopSampleTerm {
    pub mjd_utc: i32,
    pub xp_arcsec: f64,
    pub yp_arcsec: f64,
    pub ut1_minus_utc_s: f64,
    pub lod_s: Option<f64>,
    pub dx_arcsec: Option<f64>,
    pub dy_arcsec: Option<f64>,
    pub pole_rates_rad_s: Option<(f64, f64)>,
}

/// `None` in place of `Iers2010EopSample::MISSING`, which is a NaN.
fn present(value: f64) -> Option<f64> {
    (!value.is_nan()).then_some(value)
}

impl From<Iers2010EopSample> for Iers2010EopSampleTerm {
    fn from(s: Iers2010EopSample) -> Self {
        Self {
            mjd_utc: s.mjd_utc,
            xp_arcsec: s.xp_arcsec,
            yp_arcsec: s.yp_arcsec,
            ut1_minus_utc_s: s.ut1_minus_utc_s,
            lod_s: s.lod(),
            dx_arcsec: present(s.dx_arcsec),
            dy_arcsec: present(s.dy_arcsec),
            pole_rates_rad_s: s.pole_rates_rad_s.map(|[x, y]| (x, y)),
        }
    }
}

#[derive(NifMap)]
#[rustler(encode)]
pub(crate) struct PolarMotionSampleTerm {
    pub epoch_tdb_seconds: f64,
    pub xp_rad: f64,
    pub yp_rad: f64,
}

impl From<PolarMotionSample> for PolarMotionSampleTerm {
    fn from(s: PolarMotionSample) -> Self {
        Self {
            epoch_tdb_seconds: s.epoch_tdb_seconds,
            xp_rad: s.polar_motion.xp_rad,
            yp_rad: s.polar_motion.yp_rad,
        }
    }
}

fn erp_error<'a>(env: Env<'a>, err: ErpError) -> Refusal<'a> {
    let message = err.to_string();
    let (kind, detail) = match err {
        ErpError::EmptyInput => (atoms::empty_input(), detail_map(env, &[])),
        ErpError::InvalidUtf8 => (atoms::invalid_utf8(), detail_map(env, &[])),
        ErpError::UnsupportedVersion { line, reason } => (
            atoms::unsupported_version(),
            detail_map(
                env,
                &[
                    (atoms::line(), line.encode(env)),
                    (atoms::reason(), reason.encode(env)),
                ],
            ),
        ),
        ErpError::InvalidHeader { line, reason } => (
            atoms::invalid_header(),
            detail_map(
                env,
                &[
                    (atoms::line(), line.encode(env)),
                    (atoms::reason(), reason.encode(env)),
                ],
            ),
        ),
        ErpError::MixedConventions { line } => (
            atoms::mixed_conventions(),
            detail_map(env, &[(atoms::line(), line.encode(env))]),
        ),
        ErpError::MalformedLine { line, reason } => (
            atoms::malformed_line(),
            detail_map(
                env,
                &[
                    (atoms::line(), line.encode(env)),
                    (atoms::reason(), reason.encode(env)),
                ],
            ),
        ),
        ErpError::MalformedField { line, error } => (
            atoms::malformed_field(),
            detail_map(
                env,
                &[
                    (atoms::line(), line.encode(env)),
                    (atoms::error(), error.to_string().encode(env)),
                ],
            ),
        ),
        ErpError::ZonalTidesRemoved { ut1, lod } => (
            atoms::zonal_tides_removed(),
            detail_map(
                env,
                &[
                    (atoms::ut1(), ut1_convention_atom(ut1).encode(env)),
                    (atoms::lod(), lod_convention_atom(lod).encode(env)),
                ],
            ),
        ),
        ErpError::OutOfCoverage {
            requested_mjd,
            first_mjd,
            last_mjd,
        } => (
            atoms::out_of_coverage(),
            detail_map(
                env,
                &[
                    (atoms::requested_mjd(), requested_mjd.encode(env)),
                    (atoms::first_mjd(), first_mjd.encode(env)),
                    (atoms::last_mjd(), last_mjd.encode(env)),
                ],
            ),
        ),
        ErpError::InvalidInput { field, reason } => (
            atoms::invalid_input(),
            detail_map(
                env,
                &[
                    (atoms::field(), field.encode(env)),
                    (atoms::reason(), reason.encode(env)),
                ],
            ),
        ),
        ErpError::ProviderError(inner) => (
            atoms::provider_error(),
            detail_map(
                env,
                &[(atoms::error(), frame_error(env, inner).encode(env))],
            ),
        ),
        _ => (atoms::other(), detail_map(env, &[])),
    };
    Refusal {
        kind,
        detail,
        message,
    }
}

fn encode_erp_file<'a>(env: Env<'a>, file: IgsErpFile) -> Term<'a> {
    let header = HeaderTerm::from(&file.header);
    let records: Vec<RecordTerm<'a>> = file.records.iter().map(|r| record_term(env, r)).collect();
    let has_removed = file.has_zonal_tides_removed();
    let handle = ResourceArc::new(IgsErpResource { file });
    (handle, header, records, has_removed).encode(env)
}

#[rustler::nif]
fn igs_erp_constants() -> (f64, usize, usize) {
    (IGS_ERP_ARCSEC_TO_RAD, UT1R_TERM_COUNT, UT1S_TERM_COUNT)
}

fn ensure_finite_erp_value(v: ErpValueTerm) -> Result<ErpValueTerm, ErpError> {
    let ok = v.mjd_utc.is_finite()
        && v.xp_rad.is_finite()
        && v.yp_rad.is_finite()
        && v.xp_arcsec.is_finite()
        && v.yp_arcsec.is_finite()
        && v.ut1_minus_utc_s.is_finite()
        && v.ut1_minus_tai_s.is_finite()
        && v.lod_s_d.is_finite()
        && v.xpr_rad_d.is_none_or(f64::is_finite)
        && v.ypr_rad_d.is_none_or(f64::is_finite);
    if ok {
        Ok(v)
    } else {
        Err(ErpError::InvalidInput {
            field: "result",
            reason: "evaluation produced non-finite value",
        })
    }
}

fn ensure_finite_zonal(c: ZonalTideCorrectionTerm) -> Result<ZonalTideCorrectionTerm, ErpError> {
    if c.dut1_s.is_finite() && c.dlod_s_d.is_finite() && c.domega_rad_s.is_finite() {
        Ok(c)
    } else {
        Err(ErpError::InvalidInput {
            field: "t_jc",
            reason: "evaluation produced non-finite value",
        })
    }
}

#[rustler::nif]
fn igs_erp_lunisolar_fundamental_arguments<'a>(env: Env<'a>, t_jc: Term<'a>) -> Term<'a> {
    let res = decode_f64(t_jc, "t_jc")
        .and_then(lunisolar_fundamental_arguments)
        .and_then(|[a, b, c, d, e]| {
            if a.is_finite() && b.is_finite() && c.is_finite() && d.is_finite() && e.is_finite() {
                Ok((a, b, c, d, e))
            } else {
                Err(ErpError::InvalidInput {
                    field: "t_jc",
                    reason: "evaluation produced non-finite value",
                })
            }
        });
    encode_result(env, res.map_err(|e| erp_error(env, e)))
}

#[rustler::nif]
fn igs_erp_zonal_tide_ut1r_correction<'a>(env: Env<'a>, t_jc: Term<'a>) -> Term<'a> {
    let res = decode_f64(t_jc, "t_jc")
        .and_then(zonal_tide_ut1r_correction)
        .and_then(|c| ensure_finite_zonal(ZonalTideCorrectionTerm::from(c)));
    encode_result(env, res.map_err(|e| erp_error(env, e)))
}

#[rustler::nif]
fn igs_erp_zonal_tide_ut1s_correction<'a>(env: Env<'a>, t_jc: Term<'a>) -> Term<'a> {
    let res = decode_f64(t_jc, "t_jc")
        .and_then(zonal_tide_ut1s_correction)
        .and_then(|c| ensure_finite_zonal(ZonalTideCorrectionTerm::from(c)));
    encode_result(env, res.map_err(|e| erp_error(env, e)))
}

#[rustler::nif(schedule = "DirtyCpu")]
fn igs_erp_parse<'a>(env: Env<'a>, bytes: Binary<'a>) -> Term<'a> {
    let res = IgsErpFile::parse_bytes(bytes.as_slice()).map(|file| encode_erp_file(env, file));
    encode_result(env, res.map_err(|e| erp_error(env, e)))
}

#[rustler::nif(schedule = "DirtyCpu")]
fn igs_erp_restore_zonal_tides<'a>(env: Env<'a>, handle: Term<'a>) -> Term<'a> {
    let res = decode_handle(handle)
        .and_then(|res| res.file.restore_zonal_tides())
        .map(|file| encode_erp_file(env, file));
    encode_result(env, res.map_err(|e| erp_error(env, e)))
}

#[rustler::nif]
fn igs_erp_evaluate<'a>(
    env: Env<'a>,
    handle: Term<'a>,
    epoch: Term<'a>,
    options: EvalOptionsInput,
) -> Term<'a> {
    let res = (|| -> Result<ErpValueTerm, ErpError> {
        let handle = decode_handle(handle)?;
        let instant = decode_instant(epoch).map_err(|_| ErpError::InvalidInput {
            field: "epoch",
            reason: "invalid instant representation",
        })?;
        let opts = options.into_core()?;
        let val = handle.file.evaluate_with_options(instant, opts)?;
        ensure_finite_erp_value(ErpValueTerm::from(val))
    })();
    encode_result(env, res.map_err(|e| erp_error(env, e)))
}

#[rustler::nif]
fn igs_erp_evaluate_at_utc_mjd<'a>(
    env: Env<'a>,
    handle: Term<'a>,
    mjd_utc: Term<'a>,
    options: EvalOptionsInput,
) -> Term<'a> {
    let res = (|| -> Result<ErpValueTerm, ErpError> {
        let handle = decode_handle(handle)?;
        let mjd = decode_f64(mjd_utc, "mjd_utc")?;
        let opts = options.into_core()?;
        let val = handle.file.evaluate_at_utc_mjd(mjd, opts)?;
        ensure_finite_erp_value(ErpValueTerm::from(val))
    })();
    encode_result(env, res.map_err(|e| erp_error(env, e)))
}

fn decode_missing(label: &str) -> Result<MissingFieldPolicy, ErpError> {
    MissingFieldPolicy::from_label(label).ok_or(ErpError::InvalidInput {
        field: "missing_celestial_pole",
        reason: "unknown policy",
    })
}

#[rustler::nif(schedule = "DirtyCpu")]
fn igs_erp_to_iers2010_eop_samples<'a>(
    env: Env<'a>,
    handle: Term<'a>,
    tide_policy: Atom,
    missing_celestial_pole: String,
) -> Term<'a> {
    let res = (|| -> Result<Vec<Iers2010EopSampleTerm>, ErpError> {
        let handle = decode_handle(handle)?;
        let policy = decode_zonal_tide_policy(tide_policy)?;
        let samples = handle.file.to_iers2010_eop_samples_with_policy(
            policy,
            decode_missing(&missing_celestial_pole)?,
        )?;
        Ok(samples
            .into_iter()
            .map(Iers2010EopSampleTerm::from)
            .collect())
    })();
    encode_result(env, res.map_err(|e| erp_error(env, e)))
}

#[rustler::nif(schedule = "DirtyCpu")]
fn igs_erp_to_iers2010_provider<'a>(
    env: Env<'a>,
    handle: Term<'a>,
    tide_policy: Atom,
    missing_celestial_pole: String,
) -> Term<'a> {
    let res = (|| -> Result<ResourceArc<IersProvider>, ErpError> {
        let handle = decode_handle(handle)?;
        let policy = decode_zonal_tide_policy(tide_policy)?;
        let provider = handle
            .file
            .to_iers2010_provider_with_policy(policy, decode_missing(&missing_celestial_pole)?)?;
        Ok(ResourceArc::new(IersProvider(Arc::new(provider))))
    })();
    encode_result(env, res.map_err(|e| erp_error(env, e)))
}

#[rustler::nif(schedule = "DirtyCpu")]
fn igs_erp_to_polar_motion_samples<'a>(env: Env<'a>, handle: Term<'a>) -> Term<'a> {
    let res = decode_handle(handle).and_then(|res| {
        let samples = res.file.to_polar_motion_samples()?;
        Ok(samples
            .into_iter()
            .map(PolarMotionSampleTerm::from)
            .collect::<Vec<_>>())
    });
    encode_result(env, res.map_err(|e| erp_error(env, e)))
}

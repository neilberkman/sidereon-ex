//! Rustler boundary for `sidereon_core::integrity`.

use rustler::{Encoder, Env, Error, NifMap, NifResult, Term};
use sidereon_core::integrity::{
    erfc_inv, error_ellipse_2x2, error_ellipse_2x2_unit, metric_cross, metric_sigma, normal_q,
    normal_q_inv, ErrorEllipse2, IntegrityError,
};

use crate::errors::{detail_map, encode_result, Refusal};

mod atoms {
    rustler::atoms! {
        non_finite,
        not_positive_semidefinite,
        invalid_probability,
        invalid_input,
        singular,
        field,
        reason,
        infinity,
        neg_infinity,
        nan,
    }
}

fn encode_float_or_atom<'a>(env: Env<'a>, value: f64) -> Term<'a> {
    if value.is_finite() {
        value.encode(env)
    } else if value.is_nan() {
        atoms::nan().encode(env)
    } else if value.is_sign_positive() {
        atoms::infinity().encode(env)
    } else {
        atoms::neg_infinity().encode(env)
    }
}

#[derive(Debug, Clone, NifMap)]
struct ErrorEllipse2Term {
    confidence: f64,
    chi_square_scale: f64,
    semi_major: f64,
    semi_minor: f64,
    orientation_rad: f64,
}

impl From<ErrorEllipse2> for ErrorEllipse2Term {
    fn from(value: ErrorEllipse2) -> Self {
        Self {
            confidence: value.confidence,
            chi_square_scale: value.chi_square_scale,
            semi_major: value.semi_major,
            semi_minor: value.semi_minor,
            orientation_rad: value.orientation_rad,
        }
    }
}

fn decode_maybe_non_finite(term: Term<'_>) -> Result<f64, &'static str> {
    if let Ok(value) = term.decode::<f64>() {
        return Ok(value);
    }
    if let Ok(value) = term.decode::<i64>() {
        return Ok(value as f64);
    }
    if term.is_atom() {
        match term.atom_to_string().as_deref() {
            Ok("infinity") => return Ok(f64::INFINITY),
            Ok("neg_infinity") => return Ok(f64::NEG_INFINITY),
            Ok("nan") => return Ok(f64::NAN),
            _ => {}
        }
    }
    Err("expected a finite number or :infinity, :neg_infinity, or :nan")
}

fn decode_maybe_non_finite_arg(term: Term<'_>) -> NifResult<f64> {
    decode_maybe_non_finite(term).map_err(|_| Error::BadArg)
}

fn decode_cov2(term: Term<'_>) -> Result<[[f64; 2]; 2], &'static str> {
    let rows = term
        .decode::<Vec<Term<'_>>>()
        .map_err(|_| "must be a 2x2 matrix")?;
    if rows.len() != 2 {
        return Err("must be a 2x2 matrix");
    }
    let row0 = rows[0]
        .decode::<Vec<Term<'_>>>()
        .map_err(|_| "must be a 2x2 matrix")?;
    let row1 = rows[1]
        .decode::<Vec<Term<'_>>>()
        .map_err(|_| "must be a 2x2 matrix")?;
    if row0.len() != 2 || row1.len() != 2 {
        return Err("must be a 2x2 matrix");
    }
    Ok([
        [
            decode_maybe_non_finite(row0[0])?,
            decode_maybe_non_finite(row0[1])?,
        ],
        [
            decode_maybe_non_finite(row1[0])?,
            decode_maybe_non_finite(row1[1])?,
        ],
    ])
}

fn integrity_error<'a>(env: Env<'a>, err: IntegrityError) -> Refusal<'a> {
    let (kind, detail, message) = match err {
        IntegrityError::NonFinite => (
            atoms::non_finite(),
            detail_map(env, &[]),
            "non-finite integrity input".to_string(),
        ),
        IntegrityError::NotPositiveSemidefinite => (
            atoms::not_positive_semidefinite(),
            detail_map(env, &[]),
            "covariance matrix is not positive semidefinite".to_string(),
        ),
        IntegrityError::InvalidProbability { reason } => (
            atoms::invalid_probability(),
            detail_map(env, &[(atoms::reason(), reason.encode(env))]),
            format!("invalid probability: {reason}"),
        ),
        IntegrityError::InvalidInput { field, reason } => (
            atoms::invalid_input(),
            detail_map(
                env,
                &[
                    (atoms::field(), field.encode(env)),
                    (atoms::reason(), reason.encode(env)),
                ],
            ),
            format!("invalid integrity input {field}: {reason}"),
        ),
        IntegrityError::Singular => (
            atoms::singular(),
            detail_map(env, &[]),
            "weighted design matrix is singular".to_string(),
        ),
    };
    Refusal {
        kind,
        detail,
        message,
    }
}

#[rustler::nif]
fn integrity_error_ellipse_2x2<'a>(
    env: Env<'a>,
    covariance: Term<'a>,
    confidence: Term<'a>,
) -> Term<'a> {
    let cov = match decode_cov2(covariance) {
        Ok(cov) => cov,
        Err(reason) => {
            return encode_result(
                env,
                Err::<ErrorEllipse2Term, _>(integrity_error(
                    env,
                    IntegrityError::InvalidInput {
                        field: "covariance",
                        reason,
                    },
                )),
            );
        }
    };
    let conf = match decode_maybe_non_finite(confidence) {
        Ok(conf) => conf,
        Err(reason) => {
            return encode_result(
                env,
                Err::<ErrorEllipse2Term, _>(integrity_error(
                    env,
                    IntegrityError::InvalidInput {
                        field: "confidence",
                        reason,
                    },
                )),
            );
        }
    };
    encode_result(
        env,
        error_ellipse_2x2(cov, conf)
            .map(ErrorEllipse2Term::from)
            .map_err(|err| integrity_error(env, err)),
    )
}

#[rustler::nif]
fn integrity_error_ellipse_2x2_unit<'a>(env: Env<'a>, covariance: Term<'a>) -> Term<'a> {
    let cov = match decode_cov2(covariance) {
        Ok(cov) => cov,
        Err(reason) => {
            return encode_result(
                env,
                Err::<ErrorEllipse2Term, _>(integrity_error(
                    env,
                    IntegrityError::InvalidInput {
                        field: "covariance",
                        reason,
                    },
                )),
            );
        }
    };
    encode_result(
        env,
        error_ellipse_2x2_unit(cov)
            .map(ErrorEllipse2Term::from)
            .map_err(|err| integrity_error(env, err)),
    )
}

#[rustler::nif]
fn integrity_metric_sigma<'a>(
    env: Env<'a>,
    gain_row: Vec<Term<'a>>,
    sigmas_m: Vec<Term<'a>>,
) -> NifResult<Term<'a>> {
    let gain_row = gain_row
        .into_iter()
        .map(decode_maybe_non_finite_arg)
        .collect::<NifResult<Vec<_>>>()?;
    let sigmas_m = sigmas_m
        .into_iter()
        .map(decode_maybe_non_finite_arg)
        .collect::<NifResult<Vec<_>>>()?;
    Ok(encode_float_or_atom(
        env,
        metric_sigma(&gain_row, &sigmas_m),
    ))
}

#[rustler::nif]
fn integrity_metric_cross<'a>(
    env: Env<'a>,
    gain_row_a: Vec<Term<'a>>,
    gain_row_b: Vec<Term<'a>>,
    sigmas_m: Vec<Term<'a>>,
) -> NifResult<Term<'a>> {
    let gain_row_a = gain_row_a
        .into_iter()
        .map(decode_maybe_non_finite_arg)
        .collect::<NifResult<Vec<_>>>()?;
    let gain_row_b = gain_row_b
        .into_iter()
        .map(decode_maybe_non_finite_arg)
        .collect::<NifResult<Vec<_>>>()?;
    let sigmas_m = sigmas_m
        .into_iter()
        .map(decode_maybe_non_finite_arg)
        .collect::<NifResult<Vec<_>>>()?;
    Ok(encode_float_or_atom(
        env,
        metric_cross(&gain_row_a, &gain_row_b, &sigmas_m),
    ))
}

#[rustler::nif]
fn integrity_erfc_inv(y: Term<'_>) -> NifResult<Option<f64>> {
    let value = decode_maybe_non_finite_arg(y)?;
    Ok(erfc_inv(value))
}

#[rustler::nif]
fn integrity_normal_q<'a>(env: Env<'a>, x: Term<'a>) -> NifResult<Term<'a>> {
    let value = decode_maybe_non_finite_arg(x)?;
    Ok(encode_float_or_atom(env, normal_q(value)))
}

#[rustler::nif]
fn integrity_normal_q_inv(p: Term<'_>) -> NifResult<Option<f64>> {
    let value = decode_maybe_non_finite_arg(p)?;
    Ok(normal_q_inv(value))
}

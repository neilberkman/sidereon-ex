//! Rustler boundary for core geometry observability classification and
//! tuple encoding.

use rustler::types::tuple::make_tuple;
use rustler::{Encoder, Env, Error, NifResult, Term};
use sidereon_core::geometry_quality::{
    classify, GeometryQuality, GeometryQualityThresholds, ObservabilityTier,
};

mod atoms {
    rustler::atoms! {
        rank_deficient,
        zero_redundancy,
        weak,
        nominal,
        infinity,
        neg_infinity,
        nan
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

pub(crate) fn geometry_quality_to_term<'a>(env: Env<'a>, value: GeometryQuality) -> Term<'a> {
    make_tuple(
        env,
        &[
            tier_to_atom(value.tier).encode(env),
            (value.redundancy as i64).encode(env),
            (value.rank as u64).encode(env),
            encode_float_or_atom(env, value.condition_number),
            encode_float_or_atom(env, value.gdop),
            value.raim_checkable.encode(env),
            value.covariance_validated.encode(env),
        ],
    )
}

fn tier_to_atom(tier: ObservabilityTier) -> rustler::Atom {
    match tier {
        ObservabilityTier::RankDeficient => atoms::rank_deficient(),
        ObservabilityTier::ZeroRedundancy => atoms::zero_redundancy(),
        ObservabilityTier::Weak => atoms::weak(),
        ObservabilityTier::Nominal => atoms::nominal(),
    }
}

fn decode_maybe_non_finite(term: Term<'_>) -> NifResult<f64> {
    if let Ok(value) = term.decode::<f64>() {
        return Ok(value);
    }
    if term.is_atom() {
        match term.atom_to_string().as_deref() {
            Ok("infinity") => return Ok(f64::INFINITY),
            Ok("neg_infinity") => return Ok(f64::NEG_INFINITY),
            Ok("nan") => return Ok(f64::NAN),
            _ => {}
        }
    }
    Err(Error::BadArg)
}

#[rustler::nif]
fn geometry_quality_default_thresholds() -> (f64, f64) {
    let defaults = GeometryQualityThresholds::default();
    (defaults.cond_cutoff, defaults.gdop_cutoff)
}

#[rustler::nif]
#[allow(clippy::too_many_arguments)]
fn geometry_quality_classify<'a>(
    env: Env<'a>,
    rank: u64,
    n_params: u64,
    redundancy: i64,
    condition_number: Term<'a>,
    gdop: Term<'a>,
    has_valid_prior: bool,
    cond_cutoff: Term<'a>,
    gdop_cutoff: Term<'a>,
) -> NifResult<Term<'a>> {
    let rank = usize::try_from(rank).map_err(|_| Error::BadArg)?;
    let n_params = usize::try_from(n_params).map_err(|_| Error::BadArg)?;
    let redundancy = i32::try_from(redundancy).map_err(|_| Error::BadArg)?;
    let thresholds = GeometryQualityThresholds {
        cond_cutoff: decode_maybe_non_finite(cond_cutoff)?,
        gdop_cutoff: decode_maybe_non_finite(gdop_cutoff)?,
    };
    let quality = classify(
        rank,
        n_params,
        redundancy,
        decode_maybe_non_finite(condition_number)?,
        decode_maybe_non_finite(gdop)?,
        has_valid_prior,
        thresholds,
    );
    Ok(geometry_quality_to_term(env, quality))
}

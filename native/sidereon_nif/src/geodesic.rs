//! Rustler boundary for WGS84 Karney geodesic direct and inverse solves.
//!
//! This module is glue only: it decodes scalar degree/metre inputs, forwards to
//! `sidereon_core::geodesic`, and preserves the core invalid-input detail as a
//! small map for the Elixir error struct.

use rustler::{Encoder, Env, Term};
use sidereon_core::GeodesicError;
use sidereon_core::{
    geodesic_direct as core_geodesic_direct, geodesic_inverse as core_geodesic_inverse,
};

mod atoms {
    rustler::atoms! {
        ok,
        error
    }
}

#[derive(Debug, Clone, rustler::NifMap)]
struct GeodesicErrorTerm {
    field: String,
    reason: String,
}

fn error_term(error: GeodesicError) -> GeodesicErrorTerm {
    match error {
        GeodesicError::InvalidInput { field, reason } => GeodesicErrorTerm {
            field: field.to_string(),
            reason: reason.to_string(),
        },
    }
}

fn encode_result<'a, T: Encoder>(env: Env<'a>, result: Result<T, GeodesicError>) -> Term<'a> {
    match result {
        Ok(values) => (atoms::ok(), values).encode(env),
        Err(error) => (atoms::error(), error_term(error)).encode(env),
    }
}

/// Solve the WGS84 inverse geodesic problem.
#[rustler::nif]
fn geodesic_inverse<'a>(
    env: Env<'a>,
    lat1_deg: f64,
    lon1_deg: f64,
    lat2_deg: f64,
    lon2_deg: f64,
) -> Term<'a> {
    encode_result(
        env,
        core_geodesic_inverse(lat1_deg, lon1_deg, lat2_deg, lon2_deg),
    )
}

/// Solve the WGS84 direct geodesic problem.
#[rustler::nif]
fn geodesic_direct<'a>(
    env: Env<'a>,
    lat1_deg: f64,
    lon1_deg: f64,
    azi1_deg: f64,
    s12_m: f64,
) -> Term<'a> {
    encode_result(
        env,
        core_geodesic_direct(lat1_deg, lon1_deg, azi1_deg, s12_m),
    )
}

#[derive(rustler::NifMap)]
#[rustler(encode)]
struct InverseResult {
    azi1_deg: f64,
    azi2_deg: f64,
    s12_m: f64,
    a12_deg: f64,
    m12_m: f64,
    scale12: f64,
    scale21: f64,
}

#[rustler::nif]
fn geodesic_inverse_detailed(
    env: Env<'_>,
    lat1_deg: f64,
    lon1_deg: f64,
    lat2_deg: f64,
    lon2_deg: f64,
) -> Term<'_> {
    let result = sidereon_core::geodesic_inverse_detailed(lat1_deg, lon1_deg, lat2_deg, lon2_deg)
        .map(|value| InverseResult {
            azi1_deg: value.azi1_deg,
            azi2_deg: value.azi2_deg,
            s12_m: value.s12_m,
            a12_deg: value.a12_deg,
            m12_m: value.m12_m,
            scale12: value.scale12,
            scale21: value.scale21,
        });
    encode_result(env, result)
}

#[derive(rustler::NifMap)]
#[rustler(encode)]
struct DirectResult {
    lat2_deg: f64,
    lon2_deg: f64,
    azi2_deg: f64,
    s12_m: f64,
    a12_deg: f64,
    m12_m: f64,
    scale12: f64,
    scale21: f64,
}

#[rustler::nif]
fn geodesic_direct_detailed(
    env: Env<'_>,
    lat1_deg: f64,
    lon1_deg: f64,
    azi1_deg: f64,
    s12_m: f64,
) -> Term<'_> {
    let result =
        sidereon_core::geodesic_direct_detailed(lat1_deg, lon1_deg, azi1_deg, s12_m).map(|value| {
            DirectResult {
                lat2_deg: value.lat2_deg,
                lon2_deg: value.lon2_deg,
                azi2_deg: value.azi2_deg,
                s12_m: value.s12_m,
                a12_deg: value.a12_deg,
                m12_m: value.m12_m,
                scale12: value.scale12,
                scale21: value.scale21,
            }
        });
    encode_result(env, result)
}

//! Rustler boundary for code-differential GNSS correction helpers.
//!
//! The DGNSS modeling lives in `sidereon-core`; this module only decodes terms,
//! calls the crate driver, and encodes public-compatible results for Sidereon.
//! The combined corrections -> apply -> SPP -> baseline workflow is the single
//! `sidereon_core::dgnss::solve_position` driver, not reassembled here.

use std::collections::BTreeMap;

use rustler::types::atom;
use rustler::types::tuple::make_tuple;
use rustler::{Encoder, Env, Error, NifResult, ResourceArc, Term};
use sidereon_core::dgnss::{
    apply_corrections, pseudorange_corrections, solve_position_with_policy, CodeObservation,
    DgnssError, DgnssPolicyError, PositionSolution,
};
use sidereon_core::positioning::SurfaceMet;

use crate::sp3::Sp3Resource;
use crate::spp::{
    atom_from, build_solve_inputs, decode_policy, decode_pseudorange_code, decode_qzss_clock,
    decode_robust, encode_solution_body, solve_policy_error_term, spp_error_term,
};

type Vec3 = (f64, f64, f64);

// Inert atmosphere model for the DGNSS solve: the differential already removed
// the common ionosphere/troposphere delays, so `solve_position` forces the
// corrected-observation solve to `Corrections::NONE`. These coefficients and the
// surface meteorology are therefore never read; standard finite values keep the
// crate's input validation satisfied without affecting the result.
const KLOBUCHAR_NONE: (f64, f64, f64, f64) = (0.0, 0.0, 0.0, 0.0);
#[rustler::nif(schedule = "DirtyCpu")]
pub fn dgnss_corrections(
    handle: ResourceArc<Sp3Resource>,
    base_position_m: Vec3,
    base_observations: Vec<(String, f64)>,
    t_rx_j2000_s: f64,
) -> NifResult<Vec<(String, f64)>> {
    let observations = code_observations(base_observations);
    let corrections = pseudorange_corrections(
        &handle.sp3,
        vec3_to_array(base_position_m),
        &observations,
        t_rx_j2000_s,
    )
    .map_err(|error| match error {
        DgnssError::Ut1OutsideCoverage(reason) => crate::errors::ut1_outside_coverage(reason),
        other => crate::errors::invalid_input(other),
    })?;
    Ok(corrections.into_iter().collect())
}

#[rustler::nif]
#[allow(clippy::type_complexity)]
pub fn dgnss_apply(
    rover_observations: Vec<(String, f64)>,
    corrections: Vec<(String, f64)>,
) -> NifResult<(Vec<(String, f64)>, Vec<String>)> {
    let rover = code_observations(rover_observations);
    let corrections: BTreeMap<String, f64> = corrections.into_iter().collect();
    let applied = apply_corrections(&rover, &corrections).map_err(crate::errors::invalid_input)?;
    Ok((
        applied
            .corrected
            .into_iter()
            .map(|obs| (obs.satellite_id, obs.pseudorange_m))
            .collect(),
        applied.dropped,
    ))
}

/// Run the full code-differential rover solve through the single core driver:
/// compute the base pseudorange corrections, apply them to the rover
/// observations, solve the corrected-observation SPP, and derive the baseline.
/// No part of that workflow is reassembled on the Elixir side.
///
/// The receive-epoch scalars and the initial guess are forwarded verbatim into
/// the crate; the atmosphere model is inert because the differential already
/// removed the common delays (see [`KLOBUCHAR_NONE`]). The success term mirrors
/// the SPP solution body so `Sidereon.GNSS.Positioning.Decode` decodes it
/// unchanged, paired with the baseline vector, baseline length, and dropped
/// rover satellites.
#[rustler::nif(schedule = "DirtyCpu")]
#[allow(clippy::too_many_arguments)]
pub fn dgnss_position<'a>(
    env: Env<'a>,
    handle: ResourceArc<Sp3Resource>,
    base_position_m: Vec3,
    base_observations: Vec<(String, f64)>,
    rover_observations: Vec<(String, f64)>,
    t_rx_j2000_s: f64,
    t_rx_second_of_day_s: f64,
    day_of_year: f64,
    initial_guess: (f64, f64, f64, f64),
    with_geodetic: bool,
    robust: Term<'a>,
    pseudorange_code: Term<'a>,
    qzss_clock: Term<'a>,
    max_pdop: Term<'a>,
    coarse_search_seeds: Term<'a>,
) -> NifResult<Term<'a>> {
    let policy = decode_policy(max_pdop, coarse_search_seeds)?;
    let robust = decode_robust(robust)?;
    let pseudorange_code = decode_pseudorange_code(pseudorange_code)?;
    let qzss_clock = decode_qzss_clock(qzss_clock)?;
    // `solve_position` overrides the observations (with the corrected rover set)
    // and the corrections (forced to NONE), so the empty observation list and the
    // disabled atmosphere here are placeholders the driver replaces.
    let met = SurfaceMet::default();
    let mut inputs = build_solve_inputs(
        Vec::new(),
        t_rx_j2000_s,
        t_rx_second_of_day_s,
        day_of_year,
        initial_guess,
        false,
        false,
        KLOBUCHAR_NONE,
        KLOBUCHAR_NONE,
        met.pressure_hpa,
        met.temperature_k,
        met.relative_humidity,
        robust,
    )?;
    inputs.pseudorange_code = pseudorange_code;
    inputs.qzss_clock = qzss_clock;

    let base = code_observations(base_observations);
    let rover = code_observations(rover_observations);

    let result = solve_position_with_policy(
        &handle.sp3,
        vec3_to_array(base_position_m),
        &base,
        &rover,
        inputs,
        with_geodetic,
        policy,
    );
    let error = match result {
        Ok(solution) => return Ok(encode_position_solution(env, &solution)),
        Err(DgnssPolicyError::Rover(error)) => return Ok(solve_policy_error_term(env, &error)),
        Err(DgnssPolicyError::Dgnss(error)) => error,
        Err(error) => return Err(Error::Term(Box::new(error.to_string()))),
    };
    match error {
        DgnssError::Spp(error) => Ok(spp_error_term(env, &error)),
        DgnssError::InvalidInput {
            field: "broadcast group delay for the selected code",
            reason: "missing",
        } => Ok((
            atom::error(),
            atom_from(env, "missing_broadcast_group_delay"),
        )
            .encode(env)),
        DgnssError::InvalidInput { .. } => {
            Ok((atom::error(), atom_from(env, "invalid_input")).encode(env))
        }
        // The flat `{:error, tag, detail}` shape of the SPP errors, which
        // `Sidereon.GNSS.Positioning.Decode` reads.
        DgnssError::Ut1OutsideCoverage(reason) => Ok((
            atom::error(),
            atom_from(env, "ut1_outside_coverage"),
            crate::errors::degrade_reason_atom(reason),
        )
            .encode(env)),
    }
}

/// Encode a [`PositionSolution`] as `{:ok, {solution_body, baseline_vector,
/// baseline_m, dropped_sats}}`. The solution body reuses the SPP encoder so the
/// Elixir decoder is shared.
fn encode_position_solution<'a>(env: Env<'a>, solution: &PositionSolution) -> Term<'a> {
    let body = encode_solution_body(env, &solution.solution);
    let baseline_vector = (
        solution.baseline_vector_m[0],
        solution.baseline_vector_m[1],
        solution.baseline_vector_m[2],
    )
        .encode(env);
    let baseline_m = solution.baseline_m.encode(env);
    let dropped = solution.dropped_sats.encode(env);
    let payload = make_tuple(env, &[body, baseline_vector, baseline_m, dropped]);
    (atom::ok(), payload).encode(env)
}

fn code_observations(observations: Vec<(String, f64)>) -> Vec<CodeObservation> {
    observations
        .into_iter()
        .map(|(satellite_id, pseudorange_m)| CodeObservation::new(satellite_id, pseudorange_m))
        .collect()
}

fn vec3_to_array(vec: Vec3) -> [f64; 3] {
    [vec.0, vec.1, vec.2]
}

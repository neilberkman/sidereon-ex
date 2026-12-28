//! Rustler boundary for code-differential GNSS correction helpers.
//!
//! The DGNSS modeling lives in `sidereon-core`; this module only decodes terms,
//! calls the crate driver, and encodes public-compatible results for Sidereon.
//! The combined corrections -> apply -> SPP -> baseline workflow is the single
//! `sidereon_core::dgnss::solve_position` driver, not reassembled here.

use std::collections::BTreeMap;

use rustler::types::atom;
use rustler::types::tuple::make_tuple;
use rustler::{Encoder, Env, Error, NifResult, Term};
use sidereon_core::dgnss::{
    apply_corrections, pseudorange_corrections, solve_position_with_policy, CodeObservation,
    DgnssError, DgnssPolicyError, PositionSolution,
};

use crate::callback::nif_with_functions;
use crate::ephemeris_source::with_source;
use crate::solve_inputs::{with_nequick_arithmetic, SolveInputsTerm};
use crate::spp::{
    atom_from, decode_policy, encode_solution_body, solve_policy_error_term, spp_error_term,
};

type Vec3 = (f64, f64, f64);

pub fn dgnss_corrections(
    _env: Env<'_>,
    source: Term<'_>,
    base_position_m: Vec3,
    base_observations: Vec<(String, f64)>,
    t_rx_j2000_s: f64,
) -> NifResult<Vec<(String, f64)>> {
    let observations = code_observations(base_observations);
    with_source(source, |source| {
        let corrections = pseudorange_corrections(
            source.observable()?,
            vec3_to_array(base_position_m),
            &observations,
            t_rx_j2000_s,
        )
        .map_err(|error| match error {
            DgnssError::Ut1OutsideCoverage(reason) => crate::errors::ut1_outside_coverage(reason),
            other => crate::errors::invalid_input(other),
        })?;
        Ok(corrections.into_iter().collect())
    })
}

nif_with_functions!(dgnss_corrections(
    source,
    base_position_m,
    base_observations,
    t_rx_j2000_s
));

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
/// The rover is solved without ionosphere and troposphere: the differential removed the
/// common delays. The success term mirrors the SPP solution body so
/// `Sidereon.GNSS.Positioning.Decode` decodes it unchanged, paired with the baseline
/// vector, baseline length, and dropped rover satellites.
#[allow(clippy::too_many_arguments)]
pub fn dgnss_position<'a>(
    env: Env<'a>,
    source: Term<'a>,
    base_position_m: Vec3,
    base_observations: Vec<(String, f64)>,
    rover_observations: Vec<(String, f64)>,
    inputs: SolveInputsTerm<'a>,
    with_geodetic: bool,
    limits: Term<'a>,
    coarse_search_seeds: Option<usize>,
) -> NifResult<Term<'a>> {
    let policy = decode_policy(limits, coarse_search_seeds)?;
    let base = code_observations(base_observations);
    let rover = code_observations(rover_observations);
    let result = with_source(source, |source| {
        let observable = source.observable()?;
        // The driver replaces the observations by the corrected ones of the rover.
        let prepared = match inputs.over(&source)? {
            Ok(prepared) => prepared,
            Err(refusal) => return Ok(Err(refusal)),
        };
        Ok(Ok(solve_position_with_policy(
            &with_nequick_arithmetic(observable, prepared.arithmetic),
            vec3_to_array(base_position_m),
            &base,
            &rover,
            prepared.inputs,
            with_geodetic,
            policy,
        )))
    })?;
    let result = match result {
        Ok(result) => result,
        Err(refusal) => return Ok(refusal.result(env)),
    };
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

nif_with_functions!(dgnss_position(
    source,
    base_position_m,
    base_observations,
    rover_observations,
    inputs,
    with_geodetic,
    limits,
    coarse_search_seeds
));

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

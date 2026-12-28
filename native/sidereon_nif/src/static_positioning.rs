//! Rustler boundary for multi-epoch static GNSS positioning.
//!
//! This module reuses the SPP boundary marshalling for each epoch, then calls
//! `sidereon_core::positioning::solve_static`. The stacked least-squares model,
//! covariance, residuals, and influence diagnostics live in the core crate.

use rustler::types::atom;
use rustler::types::tuple::make_tuple;
use rustler::{Encoder, Env, NifResult, Term};
use sidereon_core::atmosphere::ionosphere::NequickGArithmetic;
use sidereon_core::positioning::{
    solve_static, StaticEpoch, StaticInfluenceStatus, StaticSolution, StaticSolveError,
    StaticSolveOptions,
};

use crate::callback::nif_with_functions;
use crate::ephemeris_source::with_source;
use crate::geometry_quality::geometry_quality_to_term;
use crate::solve_inputs::{
    refuse_unused, robust_config, with_nequick_arithmetic, QzssClockTerm, RobustTerm,
    SolveInputsTerm, TroposphereModelTerm,
};
use crate::spp::{
    atom_from, least_squares_error_term_from_core, matrix3_to_rows, spp_error_reason_term,
    spp_input_error_kind_name, status_atom_name,
};

type Vec3 = (f64, f64, f64);

#[derive(rustler::NifMap)]
#[rustler(decode)]
struct StaticEpochTerm<'a> {
    /// The inputs of the epoch. Its initial guess has the shared position.
    inputs: SolveInputsTerm<'a>,
    weights: Option<Vec<f64>>,
}

/// What holds for all epochs of a static solve.
#[derive(rustler::NifMap)]
#[rustler(decode)]
struct StaticOptionsTerm<'a> {
    initial_position_m: Vec3,
    with_geodetic: bool,
    robust: Option<RobustTerm>,
    qzss_clock: QzssClockTerm,
    troposphere_model: TroposphereModelTerm,
    limits: Term<'a>,
    coarse_search_seeds: Option<usize>,
    subproblem: crate::trls::SubproblemTerm,
}

impl StaticOptionsTerm<'_> {
    fn decode(self) -> NifResult<StaticSolveOptions> {
        let (x, y, z) = self.initial_position_m;
        let mut options = StaticSolveOptions::default()
            .with_initial_position_m([x, y, z])
            .with_geodetic(self.with_geodetic)
            .with_robust(self.robust.map(robust_config))
            .with_validation(crate::spp::decode_solution_limits(self.limits)?)
            .with_coarse_search_seeds(self.coarse_search_seeds)
            .with_subproblem(self.subproblem.into());
        options.qzss_clock = self.qzss_clock.into();
        options.troposphere_model = self.troposphere_model.into();
        Ok(options)
    }
}

/// Solve one receiver position from several epochs over any ephemeris source.
fn static_positioning_solve<'a>(
    env: Env<'a>,
    source: Term<'a>,
    epochs: Vec<StaticEpochTerm<'a>>,
    options: StaticOptionsTerm<'a>,
) -> NifResult<Term<'a>> {
    let options = options.decode()?;
    with_source(source, |source| {
        let mut arithmetic = NequickGArithmetic::default();
        let mut uses = Vec::with_capacity(epochs.len());
        let mut decoded = Vec::with_capacity(epochs.len());
        for epoch in epochs {
            let prepared = match epoch.inputs.of_several(&source)? {
                Ok(prepared) => prepared,
                Err(refusal) => return Ok(refusal.result(env)),
            };
            // The arithmetic holds for the solve, so every epoch states the same.
            arithmetic = prepared.arithmetic;
            uses.push(prepared.uses);
            let mut epoch_inputs = StaticEpoch::from_solve_inputs(prepared.inputs);
            epoch_inputs.weights = epoch.weights;
            decoded.push(epoch_inputs);
        }
        if let Err(refusal) = refuse_unused(&uses) {
            return Ok(refusal.result(env));
        }
        let ephemeris = with_nequick_arithmetic(source.states, arithmetic);
        Ok(match solve_static(&ephemeris, &decoded, options) {
            Ok(solution) => {
                let extrapolated = solution.extrapolated_sats(&ephemeris, &decoded);
                (atom::ok(), encode_solution(env, &solution, &extrapolated)).encode(env)
            }
            Err(error) => (atom::error(), static_error_term(env, &error)).encode(env),
        })
    })
}

nif_with_functions!(static_positioning_solve(source, epochs, options));

fn encode_solution<'a>(
    env: Env<'a>,
    solution: &StaticSolution,
    extrapolated_sats: &[Vec<sidereon_core::GnssSatelliteId>],
) -> Term<'a> {
    let position_array = solution.position.as_array();
    let position = (position_array[0], position_array[1], position_array[2]);
    let geodetic = match solution.geodetic {
        Some(geodetic) => (geodetic.lat_rad, geodetic.lon_rad, geodetic.height_m).encode(env),
        None => atom::nil().encode(env),
    };
    let per_epoch_clock: Vec<(i64, String, f64)> = solution
        .per_epoch_clock
        .iter()
        .map(|clock| {
            (
                clock.epoch_index as i64,
                clock.system.letter().to_string(),
                clock.clock_s,
            )
        })
        .collect();
    let covariance = (
        solution.covariance.state_m2.clone(),
        matrix3_to_rows(solution.covariance.position_ecef_m2),
        matrix3_to_rows(solution.covariance.position_enu_m2),
    );
    let per_epoch_influence: Vec<Term<'a>> = solution
        .per_epoch_influence
        .iter()
        .map(|row| {
            (
                row.epoch_index as i64,
                row.omitted_measurements as i64,
                influence_status_atom(env, row.status),
                optional_vec3(env, row.position_delta_m),
                optional_f64(env, row.position_delta_norm_m),
                optional_f64(env, row.residual_rms_m),
                row.min_robust_weight_ratio,
            )
                .encode(env)
        })
        .collect();
    let per_satellite_influence: Vec<Term<'a>> = solution
        .per_satellite_influence
        .iter()
        .map(|row| {
            make_tuple(
                env,
                &[
                    (row.epoch_index as i64).encode(env),
                    row.satellite_id.to_string().encode(env),
                    influence_status_atom(env, row.status),
                    optional_vec3(env, row.position_delta_m),
                    optional_f64(env, row.position_delta_norm_m),
                    optional_f64(env, row.residual_rms_m),
                    row.residual_m.encode(env),
                    row.base_weight.encode(env),
                    row.effective_weight.encode(env),
                    row.robust_weight_ratio.encode(env),
                ],
            )
        })
        .collect();
    let per_satellite_batch_influence: Vec<Term<'a>> = solution
        .per_satellite_batch_influence
        .iter()
        .map(|row| {
            (
                row.satellite_id.to_string(),
                row.omitted_measurements as i64,
                influence_status_atom(env, row.status),
                optional_vec3(env, row.position_delta_m),
                optional_f64(env, row.position_delta_norm_m),
                optional_f64(env, row.residual_rms_m),
                row.min_robust_weight_ratio,
            )
                .encode(env)
        })
        .collect();
    let residuals: Vec<(i64, String, f64, f64, f64, f64)> = solution
        .residuals_m
        .iter()
        .map(|row| {
            (
                row.epoch_index as i64,
                row.satellite_id.to_string(),
                row.residual_m,
                row.base_weight,
                row.effective_weight,
                row.robust_weight_ratio,
            )
        })
        .collect();
    let used_sats: Vec<Vec<String>> = solution
        .used_sats
        .iter()
        .map(|epoch| epoch.iter().map(ToString::to_string).collect())
        .collect();
    let rejected_sats: Vec<Vec<Term<'a>>> = solution
        .rejected_sats
        .iter()
        .map(|epoch| {
            epoch
                .iter()
                .map(|row| {
                    (
                        row.satellite_id.to_string(),
                        rejection_reason_atom(env, row.reason),
                    )
                        .encode(env)
                })
                .collect()
        })
        .collect();
    let status = atom_from(env, status_atom_name(solution.metadata.status));
    let final_robust_scale = optional_f64(env, solution.metadata.final_robust_scale_m);
    let metadata = make_tuple(
        env,
        &[
            (solution.metadata.iterations as i64).encode(env),
            solution.metadata.converged.encode(env),
            status,
            (solution.metadata.outer_iterations as i64).encode(env),
            final_robust_scale,
            (solution.metadata.used_measurements as i64).encode(env),
            (solution.metadata.n_parameters as i64).encode(env),
            (solution.metadata.redundancy as i64).encode(env),
            match solution.metadata.ut1_degraded {
                Some(reason) => crate::errors::degrade_reason_atom(reason).encode(env),
                None => atom::nil().encode(env),
            },
        ],
    );

    make_tuple(
        env,
        &[
            position.encode(env),
            geodetic,
            per_epoch_clock.encode(env),
            covariance.encode(env),
            per_epoch_influence.encode(env),
            per_satellite_influence.encode(env),
            per_satellite_batch_influence.encode(env),
            geometry_quality_to_term(env, solution.geometry_quality),
            residuals.encode(env),
            used_sats.encode(env),
            rejected_sats.encode(env),
            metadata,
            solution.residual_rms_m().encode(env),
            extrapolated_sats
                .iter()
                .map(|sats| crate::errors::sat_names(sats))
                .collect::<Vec<_>>()
                .encode(env),
        ],
    )
}

fn optional_vec3<'a>(env: Env<'a>, value: Option<[f64; 3]>) -> Term<'a> {
    match value {
        Some(value) => (value[0], value[1], value[2]).encode(env),
        None => atom::nil().encode(env),
    }
}

fn optional_f64<'a>(env: Env<'a>, value: Option<f64>) -> Term<'a> {
    match value {
        Some(value) => value.encode(env),
        None => atom::nil().encode(env),
    }
}

fn influence_status_atom<'a>(env: Env<'a>, status: StaticInfluenceStatus) -> Term<'a> {
    let name = match status {
        StaticInfluenceStatus::Solved => "solved",
        StaticInfluenceStatus::TooFewMeasurements => "too_few_measurements",
        StaticInfluenceStatus::SingularGeometry => "singular_geometry",
        StaticInfluenceStatus::InvalidInput => "invalid_input",
        StaticInfluenceStatus::EphemerisUnavailable => "ephemeris_unavailable",
        StaticInfluenceStatus::SolveFailed => "solve_failed",
    };
    atom_from(env, name)
}

fn rejection_reason_atom<'a>(
    env: Env<'a>,
    reason: sidereon_core::positioning::RejectionReason,
) -> Term<'a> {
    match reason {
        sidereon_core::positioning::RejectionReason::NonFinitePseudorange => {
            atom_from(env, "non_finite_pseudorange")
        }
        sidereon_core::positioning::RejectionReason::NonPositivePseudorange => {
            atom_from(env, "non_positive_pseudorange")
        }
        sidereon_core::positioning::RejectionReason::NoEphemeris => atom_from(env, "no_ephemeris"),
        sidereon_core::positioning::RejectionReason::SsrCorrectionExceedsLimit(size) => (
            atom_from(env, "ssr_correction_exceeds_limit"),
            SsrCorrectionSizeFields {
                orbit_m: size.orbit_m,
                clock_m: size.clock_m,
            },
        )
            .encode(env),
        sidereon_core::positioning::RejectionReason::LowElevation => {
            atom_from(env, "low_elevation")
        }
        sidereon_core::positioning::RejectionReason::SbasWithdrawn => {
            atom_from(env, "sbas_withdrawn")
        }
        sidereon_core::positioning::RejectionReason::SbasIonoUncovered => {
            atom_from(env, "sbas_iono_uncovered")
        }
        sidereon_core::positioning::RejectionReason::IonosphereCarrierUnresolved => {
            atom_from(env, "ionosphere_carrier_unresolved")
        }
    }
}

#[derive(Debug, Clone, rustler::NifMap)]
struct SsrCorrectionSizeFields {
    orbit_m: f64,
    clock_m: f64,
}

fn static_error_term<'a>(env: Env<'a>, error: &StaticSolveError) -> Term<'a> {
    match error {
        StaticSolveError::EmptyEpochs => atom_from(env, "empty_epochs"),
        StaticSolveError::InvalidInput { field, kind } => (
            atom_from(env, "invalid_input"),
            *field,
            spp_input_error_kind_name(*kind),
        )
            .encode(env),
        StaticSolveError::EpochInput {
            epoch_index,
            source,
        } => (
            atom_from(env, "epoch_input"),
            *epoch_index,
            spp_error_reason_term(env, source),
        )
            .encode(env),
        StaticSolveError::DuplicateObservation {
            epoch_index,
            satellite,
        } => (
            atom_from(env, "duplicate_observation"),
            *epoch_index,
            satellite.to_string(),
        )
            .encode(env),
        StaticSolveError::TooFewMeasurements { used, required } => {
            (atom_from(env, "too_few_measurements"), *used, *required).encode(env)
        }
        StaticSolveError::EphemerisLost {
            epoch_index,
            satellite,
        } => (
            atom_from(env, "ephemeris_lost"),
            *epoch_index,
            satellite.to_string(),
        )
            .encode(env),
        StaticSolveError::Singular(cause) => (
            atom_from(env, "singular_geometry"),
            least_squares_error_term_from_core(env, cause),
        )
            .encode(env),
        StaticSolveError::SelectionUnsettled { passes } => {
            (atom_from(env, "selection_unsettled"), *passes).encode(env)
        }
        StaticSolveError::Ut1OutsideCoverage(reason) => {
            crate::errors::ut1_outside_coverage_term(env, *reason)
        }
    }
}

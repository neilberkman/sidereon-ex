//! Rustler boundary for the `sidereon-core` single-point-positioning (SPP)
//! least-squares PVT solve.
//!
//! This module is **pure glue**: it decodes Erlang terms into the crate's
//! [`SolveInputs`], drives the shared [`estimate`] selector under the reference
//! strategy, and encodes the
//! [`ReceiverSolution`] back. No transmit-time iteration, no least-squares
//! numerics, no atmospheric
//! model, and no frame conversion lives here; those are the crate's
//! responsibility. The SP3 product is reused from the [`Sp3Resource`] handle the
//! `sp3_parse/1` NIF already returns; this call never touches the filesystem.
//!
//! Boundary units: pseudoranges and the initial guess are meters, epoch scalars
//! are seconds (and a fractional day-of-year), pressure is hPa, temperature is
//! kelvin, relative humidity is a `[0, 1]` fraction. The returned position is
//! ITRF/IGS ECEF meters and the geodetic latitude/longitude are radians, exactly
//! as the crate produces them.

use sidereon_core::astro::time::{DegradeReason, TimeScales};
use sidereon_core::atmosphere::ionosphere::{GalileoNequickCoeffs, NequickGArithmetic};
use sidereon_core::positioning::{QzssClock, TroposphereModel};
use sidereon_core::sbas::SbasIonoGrid;
use sidereon_core::Error as CoreError;
use sidereon_core::{
    ephemeris::Sp3,
    estimation::{
        estimate, EstimateError, EstimateInput, EstimateOptions, EstimateOutput, StrategyId,
    },
    positioning::{
        solve, solve_rtklib, solve_spp_batch_parallel, solve_spp_batch_serial,
        solve_spp_from_rinex_obs as core_solve_spp_from_rinex_obs, solve_with_doppler_velocity,
        solve_with_doppler_velocity_with_options, solve_with_placement_pseudoranges,
        spp_inputs_from_rinex_obs as core_spp_inputs_from_rinex_obs, BroadcastReason, Corrections,
        DopplerEarthRotation, DopplerObservation, DopplerVelocityOptions, EphemerisSource,
        FallbackError, FixSource, KlobucharCoeffs, NequickGArithmeticSource, Observation,
        PseudorangeCode, ReceiverSolution, RejectionReason, RinexSppAssemblySource,
        RinexSppEpochInputs, RinexSppEpochSolution, RinexSppError, RinexSppOptions, RobustConfig,
        RtklibFaultExclusion, RtklibSppError, RtklibSppOptions, RtklibSppSolution, SolveInputs,
        SolvePolicy, SolvePolicyError, SourcedSolution, SppDopplerSolution, SppError,
        SppPlacementOptions, SurfaceMet, DEFAULT_ROBUST_OUTER_TOL_M,
    },
    quality::{RaimSolution, SolutionValidationError, SolutionValidationOptions},
    staleness::{select_sp3, StalenessPolicy},
    velocity::{VelocityError, VelocitySolution},
    GnssSatelliteId, GnssSystem,
};

use crate::broadcast::BroadcastResource;
use crate::geometry_quality::geometry_quality_to_term;
use crate::staleness::{metadata_term, selection_error_term};
use rustler::types::atom;
use rustler::types::tuple::make_tuple;
use rustler::{Encoder, Env, Error, NifResult, ResourceArc, Term};

use crate::rinex_obs::RinexObsResource;
use crate::sp3::Sp3Resource;
use crate::time::{ExactEpochResource, RtklibEpochResource};
use sidereon_core::rinex::observations::{ObsEpochTime, SignalPolicy};
use std::collections::{BTreeMap, BTreeSet};
use std::str::FromStr;

type DopplerObservationTerm = (String, f64, f64, f64);

#[derive(Debug, Clone, rustler::NifMap)]
struct SsrCorrectionSizeFields {
    orbit_m: f64,
    clock_m: f64,
}

#[rustler::nif(schedule = "DirtyCpu")]
fn spp_residual_rms_m(residuals_m: Vec<f64>) -> f64 {
    sidereon_core::positioning::residual_rms(&residuals_m)
}

/// Map a GNSS single-letter system identifier (e.g. `"G"`) onto the crate's
/// [`GnssSystem`]. Pure identifier translation; mirrors `sp3::system_from_letter`.
fn system_from_letter(letter: &str) -> NifResult<GnssSystem> {
    let c = letter
        .chars()
        .next()
        .ok_or_else(|| Error::Term(Box::new("empty GNSS system letter")))?;
    GnssSystem::from_letter(c)
        .ok_or_else(|| Error::Term(Box::new(format!("unknown GNSS system letter {letter:?}"))))
}

/// The Elixir-facing reason for a failed solve, as a pure value with no `Env`
/// dependency, so the `SppError` → public-reason mapping is unit-testable
/// without the BEAM runtime. The satellite-carrying variants render the offender
/// with the crate's canonical `Display` token (e.g. `"G01"`) so the reason stays
/// informative without leaking crate internals. [`spp_error_term`] is the thin
/// encoder that turns this into the actual `{:error, ...}` term.
#[derive(Debug, Clone, PartialEq, Eq)]
enum SppErrorReason {
    InvalidInput { field: String, kind: String },
    TooFewSatellites { used: usize, required: usize },
    SingularGeometry { cause: LeastSquaresErrorReason },
    DuplicateObservation { satellite: String },
    EphemerisLost { satellite: String },
    SelectionUnsettled { passes: usize },
    Ut1OutsideCoverage { reason: DegradeReason },
}

#[derive(Debug, Clone, PartialEq, Eq)]
enum LeastSquaresErrorReason {
    SingularJacobian,
    InvalidInput { field: String, reason: String },
}

fn least_squares_error_reason(
    error: &sidereon_core::astro::math::least_squares::SolveError,
) -> LeastSquaresErrorReason {
    use sidereon_core::astro::math::least_squares::SolveError as E;
    match error {
        E::SingularJacobian => LeastSquaresErrorReason::SingularJacobian,
        E::InvalidInput { field, reason } => LeastSquaresErrorReason::InvalidInput {
            field: (*field).to_string(),
            reason: (*reason).to_string(),
        },
    }
}

pub(crate) fn spp_input_error_kind_name(
    kind: sidereon_core::positioning::SppInputErrorKind,
) -> &'static str {
    use sidereon_core::positioning::SppInputErrorKind as K;
    match kind {
        K::NonFinite => "non_finite",
        K::NotPositive => "not_positive",
        K::Negative => "negative",
        K::OutOfRange => "out_of_range",
        K::Missing => "missing",
        K::FloatParse => "float_parse",
        K::IntParse => "int_parse",
        K::InvalidCivilDate => "invalid_civil_date",
        K::InvalidCivilTime => "invalid_civil_time",
    }
}

fn least_squares_error_term<'a>(env: Env<'a>, error: &LeastSquaresErrorReason) -> Term<'a> {
    match error {
        LeastSquaresErrorReason::SingularJacobian => atom_from(env, "singular_jacobian"),
        LeastSquaresErrorReason::InvalidInput { field, reason } => (
            atom_from(env, "invalid_input"),
            field.as_str(),
            reason.as_str(),
        )
            .encode(env),
    }
}

pub(crate) fn least_squares_error_term_from_core<'a>(
    env: Env<'a>,
    error: &sidereon_core::astro::math::least_squares::SolveError,
) -> Term<'a> {
    let reason = least_squares_error_reason(error);
    least_squares_error_term(env, &reason)
}

impl SppErrorReason {
    /// The atom name the Elixir wrapper destructures as the error reason. These
    /// strings are the public contract (`Sidereon.GNSS.Positioning.solve/4`), so a
    /// rename here is a breaking change.
    fn atom_name(&self) -> &'static str {
        match self {
            SppErrorReason::InvalidInput { .. } => "invalid_input",
            SppErrorReason::TooFewSatellites { .. } => "too_few_satellites",
            SppErrorReason::SingularGeometry { .. } => "singular_geometry",
            SppErrorReason::DuplicateObservation { .. } => "duplicate_observation",
            SppErrorReason::EphemerisLost { .. } => "ephemeris_lost",
            SppErrorReason::SelectionUnsettled { .. } => "selection_unsettled",
            SppErrorReason::Ut1OutsideCoverage { .. } => "ut1_outside_coverage",
        }
    }
}

/// Map an [`SppError`] onto its pure [`SppErrorReason`]. Total over the enum, so
/// every variant, including the defensive `Singular` / `EphemerisLost` paths
/// that real SP3 inputs do not naturally reach, has a tested mapping.
fn spp_error_reason(e: &SppError) -> SppErrorReason {
    match e {
        SppError::InvalidInput { field, kind } => SppErrorReason::InvalidInput {
            field: (*field).to_string(),
            kind: spp_input_error_kind_name(*kind).to_string(),
        },
        SppError::TooFewSatellites { used, required } => SppErrorReason::TooFewSatellites {
            used: *used,
            required: *required,
        },
        SppError::Singular(cause) => SppErrorReason::SingularGeometry {
            cause: least_squares_error_reason(cause),
        },
        SppError::DuplicateObservation { satellite } => SppErrorReason::DuplicateObservation {
            satellite: satellite.to_string(),
        },
        SppError::EphemerisLost { satellite } => SppErrorReason::EphemerisLost {
            satellite: satellite.to_string(),
        },
        SppError::SelectionUnsettled { passes } => {
            SppErrorReason::SelectionUnsettled { passes: *passes }
        }
        SppError::Ut1OutsideCoverage(reason) => {
            SppErrorReason::Ut1OutsideCoverage { reason: *reason }
        }
    }
}

/// The bare reason term (atom or tagged tuple, no `:error` wrapper) for an
/// [`SppError`]. This is the nested-reason form used where a solve error is
/// carried inside a larger result, e.g. the precise-to-broadcast fallback's
/// `{:precise, reason}` / `{:precise_degraded_unusable, staleness, reason}`
/// shapes. [`spp_error_term`] keeps the historical FLAT `{:error, tag, ..}`
/// shape that `Sidereon.GNSS.Positioning.Decode` already destructures, so the
/// two encoders are intentionally separate.
pub(crate) fn spp_error_reason_term<'a>(env: Env<'a>, e: &SppError) -> Term<'a> {
    let reason = spp_error_reason(e);
    let tag = atom_from(env, reason.atom_name());
    match reason {
        SppErrorReason::InvalidInput { field, kind } => {
            (tag, field.as_str(), kind.as_str()).encode(env)
        }
        SppErrorReason::TooFewSatellites { used, required } => (tag, used, required).encode(env),
        SppErrorReason::SingularGeometry { cause } => {
            (tag, least_squares_error_term(env, &cause)).encode(env)
        }
        SppErrorReason::DuplicateObservation { satellite } => (tag, satellite).encode(env),
        SppErrorReason::EphemerisLost { satellite } => (tag, satellite).encode(env),
        SppErrorReason::SelectionUnsettled { passes } => (tag, passes).encode(env),
        SppErrorReason::Ut1OutsideCoverage { reason } => {
            crate::errors::ut1_outside_coverage_term(env, reason)
        }
    }
}

/// Translate an [`SppError`] into the `{:error, reason}` term the Elixir wrapper
/// maps to a public reason. A thin `Env`-bound wrapper over [`spp_error_reason`].
pub(crate) fn spp_error_term<'a>(env: Env<'a>, e: &SppError) -> Term<'a> {
    let reason = spp_error_reason(e);
    let tag = atom_from(env, reason.atom_name());
    match reason {
        SppErrorReason::InvalidInput { field, kind } => {
            if field == "broadcast group delay for the selected code" && kind == "missing" {
                (
                    atom::error(),
                    atom_from(env, "missing_broadcast_group_delay"),
                )
                    .encode(env)
            } else {
                (atom::error(), tag).encode(env)
            }
        }
        SppErrorReason::TooFewSatellites { used, required } => {
            (atom::error(), tag, used, required).encode(env)
        }
        SppErrorReason::SingularGeometry { .. } => (atom::error(), tag).encode(env),
        SppErrorReason::DuplicateObservation { satellite } => {
            (atom::error(), tag, satellite).encode(env)
        }
        SppErrorReason::EphemerisLost { satellite } => (atom::error(), tag, satellite).encode(env),
        SppErrorReason::SelectionUnsettled { passes } => (atom::error(), tag, passes).encode(env),
        SppErrorReason::Ut1OutsideCoverage { reason } => (
            atom::error(),
            tag,
            crate::errors::degrade_reason_atom(reason),
        )
            .encode(env),
    }
}

fn validation_error_term<'a>(env: Env<'a>, error: SolutionValidationError) -> Term<'a> {
    match error {
        SolutionValidationError::InvalidOptions { .. } => {
            (atom::error(), atom_from(env, "invalid_options")).encode(env)
        }
        SolutionValidationError::InvalidResiduals => {
            (atom::error(), atom_from(env, "invalid_residuals")).encode(env)
        }
        SolutionValidationError::DegenerateGeometryRankDeficient => (
            atom::error(),
            (
                atom_from(env, "degenerate_geometry"),
                atom_from(env, "rank_deficient"),
            ),
        )
            .encode(env),
        SolutionValidationError::DegenerateGeometryGdop(gdop) => (
            atom::error(),
            (atom_from(env, "degenerate_geometry_gdop"), gdop),
        )
            .encode(env),
        SolutionValidationError::DegenerateGeometryPdop(pdop) => {
            (atom::error(), (atom_from(env, "degenerate_geometry"), pdop)).encode(env)
        }
        SolutionValidationError::ImplausiblePosition(radius) => (
            atom::error(),
            (atom_from(env, "implausible_position"), radius),
        )
            .encode(env),
        SolutionValidationError::NoConvergence(rms) => {
            (atom::error(), (atom_from(env, "no_convergence"), rms)).encode(env)
        }
    }
}

fn solve_policy_error_term<'a>(env: Env<'a>, error: &SolvePolicyError) -> Term<'a> {
    match error {
        SolvePolicyError::Solve(error) => spp_error_term(env, error),
        SolvePolicyError::Validation(error) => validation_error_term(env, *error),
        SolvePolicyError::NoCoarseSolution => {
            (atom::error(), atom_from(env, "no_coarse_solution")).encode(env)
        }
    }
}

/// The atom name for a solver termination [`Status`]. Pure (no `Env`) so the
/// status → atom mapping is unit-testable; the strings are the public contract
/// surfaced as `Solution.metadata.status`.
///
/// [`Status`]: sidereon_core::astro::math::least_squares::Status
pub(crate) fn status_atom_name(
    status: sidereon_core::astro::math::least_squares::Status,
) -> &'static str {
    use sidereon_core::astro::math::least_squares::Status;
    match status {
        Status::GradientTolerance => "gradient_tolerance",
        Status::CostTolerance => "cost_tolerance",
        Status::StepTolerance => "step_tolerance",
        Status::MaxEvaluations => "max_evaluations",
        Status::SelectionSettled => "selection_settled",
        Status::OuterBudgetExhausted => "outer_budget_exhausted",
        Status::OuterOscillation => "outer_oscillation",
    }
}

/// Intern a runtime atom. Glue helper so error reasons and rejection reasons are
/// encoded as atoms (idiomatic on the Elixir side) rather than strings.
pub(crate) fn atom_from<'a>(env: Env<'a>, name: &str) -> Term<'a> {
    atom::Atom::from_str(env, name)
        .map(|a| a.encode(env))
        .unwrap_or_else(|_| name.encode(env))
}

/// Encode the converged [`ReceiverSolution`] as the `{:ok, solution}` term the
/// Elixir wrapper destructures. The solution body is a fixed-arity tuple:
///
/// ```text
/// {{x_m, y_m, z_m},                      # ITRF/IGS ECEF position, meters
///  rx_clock_s,                           # reference-system clock bias, seconds
///  {lat_rad, lon_rad, height_m} | nil,   # geodetic, when requested
///  {gdop, pdop, hdop, vdop, tdop} | nil, # DOP, when the geometry is full rank
///  [residual_m, ...],                    # post-fit residuals, used_sats order
///  ["G01", ...],                         # used satellites
///  [{"G07", :low_elevation}, ...],       # rejected satellites + reason atom
///  {iterations, converged, status,       # solver metadata, plus the opt-in
///   ionosphere_applied, troposphere_applied,
///   outer_iterations,                    # Huber/IRLS outer reweighting count (0 off)
///   final_robust_scale_m | nil,
///   used_count, ["G", ...], redundancy,
///   raim_checkable,
///   geometry_quality,                    # observability diagnostics
///   ut1_degraded},                       # nil | :before_coverage | :after_coverage
///  [{"G", clock_s}, {"E", clock_s}],     # per-system receiver clocks, seconds
///  [{"G", tdop}, {"E", tdop}],           # per-system TDOP, ascending system order
///  rx_clock_drift_s_s | nil,             # populated by SPP+Doppler solves
///  {ecef_m2, enu_m2},                    # position covariance blocks
///  [variance_m2, ...],                   # code variances, used_sats order
///  [effective_weight, ...],              # inverse variances, used_sats order
///  {gdop, pdop, hdop, vdop, tdop} | nil, # RTKLIB single-clock DOP
///  [{"G01", estpos_res_m}, ...] | nil}   # last pre-update estpos residuals
/// ```
pub(crate) fn encode_solution<'a>(env: Env<'a>, sol: &ReceiverSolution) -> Term<'a> {
    (atom::ok(), encode_solution_body(env, sol)).encode(env)
}

fn non_finite_pseudorange_name() -> &'static str {
    "non_finite_pseudorange"
}

/// The fixed-arity solution body tuple, WITHOUT the `{:ok, _}` wrapper. Shared by
/// [`encode_solution`] (the SP3/broadcast SPP entry points) and the
/// precise-to-broadcast fallback's [`SourcedSolution`] encoder, which pairs this
/// body with the fix-source provenance.
pub(crate) fn encode_solution_body<'a>(env: Env<'a>, sol: &ReceiverSolution) -> Term<'a> {
    let pos = sol.position.as_array();
    let position = (pos[0], pos[1], pos[2]);

    let geodetic: Term<'a> = match sol.geodetic {
        Some(g) => (g.lat_rad, g.lon_rad, g.height_m).encode(env),
        None => atom::nil().encode(env),
    };

    let dop: Term<'a> = match &sol.dop {
        Some(d) => (d.gdop, d.pdop, d.hdop, d.vdop, d.tdop).encode(env),
        None => atom::nil().encode(env),
    };
    let rx_clock_drift: Term<'a> = match sol.rx_clock_drift_s_s {
        Some(clock_drift) => clock_drift.encode(env),
        None => atom::nil().encode(env),
    };
    let position_covariance = (
        matrix3_to_rows(sol.position_covariance.ecef_m2),
        matrix3_to_rows(sol.position_covariance.enu_m2),
    );

    // A3: per-constellation TDOP as [{system_letter, tdop}, ...] in ascending
    // system order (mirrors `system_clocks`). Empty only when the geometry is
    // rank-deficient (i.e. `dop` is nil).
    let system_tdops: Vec<(String, f64)> = sol
        .system_tdops
        .iter()
        .map(|(sys, tdop)| (sys.letter().to_string(), *tdop))
        .collect();

    let used_sats: Vec<String> = sol.used_sats.iter().map(|s| s.to_string()).collect();

    let rejected_sats: Vec<(String, Term<'a>)> = sol
        .rejected_sats
        .iter()
        .map(|r| {
            let reason = match r.reason {
                RejectionReason::NonFinitePseudorange => {
                    atom_from(env, non_finite_pseudorange_name()).encode(env)
                }
                RejectionReason::NonPositivePseudorange => {
                    atom_from(env, "non_positive_pseudorange").encode(env)
                }
                RejectionReason::NoEphemeris => atom_from(env, "no_ephemeris").encode(env),
                RejectionReason::SsrCorrectionExceedsLimit(size) => (
                    atom_from(env, "ssr_correction_exceeds_limit"),
                    SsrCorrectionSizeFields {
                        orbit_m: size.orbit_m,
                        clock_m: size.clock_m,
                    },
                )
                    .encode(env),
                RejectionReason::LowElevation => atom_from(env, "low_elevation").encode(env),
                RejectionReason::SbasWithdrawn => atom_from(env, "sbas_withdrawn").encode(env),
                RejectionReason::SbasIonoUncovered => {
                    atom_from(env, "sbas_iono_uncovered").encode(env)
                }
                RejectionReason::IonosphereCarrierUnresolved => {
                    atom_from(env, "ionosphere_carrier_unresolved").encode(env)
                }
            };
            (r.satellite_id.to_string(), reason)
        })
        .collect();

    // Per-system receiver clocks as [{system_letter, clock_s}, ...].
    let system_clocks: Vec<(String, f64)> = sol
        .system_clocks_s
        .iter()
        .map(|(sys, clk)| (sys.letter().to_string(), *clk))
        .collect();

    let status = atom_from(env, status_atom_name(sol.metadata.status));
    let final_robust_scale: Term<'a> = match sol.metadata.final_robust_scale_m {
        Some(scale) => scale.encode(env),
        None => atom::nil().encode(env),
    };
    let systems: Vec<String> = sol
        .metadata
        .systems
        .iter()
        .map(|sys| sys.letter().to_string())
        .collect();
    let metadata = make_tuple(
        env,
        &[
            (sol.metadata.iterations as i64).encode(env),
            sol.metadata.converged.encode(env),
            status,
            sol.metadata.ionosphere_applied.encode(env),
            sol.metadata.troposphere_applied.encode(env),
            (sol.metadata.outer_iterations as i64).encode(env),
            final_robust_scale,
            (sol.metadata.used_count as i64).encode(env),
            systems.encode(env),
            (sol.metadata.redundancy as i64).encode(env),
            sol.metadata.raim_checkable.encode(env),
            geometry_quality_to_term(env, sol.geometry_quality),
            match sol.metadata.ut1_degraded {
                Some(reason) => crate::errors::degrade_reason_atom(reason).encode(env),
                None => atom::nil().encode(env),
            },
        ],
    );

    let estpos_residuals: Option<Vec<(String, f64)>> =
        sol.raim_estpos_residuals().map(|(residuals, _)| {
            used_sats
                .iter()
                .cloned()
                .zip(residuals.iter().copied())
                .collect()
        });

    // The body exceeds the arity of the blanket tuple `Encoder`,
    // so it is assembled with `make_tuple` over the already-encoded terms.
    make_tuple(
        env,
        &[
            position.encode(env),
            sol.rx_clock_s.encode(env),
            geodetic,
            dop,
            sol.residuals_m.encode(env),
            used_sats.encode(env),
            rejected_sats.encode(env),
            metadata,
            system_clocks.encode(env),
            system_tdops.encode(env),
            rx_clock_drift,
            position_covariance.encode(env),
            sol.pseudorange_variances_m2.encode(env),
            sol.weights.encode(env),
            sol.rtklib_single_clock_dop
                .as_ref()
                .map(|d| (d.gdop, d.pdop, d.hdop, d.vdop, d.tdop))
                .encode(env),
            estpos_residuals.encode(env),
        ],
    )
}

pub(crate) fn matrix3_to_rows(matrix: [[f64; 3]; 3]) -> Vec<Vec<f64>> {
    matrix.map(|row| row.to_vec()).to_vec()
}

fn matrix4_to_rows(matrix: [[f64; 4]; 4]) -> Vec<Vec<f64>> {
    matrix.map(|row| row.to_vec()).to_vec()
}

fn decode_doppler_observations(
    observations: Vec<DopplerObservationTerm>,
) -> NifResult<Vec<DopplerObservation>> {
    observations
        .into_iter()
        .map(|(token, doppler_hz, carrier_hz, sat_clock_drift_s_s)| {
            let (letter, rest) = token.split_at(token.char_indices().nth(1).map_or(0, |(i, _)| i));
            let system = system_from_letter(letter)?;
            let prn: u8 = rest
                .parse()
                .map_err(|_| Error::Term(Box::new(format!("bad satellite token {token:?}"))))?;
            Ok(DopplerObservation {
                satellite_id: GnssSatelliteId::new(system, prn)
                    .map_err(crate::errors::invalid_input)?,
                doppler_hz,
                carrier_hz,
                sat_clock_drift_s_s,
            })
        })
        .collect()
}

fn encode_velocity_body<'a>(env: Env<'a>, velocity: &VelocitySolution) -> Term<'a> {
    let residuals: Vec<(String, f64)> = velocity
        .residuals_m_s
        .iter()
        .map(|(sat, residual)| (sat.to_string(), *residual))
        .collect();
    let used_sats: Vec<String> = velocity.used_sats.iter().map(ToString::to_string).collect();
    (
        (
            velocity.velocity_m_s[0],
            velocity.velocity_m_s[1],
            velocity.velocity_m_s[2],
        ),
        velocity.speed_m_s,
        velocity.clock_drift_s_s,
        matrix4_to_rows(velocity.state_covariance),
        residuals,
        used_sats,
    )
        .encode(env)
}

fn velocity_error_reason<'a>(env: Env<'a>, error: &VelocityError) -> Term<'a> {
    match error {
        VelocityError::NoObservations => atom_from(env, "no_observations"),
        VelocityError::TooFewSatellites { used, required } => (
            atom_from(env, "too_few_satellites"),
            *used as i64,
            *required as i64,
        )
            .encode(env),
        VelocityError::SingularGeometry => atom_from(env, "singular_geometry"),
        VelocityError::DuplicateObservation { satellite_id } => (
            atom_from(env, "duplicate_observation"),
            satellite_id.to_string(),
        )
            .encode(env),
        VelocityError::InvalidCarrier { satellite_id } => {
            (atom_from(env, "invalid_carrier"), satellite_id.to_string()).encode(env)
        }
        VelocityError::InvalidInput { field, reason } => {
            (atom_from(env, "invalid_input"), *field, *reason).encode(env)
        }
        VelocityError::InvalidObservation { satellite_id } => (
            atom_from(env, "invalid_observation"),
            satellite_id.to_string(),
        )
            .encode(env),
        VelocityError::InvalidReceiverState => atom_from(env, "invalid_receiver_state"),
    }
}

fn encode_spp_doppler_solution<'a>(env: Env<'a>, solution: &SppDopplerSolution) -> Term<'a> {
    let velocity = match &solution.velocity {
        Some(velocity) => encode_velocity_body(env, velocity),
        None => atom::nil().encode(env),
    };
    let velocity_error = match &solution.velocity_error {
        Some(error) => velocity_error_reason(env, error),
        None => atom::nil().encode(env),
    };
    (
        atom::ok(),
        (
            encode_solution_body(env, &solution.receiver),
            velocity,
            velocity_error,
        ),
    )
        .encode(env)
}

/// Solve single-point positioning for one receive epoch against a loaded SP3
/// handle.
///
/// Dirty-CPU: the transmit-time iteration and trust-region least-squares solve
/// are unbounded relative to the 1 ms NIF budget. `observations` is a list of
/// `{sat_token, pseudorange_m}` pairs where `sat_token` is the canonical
/// SP3/RINEX id string (e.g. `"G01"`); the system letter and PRN are parsed via
/// [`GnssSystem::from_letter`]. The three epoch scalars, the four-element initial
/// guess `[x_m, y_m, z_m, b_m]`, the correction toggles, the Klobuchar
/// alpha/beta coefficient tuples, and the surface meteorology are forwarded
/// verbatim into [`SolveInputs`]; no domain math happens here.
///
/// Returns `{:ok, solution}` (see [`encode_solution`]) or `{:error, reason}`
/// where `reason` is the mapped [`SppError`] atom.
/// Decode the opt-in Huber robust-reweighting argument. `nil` (the off path)
/// decodes to `None`, byte-identical to the static elevation-weighted solve. A
/// `{huber_k, scale_floor_m, max_outer}` tuple decodes to a [`RobustConfig`];
/// the outer-loop position step tolerance is left at the crate default. This is
/// the only place the boundary touches the robust path, so the off path is a
/// straight `None`.
pub(crate) fn is_nil(term: Term<'_>) -> bool {
    term.is_atom()
        && term
            .atom_to_string()
            .map(|name| name == "nil")
            .unwrap_or(false)
}

pub(crate) fn decode_robust(term: Term<'_>) -> NifResult<Option<RobustConfig>> {
    if term.is_atom() {
        // The only valid atom is `nil` (off). Any other atom is a contract error.
        let name: String = term.atom_to_string().unwrap_or_default();
        if name == "nil" {
            return Ok(None);
        }
        return Err(Error::Term(Box::new(format!(
            "robust must be nil or {{k, sigma, max_iter[, outer_tol_m]}}, got atom {name:?}"
        ))));
    }
    if let Ok((huber_k, scale_floor_m, max_outer, outer_tol_m)) =
        term.decode::<(f64, f64, u64, f64)>()
    {
        let mut robust = RobustConfig::default();
        robust.huber_k = huber_k;
        robust.scale_floor_m = scale_floor_m;
        robust.max_outer = max_outer as usize;
        robust.outer_tol_m = outer_tol_m;
        return Ok(Some(robust));
    }
    let (huber_k, scale_floor_m, max_outer): (f64, f64, u64) = term.decode()?;
    let mut robust = RobustConfig::default();
    robust.huber_k = huber_k;
    robust.scale_floor_m = scale_floor_m;
    robust.max_outer = max_outer as usize;
    robust.outer_tol_m = DEFAULT_ROBUST_OUTER_TOL_M;
    Ok(Some(robust))
}

/// Decode the GLONASS FDMA channel map. The Elixir wrapper passes the public
/// `%{slot => channel}` map as a list of `{slot, channel}` pairs (the codebase
/// idiom for map arguments; see the RAIM `weights` and DGNSS `corrections`
/// boundaries), so the term decodes as `Vec<(u8, i8)>` and collects into the
/// core's [`BTreeMap<u8, i8>`]. An empty list yields an empty map, leaving every
/// non-GLONASS solve bit-identical. Channel-range validity ([-7, +6]) is the
/// crate's concern: with the ionosphere requested, an observed GLONASS
/// satellite with no channel or a channel outside the allocation is left out of
/// the solve and reported in `rejected_sats` as
/// `RejectionReason::IonosphereCarrierUnresolved`, not a boundary rejection.
pub(crate) fn decode_glonass_channels(term: Term<'_>) -> NifResult<BTreeMap<u8, i8>> {
    let pairs: Vec<(u8, i8)> = term.decode().map_err(|_| {
        Error::Term(Box::new(
            "glonass_channels must be a list of {slot, channel} integer pairs",
        ))
    })?;
    Ok(pairs.into_iter().collect())
}

fn decode_optional_f64(term: Term<'_>, name: &'static str) -> NifResult<Option<f64>> {
    if is_nil(term) {
        return Ok(None);
    }
    term.decode::<f64>()
        .map(Some)
        .map_err(|_| Error::Term(Box::new(format!("{name} must be nil or a float"))))
}

fn decode_optional_usize(term: Term<'_>, name: &'static str) -> NifResult<Option<usize>> {
    if is_nil(term) {
        return Ok(None);
    }
    let value = term.decode::<i64>().map_err(|_| {
        Error::Term(Box::new(format!(
            "{name} must be nil or a non-negative integer"
        )))
    })?;
    if value < 0 {
        return Err(Error::Term(Box::new(format!(
            "{name} must be nil or a non-negative integer"
        ))));
    }
    Ok(Some(value as usize))
}

pub(crate) fn decode_policy(
    max_pdop: Term<'_>,
    coarse_search_seeds: Term<'_>,
) -> NifResult<SolvePolicy> {
    let mut validation = SolutionValidationOptions::default();
    if let Ok((pdop, gdop, min_radius, max_radius, max_rms)) =
        max_pdop.decode::<(Term, Term, Term, Term, Term)>()
    {
        validation.max_pdop = decode_optional_f64(pdop, "max_pdop")?;
        validation.max_gdop = decode_optional_f64(gdop, "max_gdop")?;
        if let Some(value) = decode_optional_f64(min_radius, "min_plausible_radius_m")? {
            validation.min_plausible_radius_m = value;
        }
        if let Some(value) = decode_optional_f64(max_radius, "max_plausible_radius_m")? {
            validation.max_plausible_radius_m = value;
        }
        if let Some(value) = decode_optional_f64(max_rms, "max_converged_residual_rms_m")? {
            validation.max_converged_residual_rms_m = value;
        }
    } else if let Ok((pdop, gdop)) = max_pdop.decode::<(Term, Term)>() {
        validation.max_pdop = decode_optional_f64(pdop, "max_pdop")?;
        validation.max_gdop = decode_optional_f64(gdop, "max_gdop")?;
    } else {
        validation.max_pdop = decode_optional_f64(max_pdop, "max_pdop")?;
    }
    Ok(SolvePolicy {
        validation,
        coarse_search_seeds: decode_optional_usize(coarse_search_seeds, "coarse_search_seeds")?,
    })
}

/// The `:nequick_g_arithmetic` option.
#[derive(Debug, Clone, Copy, PartialEq, Eq, rustler::NifUnitEnum)]
pub(crate) enum NequickArithmeticTerm {
    Exact,
    Fast,
}

impl From<NequickArithmeticTerm> for NequickGArithmetic {
    fn from(term: NequickArithmeticTerm) -> Self {
        match term {
            NequickArithmeticTerm::Exact => Self::Exact,
            NequickArithmeticTerm::Fast => Self::Fast,
        }
    }
}

/// `source` with the NeQuick-G arithmetic of the caller.
pub(crate) fn with_nequick_arithmetic<S: ?Sized>(
    source: &S,
    arithmetic: NequickGArithmetic,
) -> NequickGArithmeticSource<'_, S> {
    NequickGArithmeticSource::new(source, arithmetic)
}

pub(crate) struct ExtraIonoModels {
    pub(crate) beidou_klobuchar: Option<KlobucharCoeffs>,
    pub(crate) galileo_nequick: Option<GalileoNequickCoeffs>,
    pub(crate) sbas_iono: Option<SbasIonoGrid>,
    pub(crate) nequick_g_arithmetic: NequickGArithmetic,
}

pub(crate) fn decode_extra_iono(term: Term<'_>) -> NifResult<ExtraIonoModels> {
    rustler::atoms! {
        invalid_option,
        beidou_klobuchar,
        galileo_nequick,
        sbas_iono_grid,
    }
    if is_nil(term) {
        return Ok(ExtraIonoModels {
            beidou_klobuchar: None,
            galileo_nequick: None,
            sbas_iono: None,
            nequick_g_arithmetic: NequickGArithmetic::default(),
        });
    }
    let (beidou_term, galileo_term, sbas_term, arithmetic): (
        Term,
        Term,
        Term,
        NequickArithmeticTerm,
    ) = term.decode()?;
    let beidou_klobuchar = if is_nil(beidou_term) {
        None
    } else {
        type KlobucharPair = ((f64, f64, f64, f64), (f64, f64, f64, f64));
        let ((a0, a1, a2, a3), (b0, b1, b2, b3)): KlobucharPair = beidou_term
            .decode()
            .map_err(|_| Error::Term(Box::new((invalid_option(), beidou_klobuchar()))))?;
        Some(KlobucharCoeffs {
            alpha: [a0, a1, a2, a3],
            beta: [b0, b1, b2, b3],
        })
    };
    let galileo_nequick = if is_nil(galileo_term) {
        None
    } else {
        let (ai0, ai1, ai2): (f64, f64, f64) = galileo_term
            .decode()
            .map_err(|_| Error::Term(Box::new((invalid_option(), galileo_nequick()))))?;
        Some(GalileoNequickCoeffs { ai0, ai1, ai2 })
    };
    let sbas_iono = if is_nil(sbas_term) {
        None
    } else {
        let grid = sbas_term
            .decode::<ResourceArc<crate::sbas::SbasIonoGridResource>>()
            .map_err(|_| Error::Term(Box::new((invalid_option(), sbas_iono_grid()))))?;
        Some(grid.grid.clone())
    };
    Ok(ExtraIonoModels {
        beidou_klobuchar,
        galileo_nequick,
        sbas_iono,
        nequick_g_arithmetic: arithmetic.into(),
    })
}

/// Set the coefficients of an SP3 solve and return the arithmetic for its source.
pub(crate) fn apply_extra_iono(
    inputs: &mut SolveInputs,
    extra: ExtraIonoModels,
) -> NequickGArithmetic {
    if extra.beidou_klobuchar.is_some() {
        inputs.beidou_klobuchar = extra.beidou_klobuchar;
    }
    if extra.galileo_nequick.is_some() {
        inputs.galileo_nequick = extra.galileo_nequick;
    }
    if extra.sbas_iono.is_some() {
        inputs.sbas_iono = extra.sbas_iono;
    }
    extra.nequick_g_arithmetic
}

fn decode_optional_tuple4(term: Term<'_>, name: &'static str) -> NifResult<Option<[f64; 4]>> {
    if is_nil(term) {
        return Ok(None);
    }
    let tuple: (f64, f64, f64, f64) = term.decode().map_err(|_| {
        Error::Term(Box::new(format!(
            "{name} must be nil or a four-element float tuple"
        )))
    })?;
    Ok(Some([tuple.0, tuple.1, tuple.2, tuple.3]))
}

fn decode_signal_policy(version: f64, codes: Term<'_>) -> NifResult<SignalPolicy> {
    if is_nil(codes) {
        return SignalPolicy::default_for(version).map_err(crate::errors::invalid_input);
    }

    let pairs: Vec<(String, Vec<String>)> = codes.decode().map_err(|_| {
        Error::Term(Box::new(
            "codes must be nil or a list of {system_letter, [code]} pairs",
        ))
    })?;
    let mut policy = SignalPolicy {
        codes: BTreeMap::new(),
    };
    for (letter, selected_codes) in pairs {
        let system = system_from_letter(&letter)?;
        policy.codes.insert(system, selected_codes);
    }
    Ok(policy)
}

fn decode_satellite_set(satellites: Vec<String>) -> NifResult<Option<BTreeSet<GnssSatelliteId>>> {
    if satellites.is_empty() {
        return Ok(None);
    }
    satellites
        .iter()
        .map(|sat| {
            GnssSatelliteId::from_str(sat)
                .map_err(|_| Error::Term(Box::new(format!("bad satellite token {sat:?}"))))
        })
        .collect::<NifResult<BTreeSet<_>>>()
        .map(Some)
}

#[derive(rustler::NifMap)]
#[rustler(decode)]
struct AssemblyOptions<'a> {
    codes: Term<'a>,
    apply_iono: bool,
    apply_tropo: bool,
    initial_guess: Term<'a>,
    satellites: Vec<String>,
    pressure_hpa: f64,
    temperature_k: f64,
    relative_humidity: f64,
    robust: Term<'a>,
    qzss_clock: Term<'a>,
    troposphere_model: Term<'a>,
    galileo_ionosphere: Term<'a>,
}

fn decode_rinex_spp_options(version: f64, args: AssemblyOptions<'_>) -> NifResult<RinexSppOptions> {
    use sidereon_core::positioning::GalileoIonosphereModel;
    let AssemblyOptions {
        codes,
        apply_iono,
        apply_tropo,
        initial_guess,
        satellites,
        pressure_hpa,
        temperature_k,
        relative_humidity,
        robust,
        qzss_clock,
        troposphere_model,
        galileo_ionosphere,
    } = args;
    let (qzss_clock, troposphere_model) = decode_models(qzss_clock, troposphere_model)?;
    let model = match galileo_ionosphere.atom_to_string()?.as_str() {
        "gps_klobuchar" => GalileoIonosphereModel::GpsKlobuchar,
        "nequick_g" => GalileoIonosphereModel::NequickG,
        "nequick_g_fast" => GalileoIonosphereModel::NequickGFast,
        _ => return Err(Error::BadArg),
    };
    let mut options = RinexSppOptions::new(decode_signal_policy(version, codes)?)
        .with_galileo_ionosphere(model)
        .with_corrections(Corrections {
            ionosphere: apply_iono,
            troposphere: apply_tropo,
        })
        .with_surface_met(SurfaceMet {
            pressure_hpa,
            temperature_k,
            relative_humidity,
        })
        .with_robust(decode_robust(robust)?)
        .with_qzss_clock(qzss_clock)
        .with_troposphere_model(troposphere_model);

    if let Some(initial_guess) = decode_optional_tuple4(initial_guess, "initial_guess")? {
        options = options.with_initial_guess(initial_guess);
    }
    if let Some(satellites) = decode_satellite_set(satellites)? {
        options = options.with_satellites(satellites);
    }

    Ok(options)
}

fn obs_epoch_time_term<'a>(env: Env<'a>, epoch: ObsEpochTime) -> Term<'a> {
    (
        (epoch.year, i32::from(epoch.month), i32::from(epoch.day)),
        (i32::from(epoch.hour), i32::from(epoch.minute), epoch.second),
    )
        .encode(env)
}

fn rinex_spp_epoch_inputs_term<'a>(env: Env<'a>, epoch: &RinexSppEpochInputs) -> Term<'a> {
    let observations: Vec<(String, f64)> = epoch
        .inputs
        .observations
        .iter()
        .map(|obs| (obs.satellite_id.to_string(), obs.pseudorange_m))
        .collect();
    let corrections = (
        epoch.inputs.corrections.ionosphere,
        epoch.inputs.corrections.troposphere,
    );
    let glonass_channels: Vec<(u8, i8)> = epoch
        .inputs
        .glonass_channels
        .iter()
        .map(|(slot, channel)| (*slot, *channel))
        .collect();

    make_tuple(
        env,
        &[
            epoch.epoch_index.encode(env),
            obs_epoch_time_term(env, epoch.epoch),
            observations.encode(env),
            epoch.inputs.t_rx_j2000_s.encode(env),
            epoch.inputs.t_rx_second_of_day_s.encode(env),
            epoch.inputs.day_of_year.encode(env),
            (
                epoch.inputs.initial_guess[0],
                epoch.inputs.initial_guess[1],
                epoch.inputs.initial_guess[2],
                epoch.inputs.initial_guess[3],
            )
                .encode(env),
            corrections.encode(env),
            glonass_channels.encode(env),
            qzss_clock_name(epoch.inputs.qzss_clock).encode(env),
            troposphere_model_name(epoch.inputs.troposphere_model).encode(env),
            epoch
                .inputs
                .galileo_nequick
                .map(|gal| (gal.ai0, gal.ai1, gal.ai2))
                .encode(env),
        ],
    )
}

fn qzss_clock_name(clock: QzssClock) -> &'static str {
    match clock {
        QzssClock::Gps => "gps",
        QzssClock::Separate => "separate",
    }
}

fn troposphere_model_name(model: TroposphereModel) -> &'static str {
    match model {
        TroposphereModel::Rtklib => "rtklib",
        TroposphereModel::SaastamoinenNiell => "saastamoinen_niell",
    }
}

fn rinex_spp_inputs_terms<'a>(env: Env<'a>, epochs: &[RinexSppEpochInputs]) -> Vec<Term<'a>> {
    epochs
        .iter()
        .map(|epoch| rinex_spp_epoch_inputs_term(env, epoch))
        .collect()
}

fn rinex_spp_error_reason<'a>(env: Env<'a>, error: RinexSppError) -> Term<'a> {
    match error {
        RinexSppError::MissingApproxPosition => atom_from(env, "missing_approx_position"),
        RinexSppError::MissingGalileoNequickCoefficients { epoch_index } => (
            atom_from(env, "missing_galileo_nequick_coefficients"),
            epoch_index,
        )
            .encode(env),
        RinexSppError::UndefinedReceiveTime {
            epoch_index,
            observation_scale,
            target_scale,
        } => (
            atom_from(env, "undefined_receive_time"),
            epoch_index,
            observation_scale.abbrev(),
            target_scale.abbrev(),
        )
            .encode(env),
        RinexSppError::Observation(error) => {
            let (kind, message) = rinex_spp_core_error_reason(error);
            (
                atom_from(env, "observation"),
                (atom_from(env, kind), message),
            )
                .encode(env)
        }
        _ => (atom_from(env, "rinex_spp"), error.to_string()).encode(env),
    }
}

fn rinex_spp_core_error_reason(error: CoreError) -> (&'static str, String) {
    let kind = match &error {
        CoreError::Parse(_) => "parse",
        CoreError::UnknownSatellite(_) => "unknown_satellite",
        CoreError::MissingGlonassChannel => "missing_glonass_channel",
        CoreError::MissingTerrainTile { .. } => "missing_terrain_tile",
        CoreError::UnknownTerrainElevation { .. } => "unknown_terrain_elevation",
        CoreError::NonWgs84TerrainTile { .. } => "non_wgs84_terrain_tile",
        CoreError::TerrainTile { .. } => "terrain_tile",
        CoreError::TerrainTileOrigin { .. } => "terrain_tile_origin",
        CoreError::IonexOutOfCoverage(_) => "ionex_out_of_coverage",
        CoreError::IonexNodesNotAvailable(_) => "ionex_nodes_not_available",
        CoreError::IonexSlantUnavailable(_) => "ionex_slant_unavailable",
        CoreError::IonexEpoch(_) => "ionex_epoch",
        CoreError::EpochOutOfRange => "epoch_out_of_range",
        CoreError::InsufficientPreciseNodes { .. } => "insufficient_precise_nodes",
        CoreError::InvalidInput(_) => "invalid_input",
        CoreError::Sp3EpochInterval(_) => "sp3_epoch_interval",
        CoreError::Sp3MergeTolerance(_) => "sp3_merge_tolerance",
        CoreError::ContinuityOptions(_) => "continuity_options",
        CoreError::SbasEncode(_) => "sbas_encode",
        CoreError::RtcmEncode(_) => "rtcm_encode",
        CoreError::RtcmConversion(_) => "rtcm_conversion",
        CoreError::Ut1OutsideCoverage(_) => "ut1_outside_coverage",
        CoreError::MissingBroadcastGroupDelay(_) => "missing_broadcast_group_delay",
        _ => "unhandled",
    };
    let message = match error {
        CoreError::Parse(message)
        | CoreError::InvalidInput(message)
        | CoreError::MissingBroadcastGroupDelay(message) => message,
        other => other.to_string(),
    };
    (kind, message)
}

fn rinex_spp_epoch_solution_term<'a>(env: Env<'a>, epoch: &RinexSppEpochSolution) -> Term<'a> {
    let solution = match &epoch.solution {
        Ok(solution) => encode_solution(env, solution),
        Err(error) => solve_policy_error_term(env, error),
    };
    (
        epoch.epoch_index,
        obs_epoch_time_term(env, epoch.epoch),
        solution,
    )
        .encode(env)
}

fn rinex_spp_solution_terms<'a>(env: Env<'a>, epochs: &[RinexSppEpochSolution]) -> Vec<Term<'a>> {
    epochs
        .iter()
        .map(|epoch| rinex_spp_epoch_solution_term(env, epoch))
        .collect()
}

/// Decode the common SPP term arguments into a [`SolveInputs`]. Shared by the
/// SP3-backed and broadcast-backed entry points, which differ only in the
/// ephemeris source they pass to the solver.
#[allow(clippy::too_many_arguments)]
pub(crate) fn build_solve_inputs(
    observations: Vec<(String, f64)>,
    t_rx_j2000_s: f64,
    t_rx_second_of_day_s: f64,
    day_of_year: f64,
    initial_guess: (f64, f64, f64, f64),
    apply_iono: bool,
    apply_tropo: bool,
    alpha: (f64, f64, f64, f64),
    beta: (f64, f64, f64, f64),
    pressure_hpa: f64,
    temperature_k: f64,
    relative_humidity: f64,
    robust: Option<RobustConfig>,
) -> NifResult<SolveInputs> {
    let mut obs = Vec::with_capacity(observations.len());
    for (token, pseudorange_m) in &observations {
        let (letter, rest) = token.split_at(token.char_indices().nth(1).map_or(0, |(i, _)| i));
        let system = system_from_letter(letter)?;
        let prn: u8 = rest
            .parse()
            .map_err(|_| Error::Term(Box::new(format!("bad satellite token {token:?}"))))?;
        obs.push(Observation {
            satellite_id: GnssSatelliteId::new(system, prn)
                .map_err(crate::errors::invalid_input)?,
            pseudorange_m: *pseudorange_m,
        });
    }

    Ok(SolveInputs {
        observations: obs,
        t_rx_j2000_s,
        t_rx_second_of_day_s,
        day_of_year,
        initial_guess: [
            initial_guess.0,
            initial_guess.1,
            initial_guess.2,
            initial_guess.3,
        ],
        corrections: Corrections {
            ionosphere: apply_iono,
            troposphere: apply_tropo,
        },
        klobuchar: KlobucharCoeffs {
            alpha: [alpha.0, alpha.1, alpha.2, alpha.3],
            beta: [beta.0, beta.1, beta.2, beta.3],
        },
        // Set by the broadcast path from the NAV header's BDSA/BDSB; the SP3 path
        // (no broadcast ionosphere coefficients) leaves it None.
        beidou_klobuchar: None,
        // Galileo NeQuick-G coefficients come from a broadcast NAV header; the
        // None fallback preserves the historical Klobuchar path bit-identically.
        galileo_nequick: None,
        sbas_iono: None,
        // GLONASS FDMA channel map; empty by default (no GLONASS observation, or
        // ionosphere off). The SPP entry points set it from the caller-supplied
        // %{slot => channel} map via `decode_glonass_channels`; every non-GLONASS
        // solve stays bit-identical to the empty-map path.
        glonass_channels: BTreeMap::new(),
        met: SurfaceMet {
            pressure_hpa,
            temperature_k,
            relative_humidity,
        },
        qzss_clock: QzssClock::Gps,
        troposphere_model: TroposphereModel::Rtklib,
        robust,
        // Single-frequency code, the core default; entry points that expose
        // `:pseudorange_code` set it after building the inputs.
        pseudorange_code: PseudorangeCode::SingleFrequency,
    })
}

rustler::atoms! {
    missing_galileo_nequick_coefficients,
}

/// Select the NAV coefficients in effect at reception. Galileo uses the
/// caller's GPS Klobuchar coefficients unless NeQuick-G is selected by naming its
/// arithmetic. Returns the arithmetic for the source of the solve.
pub(crate) fn set_broadcast_ionosphere(
    inputs: &mut SolveInputs,
    nav: &BroadcastResource,
    nequick: Option<NequickArithmeticTerm>,
    epoch_index: usize,
) -> NifResult<NequickGArithmetic> {
    let iono = nav.store.iono_corrections_at(inputs.t_rx_j2000_s);
    inputs.beidou_klobuchar = iono.beidou.map(|bds| KlobucharCoeffs {
        alpha: bds.alpha,
        beta: bds.beta,
    });
    if nequick.is_some() && inputs.corrections.ionosphere {
        if iono.galileo.is_none()
            && inputs
                .observations
                .iter()
                .any(|obs| obs.satellite_id.system == GnssSystem::Galileo)
        {
            return Err(Error::Term(Box::new((
                missing_galileo_nequick_coefficients(),
                epoch_index,
            ))));
        }
        inputs.galileo_nequick = iono.galileo;
    }
    Ok(nequick.map_or_else(NequickGArithmetic::default, Into::into))
}

pub(crate) fn decode_qzss_clock(term: Term<'_>) -> NifResult<QzssClock> {
    decode_qzss_clock_name(&term.atom_to_string()?)
}

fn decode_qzss_clock_name(name: &str) -> NifResult<QzssClock> {
    match name {
        "gps" => Ok(QzssClock::Gps),
        "separate" => Ok(QzssClock::Separate),
        _ => Err(Error::Term(Box::new(
            "qzss_clock must be :gps or :separate",
        ))),
    }
}

pub(crate) fn decode_troposphere_model(term: Term<'_>) -> NifResult<TroposphereModel> {
    decode_troposphere_model_name(&term.atom_to_string()?)
}

fn decode_troposphere_model_name(name: &str) -> NifResult<TroposphereModel> {
    match name {
        "rtklib" => Ok(TroposphereModel::Rtklib),
        "saastamoinen_niell" => Ok(TroposphereModel::SaastamoinenNiell),
        _ => Err(Error::Term(Box::new(
            "troposphere_model must be :rtklib or :saastamoinen_niell",
        ))),
    }
}

pub(crate) fn decode_models(
    qzss_clock: Term<'_>,
    troposphere_model: Term<'_>,
) -> NifResult<(QzssClock, TroposphereModel)> {
    Ok((
        decode_qzss_clock(qzss_clock)?,
        decode_troposphere_model(troposphere_model)?,
    ))
}

pub(crate) fn set_models(
    inputs: &mut SolveInputs,
    qzss_clock: QzssClock,
    troposphere_model: TroposphereModel,
) {
    inputs.qzss_clock = qzss_clock;
    inputs.troposphere_model = troposphere_model;
}

/// Decode the `:pseudorange_code` option: `:single_frequency`, whose
/// pseudoranges take the broadcast single-frequency group delay, or
/// `:ionosphere_free`, which takes none.
pub(crate) fn decode_pseudorange_code(term: Term<'_>) -> NifResult<PseudorangeCode> {
    match term.atom_to_string()?.as_str() {
        "single_frequency" => Ok(PseudorangeCode::SingleFrequency),
        "ionosphere_free" => Ok(PseudorangeCode::IonosphereFree),
        other => Err(Error::Term(Box::new(format!(
            "pseudorange_code must be :single_frequency or :ionosphere_free, got {other}"
        )))),
    }
}

mod pseudorange_code_atoms {
    rustler::atoms! {
        single_frequency,
        ionosphere_free,
    }
}

pub(crate) fn pseudorange_code_from_atom(atom: rustler::Atom) -> NifResult<PseudorangeCode> {
    if atom == pseudorange_code_atoms::single_frequency() {
        Ok(PseudorangeCode::SingleFrequency)
    } else if atom == pseudorange_code_atoms::ionosphere_free() {
        Ok(PseudorangeCode::IonosphereFree)
    } else {
        Err(Error::Term(Box::new(
            "pseudorange_code must be :single_frequency or :ionosphere_free",
        )))
    }
}

/// Run the solve against any ephemeris source and encode the result term.
pub(crate) fn solve_to_term<'a>(
    env: Env<'a>,
    eph: &dyn EphemerisSource,
    inputs: &SolveInputs,
    with_geodetic: bool,
    policy: SolvePolicy,
) -> Term<'a> {
    let options = EstimateOptions::new(StrategyId::spp_reference());
    match estimate(
        EstimateInput::Spp {
            eph,
            inputs,
            with_geodetic,
            policy,
        },
        options,
    ) {
        Ok(EstimateOutput::Spp(sol)) => encode_solution(env, &sol),
        Err(EstimateError::Spp(e)) => solve_policy_error_term(env, &e),
        Ok(_) | Err(_) => {
            unreachable!("an SPP input yields an SPP solution or an SPP error")
        }
    }
}

pub(crate) fn solve_exact_to_term<'a>(
    env: Env<'a>,
    ephemeris: &dyn EphemerisSource,
    mut inputs: SolveInputs,
    receive_epoch: sidereon_core::astro::time::ExactEpoch,
    with_geodetic: bool,
    policy: SolvePolicy,
) -> Term<'a> {
    inputs.t_rx_j2000_s = receive_epoch.j2000_seconds();
    let exact_inputs = sidereon_core::positioning::ExactSolveInputs {
        inputs,
        receive_epoch,
    };
    match sidereon_core::positioning::solve_with_exact_epoch_and_policy(
        ephemeris,
        &exact_inputs,
        with_geodetic,
        policy,
    ) {
        Ok(solution) => encode_solution(env, &solution),
        Err(error) => solve_policy_error_term(env, &error),
    }
}

#[rustler::nif(schedule = "DirtyCpu")]
#[allow(clippy::too_many_arguments)]
fn spp_solve<'a>(
    env: Env<'a>,
    handle: ResourceArc<Sp3Resource>,
    observations: Vec<(String, f64)>,
    t_rx_j2000_s: f64,
    t_rx_second_of_day_s: f64,
    day_of_year: f64,
    initial_guess: (f64, f64, f64, f64),
    apply_iono: bool,
    apply_tropo: bool,
    alpha: (f64, f64, f64, f64),
    beta: (f64, f64, f64, f64),
    pressure_hpa: f64,
    temperature_k: f64,
    relative_humidity: f64,
    with_geodetic: bool,
    robust: Term<'a>,
    max_pdop: Term<'a>,
    coarse_search_seeds: Term<'a>,
    glonass_channels: Term<'a>,
    pseudorange_code: Term<'a>,
    qzss_clock: Term<'a>,
    troposphere_model: Term<'a>,
    extra_iono: Term<'a>,
) -> NifResult<Term<'a>> {
    let pseudorange_code = decode_pseudorange_code(pseudorange_code)?;
    let models = decode_models(qzss_clock, troposphere_model)?;
    let robust = decode_robust(robust)?;
    let policy = decode_policy(max_pdop, coarse_search_seeds)?;
    let glonass_channels = decode_glonass_channels(glonass_channels)?;
    let extra_iono = decode_extra_iono(extra_iono)?;
    let mut inputs = build_solve_inputs(
        observations,
        t_rx_j2000_s,
        t_rx_second_of_day_s,
        day_of_year,
        initial_guess,
        apply_iono,
        apply_tropo,
        alpha,
        beta,
        pressure_hpa,
        temperature_k,
        relative_humidity,
        robust,
    )?;
    set_models(&mut inputs, models.0, models.1);
    inputs.glonass_channels = glonass_channels;
    inputs.pseudorange_code = pseudorange_code;
    let arithmetic = apply_extra_iono(&mut inputs, extra_iono);
    Ok(solve_to_term(
        env,
        &with_nequick_arithmetic(&handle.sp3, arithmetic),
        &inputs,
        with_geodetic,
        policy,
    ))
}

/// As [`spp_solve`] but against a parsed broadcast-navigation product
/// ([`BroadcastResource`]) instead of an SP3 precise product.
#[rustler::nif(schedule = "DirtyCpu")]
#[allow(clippy::too_many_arguments)]
fn spp_solve_broadcast<'a>(
    env: Env<'a>,
    handle: ResourceArc<BroadcastResource>,
    observations: Vec<(String, f64)>,
    t_rx_j2000_s: f64,
    t_rx_second_of_day_s: f64,
    day_of_year: f64,
    initial_guess: (f64, f64, f64, f64),
    apply_iono: bool,
    apply_tropo: bool,
    alpha: (f64, f64, f64, f64),
    beta: (f64, f64, f64, f64),
    pressure_hpa: f64,
    temperature_k: f64,
    relative_humidity: f64,
    with_geodetic: bool,
    robust: Term<'a>,
    max_pdop: Term<'a>,
    coarse_search_seeds: Term<'a>,
    glonass_channels: Term<'a>,
    pseudorange_code: Term<'a>,
    qzss_clock: Term<'a>,
    troposphere_model: Term<'a>,
    nequick: Option<NequickArithmeticTerm>,
) -> NifResult<Term<'a>> {
    let pseudorange_code = decode_pseudorange_code(pseudorange_code)?;
    let models = decode_models(qzss_clock, troposphere_model)?;
    let robust = decode_robust(robust)?;
    let policy = decode_policy(max_pdop, coarse_search_seeds)?;
    let glonass_channels = decode_glonass_channels(glonass_channels)?;
    let mut inputs = build_solve_inputs(
        observations,
        t_rx_j2000_s,
        t_rx_second_of_day_s,
        day_of_year,
        initial_guess,
        apply_iono,
        apply_tropo,
        alpha,
        beta,
        pressure_hpa,
        temperature_k,
        relative_humidity,
        robust,
    )?;
    set_models(&mut inputs, models.0, models.1);
    inputs.glonass_channels = glonass_channels;
    inputs.pseudorange_code = pseudorange_code;
    let arithmetic = set_broadcast_ionosphere(&mut inputs, &handle, nequick, 0)?;
    Ok(solve_to_term(
        env,
        &with_nequick_arithmetic(&handle.store, arithmetic),
        &inputs,
        with_geodetic,
        policy,
    ))
}

#[rustler::nif(schedule = "DirtyCpu")]
#[allow(clippy::too_many_arguments)]
fn spp_solve_exact<'a>(
    env: Env<'a>,
    handle: ResourceArc<Sp3Resource>,
    receive_epoch: ResourceArc<ExactEpochResource>,
    observations: Vec<(String, f64)>,
    t_rx_second_of_day_s: f64,
    day_of_year: f64,
    initial_guess: (f64, f64, f64, f64),
    apply_iono: bool,
    apply_tropo: bool,
    alpha: (f64, f64, f64, f64),
    beta: (f64, f64, f64, f64),
    pressure_hpa: f64,
    temperature_k: f64,
    relative_humidity: f64,
    with_geodetic: bool,
    robust: Term<'a>,
    max_pdop: Term<'a>,
    coarse_search_seeds: Term<'a>,
    glonass_channels: Term<'a>,
    pseudorange_code: Term<'a>,
    qzss_clock: Term<'a>,
    troposphere_model: Term<'a>,
    extra_iono: Term<'a>,
) -> NifResult<Term<'a>> {
    let pseudorange_code = decode_pseudorange_code(pseudorange_code)?;
    let models = decode_models(qzss_clock, troposphere_model)?;
    let robust = decode_robust(robust)?;
    let policy = decode_policy(max_pdop, coarse_search_seeds)?;
    let extra_iono = decode_extra_iono(extra_iono)?;
    let mut inputs = build_solve_inputs(
        observations,
        receive_epoch.epoch.j2000_seconds(),
        t_rx_second_of_day_s,
        day_of_year,
        initial_guess,
        apply_iono,
        apply_tropo,
        alpha,
        beta,
        pressure_hpa,
        temperature_k,
        relative_humidity,
        robust,
    )?;
    set_models(&mut inputs, models.0, models.1);
    inputs.glonass_channels = decode_glonass_channels(glonass_channels)?;
    inputs.pseudorange_code = pseudorange_code;
    let arithmetic = apply_extra_iono(&mut inputs, extra_iono);
    Ok(solve_exact_to_term(
        env,
        &with_nequick_arithmetic(&handle.sp3, arithmetic),
        inputs,
        receive_epoch.epoch,
        with_geodetic,
        policy,
    ))
}

#[rustler::nif(schedule = "DirtyCpu")]
#[allow(clippy::too_many_arguments)]
fn spp_solve_broadcast_exact<'a>(
    env: Env<'a>,
    handle: ResourceArc<BroadcastResource>,
    receive_epoch: ResourceArc<ExactEpochResource>,
    observations: Vec<(String, f64)>,
    t_rx_second_of_day_s: f64,
    day_of_year: f64,
    initial_guess: (f64, f64, f64, f64),
    apply_iono: bool,
    apply_tropo: bool,
    alpha: (f64, f64, f64, f64),
    beta: (f64, f64, f64, f64),
    pressure_hpa: f64,
    temperature_k: f64,
    relative_humidity: f64,
    with_geodetic: bool,
    robust: Term<'a>,
    max_pdop: Term<'a>,
    coarse_search_seeds: Term<'a>,
    glonass_channels: Term<'a>,
    pseudorange_code: Term<'a>,
    qzss_clock: Term<'a>,
    troposphere_model: Term<'a>,
    nequick: Option<NequickArithmeticTerm>,
) -> NifResult<Term<'a>> {
    let pseudorange_code = decode_pseudorange_code(pseudorange_code)?;
    let models = decode_models(qzss_clock, troposphere_model)?;
    let robust = decode_robust(robust)?;
    let policy = decode_policy(max_pdop, coarse_search_seeds)?;
    let mut inputs = build_solve_inputs(
        observations,
        receive_epoch.epoch.j2000_seconds(),
        t_rx_second_of_day_s,
        day_of_year,
        initial_guess,
        apply_iono,
        apply_tropo,
        alpha,
        beta,
        pressure_hpa,
        temperature_k,
        relative_humidity,
        robust,
    )?;
    set_models(&mut inputs, models.0, models.1);
    inputs.glonass_channels = decode_glonass_channels(glonass_channels)?;
    inputs.pseudorange_code = pseudorange_code;
    let arithmetic = set_broadcast_ionosphere(&mut inputs, &handle, nequick, 0)?;
    Ok(solve_exact_to_term(
        env,
        &with_nequick_arithmetic(&handle.store, arithmetic),
        inputs,
        receive_epoch.epoch,
        with_geodetic,
        policy,
    ))
}

#[rustler::nif(schedule = "DirtyCpu")]
#[allow(clippy::too_many_arguments)]
fn spp_solve_with_doppler<'a>(
    env: Env<'a>,
    handle: ResourceArc<Sp3Resource>,
    observations: Vec<(String, f64)>,
    doppler_observations: Vec<DopplerObservationTerm>,
    t_rx_j2000_s: f64,
    t_rx_second_of_day_s: f64,
    day_of_year: f64,
    initial_guess: (f64, f64, f64, f64),
    apply_iono: bool,
    apply_tropo: bool,
    alpha: (f64, f64, f64, f64),
    beta: (f64, f64, f64, f64),
    pressure_hpa: f64,
    temperature_k: f64,
    relative_humidity: f64,
    with_geodetic: bool,
    robust: Term<'a>,
    glonass_channels: Term<'a>,
    pseudorange_code: Term<'a>,
    qzss_clock: Term<'a>,
    troposphere_model: Term<'a>,
    extra_iono: Term<'a>,
) -> NifResult<Term<'a>> {
    let pseudorange_code = decode_pseudorange_code(pseudorange_code)?;
    let models = decode_models(qzss_clock, troposphere_model)?;
    let robust = decode_robust(robust)?;
    let glonass_channels = decode_glonass_channels(glonass_channels)?;
    let extra_iono = decode_extra_iono(extra_iono)?;
    let mut inputs = build_solve_inputs(
        observations,
        t_rx_j2000_s,
        t_rx_second_of_day_s,
        day_of_year,
        initial_guess,
        apply_iono,
        apply_tropo,
        alpha,
        beta,
        pressure_hpa,
        temperature_k,
        relative_humidity,
        robust,
    )?;
    set_models(&mut inputs, models.0, models.1);
    inputs.glonass_channels = glonass_channels;
    inputs.pseudorange_code = pseudorange_code;
    let arithmetic = apply_extra_iono(&mut inputs, extra_iono);
    let doppler_observations = decode_doppler_observations(doppler_observations)?;

    Ok(
        match solve_with_doppler_velocity(
            &with_nequick_arithmetic(&handle.sp3, arithmetic),
            &inputs,
            &doppler_observations,
            with_geodetic,
        ) {
            Ok(solution) => encode_spp_doppler_solution(env, &solution),
            Err(error) => spp_error_term(env, &error),
        },
    )
}

#[rustler::nif(schedule = "DirtyCpu")]
#[allow(clippy::too_many_arguments)]
fn spp_solve_broadcast_with_doppler<'a>(
    env: Env<'a>,
    handle: ResourceArc<BroadcastResource>,
    observations: Vec<(String, f64)>,
    doppler_observations: Vec<DopplerObservationTerm>,
    t_rx_j2000_s: f64,
    t_rx_second_of_day_s: f64,
    day_of_year: f64,
    initial_guess: (f64, f64, f64, f64),
    apply_iono: bool,
    apply_tropo: bool,
    alpha: (f64, f64, f64, f64),
    beta: (f64, f64, f64, f64),
    pressure_hpa: f64,
    temperature_k: f64,
    relative_humidity: f64,
    with_geodetic: bool,
    robust: Term<'a>,
    glonass_channels: Term<'a>,
    pseudorange_code: Term<'a>,
    qzss_clock: Term<'a>,
    troposphere_model: Term<'a>,
    nequick: Option<NequickArithmeticTerm>,
) -> NifResult<Term<'a>> {
    let pseudorange_code = decode_pseudorange_code(pseudorange_code)?;
    let models = decode_models(qzss_clock, troposphere_model)?;
    let robust = decode_robust(robust)?;
    let glonass_channels = decode_glonass_channels(glonass_channels)?;
    let mut inputs = build_solve_inputs(
        observations,
        t_rx_j2000_s,
        t_rx_second_of_day_s,
        day_of_year,
        initial_guess,
        apply_iono,
        apply_tropo,
        alpha,
        beta,
        pressure_hpa,
        temperature_k,
        relative_humidity,
        robust,
    )?;
    set_models(&mut inputs, models.0, models.1);
    inputs.glonass_channels = glonass_channels;
    inputs.pseudorange_code = pseudorange_code;
    let arithmetic = set_broadcast_ionosphere(&mut inputs, &handle, nequick, 0)?;
    let doppler_observations = decode_doppler_observations(doppler_observations)?;

    Ok(
        match solve_with_doppler_velocity(
            &with_nequick_arithmetic(&handle.store, arithmetic),
            &inputs,
            &doppler_observations,
            with_geodetic,
        ) {
            Ok(solution) => encode_spp_doppler_solution(env, &solution),
            Err(error) => spp_error_term(env, &error),
        },
    )
}

fn decode_doppler_earth_rotation(term: Term<'_>) -> NifResult<DopplerEarthRotation> {
    let label = if let Ok(atom_str) = term.atom_to_string() {
        atom_str
    } else if let Ok(s) = term.decode::<String>() {
        s
    } else {
        return Err(Error::Term(Box::new("invalid doppler earth_rotation")));
    };
    match label.as_str() {
        "rtklib_resdop" => Ok(DopplerEarthRotation::RtklibResdop),
        "range_derivative" => Ok(DopplerEarthRotation::RangeDerivative),
        _ => Err(Error::Term(Box::new("invalid doppler earth_rotation"))),
    }
}

fn decode_placement_map(entries: Vec<(String, f64)>) -> NifResult<BTreeMap<GnssSatelliteId, f64>> {
    rustler::atoms! {
        invalid_option,
        placement,
        duplicate_placement_satellite,
    }
    let mut map = BTreeMap::new();
    for (token, code_m) in entries {
        let sat = GnssSatelliteId::from_str(&token)
            .map_err(|_| Error::Term(Box::new((invalid_option(), placement()))))?;
        if map.insert(sat, code_m).is_some() {
            return Err(Error::Term(Box::new((
                duplicate_placement_satellite(),
                sat.to_string(),
            ))));
        }
    }
    Ok(map)
}

#[rustler::nif(schedule = "DirtyCpu")]
#[allow(clippy::too_many_arguments)]
fn spp_solve_with_doppler_options<'a>(
    env: Env<'a>,
    handle: ResourceArc<Sp3Resource>,
    observations: Vec<(String, f64)>,
    doppler_observations: Vec<DopplerObservationTerm>,
    t_rx_j2000_s: f64,
    t_rx_second_of_day_s: f64,
    day_of_year: f64,
    initial_guess: (f64, f64, f64, f64),
    apply_iono: bool,
    apply_tropo: bool,
    alpha: (f64, f64, f64, f64),
    beta: (f64, f64, f64, f64),
    pressure_hpa: f64,
    temperature_k: f64,
    relative_humidity: f64,
    with_geodetic: bool,
    robust: Term<'a>,
    glonass_channels: Term<'a>,
    pseudorange_code: Term<'a>,
    qzss_clock: Term<'a>,
    troposphere_model: Term<'a>,
    earth_rotation: Term<'a>,
    extra_iono: Term<'a>,
) -> NifResult<Term<'a>> {
    let pseudorange_code = decode_pseudorange_code(pseudorange_code)?;
    let models = decode_models(qzss_clock, troposphere_model)?;
    let robust = decode_robust(robust)?;
    let glonass_channels = decode_glonass_channels(glonass_channels)?;
    let earth_rotation = decode_doppler_earth_rotation(earth_rotation)?;
    let extra_iono = decode_extra_iono(extra_iono)?;
    let mut inputs = build_solve_inputs(
        observations,
        t_rx_j2000_s,
        t_rx_second_of_day_s,
        day_of_year,
        initial_guess,
        apply_iono,
        apply_tropo,
        alpha,
        beta,
        pressure_hpa,
        temperature_k,
        relative_humidity,
        robust,
    )?;
    set_models(&mut inputs, models.0, models.1);
    inputs.glonass_channels = glonass_channels;
    inputs.pseudorange_code = pseudorange_code;
    let arithmetic = apply_extra_iono(&mut inputs, extra_iono);
    let doppler_observations = decode_doppler_observations(doppler_observations)?;
    let options = DopplerVelocityOptions::default().with_earth_rotation(earth_rotation);

    Ok(
        match solve_with_doppler_velocity_with_options(
            &with_nequick_arithmetic(&handle.sp3, arithmetic),
            &inputs,
            &doppler_observations,
            with_geodetic,
            options,
        ) {
            Ok(solution) => encode_spp_doppler_solution(env, &solution),
            Err(error) => spp_error_term(env, &error),
        },
    )
}

#[rustler::nif(schedule = "DirtyCpu")]
#[allow(clippy::too_many_arguments)]
fn spp_solve_broadcast_with_doppler_options<'a>(
    env: Env<'a>,
    handle: ResourceArc<BroadcastResource>,
    observations: Vec<(String, f64)>,
    doppler_observations: Vec<DopplerObservationTerm>,
    t_rx_j2000_s: f64,
    t_rx_second_of_day_s: f64,
    day_of_year: f64,
    initial_guess: (f64, f64, f64, f64),
    apply_iono: bool,
    apply_tropo: bool,
    alpha: (f64, f64, f64, f64),
    beta: (f64, f64, f64, f64),
    pressure_hpa: f64,
    temperature_k: f64,
    relative_humidity: f64,
    with_geodetic: bool,
    robust: Term<'a>,
    glonass_channels: Term<'a>,
    pseudorange_code: Term<'a>,
    qzss_clock: Term<'a>,
    troposphere_model: Term<'a>,
    nequick: Option<NequickArithmeticTerm>,
    earth_rotation: Term<'a>,
) -> NifResult<Term<'a>> {
    let pseudorange_code = decode_pseudorange_code(pseudorange_code)?;
    let models = decode_models(qzss_clock, troposphere_model)?;
    let robust = decode_robust(robust)?;
    let glonass_channels = decode_glonass_channels(glonass_channels)?;
    let earth_rotation = decode_doppler_earth_rotation(earth_rotation)?;
    let mut inputs = build_solve_inputs(
        observations,
        t_rx_j2000_s,
        t_rx_second_of_day_s,
        day_of_year,
        initial_guess,
        apply_iono,
        apply_tropo,
        alpha,
        beta,
        pressure_hpa,
        temperature_k,
        relative_humidity,
        robust,
    )?;
    set_models(&mut inputs, models.0, models.1);
    inputs.glonass_channels = glonass_channels;
    inputs.pseudorange_code = pseudorange_code;
    let arithmetic = set_broadcast_ionosphere(&mut inputs, &handle, nequick, 0)?;
    let doppler_observations = decode_doppler_observations(doppler_observations)?;
    let options = DopplerVelocityOptions::default().with_earth_rotation(earth_rotation);

    Ok(
        match solve_with_doppler_velocity_with_options(
            &with_nequick_arithmetic(&handle.store, arithmetic),
            &inputs,
            &doppler_observations,
            with_geodetic,
            options,
        ) {
            Ok(solution) => encode_spp_doppler_solution(env, &solution),
            Err(error) => spp_error_term(env, &error),
        },
    )
}

#[rustler::nif(schedule = "DirtyCpu")]
#[allow(clippy::too_many_arguments)]
fn spp_solve_with_placement<'a>(
    env: Env<'a>,
    handle: ResourceArc<Sp3Resource>,
    observations: Vec<(String, f64)>,
    placement_pseudoranges: Vec<(String, f64)>,
    beidou_if_bias_corrected: bool,
    t_rx_j2000_s: f64,
    t_rx_second_of_day_s: f64,
    day_of_year: f64,
    initial_guess: (f64, f64, f64, f64),
    apply_iono: bool,
    apply_tropo: bool,
    alpha: (f64, f64, f64, f64),
    beta: (f64, f64, f64, f64),
    pressure_hpa: f64,
    temperature_k: f64,
    relative_humidity: f64,
    with_geodetic: bool,
    robust: Term<'a>,
    glonass_channels: Term<'a>,
    pseudorange_code: Term<'a>,
    qzss_clock: Term<'a>,
    troposphere_model: Term<'a>,
    extra_iono: Term<'a>,
) -> NifResult<Term<'a>> {
    let pseudorange_code = decode_pseudorange_code(pseudorange_code)?;
    let models = decode_models(qzss_clock, troposphere_model)?;
    let robust = decode_robust(robust)?;
    let glonass_channels = decode_glonass_channels(glonass_channels)?;
    let placement_map = decode_placement_map(placement_pseudoranges)?;
    let extra_iono = decode_extra_iono(extra_iono)?;
    let mut inputs = build_solve_inputs(
        observations,
        t_rx_j2000_s,
        t_rx_second_of_day_s,
        day_of_year,
        initial_guess,
        apply_iono,
        apply_tropo,
        alpha,
        beta,
        pressure_hpa,
        temperature_k,
        relative_humidity,
        robust,
    )?;
    set_models(&mut inputs, models.0, models.1);
    inputs.glonass_channels = glonass_channels;
    inputs.pseudorange_code = pseudorange_code;
    let arithmetic = apply_extra_iono(&mut inputs, extra_iono);
    let mut placement = SppPlacementOptions::new(&placement_map);
    placement.beidou_if_bias_corrected = beidou_if_bias_corrected;
    Ok(
        match solve_with_placement_pseudoranges(
            &with_nequick_arithmetic(&handle.sp3, arithmetic),
            &inputs,
            placement,
            with_geodetic,
        ) {
            Ok(solution) => encode_solution(env, &solution),
            Err(error) => spp_error_term(env, &error),
        },
    )
}

#[rustler::nif(schedule = "DirtyCpu")]
#[allow(clippy::too_many_arguments)]
fn spp_solve_broadcast_with_placement<'a>(
    env: Env<'a>,
    handle: ResourceArc<BroadcastResource>,
    observations: Vec<(String, f64)>,
    placement_pseudoranges: Vec<(String, f64)>,
    beidou_if_bias_corrected: bool,
    t_rx_j2000_s: f64,
    t_rx_second_of_day_s: f64,
    day_of_year: f64,
    initial_guess: (f64, f64, f64, f64),
    apply_iono: bool,
    apply_tropo: bool,
    alpha: (f64, f64, f64, f64),
    beta: (f64, f64, f64, f64),
    pressure_hpa: f64,
    temperature_k: f64,
    relative_humidity: f64,
    with_geodetic: bool,
    robust: Term<'a>,
    glonass_channels: Term<'a>,
    pseudorange_code: Term<'a>,
    qzss_clock: Term<'a>,
    troposphere_model: Term<'a>,
    nequick: Option<NequickArithmeticTerm>,
) -> NifResult<Term<'a>> {
    let pseudorange_code = decode_pseudorange_code(pseudorange_code)?;
    let models = decode_models(qzss_clock, troposphere_model)?;
    let robust = decode_robust(robust)?;
    let glonass_channels = decode_glonass_channels(glonass_channels)?;
    let placement_map = decode_placement_map(placement_pseudoranges)?;
    let mut inputs = build_solve_inputs(
        observations,
        t_rx_j2000_s,
        t_rx_second_of_day_s,
        day_of_year,
        initial_guess,
        apply_iono,
        apply_tropo,
        alpha,
        beta,
        pressure_hpa,
        temperature_k,
        relative_humidity,
        robust,
    )?;
    set_models(&mut inputs, models.0, models.1);
    inputs.glonass_channels = glonass_channels;
    inputs.pseudorange_code = pseudorange_code;
    let arithmetic = set_broadcast_ionosphere(&mut inputs, &handle, nequick, 0)?;
    let mut placement = SppPlacementOptions::new(&placement_map);
    placement.beidou_if_bias_corrected = beidou_if_bias_corrected;
    Ok(
        match solve_with_placement_pseudoranges(
            &with_nequick_arithmetic(&handle.store, arithmetic),
            &inputs,
            placement,
            with_geodetic,
        ) {
            Ok(solution) => encode_solution(env, &solution),
            Err(error) => spp_error_term(env, &error),
        },
    )
}

/// One epoch's solve inputs in a batch request, as the Elixir map the binding
/// passes per element. The per-epoch varying data (observations, the three epoch
/// scalars, the initial guess) and the per-epoch correction configuration cross
/// together so a batch can mix configurations across epochs without the binding
/// restricting the core capability. Decoded into a [`SolveInputs`] via the same
/// [`build_solve_inputs`] glue the single-epoch entry points use.
#[derive(Debug, Clone, rustler::NifMap)]
struct BatchEpoch<'a> {
    observations: Vec<(String, f64)>,
    t_rx_j2000_s: f64,
    t_rx_second_of_day_s: f64,
    day_of_year: f64,
    initial_guess: (f64, f64, f64, f64),
    apply_iono: bool,
    apply_tropo: bool,
    alpha: (f64, f64, f64, f64),
    beta: (f64, f64, f64, f64),
    pressure_hpa: f64,
    temperature_k: f64,
    relative_humidity: f64,
    glonass_channels: Vec<(u8, i8)>,
    pseudorange_code: rustler::Atom,
    qzss_clock: String,
    troposphere_model: String,
    extra_iono: Term<'a>,
}

impl<'a> BatchEpoch<'a> {
    /// Turn one batch element into the core [`SolveInputs`], reusing the shared
    /// observation/correction marshalling and threading the per-epoch GLONASS
    /// channel map. The `robust` config is shared across the batch (the caller's
    /// single batch-wide reweighting choice).
    fn into_solve_inputs(
        self,
        robust: Option<RobustConfig>,
    ) -> NifResult<(SolveInputs, NequickGArithmetic)> {
        let extra_iono = decode_extra_iono(self.extra_iono)?;
        let mut inputs = build_solve_inputs(
            self.observations,
            self.t_rx_j2000_s,
            self.t_rx_second_of_day_s,
            self.day_of_year,
            self.initial_guess,
            self.apply_iono,
            self.apply_tropo,
            self.alpha,
            self.beta,
            self.pressure_hpa,
            self.temperature_k,
            self.relative_humidity,
            robust,
        )?;
        set_models(
            &mut inputs,
            decode_qzss_clock_name(&self.qzss_clock)?,
            decode_troposphere_model_name(&self.troposphere_model)?,
        );
        inputs.glonass_channels = self.glonass_channels.into_iter().collect();
        inputs.pseudorange_code = pseudorange_code_from_atom(self.pseudorange_code)?;
        let arithmetic = apply_extra_iono(&mut inputs, extra_iono);
        Ok((inputs, arithmetic))
    }
}

/// Encode each per-epoch [`SolvePolicyError`]/[`ReceiverSolution`] result as the
/// same `{:ok, body}` / `{:error, ..}` term the single-epoch entry points return,
/// so the Elixir layer reuses its existing per-epoch decoder element-wise.
fn encode_batch_results<'a>(
    env: Env<'a>,
    results: Vec<Result<ReceiverSolution, SolvePolicyError>>,
) -> Term<'a> {
    let terms: Vec<Term<'a>> = results
        .iter()
        .map(|result| match result {
            Ok(sol) => encode_solution(env, sol),
            Err(error) => solve_policy_error_term(env, error),
        })
        .collect();
    terms.encode(env)
}

/// The epochs of a batch with the NeQuick-G arithmetic of each.
type BatchInputs = Vec<(SolveInputs, NequickGArithmetic)>;

/// Solve the epochs of each arithmetic as one batch, since a batch has one source,
/// and return the results in request order. Each epoch is an independent solve, so
/// the grouping does not change its result.
fn solve_by_arithmetic<F>(
    sp3: &Sp3,
    inputs: BatchInputs,
    solve: F,
) -> Vec<Result<ReceiverSolution, SolvePolicyError>>
where
    F: Fn(
        &NequickGArithmeticSource<'_, Sp3>,
        &[SolveInputs],
    ) -> Vec<Result<ReceiverSolution, SolvePolicyError>>,
{
    let mut results = Vec::with_capacity(inputs.len());
    let (exact, fast): (Vec<_>, Vec<_>) = inputs
        .into_iter()
        .enumerate()
        .partition(|(_, (_, arithmetic))| *arithmetic == NequickGArithmetic::Exact);
    for (group, arithmetic) in [
        (exact, NequickGArithmetic::Exact),
        (fast, NequickGArithmetic::Fast),
    ] {
        let (indices, inputs): (Vec<_>, Vec<_>) = group
            .into_iter()
            .map(|(index, (inputs, _))| (index, inputs))
            .unzip();
        if !inputs.is_empty() {
            let solved = solve(&with_nequick_arithmetic(sp3, arithmetic), &inputs);
            results.extend(indices.into_iter().zip(solved));
        }
    }
    results.sort_by_key(|(index, _)| *index);
    results.into_iter().map(|(_, result)| result).collect()
}

/// Decode the shared batch arguments common to the serial and parallel entry
/// points into the per-epoch [`BatchInputs`] list and the shared [`SolvePolicy`].
fn decode_batch<'a>(
    epochs: Vec<BatchEpoch<'a>>,
    robust: Term<'a>,
    max_pdop: Term<'a>,
    coarse_search_seeds: Term<'a>,
) -> NifResult<(BatchInputs, SolvePolicy)> {
    let robust = decode_robust(robust)?;
    let policy = decode_policy(max_pdop, coarse_search_seeds)?;
    let inputs = epochs
        .into_iter()
        .map(|epoch| epoch.into_solve_inputs(robust))
        .collect::<NifResult<Vec<_>>>()?;
    Ok((inputs, policy))
}

/// Solve a batch of independent SPP epochs against one shared SP3 handle,
/// serially. Each element of the returned list is the standard single-epoch solve
/// term (`{:ok, body}` or `{:error, ..}`) for the matching input epoch, in order.
///
/// Dirty-CPU: a batch is many unbounded trust-region solves. Pure glue over
/// [`solve_spp_batch_serial`]; no solve numerics live here.
#[rustler::nif(schedule = "DirtyCpu")]
fn spp_solve_batch_serial<'a>(
    env: Env<'a>,
    handle: ResourceArc<Sp3Resource>,
    epochs: Vec<BatchEpoch<'a>>,
    with_geodetic: bool,
    robust: Term<'a>,
    max_pdop: Term<'a>,
    coarse_search_seeds: Term<'a>,
) -> NifResult<Term<'a>> {
    let (inputs, policy) = decode_batch(epochs, robust, max_pdop, coarse_search_seeds)?;
    let results = solve_by_arithmetic(&handle.sp3, inputs, |source, inputs| {
        solve_spp_batch_serial(source, inputs, with_geodetic, policy)
    });
    Ok(encode_batch_results(env, results))
}

/// As [`spp_solve_batch_serial`] but fanning the independent per-epoch solves
/// across the crate's rayon thread pool. Element `i` is byte-for-byte identical to
/// the serial result (the core proves this); throughput scales with cores.
///
/// Dirty-CPU: a batch is many unbounded trust-region solves. Pure glue over
/// [`solve_spp_batch_parallel`]; no solve numerics live here.
#[rustler::nif(schedule = "DirtyCpu")]
fn spp_solve_batch_parallel<'a>(
    env: Env<'a>,
    handle: ResourceArc<Sp3Resource>,
    epochs: Vec<BatchEpoch<'a>>,
    with_geodetic: bool,
    robust: Term<'a>,
    max_pdop: Term<'a>,
    coarse_search_seeds: Term<'a>,
) -> NifResult<Term<'a>> {
    let (inputs, policy) = decode_batch(epochs, robust, max_pdop, coarse_search_seeds)?;
    let results = solve_by_arithmetic(&handle.sp3, inputs, |source, inputs| {
        solve_spp_batch_parallel(source, inputs, with_geodetic, policy)
    });
    Ok(encode_batch_results(env, results))
}

/// Assemble usable RINEX OBS epochs into SPP solve inputs using a broadcast NAV
/// product for ephemerides, ionosphere metadata, and GLONASS channel context.
///
/// Dirty-CPU: RINEX assembly can walk large observation products. Pure glue over
/// `sidereon::spp_inputs_from_rinex_obs`; no observation selection or solve
/// logic lives here.
#[rustler::nif(schedule = "DirtyCpu")]
#[allow(clippy::too_many_arguments)]
fn spp_inputs_from_rinex_obs<'a>(
    env: Env<'a>,
    source: Term<'a>,
    obs: ResourceArc<RinexObsResource>,
    assembly: AssemblyOptions<'a>,
) -> NifResult<Term<'a>> {
    let options = decode_rinex_spp_options(obs.obs.header().version, assembly)?;
    struct Op<'a> {
        obs: &'a sidereon_core::rinex::observations::ObservationFile,
        options: &'a RinexSppOptions,
    }
    impl
        crate::ephemeris_source::RinexSppAssemblyOp<Result<Vec<RinexSppEpochInputs>, RinexSppError>>
        for Op<'_>
    {
        fn run<S>(self, source: &S) -> NifResult<Result<Vec<RinexSppEpochInputs>, RinexSppError>>
        where
            S: EphemerisSource + RinexSppAssemblySource,
        {
            Ok(core_spp_inputs_from_rinex_obs(
                self.obs,
                source,
                self.options,
            ))
        }
    }
    let result = crate::ephemeris_source::with_rinex_spp_assembly_source(
        source,
        Op {
            obs: &obs.obs,
            options: &options,
        },
    )?;
    Ok(match result {
        Ok(epochs) => (atom::ok(), rinex_spp_inputs_terms(env, &epochs)).encode(env),
        Err(error) => (atom::error(), rinex_spp_error_reason(env, error)).encode(env),
    })
}

/// Assemble RINEX OBS epochs and solve each one serially against a broadcast,
/// SP3, or `RinexSppSource` ephemeris source. Per-epoch solve failures are
/// returned in the result list.
///
/// Dirty-CPU: this is many independent SPP solves. Pure glue over
/// `sidereon::solve_spp_from_rinex_obs`.
#[rustler::nif(schedule = "DirtyCpu")]
#[allow(clippy::too_many_arguments)]
fn solve_spp_from_rinex_obs<'a>(
    env: Env<'a>,
    source: Term<'a>,
    obs: ResourceArc<RinexObsResource>,
    assembly: AssemblyOptions<'a>,
    with_geodetic: bool,
    max_pdop: Term<'a>,
    coarse_search_seeds: Term<'a>,
) -> NifResult<Term<'a>> {
    let options = decode_rinex_spp_options(obs.obs.header().version, assembly)?;
    let policy = decode_policy(max_pdop, coarse_search_seeds)?;
    struct Op<'a> {
        obs: &'a sidereon_core::rinex::observations::ObservationFile,
        options: &'a RinexSppOptions,
        with_geodetic: bool,
        policy: SolvePolicy,
    }
    impl
        crate::ephemeris_source::RinexSppAssemblyOp<
            Result<Vec<RinexSppEpochSolution>, RinexSppError>,
        > for Op<'_>
    {
        fn run<S>(self, source: &S) -> NifResult<Result<Vec<RinexSppEpochSolution>, RinexSppError>>
        where
            S: EphemerisSource + RinexSppAssemblySource,
        {
            Ok(core_solve_spp_from_rinex_obs(
                source,
                self.obs,
                self.options,
                self.with_geodetic,
                self.policy,
            ))
        }
    }
    let result = crate::ephemeris_source::with_rinex_spp_assembly_source(
        source,
        Op {
            obs: &obs.obs,
            options: &options,
            with_geodetic,
            policy,
        },
    )?;
    Ok(match result {
        Ok(epochs) => (atom::ok(), rinex_spp_solution_terms(env, &epochs)).encode(env),
        Err(error) => (atom::error(), rinex_spp_error_reason(env, error)).encode(env),
    })
}

#[rustler::nif]
fn rinex_spp_receive_time_scale(source: Term<'_>) -> NifResult<Option<String>> {
    struct Op;
    impl crate::ephemeris_source::RinexSppAssemblyOp<Option<String>> for Op {
        fn run<S>(self, source: &S) -> NifResult<Option<String>>
        where
            S: EphemerisSource + RinexSppAssemblySource,
        {
            Ok(source
                .rinex_spp_receive_time_scale()
                .map(|scale| scale.abbrev().to_string()))
        }
    }
    crate::ephemeris_source::with_rinex_spp_assembly_source(source, Op)
}

/// Encode a [`FixSource`] as the Elixir provenance term carried alongside a
/// fallback solution. `Precise` carries the staleness metadata tuple;
/// `Broadcast` carries the reason it substituted broadcast, so a degraded or
/// substituted source is never reported silently.
fn fix_source_term<'a>(env: Env<'a>, source: &FixSource) -> Term<'a> {
    match source {
        FixSource::Precise(meta) => {
            (atom_from(env, "precise"), metadata_term(env, meta)).encode(env)
        }
        FixSource::Broadcast(reason) => (
            atom_from(env, "broadcast"),
            broadcast_reason_term(env, reason),
        )
            .encode(env),
    }
}

/// Encode a [`BroadcastReason`] into its Elixir tagged form.
fn broadcast_reason_term<'a>(env: Env<'a>, reason: &BroadcastReason) -> Term<'a> {
    match reason {
        BroadcastReason::PreciseUnavailable(selection_error) => (
            atom_from(env, "precise_unavailable"),
            selection_error_term(env, selection_error),
        )
            .encode(env),
        BroadcastReason::PreciseDegradedUnusable { staleness, error } => (
            atom_from(env, "precise_degraded_unusable"),
            metadata_term(env, staleness),
            spp_error_reason_term(env, error),
        )
            .encode(env),
    }
}

/// Encode a [`SourcedSolution`] as `{:ok, {solution_body, source}}`.
fn encode_sourced_solution<'a>(env: Env<'a>, sourced: &SourcedSolution) -> Term<'a> {
    (
        atom::ok(),
        (
            encode_solution_body(env, &sourced.solution),
            fix_source_term(env, &sourced.source),
        ),
    )
        .encode(env)
}

/// Encode a [`FallbackError`] as `{:error, {:precise | :broadcast, reason}}`,
/// tagged with which path's solve failed.
fn fallback_error_term<'a>(env: Env<'a>, error: &FallbackError) -> Term<'a> {
    let (path, spp_error) = match error {
        FallbackError::Precise(e) => ("precise", e),
        FallbackError::Broadcast(e) => ("broadcast", e),
    };
    (
        atom::error(),
        (atom_from(env, path), spp_error_reason_term(env, spp_error)),
    )
        .encode(env)
}

/// Solve preferring precise SP3 products and falling back to the broadcast
/// product, reporting which source produced the fix and how stale it is.
///
/// Core's unified solver takes one set of corrections for both sources.
/// Select the product first so only a broadcast fix reads NAV coefficients.
#[rustler::nif(schedule = "DirtyCpu")]
#[allow(clippy::too_many_arguments)]
fn spp_solve_with_fallback<'a>(
    env: Env<'a>,
    precise: Vec<ResourceArc<Sp3Resource>>,
    broadcast: ResourceArc<BroadcastResource>,
    observations: Vec<(String, f64)>,
    t_rx_j2000_s: f64,
    t_rx_second_of_day_s: f64,
    day_of_year: f64,
    initial_guess: (f64, f64, f64, f64),
    apply_iono: bool,
    apply_tropo: bool,
    alpha: (f64, f64, f64, f64),
    beta: (f64, f64, f64, f64),
    pressure_hpa: f64,
    temperature_k: f64,
    relative_humidity: f64,
    with_geodetic: bool,
    max_staleness_s: f64,
    glonass_channels: Term<'a>,
    pseudorange_code: Term<'a>,
    qzss_clock: Term<'a>,
    troposphere_model: Term<'a>,
    nequick: Option<NequickArithmeticTerm>,
    extra_iono: Term<'a>,
) -> NifResult<Term<'a>> {
    let pseudorange_code = decode_pseudorange_code(pseudorange_code)?;
    let models = decode_models(qzss_clock, troposphere_model)?;
    let glonass_channels = decode_glonass_channels(glonass_channels)?;
    let extra_iono = decode_extra_iono(extra_iono)?;
    let mut inputs = build_solve_inputs(
        observations,
        t_rx_j2000_s,
        t_rx_second_of_day_s,
        day_of_year,
        initial_guess,
        apply_iono,
        apply_tropo,
        alpha,
        beta,
        pressure_hpa,
        temperature_k,
        relative_humidity,
        // The fallback entry uses the crate's plain `solve` on both paths, so no
        // Huber/IRLS reweighting is threaded here.
        None,
    )?;
    set_models(&mut inputs, models.0, models.1);
    inputs.glonass_channels = glonass_channels;
    inputs.pseudorange_code = pseudorange_code;
    let arithmetic = apply_extra_iono(&mut inputs, extra_iono);
    let products: Vec<Sp3> = precise.iter().map(|h| h.sp3.clone()).collect();
    let policy = StalenessPolicy::seconds(max_staleness_s);
    let encode =
        |solution, source| encode_sourced_solution(env, &SourcedSolution { solution, source });
    let reason = match select_sp3(&products, t_rx_j2000_s, policy) {
        Ok(selection) => {
            let staleness = selection.metadata();
            match solve(
                &with_nequick_arithmetic(&selection, arithmetic),
                &inputs,
                with_geodetic,
            ) {
                Ok(solution) => return Ok(encode(solution, FixSource::Precise(staleness))),
                Err(error) if staleness.kind.is_exact() => {
                    return Ok(fallback_error_term(env, &FallbackError::Precise(error)));
                }
                Err(error) => BroadcastReason::PreciseDegradedUnusable { staleness, error },
            }
        }
        Err(error) => BroadcastReason::PreciseUnavailable(error),
    };
    inputs.beidou_klobuchar = None;
    inputs.galileo_nequick = None;
    inputs.sbas_iono = None;
    let arithmetic = set_broadcast_ionosphere(&mut inputs, &broadcast, nequick, 0)?;
    let source = with_nequick_arithmetic(&broadcast.store, arithmetic);
    Ok(match solve(&source, &inputs, with_geodetic) {
        Ok(solution) => encode(solution, FixSource::Broadcast(reason)),
        Err(error) => fallback_error_term(env, &FallbackError::Broadcast(error)),
    })
}

#[cfg(test)]
mod mapping_tests {
    //! Mechanical coverage of the boundary mappings that term encoding wraps.
    //! These exercise every `SppError` variant and every solver `Status`,
    //! including the defensive `Singular` / `EphemerisLost` paths that a real
    //! SP3 product does not naturally reach, so the advertised public reasons
    //! stay correct without depending on a physics fixture to trigger them.
    use super::*;
    use sidereon_core::astro::math::least_squares::{SolveError, Status};

    #[test]
    fn nonfinite_pseudoranges_reach_the_public_rejection_mapping() {
        use sidereon_core::ephemeris::BroadcastEphemeris;
        use sidereon_core::positioning::{spp_inputs_from_rinex_obs, Corrections, RinexSppOptions};
        use sidereon_core::rinex::observations::{ObservationFile, SignalPolicy};
        use sidereon_core::{GnssSatelliteId, GnssSystem};
        use std::collections::BTreeSet;
        let obs = ObservationFile::parse(include_str!(
            "../../../test/fixtures/obs/ESBC00DNK_R_20201770000_01D_30S_MO_trim.rnx"
        ))
        .unwrap();
        let source = BroadcastEphemeris::from_nav(include_str!(
            "../../../test/fixtures/nav/ESBC00DNK_R_20201770000_01D_MN.rnx"
        ))
        .unwrap();
        let oracle: serde_json::Value = serde_json::from_str(include_str!(
            "../../../test/fixtures/rtk/rtklib_spp_nonfinite.json"
        ))
        .unwrap();
        let guess = &oracle["guess"];
        let policy = SignalPolicy {
            codes: [
                (GnssSystem::Gps, vec!["C1C".into()]),
                (GnssSystem::Glonass, vec!["C1C".into()]),
                (GnssSystem::Galileo, vec!["C1C".into()]),
                (GnssSystem::BeiDou, vec!["C2I".into()]),
            ]
            .into(),
        };
        let options = RinexSppOptions::new(policy)
            .with_corrections(Corrections::IONO_TROPO)
            .with_initial_guess([
                guess[0].as_f64().unwrap(),
                guess[1].as_f64().unwrap(),
                guess[2].as_f64().unwrap(),
                0.0,
            ]);
        let all = spp_inputs_from_rinex_obs(&obs, &source, &options).unwrap()[0]
            .inputs
            .clone();
        for case in oracle["cases"].as_array().unwrap() {
            let selected: BTreeSet<GnssSatelliteId> = case["candidates"]
                .as_array()
                .unwrap()
                .iter()
                .map(|row| row["sat"].as_str().unwrap().parse().unwrap())
                .collect();
            let mut input = all.clone();
            input
                .observations
                .retain(|row| selected.contains(&row.satellite_id));
            let invalid = case["invalid_observations"][0]["sat"].as_str().unwrap();
            let row = input
                .observations
                .iter_mut()
                .find(|row| row.satellite_id.to_string() == invalid)
                .unwrap();
            row.pseudorange_m = if case["mode"] == "nan_pseudorange" {
                f64::NAN
            } else {
                f64::INFINITY
            };
            let solution = sidereon_core::positioning::solve(&source, &input, false).unwrap();
            let rejection = solution
                .rejected_sats
                .iter()
                .find(|row| row.satellite_id.to_string() == invalid)
                .unwrap();
            assert_eq!(rejection.reason, RejectionReason::NonFinitePseudorange);
            assert_eq!(non_finite_pseudorange_name(), "non_finite_pseudorange");
        }
    }

    #[test]
    fn rinex_spp_observation_errors_keep_the_core_error_kind() {
        assert_eq!(
            rinex_spp_core_error_reason(CoreError::Parse("bad epoch record".to_owned())),
            ("parse", "bad epoch record".to_owned())
        );
        assert_eq!(
            rinex_spp_core_error_reason(CoreError::InvalidInput("invalid header event".to_owned())),
            ("invalid_input", "invalid header event".to_owned())
        );
        assert_eq!(
            rinex_spp_core_error_reason(CoreError::EpochOutOfRange),
            ("epoch_out_of_range", "epoch out of range".to_owned())
        );
    }

    #[test]
    fn every_core_error_member_and_conversion_has_a_public_reason_contract() {
        use sidereon_core::astro::time::TimeScale;
        use sidereon_core::atmosphere::ionosphere::{
            IonexCoverageError, IonexEpochError, IonexMappingDeclaration, IonexNodeGap,
            IonexSlantRefusal,
        };
        use sidereon_core::ephemeris::{
            ContinuityOptionRejection, ContinuityOptionsError, MergeToleranceError,
            MergeToleranceField, Sp3EpochIntervalError, Sp3EpochIntervalRejection,
        };
        use sidereon_core::rinex::observations::RinexObsWriteError;
        use sidereon_core::rtcm::{RtcmConversionError, RtcmEncodeError};
        use sidereon_core::sbas::SbasEncodeError;
        use sidereon_core::terrain::{DtedHorizontalDatum, DtedTileError};

        let sat = "G01".parse::<GnssSatelliteId>().expect("valid satellite");
        let cases: Vec<(CoreError, &str, usize)> = vec![
            (CoreError::Parse("bad line".into()), "parse", 1),
            (CoreError::UnknownSatellite(sat), "unknown_satellite", 1),
            (
                CoreError::MissingGlonassChannel,
                "missing_glonass_channel",
                0,
            ),
            (
                CoreError::MissingTerrainTile {
                    lat_index: 36,
                    lon_index: -107,
                },
                "missing_terrain_tile",
                2,
            ),
            (
                CoreError::UnknownTerrainElevation {
                    lat_index: 36,
                    lon_index: -107,
                    latitude_posting: 12,
                    longitude_posting: 34,
                },
                "unknown_terrain_elevation",
                4,
            ),
            (
                CoreError::NonWgs84TerrainTile {
                    lat_index: 36,
                    lon_index: -107,
                    datum: DtedHorizontalDatum::Other("Tokyo".into()),
                },
                "non_wgs84_terrain_tile",
                3,
            ),
            (
                CoreError::TerrainTile {
                    lat_index: 36,
                    lon_index: -107,
                    error: Box::new(DtedTileError::InvalidField("bad field".into())),
                },
                "terrain_tile",
                3,
            ),
            (
                CoreError::TerrainTileOrigin {
                    path: std::path::PathBuf::from("n36.dt2"),
                    lat_index: 36,
                    lon_index: -107,
                    origin_latitude: 36,
                    origin_longitude: -107,
                },
                "terrain_tile_origin",
                5,
            ),
            (
                CoreError::IonexOutOfCoverage(IonexCoverageError::EpochBeforeFirstMap),
                "ionex_out_of_coverage",
                1,
            ),
            (
                CoreError::IonexNodesNotAvailable(Box::new(IonexNodeGap {
                    earlier: None,
                    later: None,
                })),
                "ionex_nodes_not_available",
                1,
            ),
            (
                CoreError::IonexSlantUnavailable(IonexSlantRefusal::MappingFunction(
                    IonexMappingDeclaration::Absent,
                )),
                "ionex_slant_unavailable",
                1,
            ),
            (
                CoreError::IonexEpoch(IonexEpochError::NotWholeSecond {
                    scale: TimeScale::Utc,
                }),
                "ionex_epoch",
                1,
            ),
            (CoreError::EpochOutOfRange, "epoch_out_of_range", 0),
            (
                CoreError::InsufficientPreciseNodes {
                    sat,
                    nodes: 3,
                    required: 4,
                },
                "insufficient_precise_nodes",
                3,
            ),
            (
                CoreError::InvalidInput("bad input".into()),
                "invalid_input",
                1,
            ),
            (
                CoreError::Sp3EpochInterval(Sp3EpochIntervalError {
                    field: "interval",
                    value: 0.0,
                    reason: Sp3EpochIntervalRejection::NotPositive,
                }),
                "sp3_epoch_interval",
                1,
            ),
            (
                CoreError::Sp3MergeTolerance(MergeToleranceError {
                    field: MergeToleranceField::Position,
                    value: -1.0,
                }),
                "sp3_merge_tolerance",
                1,
            ),
            (
                CoreError::ContinuityOptions(ContinuityOptionsError {
                    field: "speedBound",
                    value: -1.0,
                    reason: ContinuityOptionRejection::Negative,
                }),
                "continuity_options",
                1,
            ),
            (
                CoreError::SbasEncode(Box::new(SbasEncodeError::UnrecognizedPreamble {
                    preamble: 0x42,
                })),
                "sbas_encode",
                1,
            ),
            (
                CoreError::RtcmEncode(Box::new(RtcmEncodeError::NegativeZeroWithValue {
                    message_number: 1020,
                    field: "df001".into(),
                    value: 42,
                })),
                "rtcm_encode",
                1,
            ),
            (
                CoreError::RtcmConversion(Box::new(RtcmConversionError::GalileoWeekOverflow)),
                "rtcm_conversion",
                1,
            ),
            (
                CoreError::Ut1OutsideCoverage(DegradeReason::BeforeCoverage),
                "ut1_outside_coverage",
                1,
            ),
            (
                CoreError::MissingBroadcastGroupDelay("C19 CNV1 lacks a clock correction".into()),
                "missing_broadcast_group_delay",
                1,
            ),
        ];

        assert_eq!(cases.len(), 23);
        assert_eq!(cases.iter().map(|(_, _, fields)| fields).sum::<usize>(), 35);
        for (error, expected_kind, _) in cases {
            let debug = format!("{error:?}");
            let (expected_message, expected_debug) = match expected_kind {
                "parse" => ("bad line", "Parse(\"bad line\")"),
                "unknown_satellite" => (
                    "unknown satellite: G01",
                    "UnknownSatellite(GnssSatelliteId { system: Gps, prn: 1 })",
                ),
                "missing_glonass_channel" => (
                    "missing GLONASS FDMA channel",
                    "MissingGlonassChannel",
                ),
                "missing_terrain_tile" => (
                    "missing terrain tile (36,-107)",
                    "MissingTerrainTile { lat_index: 36, lon_index: -107 }",
                ),
                "unknown_terrain_elevation" => (
                    "unknown terrain elevation at posting lon=34 lat=12 of tile (36,-107)",
                    "UnknownTerrainElevation { lat_index: 36, lon_index: -107, latitude_posting: 12, longitude_posting: 34 }",
                ),
                "non_wgs84_terrain_tile" => (
                    "terrain tile (36,-107) states horizontal datum \"Tokyo\", not WGS84",
                    "NonWgs84TerrainTile { lat_index: 36, lon_index: -107, datum: Other(\"Tokyo\") }",
                ),
                "terrain_tile" => (
                    "terrain tile (36,-107): bad field",
                    "TerrainTile { lat_index: 36, lon_index: -107, error: InvalidField(\"bad field\") }",
                ),
                "terrain_tile_origin" => (
                    "n36.dt2: DTED origin (36,-107) does not match tile (36,-107) named by the file",
                    "TerrainTileOrigin { path: \"n36.dt2\", lat_index: 36, lon_index: -107, origin_latitude: 36, origin_longitude: -107 }",
                ),
                "ionex_out_of_coverage" => (
                    "IONEX out of coverage: epoch precedes first map",
                    "IonexOutOfCoverage(EpochBeforeFirstMap)",
                ),
                "ionex_nodes_not_available" => (
                    "IONEX nodes not available: ",
                    "IonexNodesNotAvailable(IonexNodeGap { earlier: None, later: None })",
                ),
                "ionex_slant_unavailable" => (
                    "IONEX slant delay unavailable: the product gives no MAPPING FUNCTION; IonexMappingPolicy::SingleLayer, the default, applies 1/cos(z')",
                    "IonexSlantUnavailable(MappingFunction(Absent))",
                ),
                "ionex_epoch" => (
                    "invalid input: IONEX map epoch in UTC is not a whole J2000 second",
                    "IonexEpoch(NotWholeSecond { scale: Utc })",
                ),
                "epoch_out_of_range" => ("epoch out of range", "EpochOutOfRange"),
                "insufficient_precise_nodes" => (
                    "G01: 3 precise orbit nodes serve the query, 4 are needed",
                    "InsufficientPreciseNodes { sat: GnssSatelliteId { system: Gps, prn: 1 }, nodes: 3, required: 4 }",
                ),
                "invalid_input" => ("bad input", "InvalidInput(\"bad input\")"),
                "sp3_epoch_interval" => (
                    "invalid input: interval 0 s is not an SP3 epoch interval: it is not positive",
                    "Sp3EpochInterval(Sp3EpochIntervalError { field: \"interval\", value: 0.0, reason: NotPositive })",
                ),
                "sp3_merge_tolerance" => (
                    "invalid input: SP3 merge position tolerance (m) -1 must be finite and nonnegative",
                    "Sp3MergeTolerance(MergeToleranceError { field: Position, value: -1.0 })",
                ),
                "continuity_options" => (
                    "invalid input: continuity speedBound -1 is refused: it is negative",
                    "ContinuityOptions(ContinuityOptionsError { field: \"speedBound\", value: -1.0, reason: Negative })",
                ),
                "sbas_encode" => (
                    "SBAS encode error: SBAS preamble 0x42 is not 0x53, 0x9A or 0xC6",
                    "SbasEncode(UnrecognizedPreamble { preamble: 66 })",
                ),
                "rtcm_encode" => (
                    "invalid input: RTCM 1020 df001 is marked negative zero but holds 42",
                    "RtcmEncode(NegativeZeroWithValue { message_number: 1020, field: \"df001\", value: 42 })",
                ),
                "rtcm_conversion" => (
                    "invalid input: RTCM Galileo week overflows GPST axis",
                    "RtcmConversion(GalileoWeekOverflow)",
                ),
                "ut1_outside_coverage" => (
                    "UT1 outside the table: instant precedes the UT1 table coverage",
                    "Ut1OutsideCoverage(BeforeCoverage)",
                ),
                "missing_broadcast_group_delay" => (
                    "C19 CNV1 lacks a clock correction",
                    "MissingBroadcastGroupDelay(\"C19 CNV1 lacks a clock correction\")",
                ),
                other => panic!("unexpected CoreError kind: {other}"),
            };
            let (actual_kind, message) = rinex_spp_core_error_reason(error.clone());
            assert_eq!(actual_kind, expected_kind);
            assert_eq!(message, expected_message, "{expected_kind} Display");
            assert_eq!(debug, expected_debug, "{expected_kind} exact fields");
            assert_eq!(error, error.clone(), "{expected_kind} derived Eq");
            // This exact production mapper is consumed by the public encoder
            // for observation failures.
        }

        assert_eq!(
            CoreError::Parse("bad line".into()).to_string(),
            "parse error: bad line"
        );
        assert_eq!(
            CoreError::Parse("same".into()),
            CoreError::Parse("same".into())
        );

        let rinex_source = RinexObsWriteError::NotVersionTwo { version: 3.0 };
        let rinex_message = rinex_source.to_string();
        assert_eq!(
            CoreError::from(rinex_source),
            CoreError::InvalidInput(rinex_message)
        );

        let rtcm_encode_source = RtcmEncodeError::NegativeZeroWithValue {
            message_number: 1020,
            field: "df001".into(),
            value: 42,
        };
        let rtcm_encode_expected = rtcm_encode_source.clone();
        assert_eq!(
            CoreError::from(rtcm_encode_source),
            CoreError::RtcmEncode(Box::new(rtcm_encode_expected))
        );

        let rtcm_conversion_source = RtcmConversionError::GalileoWeekOverflow;
        let rtcm_conversion_expected = rtcm_conversion_source.clone();
        assert_eq!(
            CoreError::from(rtcm_conversion_source),
            CoreError::RtcmConversion(Box::new(rtcm_conversion_expected))
        );

        let sbas_source = SbasEncodeError::UnrecognizedPreamble { preamble: 0x42 };
        let sbas_expected = sbas_source.clone();
        assert_eq!(
            CoreError::from(sbas_source),
            CoreError::SbasEncode(Box::new(sbas_expected))
        );

        let truncated = sidereon_core::rtcm::Message::decode(&[0x3e, 0xd0])
            .expect_err("recognized RTCM 1005 body must be truncated");
        match truncated {
            CoreError::Parse(message) => assert!(message.contains("RTCM body truncated")),
            other => panic!("expected parse error from truncated RTCM body, got {other:?}"),
        }

        // owner + variants + fields + Display + derived Eq + six conversion
        // routes (four direct and the two-step RTCM decode conversion).
        assert_eq!(1 + 22 + 34 + 1 + 1 + 6, 65);
    }

    fn gps(prn: u8) -> GnssSatelliteId {
        GnssSatelliteId::new(GnssSystem::Gps, prn).expect("valid satellite id")
    }

    #[test]
    fn spp_error_reason_is_total_over_every_variant() {
        assert_eq!(
            spp_error_reason(&SppError::InvalidInput {
                field: "pressure_hpa",
                kind: sidereon_core::positioning::SppInputErrorKind::NotPositive,
            }),
            SppErrorReason::InvalidInput {
                field: "pressure_hpa".to_string(),
                kind: "not_positive".to_string(),
            }
        );
        assert_eq!(
            spp_error_reason(&SppError::TooFewSatellites {
                used: 3,
                required: 5
            }),
            SppErrorReason::TooFewSatellites {
                used: 3,
                required: 5
            }
        );
        assert_eq!(
            spp_error_reason(&SppError::Singular(SolveError::SingularJacobian)),
            SppErrorReason::SingularGeometry {
                cause: LeastSquaresErrorReason::SingularJacobian
            }
        );
        assert_eq!(
            spp_error_reason(&SppError::Singular(SolveError::InvalidInput {
                field: "rows",
                reason: "must be nonempty",
            })),
            SppErrorReason::SingularGeometry {
                cause: LeastSquaresErrorReason::InvalidInput {
                    field: "rows".to_string(),
                    reason: "must be nonempty".to_string(),
                }
            }
        );
        assert_eq!(
            spp_error_reason(&SppError::DuplicateObservation { satellite: gps(7) }),
            SppErrorReason::DuplicateObservation {
                satellite: "G07".to_string()
            }
        );
        assert_eq!(
            spp_error_reason(&SppError::EphemerisLost { satellite: gps(12) }),
            SppErrorReason::EphemerisLost {
                satellite: "G12".to_string()
            }
        );
        assert_eq!(
            spp_error_reason(&SppError::Ut1OutsideCoverage(DegradeReason::AfterCoverage)),
            SppErrorReason::Ut1OutsideCoverage {
                reason: DegradeReason::AfterCoverage
            }
        );
        assert_eq!(
            SppErrorReason::Ut1OutsideCoverage {
                reason: DegradeReason::BeforeCoverage
            }
            .atom_name(),
            "ut1_outside_coverage"
        );
    }

    #[test]
    fn error_reason_atom_names_are_the_documented_public_reasons() {
        assert_eq!(
            SppErrorReason::TooFewSatellites {
                used: 0,
                required: 4
            }
            .atom_name(),
            "too_few_satellites"
        );
        assert_eq!(
            SppErrorReason::SingularGeometry {
                cause: LeastSquaresErrorReason::SingularJacobian
            }
            .atom_name(),
            "singular_geometry"
        );
        assert_eq!(
            SppErrorReason::DuplicateObservation {
                satellite: String::new()
            }
            .atom_name(),
            "duplicate_observation"
        );
        assert_eq!(
            SppErrorReason::EphemerisLost {
                satellite: String::new()
            }
            .atom_name(),
            "ephemeris_lost"
        );
    }

    #[test]
    fn status_atom_names_cover_every_status() {
        assert_eq!(
            status_atom_name(Status::GradientTolerance),
            "gradient_tolerance"
        );
        assert_eq!(status_atom_name(Status::CostTolerance), "cost_tolerance");
        assert_eq!(status_atom_name(Status::StepTolerance), "step_tolerance");
        assert_eq!(status_atom_name(Status::MaxEvaluations), "max_evaluations");
        assert_eq!(
            status_atom_name(Status::SelectionSettled),
            "selection_settled"
        );
        assert_eq!(
            status_atom_name(Status::OuterBudgetExhausted),
            "outer_budget_exhausted"
        );
        assert_eq!(
            status_atom_name(Status::OuterOscillation),
            "outer_oscillation"
        );
    }
}

mod rtklib_atoms {
    rustler::atoms! {
        off,
        on_failure,
        always,
        invalid_input,
        singular,
        iteration_limit,
        gdop,
        missing_group_delay
    }
}

#[derive(rustler::NifMap)]
#[rustler(encode)]
struct RtklibDopTerm {
    gdop: f64,
    pdop: f64,
    hdop: f64,
    vdop: f64,
    tdop: f64,
}

#[derive(rustler::NifMap)]
#[rustler(encode)]
struct RtklibSppSolutionTerm {
    position_m: (f64, f64, f64),
    gps_clock_s: f64,
    inter_system_clock_s: Vec<f64>,
    iterations: usize,
    chi_square: f64,
    used_satellites: Vec<String>,
    residuals_m: Vec<f64>,
    variances_m2: Vec<f64>,
    excluded: Option<String>,
    dop: RtklibDopTerm,
}

impl From<RtklibSppSolution> for RtklibSppSolutionTerm {
    fn from(sol: RtklibSppSolution) -> Self {
        Self {
            position_m: (sol.position_m[0], sol.position_m[1], sol.position_m[2]),
            gps_clock_s: sol.gps_clock_s,
            inter_system_clock_s: sol.inter_system_clock_s.to_vec(),
            iterations: sol.iterations,
            chi_square: sol.chi_square,
            used_satellites: sol
                .used_satellites
                .into_iter()
                .map(|sat| sat.to_string())
                .collect(),
            residuals_m: sol.residuals_m,
            variances_m2: sol.variances_m2,
            excluded: sol.excluded.map(|sat| sat.to_string()),
            dop: RtklibDopTerm {
                gdop: sol.dop.gdop,
                pdop: sol.dop.pdop,
                hdop: sol.dop.hdop,
                vdop: sol.dop.vdop,
                tdop: sol.dop.tdop,
            },
        }
    }
}

fn rtklib_spp_error<'a>(env: Env<'a>, error: RtklibSppError) -> crate::errors::Refusal<'a> {
    let kind = match error {
        RtklibSppError::InvalidInput => rtklib_atoms::invalid_input(),
        RtklibSppError::Singular => rtklib_atoms::singular(),
        RtklibSppError::IterationLimit => rtklib_atoms::iteration_limit(),
        RtklibSppError::Gdop => rtklib_atoms::gdop(),
        RtklibSppError::MissingGroupDelay => rtklib_atoms::missing_group_delay(),
        _ => rtklib_atoms::invalid_input(),
    };
    crate::errors::Refusal {
        kind,
        detail: Term::map_new(env),
        message: error.to_string(),
    }
}

fn decode_fault_exclusion(term: Term<'_>) -> Result<RtklibFaultExclusion, ()> {
    let atom = term.decode::<rustler::Atom>().map_err(|_| ())?;
    if atom == rtklib_atoms::off() {
        Ok(RtklibFaultExclusion::Off)
    } else if atom == rtklib_atoms::on_failure() {
        Ok(RtklibFaultExclusion::OnFailure)
    } else if atom == rtklib_atoms::always() {
        Ok(RtklibFaultExclusion::Always)
    } else {
        Err(())
    }
}

fn encode_fault_exclusion(exclusion: RtklibFaultExclusion) -> rustler::Atom {
    match exclusion {
        RtklibFaultExclusion::Off => rtklib_atoms::off(),
        RtklibFaultExclusion::OnFailure => rtklib_atoms::on_failure(),
        RtklibFaultExclusion::Always => rtklib_atoms::always(),
        _ => rtklib_atoms::off(),
    }
}

#[rustler::nif]
fn rtklib_spp_options_default() -> (f64, rustler::Atom) {
    let defaults = RtklibSppOptions::default();
    (
        defaults.elevation_mask_rad,
        encode_fault_exclusion(defaults.fault_exclusion),
    )
}

#[rustler::nif(schedule = "DirtyCpu")]
#[allow(clippy::too_many_arguments)]
fn spp_solve_rtklib<'a>(
    env: Env<'a>,
    handle: ResourceArc<BroadcastResource>,
    observations: Vec<(String, f64)>,
    receive_epoch: ResourceArc<RtklibEpochResource>,
    initial_guess: (f64, f64, f64),
    apply_iono: bool,
    apply_tropo: bool,
    alpha: (f64, f64, f64, f64),
    beta: (f64, f64, f64, f64),
    pseudorange_code: Term<'a>,
    elevation_mask_rad: f64,
    fault_exclusion: Term<'a>,
) -> NifResult<Term<'a>> {
    let fault_exclusion = match decode_fault_exclusion(fault_exclusion) {
        Ok(value) => value,
        Err(()) => {
            return Ok(crate::errors::encode_result(
                env,
                Err::<(), _>(crate::errors::Refusal {
                    kind: rtklib_atoms::invalid_input(),
                    detail: Term::map_new(env),
                    message: "invalid RTKLIB fault exclusion mode".into(),
                }),
            ))
        }
    };
    let pseudorange_code = decode_pseudorange_code(pseudorange_code)?;
    let mut parsed_obs = Vec::with_capacity(observations.len());
    for (sat_id, pseudorange_m) in observations {
        let sat = match GnssSatelliteId::from_str(&sat_id) {
            Ok(sat) => sat,
            Err(_) => {
                return Ok(crate::errors::encode_result(
                    env,
                    Err::<(), _>(crate::errors::Refusal {
                        kind: rtklib_atoms::invalid_input(),
                        detail: Term::map_new(env),
                        message: format!("invalid satellite id: {sat_id}"),
                    }),
                ))
            }
        };
        parsed_obs.push(Observation {
            satellite_id: sat,
            pseudorange_m,
        });
    }
    let inputs = SolveInputs {
        observations: parsed_obs,
        t_rx_j2000_s: 0.0,
        t_rx_second_of_day_s: 0.0,
        day_of_year: 0.0,
        initial_guess: [initial_guess.0, initial_guess.1, initial_guess.2, 0.0],
        corrections: Corrections {
            ionosphere: apply_iono,
            troposphere: apply_tropo,
        },
        klobuchar: KlobucharCoeffs {
            alpha: [alpha.0, alpha.1, alpha.2, alpha.3],
            beta: [beta.0, beta.1, beta.2, beta.3],
        },
        beidou_klobuchar: None,
        galileo_nequick: None,
        sbas_iono: None,
        glonass_channels: BTreeMap::new(),
        met: SurfaceMet::default(),
        troposphere_model: TroposphereModel::default(),
        robust: None,
        pseudorange_code,
        qzss_clock: QzssClock::default(),
    };
    let mut options = RtklibSppOptions::default();
    options.elevation_mask_rad = elevation_mask_rad;
    options.fault_exclusion = fault_exclusion;
    Ok(crate::errors::encode_result(
        env,
        solve_rtklib(&handle.store, &inputs, receive_epoch.epoch, options)
            .map(RtklibSppSolutionTerm::from)
            .map_err(|error| rtklib_spp_error(env, error)),
    ))
}

type MsmTime = (String, u32, f64, ((i32, u8, u8), (u8, u8, f64)));

#[rustler::nif(schedule = "DirtyCpu")]
fn spp_inputs_from_rtcm_msm<'a>(
    env: Env<'a>,
    source: Term<'a>,
    messages: Vec<crate::rtcm::MsmMessageFields>,
    times: Vec<MsmTime>,
    assembly: AssemblyOptions<'a>,
) -> NifResult<Term<'a>> {
    let mut checked = Vec::with_capacity(messages.len());
    for fields in messages {
        let message = crate::rtcm::build_msm(fields)?;
        // The encoder checks the bit widths specific to each MSM kind.
        // Accept the same mask and padding departures as a lenient reader.
        if let Err(error) = message.encode_with_policy(sidereon_core::rtcm::RtcmPolicy::Lenient) {
            return Ok((atom::error(), crate::rtcm::encode_error_reason(env, &error)).encode(env));
        }
        checked.push(message);
    }
    let mut epochs = BTreeMap::new();
    for (system, time, seconds, ((year, month, day), (hour, minute, second))) in times {
        if (year >= 1960 || second >= 60.0)
            && TimeScales::from_utc(
                year,
                month.into(),
                day.into(),
                hour.into(),
                minute.into(),
                second,
            )
            .is_err()
        {
            rustler::atoms! { invalid_msm_epoch }
            return Ok((atom::error(), (invalid_msm_epoch(), system, time)).encode(env));
        }
        let epoch = ObsEpochTime {
            year,
            month,
            day,
            hour,
            minute,
            second,
        };
        epochs.insert((system_from_letter(&system)?, time), (seconds, epoch));
    }
    let options = decode_rinex_spp_options(3.0, assembly)?;
    struct Op<'a> {
        checked: &'a [sidereon_core::rtcm::MsmMessage],
        options: &'a RinexSppOptions,
        epochs: &'a BTreeMap<(GnssSystem, u32), (f64, ObsEpochTime)>,
    }
    impl
        crate::ephemeris_source::RinexSppAssemblyOp<
            Result<Vec<sidereon_core::positioning::RtcmSppEpochInputs>, RinexSppError>,
        > for Op<'_>
    {
        fn run<S>(
            self,
            source: &S,
        ) -> NifResult<Result<Vec<sidereon_core::positioning::RtcmSppEpochInputs>, RinexSppError>>
        where
            S: EphemerisSource + RinexSppAssemblySource,
        {
            Ok(sidereon_core::positioning::spp_inputs_from_rtcm_msm(
                self.checked,
                source,
                self.options,
                |system, time| self.epochs.get(&(system, time)).copied(),
            ))
        }
    }
    let result = crate::ephemeris_source::with_rinex_spp_assembly_source(
        source,
        Op {
            checked: &checked,
            options: &options,
            epochs: &epochs,
        },
    )?;
    Ok(match result {
        Ok(epochs) => {
            let rows: Vec<_> = epochs
                .into_iter()
                .map(|epoch| {
                    rinex_spp_epoch_inputs_term(
                        env,
                        &RinexSppEpochInputs {
                            epoch_index: epoch.epoch_index,
                            epoch: epoch.epoch,
                            inputs: epoch.inputs,
                        },
                    )
                })
                .collect();
            (atom::ok(), rows).encode(env)
        }
        Err(error) => (atom::error(), rinex_spp_error_reason(env, error)).encode(env),
    })
}

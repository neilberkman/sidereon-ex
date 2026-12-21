//! Rustler boundary for SP3/sample-backed precise orbit fitting.

use rustler::{Encoder, Env, NifMap, NifResult, ResourceArc, Term};
use sidereon_core::astro::frames::EarthOrientationProvider;
use sidereon_core::astro::math::least_squares::TrustRegionSolve;
use sidereon_core::astro::time::ValidityMode;
use sidereon_core::geometry_quality::{
    GeometryQuality, GeometryQualityThresholds, ObservabilityTier,
};
use sidereon_core::orbit_determination::{
    fit_all_sp3_ecef_precise_orbits_with_validity, fit_all_sp3_precise_orbits_with_validity,
    fit_precise_ephemeris_sample_orbit_with_initial_state_with_validity,
    fit_precise_ephemeris_sample_orbit_with_validity,
    fit_precise_ephemeris_sample_orbits_with_validity,
    fit_precise_ephemeris_state_sample_orbit_with_validity,
    fit_precise_ephemeris_state_sample_orbits_with_validity,
    fit_sp3_ecef_precise_orbit_with_validity, fit_sp3_ecef_precise_orbits_with_validity,
    fit_sp3_precise_orbit_with_initial_state_with_validity, fit_sp3_precise_orbit_with_validity,
    fit_sp3_precise_orbits_with_validity, OrbitFitCovariance, OrbitFitError, OrbitFitEstimator,
    OrbitFitOptions, OrbitFitReport, OrbitFitSolution, OrbitResidualLedger, OrbitResidualStats,
    OrientedPreciseEphemerisStateSample,
};
use sidereon_core::{GnssSatelliteId, TdbEarthOrientationProvider};

use crate::analytic::{decode_state, StateTerm as InitialStateTerm};
use crate::earth_orientation::{
    frame_error, propagation_context, ContextResource, EarthOrientationResource, IersProvider,
    Validity,
};
use crate::errors::{degrade_reason_atom, encode_result};
use crate::precise_samples::{decode_sample, decode_state_sample, SampleTerm, StateSampleTerm};
use crate::sp3::{system_from_letter, Sp3Resource};
use crate::space_weather::{table_source, SpaceWeatherPolicyTerm, SpaceWeatherTableResource};
use crate::variational::{Integrator, Options as IntegratorOptionsTerm};

mod atoms {
    rustler::atoms! {
        ok,
        error,
        empty_selection,
        invalid_option,
        too_few_samples,
        non_monotonic_epochs,
        mixed_timescales,
        invalid_epoch,
        invalid_observation,
        frame,
        propagation,
        least_squares,
        singular_geometry,
        did_not_converge,
        rtn_frame,
        ut1_validity_mismatch,
        auto,
        normalized_qr,
        trust_region,
    }
}

type Vec3 = (f64, f64, f64);
type SatelliteTerm = (String, u8);
type OrientedStateSampleTerm = (StateSampleTerm, ResourceArc<EarthOrientationResource>);

#[derive(NifMap)]
#[rustler(decode)]
pub(crate) struct OptionsTerm {
    forces: Vec<String>,
    abs_tol: f64,
    rel_tol: f64,
    max_nfev: usize,
    min_ledger_samples: usize,
    estimator: String,
    linear_solve: Option<String>,
    integrator: Option<Integrator>,
    integrator_options: Option<IntegratorOptionsTerm>,
    gtol: Option<f64>,
    ftol: Option<f64>,
    xtol: Option<f64>,
    geometry_thresholds: Option<(f64, f64)>,
    drag: Option<crate::drag::DragParametersTerm>,
    space_weather: Option<ResourceArc<SpaceWeatherTableResource>>,
    space_weather_fixed: Option<crate::space_weather::SpaceWeatherTerm>,
    space_weather_policy: Option<SpaceWeatherPolicyTerm>,
    propagation_context: Option<ResourceArc<ContextResource>>,
}

#[derive(Debug, Clone, NifMap)]
pub(crate) struct GeometryQualityTerm {
    tier: String,
    redundancy: i64,
    rank: i64,
    condition_number: f64,
    gdop: f64,
    raim_checkable: bool,
    covariance_validated: bool,
}

#[derive(Debug, Clone, NifMap)]
struct StateTerm {
    epoch_tdb_seconds: f64,
    position_km: Vec3,
    velocity_km_s: Vec3,
}

#[derive(Debug, Clone, NifMap)]
struct OrbitFitCovarianceTerm {
    kind: String,
    matrix: Option<Vec<Vec<f64>>>,
}

#[derive(Debug, Clone, NifMap)]
struct OrbitFitSolutionTerm {
    satellite: String,
    initial_state: StateTerm,
    covariance: OrbitFitCovarianceTerm,
    geometry_quality: GeometryQualityTerm,
    seed_rms_3d_m: f64,
    fit_rms_3d_m: f64,
    iterations: i64,
}

#[derive(Debug, Clone, NifMap)]
pub(crate) struct OrbitResidualStatsTerm {
    radial_rms_m: f64,
    along_rms_m: f64,
    cross_rms_m: f64,
    rms_3d_m: f64,
    n: usize,
    low_sample_count: bool,
}

#[derive(Debug, Clone, NifMap)]
struct OrbitArcSpanTerm {
    time_scale: String,
    start_j2000_s: f64,
    end_j2000_s: f64,
    duration_s: f64,
}

#[derive(Debug, Clone, NifMap)]
struct OrbitResidualLedgerTerm {
    per_sat: Vec<(String, OrbitResidualStatsTerm)>,
    per_constellation: Vec<(String, OrbitResidualStatsTerm)>,
    arc_span: OrbitArcSpanTerm,
}

#[derive(Debug, Clone, NifMap)]
struct OrbitFitReportTerm {
    fits: Vec<OrbitFitSolutionTerm>,
    ledger: OrbitResidualLedgerTerm,
}

fn vec3(value: [f64; 3]) -> Vec3 {
    (value[0], value[1], value[2])
}

pub(crate) fn options(term: OptionsTerm, mode: ValidityMode) -> NifResult<OrbitFitOptions> {
    let force_model = crate::propagation::covariance_force_model_kind(&term.forces)
        .map_err(|_| rustler::Error::Term(Box::new(atoms::invalid_option())))?;
    let linear_solve = match term.linear_solve.as_deref() {
        None => None,
        Some("nalgebra_lu") => Some(TrustRegionSolve::NalgebraLu),
        Some("owned_gaussian_first_tie") => Some(TrustRegionSolve::OwnedGaussianFirstTie),
        Some(_) => return Err(rustler::Error::Term(Box::new(atoms::invalid_option()))),
    };
    let mut options = match term.estimator.as_str() {
        "auto" => {
            let mut options = OrbitFitOptions::default();
            options.estimator = OrbitFitEstimator::Auto;
            if let Some(linear_solve) = linear_solve {
                options.linear_solve = linear_solve;
            }
            options
        }
        "normalized_qr" => {
            let mut options = OrbitFitOptions::default();
            options.estimator = OrbitFitEstimator::NormalizedQr;
            if let Some(linear_solve) = linear_solve {
                options.linear_solve = linear_solve;
            }
            options
        }
        "trust_region" => OrbitFitOptions::trust_region(
            linear_solve.unwrap_or_else(|| OrbitFitOptions::default().linear_solve),
        ),
        _ => return Err(rustler::Error::Term(Box::new(atoms::invalid_option()))),
    };
    options.force_model = force_model;
    options.propagation_context = if term.propagation_context.is_some() {
        propagation_context(term.propagation_context)
    } else {
        crate::propagation::propagation_context_for_force_model_with_validity(force_model, mode)
    };
    options.min_ledger_samples = term.min_ledger_samples;
    if let Some(integrator) = term.integrator {
        options.integrator = integrator.into();
    }
    if let Some(integrator_options) = term.integrator_options {
        options.integrator_options = integrator_options.into();
    } else {
        options.integrator_options.abs_tol = term.abs_tol;
        options.integrator_options.rel_tol = term.rel_tol;
    }
    options.solver_options.max_nfev = term.max_nfev;
    if let Some(gtol) = term.gtol {
        options.solver_options.gtol = gtol;
    }
    if let Some(ftol) = term.ftol {
        options.solver_options.ftol = ftol;
    }
    if let Some(xtol) = term.xtol {
        options.solver_options.xtol = xtol;
    }
    if let Some((cond_cutoff, gdop_cutoff)) = term.geometry_thresholds {
        if !cond_cutoff.is_finite()
            || cond_cutoff <= 0.0
            || !gdop_cutoff.is_finite()
            || gdop_cutoff <= 0.0
        {
            return Err(rustler::Error::Term(Box::new(atoms::invalid_option())));
        }
        options.geometry_thresholds = GeometryQualityThresholds {
            cond_cutoff,
            gdop_cutoff,
        };
    }
    options.drag = term
        .drag
        .map(crate::drag::DragParametersTerm::decode_with_reason)
        .transpose()
        .map_err(|_| rustler::Error::Term(Box::new(atoms::invalid_option())))?;
    options.space_weather = match (term.space_weather, term.space_weather_fixed) {
        (Some(_), Some(_)) => return Err(rustler::Error::Term(Box::new(atoms::invalid_option()))),
        (Some(table), None) => Some(table_source(&table, term.space_weather_policy)),
        (None, Some(fixed)) => {
            if term.space_weather_policy.is_some() {
                return Err(rustler::Error::Term(Box::new(atoms::invalid_option())));
            }
            let sw: sidereon_core::astro::forces::SpaceWeather = fixed.into();
            if !sw.f107.is_finite()
                || sw.f107 < 0.0
                || !sw.f107a.is_finite()
                || sw.f107a < 0.0
                || !sw.ap.is_finite()
                || sw.ap < 0.0
            {
                return Err(rustler::Error::Term(Box::new(atoms::invalid_option())));
            }
            Some(sidereon_core::astro::forces::SpaceWeatherSource::Fixed(sw))
        }
        (None, None) => {
            if term.space_weather_policy.is_some() {
                return Err(rustler::Error::Term(Box::new(atoms::invalid_option())));
            }
            None
        }
    };
    Ok(options)
}

#[rustler::nif]
fn orbit_fit_state_estimator_default() -> rustler::Atom {
    match OrbitFitEstimator::default() {
        OrbitFitEstimator::Auto => atoms::auto(),
        OrbitFitEstimator::NormalizedQr => atoms::normalized_qr(),
        OrbitFitEstimator::TrustRegion => atoms::trust_region(),
        _ => atoms::auto(),
    }
}

#[rustler::nif]
fn orbit_fit_tdb_orientation_handle<'a>(
    env: Env<'a>,
    tdb_seconds: f64,
    mode: Validity,
) -> Term<'a> {
    let provider = TdbEarthOrientationProvider::new().with_validity(mode.into());
    encode_result(
        env,
        provider
            .orientation_at_tdb_seconds(tdb_seconds)
            .map(EarthOrientationResource)
            .map(ResourceArc::new)
            .map_err(|err| frame_error(env, err)),
    )
}

fn satellite(system_letter: String, prn: u8) -> NifResult<GnssSatelliteId> {
    let system = system_from_letter(&system_letter)?;
    GnssSatelliteId::new(system, prn).map_err(crate::errors::invalid_input)
}

fn satellites(terms: Vec<SatelliteTerm>) -> NifResult<Vec<GnssSatelliteId>> {
    terms
        .into_iter()
        .map(|(system_letter, prn)| satellite(system_letter, prn))
        .collect()
}

pub(crate) fn geometry_quality(value: GeometryQuality) -> GeometryQualityTerm {
    let tier = match value.tier {
        ObservabilityTier::RankDeficient => "rank_deficient",
        ObservabilityTier::ZeroRedundancy => "zero_redundancy",
        ObservabilityTier::Weak => "weak",
        ObservabilityTier::Nominal => "nominal",
    };
    GeometryQualityTerm {
        tier: tier.to_string(),
        redundancy: value.redundancy as i64,
        rank: value.rank as i64,
        condition_number: value.condition_number,
        gdop: value.gdop,
        raim_checkable: value.raim_checkable,
        covariance_validated: value.covariance_validated,
    }
}

fn covariance(value: OrbitFitCovariance) -> OrbitFitCovarianceTerm {
    match value {
        OrbitFitCovariance::Estimated { matrix } => OrbitFitCovarianceTerm {
            kind: "estimated".to_string(),
            matrix: Some(matrix.iter().map(|row| row.to_vec()).collect()),
        },
        OrbitFitCovariance::Unbounded => OrbitFitCovarianceTerm {
            kind: "unbounded".to_string(),
            matrix: None,
        },
    }
}

fn solution(value: OrbitFitSolution) -> OrbitFitSolutionTerm {
    OrbitFitSolutionTerm {
        satellite: value.satellite.to_string(),
        initial_state: StateTerm {
            epoch_tdb_seconds: value.initial_state.epoch_tdb_seconds,
            position_km: vec3(value.initial_state.position_array()),
            velocity_km_s: vec3(value.initial_state.velocity_array()),
        },
        covariance: covariance(value.covariance),
        geometry_quality: geometry_quality(value.geometry_quality),
        seed_rms_3d_m: value.seed_rms_3d_m,
        fit_rms_3d_m: value.fit_rms_3d_m,
        iterations: value.iterations as i64,
    }
}

pub(crate) fn residual_stats(value: OrbitResidualStats) -> OrbitResidualStatsTerm {
    OrbitResidualStatsTerm {
        radial_rms_m: value.radial_rms_m,
        along_rms_m: value.along_rms_m,
        cross_rms_m: value.cross_rms_m,
        rms_3d_m: value.rms_3d_m,
        n: value.n,
        low_sample_count: value.low_sample_count,
    }
}

fn ledger(value: OrbitResidualLedger) -> OrbitResidualLedgerTerm {
    OrbitResidualLedgerTerm {
        per_sat: value
            .per_sat
            .into_iter()
            .map(|(sat, stats)| (sat.to_string(), residual_stats(stats)))
            .collect(),
        per_constellation: value
            .per_constellation
            .into_iter()
            .map(|(system, stats)| (system.letter().to_string(), residual_stats(stats)))
            .collect(),
        arc_span: OrbitArcSpanTerm {
            time_scale: value.arc_span.time_scale.abbrev().to_string(),
            start_j2000_s: value.arc_span.start_j2000_s,
            end_j2000_s: value.arc_span.end_j2000_s,
            duration_s: value.arc_span.duration_s,
        },
    }
}

fn report(value: OrbitFitReport) -> OrbitFitReportTerm {
    OrbitFitReportTerm {
        fits: value.fits.into_values().map(solution).collect(),
        ledger: ledger(value.ledger),
    }
}

fn error_term<'a>(env: Env<'a>, error: OrbitFitError) -> Term<'a> {
    match error {
        OrbitFitError::EmptySelection => atoms::empty_selection().encode(env),
        OrbitFitError::InvalidOption { .. } => atoms::invalid_option().encode(env),
        OrbitFitError::TooFewSamples { .. } => atoms::too_few_samples().encode(env),
        OrbitFitError::NonMonotonicEpochs { .. } => atoms::non_monotonic_epochs().encode(env),
        OrbitFitError::MixedTimeScales => atoms::mixed_timescales().encode(env),
        OrbitFitError::InvalidEpoch { .. } => atoms::invalid_epoch().encode(env),
        OrbitFitError::InvalidObservation { .. } => atoms::invalid_observation().encode(env),
        OrbitFitError::Frame { .. } => atoms::frame().encode(env),
        OrbitFitError::Propagation { .. } => atoms::propagation().encode(env),
        OrbitFitError::LeastSquares { .. } => atoms::least_squares().encode(env),
        OrbitFitError::SingularGeometry { .. } => atoms::singular_geometry().encode(env),
        OrbitFitError::DidNotConverge { .. } => atoms::did_not_converge().encode(env),
        OrbitFitError::RtnFrame { .. } => atoms::rtn_frame().encode(env),
        OrbitFitError::Ut1OutsideCoverage(reason) => {
            crate::errors::ut1_outside_coverage_term(env, reason)
        }
        OrbitFitError::Ut1ValidityMismatch { .. } => atoms::ut1_validity_mismatch().encode(env),
    }
}

fn encode_validated_report<'a>(
    env: Env<'a>,
    result: Result<sidereon_core::astro::time::Validated<OrbitFitReport>, OrbitFitError>,
) -> Term<'a> {
    match result {
        Ok(validated) => (
            atoms::ok(),
            (
                report(validated.value),
                validated.degraded.map(degrade_reason_atom),
            ),
        )
            .encode(env),
        Err(error) => (atoms::error(), error_term(env, error)).encode(env),
    }
}

fn decode_oriented_samples(
    terms: Vec<OrientedStateSampleTerm>,
) -> NifResult<Vec<OrientedPreciseEphemerisStateSample>> {
    terms
        .into_iter()
        .map(|(sample_term, orientation)| {
            let sample = decode_state_sample(sample_term)?;
            Ok(OrientedPreciseEphemerisStateSample::new(
                sample,
                orientation.0,
            ))
        })
        .collect()
}

#[rustler::nif(schedule = "DirtyCpu")]
fn orbit_fit_sp3_precise_orbit_with_validity<'a>(
    env: Env<'a>,
    handle: ResourceArc<Sp3Resource>,
    system_letter: String,
    prn: u8,
    opts: OptionsTerm,
    mode: Validity,
) -> NifResult<Term<'a>> {
    let sat = satellite(system_letter, prn)?;
    let mode: ValidityMode = mode.into();
    let opts = options(opts, mode)?;
    Ok(encode_validated_report(
        env,
        fit_sp3_precise_orbit_with_validity(&handle.sp3, sat, &opts, mode),
    ))
}

#[rustler::nif(schedule = "DirtyCpu")]
fn orbit_fit_sp3_precise_orbit_with_initial_state_with_validity<'a>(
    env: Env<'a>,
    handle: ResourceArc<Sp3Resource>,
    system_letter: String,
    prn: u8,
    initial_state: InitialStateTerm,
    opts: OptionsTerm,
    mode: Validity,
) -> NifResult<Term<'a>> {
    let sat = satellite(system_letter, prn)?;
    let seed = decode_state(initial_state);
    let mode: ValidityMode = mode.into();
    let opts = options(opts, mode)?;
    Ok(encode_validated_report(
        env,
        fit_sp3_precise_orbit_with_initial_state_with_validity(&handle.sp3, sat, seed, &opts, mode),
    ))
}

#[rustler::nif(schedule = "DirtyCpu")]
fn orbit_fit_sp3_precise_orbits_with_validity<'a>(
    env: Env<'a>,
    handle: ResourceArc<Sp3Resource>,
    satellite_terms: Vec<SatelliteTerm>,
    opts: OptionsTerm,
    mode: Validity,
) -> NifResult<Term<'a>> {
    let sats = satellites(satellite_terms)?;
    let mode: ValidityMode = mode.into();
    let opts = options(opts, mode)?;
    Ok(encode_validated_report(
        env,
        fit_sp3_precise_orbits_with_validity(&handle.sp3, &sats, &opts, mode),
    ))
}

#[rustler::nif(schedule = "DirtyCpu")]
fn orbit_fit_all_sp3_precise_orbits_with_validity<'a>(
    env: Env<'a>,
    handle: ResourceArc<Sp3Resource>,
    opts: OptionsTerm,
    mode: Validity,
) -> NifResult<Term<'a>> {
    let mode: ValidityMode = mode.into();
    let opts = options(opts, mode)?;
    Ok(encode_validated_report(
        env,
        fit_all_sp3_precise_orbits_with_validity(&handle.sp3, &opts, mode),
    ))
}

#[rustler::nif(schedule = "DirtyCpu")]
fn orbit_fit_sp3_ecef_precise_orbit_with_validity<'a>(
    env: Env<'a>,
    handle: ResourceArc<Sp3Resource>,
    system_letter: String,
    prn: u8,
    opts: OptionsTerm,
    mode: Validity,
    orientation_provider: Option<ResourceArc<IersProvider>>,
) -> NifResult<Term<'a>> {
    let sat = satellite(system_letter, prn)?;
    let mode: ValidityMode = mode.into();
    let opts = options(opts, mode)?;
    let builtin = TdbEarthOrientationProvider::new().with_validity(mode);
    let provider: &dyn EarthOrientationProvider = match &orientation_provider {
        Some(p) => p.0.as_ref(),
        None => &builtin,
    };
    Ok(encode_validated_report(
        env,
        fit_sp3_ecef_precise_orbit_with_validity(&handle.sp3, sat, provider, &opts, mode),
    ))
}

#[rustler::nif(schedule = "DirtyCpu")]
fn orbit_fit_sp3_ecef_precise_orbits_with_validity<'a>(
    env: Env<'a>,
    handle: ResourceArc<Sp3Resource>,
    satellite_terms: Vec<SatelliteTerm>,
    opts: OptionsTerm,
    mode: Validity,
    orientation_provider: Option<ResourceArc<IersProvider>>,
) -> NifResult<Term<'a>> {
    let sats = satellites(satellite_terms)?;
    let mode: ValidityMode = mode.into();
    let opts = options(opts, mode)?;
    let builtin = TdbEarthOrientationProvider::new().with_validity(mode);
    let provider: &dyn EarthOrientationProvider = match &orientation_provider {
        Some(p) => p.0.as_ref(),
        None => &builtin,
    };
    Ok(encode_validated_report(
        env,
        fit_sp3_ecef_precise_orbits_with_validity(&handle.sp3, &sats, provider, &opts, mode),
    ))
}

#[rustler::nif(schedule = "DirtyCpu")]
fn orbit_fit_all_sp3_ecef_precise_orbits_with_validity<'a>(
    env: Env<'a>,
    handle: ResourceArc<Sp3Resource>,
    opts: OptionsTerm,
    mode: Validity,
    orientation_provider: Option<ResourceArc<IersProvider>>,
) -> NifResult<Term<'a>> {
    let mode: ValidityMode = mode.into();
    let opts = options(opts, mode)?;
    let builtin = TdbEarthOrientationProvider::new().with_validity(mode);
    let provider: &dyn EarthOrientationProvider = match &orientation_provider {
        Some(p) => p.0.as_ref(),
        None => &builtin,
    };
    Ok(encode_validated_report(
        env,
        fit_all_sp3_ecef_precise_orbits_with_validity(&handle.sp3, provider, &opts, mode),
    ))
}

#[rustler::nif(schedule = "DirtyCpu")]
fn orbit_fit_precise_ephemeris_sample_orbit_with_validity<'a>(
    env: Env<'a>,
    sample_terms: Vec<SampleTerm>,
    system_letter: String,
    prn: u8,
    opts: OptionsTerm,
    mode: Validity,
) -> NifResult<Term<'a>> {
    let samples = sample_terms
        .into_iter()
        .map(decode_sample)
        .collect::<NifResult<Vec<_>>>()?;
    let sat = satellite(system_letter, prn)?;
    let mode: ValidityMode = mode.into();
    let opts = options(opts, mode)?;
    Ok(encode_validated_report(
        env,
        fit_precise_ephemeris_sample_orbit_with_validity(&samples, sat, &opts, mode),
    ))
}

#[rustler::nif(schedule = "DirtyCpu")]
fn orbit_fit_precise_ephemeris_sample_orbit_with_initial_state_with_validity<'a>(
    env: Env<'a>,
    sample_terms: Vec<SampleTerm>,
    system_letter: String,
    prn: u8,
    initial_state: InitialStateTerm,
    opts: OptionsTerm,
    mode: Validity,
) -> NifResult<Term<'a>> {
    let samples = sample_terms
        .into_iter()
        .map(decode_sample)
        .collect::<NifResult<Vec<_>>>()?;
    let sat = satellite(system_letter, prn)?;
    let seed = decode_state(initial_state);
    let mode: ValidityMode = mode.into();
    let opts = options(opts, mode)?;
    Ok(encode_validated_report(
        env,
        fit_precise_ephemeris_sample_orbit_with_initial_state_with_validity(
            &samples, sat, seed, &opts, mode,
        ),
    ))
}

#[rustler::nif(schedule = "DirtyCpu")]
fn orbit_fit_precise_ephemeris_sample_orbits_with_validity<'a>(
    env: Env<'a>,
    sample_terms: Vec<SampleTerm>,
    satellite_terms: Vec<SatelliteTerm>,
    opts: OptionsTerm,
    mode: Validity,
) -> NifResult<Term<'a>> {
    let samples = sample_terms
        .into_iter()
        .map(decode_sample)
        .collect::<NifResult<Vec<_>>>()?;
    let sats = satellites(satellite_terms)?;
    let mode: ValidityMode = mode.into();
    let opts = options(opts, mode)?;
    Ok(encode_validated_report(
        env,
        fit_precise_ephemeris_sample_orbits_with_validity(&samples, &sats, &opts, mode),
    ))
}

#[rustler::nif(schedule = "DirtyCpu")]
fn orbit_fit_precise_ephemeris_state_sample_orbit_with_validity<'a>(
    env: Env<'a>,
    sample_terms: Vec<OrientedStateSampleTerm>,
    system_letter: String,
    prn: u8,
    opts: OptionsTerm,
    mode: Validity,
) -> NifResult<Term<'a>> {
    let samples = decode_oriented_samples(sample_terms)?;
    let sat = satellite(system_letter, prn)?;
    let mode: ValidityMode = mode.into();
    let opts = options(opts, mode)?;
    Ok(encode_validated_report(
        env,
        fit_precise_ephemeris_state_sample_orbit_with_validity(&samples, sat, &opts, mode),
    ))
}

#[rustler::nif(schedule = "DirtyCpu")]
fn orbit_fit_precise_ephemeris_state_sample_orbits_with_validity<'a>(
    env: Env<'a>,
    sample_terms: Vec<OrientedStateSampleTerm>,
    satellite_terms: Vec<SatelliteTerm>,
    opts: OptionsTerm,
    mode: Validity,
) -> NifResult<Term<'a>> {
    let samples = decode_oriented_samples(sample_terms)?;
    let sats = satellites(satellite_terms)?;
    let mode: ValidityMode = mode.into();
    let opts = options(opts, mode)?;
    Ok(encode_validated_report(
        env,
        fit_precise_ephemeris_state_sample_orbits_with_validity(&samples, &sats, &opts, mode),
    ))
}

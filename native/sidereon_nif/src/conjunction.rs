use crate::covariance_transport::{decode_covariance, integrator, process_noise, ProcessNoiseTerm};
use crate::propagation::{elements_from_map, opsmode_from_term};
use rustler::{Atom, Encoder, Env, NifMap, NifResult, Term};
use sidereon_core::astro::conjunction::PcMethod;
use sidereon_core::astro::covariance::Covariance6;
use sidereon_core::astro::propagator::{ForceModelKind, IntegratorKind, IntegratorOptions};
use sidereon_core::astro::sgp4::{JulianDate, Satellite};
use sidereon_core::astro::tca::{
    find_tca_candidates_between_tles, find_tca_conjunctions_between_tles,
    find_tca_conjunctions_with_propagated_covariance, screen_catalog_pairs,
    screen_state_vector_catalog, screen_tca_candidates_from_tle_catalog_parallel,
    screen_tca_catalog_parallel, screen_tca_catalog_serial,
    screen_tca_conjunctions_from_tle_catalog_parallel,
    screen_tca_conjunctions_with_propagated_covariance_parallel,
    screen_tca_conjunctions_with_propagated_covariance_serial,
    tca_collision_probability as core_tca_collision_probability,
    tca_collision_probability_with_propagated_covariance,
    teme_to_gcrs_position_covariance as core_teme_to_gcrs_position_covariance,
    CatalogScreeningOptions, CatalogStateVector, TcaCandidate, TcaCatalogEntry, TcaCatalogHit,
    TcaCatalogSatelliteError, TcaCatalogScreeningOptions, TcaCatalogScreeningReport,
    TcaCatalogStageCounts, TcaConjunction, TcaFinderOptions, TcaPcOptions,
    TcaPropagatedCovarianceOptions, TcaPropagatedCovariancePcOptions, TcaSatelliteWithCovariance,
    TcaScreeningConjunctionHit, TcaScreeningHit, TcaTle, TcaWindow,
    DEFAULT_CATALOG_GRID_MEMORY_BYTES,
};
use sidereon_core::astro::tle;

type Vec3 = (f64, f64, f64);
type CandidateTerm = (f64, f64, f64, f64, f64, Vec3, Vec3);
/// A candidate of the caller: without the Julian date in one number, which follows from the two parts.
type StatedCandidateTerm = (f64, f64, f64, f64, Vec3, Vec3);
type ConjunctionTerm = (CandidateTerm, f64, f64, f64, f64, f64);
type ScreeningHitTerm = (u64, CandidateTerm);
type ScreeningConjunctionHitTerm = (u64, ConjunctionTerm);

mod atoms {
    rustler::atoms! {
        ok,
        error,
        equal_area,
        numerical,
        alfano_2005,
        foster_equal_area,
        foster_numerical,
        primary,
        secondary,
        invalid_covariance
    }
}

fn tuple3(v: [f64; 3]) -> Vec3 {
    (v[0], v[1], v[2])
}

fn finder_options(coarse_step_seconds: f64, time_tolerance_seconds: f64) -> TcaFinderOptions {
    TcaFinderOptions::default()
        .with_coarse_step_seconds(coarse_step_seconds)
        .with_time_tolerance_seconds(time_tolerance_seconds)
}

fn tca_window(
    start_whole: f64,
    start_fraction: f64,
    end_whole: f64,
    end_fraction: f64,
) -> TcaWindow {
    TcaWindow::new(
        JulianDate(start_whole, start_fraction),
        JulianDate(end_whole, end_fraction),
    )
}

fn method_from_atom(method: Atom) -> NifResult<PcMethod> {
    if method == atoms::equal_area() || method == atoms::foster_equal_area() {
        Ok(PcMethod::FosterEqualArea)
    } else if method == atoms::numerical() || method == atoms::foster_numerical() {
        Ok(PcMethod::FosterNumerical)
    } else if method == atoms::alfano_2005() {
        Ok(PcMethod::Alfano2005)
    } else {
        Err(rustler::Error::BadArg)
    }
}

fn mat3(rows: Option<Vec<Vec<f64>>>) -> NifResult<Option<[[f64; 3]; 3]>> {
    let Some(rows) = rows else {
        return Ok(None);
    };
    if rows.len() != 3 || rows.iter().any(|row| row.len() != 3) {
        return Err(rustler::Error::BadArg);
    }
    Ok(Some([
        [rows[0][0], rows[0][1], rows[0][2]],
        [rows[1][0], rows[1][1], rows[1][2]],
        [rows[2][0], rows[2][1], rows[2][2]],
    ]))
}

fn pc_options(
    hard_body_radius_km: f64,
    method: Atom,
    primary_covariance_km2: Option<Vec<Vec<f64>>>,
    secondary_covariance_km2: Option<Vec<Vec<f64>>>,
) -> NifResult<TcaPcOptions> {
    Ok(TcaPcOptions::from_optional_covariances(
        hard_body_radius_km,
        method_from_atom(method)?,
        mat3(primary_covariance_km2)?,
        mat3(secondary_covariance_km2)?,
    ))
}

fn candidate_term(candidate: TcaCandidate) -> CandidateTerm {
    (
        candidate.tca_time.0,
        candidate.tca_time.1,
        candidate.tca_time.0 + candidate.tca_time.1,
        candidate.tca_seconds_since_window_start,
        candidate.miss_distance_km,
        tuple3(candidate.relative_position_km),
        tuple3(candidate.relative_velocity_km_s),
    )
}

fn conjunction_term(conjunction: TcaConjunction) -> ConjunctionTerm {
    let pc = conjunction.collision_probability;
    (
        candidate_term(conjunction.candidate),
        pc.pc,
        pc.miss_km,
        pc.relative_speed_km_s,
        pc.sigma_x_km,
        pc.sigma_z_km,
    )
}

fn encode_result<'a, T: Encoder>(
    env: Env<'a>,
    result: Result<T, sidereon_core::astro::tca::TcaError>,
) -> Term<'a> {
    match result {
        Ok(value) => (atoms::ok(), value).encode(env),
        Err(error) => (atoms::error(), error.to_string()).encode(env),
    }
}

#[allow(clippy::too_many_arguments)]
pub(crate) fn find_tca_candidates_impl<'a>(
    env: Env<'a>,
    primary_line1: String,
    primary_line2: String,
    secondary_line1: String,
    secondary_line2: String,
    start_whole: f64,
    start_fraction: f64,
    end_whole: f64,
    end_fraction: f64,
    coarse_step_seconds: f64,
    time_tolerance_seconds: f64,
) -> NifResult<Term<'a>> {
    let primary = TcaTle::new(&primary_line1, &primary_line2);
    let secondary = TcaTle::new(&secondary_line1, &secondary_line2);
    let window = tca_window(start_whole, start_fraction, end_whole, end_fraction);
    let options = finder_options(coarse_step_seconds, time_tolerance_seconds);
    let result =
        find_tca_candidates_between_tles(primary, secondary, window, options).map(|candidates| {
            candidates
                .into_iter()
                .map(candidate_term)
                .collect::<Vec<_>>()
        });
    Ok(encode_result(env, result))
}

#[allow(clippy::too_many_arguments)]
pub(crate) fn find_tca_conjunctions_impl<'a>(
    env: Env<'a>,
    primary_line1: String,
    primary_line2: String,
    secondary_line1: String,
    secondary_line2: String,
    start_whole: f64,
    start_fraction: f64,
    end_whole: f64,
    end_fraction: f64,
    hard_body_radius_km: f64,
    method: Atom,
    primary_covariance_km2: Option<Vec<Vec<f64>>>,
    secondary_covariance_km2: Option<Vec<Vec<f64>>>,
    coarse_step_seconds: f64,
    time_tolerance_seconds: f64,
) -> NifResult<Term<'a>> {
    let primary = TcaTle::new(&primary_line1, &primary_line2);
    let secondary = TcaTle::new(&secondary_line1, &secondary_line2);
    let window = tca_window(start_whole, start_fraction, end_whole, end_fraction);
    let options = finder_options(coarse_step_seconds, time_tolerance_seconds);
    let pc = pc_options(
        hard_body_radius_km,
        method,
        primary_covariance_km2,
        secondary_covariance_km2,
    )?;
    let result = find_tca_conjunctions_between_tles(primary, secondary, window, options, pc).map(
        |conjunctions| {
            conjunctions
                .into_iter()
                .map(conjunction_term)
                .collect::<Vec<_>>()
        },
    );
    Ok(encode_result(env, result))
}

#[allow(clippy::too_many_arguments)]
pub(crate) fn screen_tca_candidates_impl<'a>(
    env: Env<'a>,
    primary_line1: String,
    primary_line2: String,
    secondaries: Vec<(String, String)>,
    start_whole: f64,
    start_fraction: f64,
    end_whole: f64,
    end_fraction: f64,
    miss_distance_threshold_km: f64,
    coarse_step_seconds: f64,
    time_tolerance_seconds: f64,
) -> NifResult<Term<'a>> {
    let primary = TcaTle::new(&primary_line1, &primary_line2);
    let secondary_tles = secondaries
        .iter()
        .map(|(line1, line2)| TcaTle::new(line1, line2))
        .collect::<Vec<_>>();
    let window = tca_window(start_whole, start_fraction, end_whole, end_fraction);
    let options = finder_options(coarse_step_seconds, time_tolerance_seconds);
    let result = screen_tca_candidates_from_tle_catalog_parallel(
        primary,
        &secondary_tles,
        window,
        miss_distance_threshold_km,
        options,
    )
    .map(|hits| {
        hits.into_iter()
            .map(
                |TcaScreeningHit {
                     secondary_index,
                     candidate,
                 }| { (secondary_index as u64, candidate_term(candidate)) },
            )
            .collect::<Vec<ScreeningHitTerm>>()
    });
    Ok(encode_result(env, result))
}

#[allow(clippy::too_many_arguments)]
pub(crate) fn screen_tca_conjunctions_impl<'a>(
    env: Env<'a>,
    primary_line1: String,
    primary_line2: String,
    secondaries: Vec<(String, String)>,
    start_whole: f64,
    start_fraction: f64,
    end_whole: f64,
    end_fraction: f64,
    miss_distance_threshold_km: f64,
    hard_body_radius_km: f64,
    method: Atom,
    primary_covariance_km2: Option<Vec<Vec<f64>>>,
    secondary_covariance_km2: Option<Vec<Vec<f64>>>,
    coarse_step_seconds: f64,
    time_tolerance_seconds: f64,
) -> NifResult<Term<'a>> {
    let primary = TcaTle::new(&primary_line1, &primary_line2);
    let secondary_tles = secondaries
        .iter()
        .map(|(line1, line2)| TcaTle::new(line1, line2))
        .collect::<Vec<_>>();
    let window = tca_window(start_whole, start_fraction, end_whole, end_fraction);
    let options = finder_options(coarse_step_seconds, time_tolerance_seconds);
    let pc = pc_options(
        hard_body_radius_km,
        method,
        primary_covariance_km2,
        secondary_covariance_km2,
    )?;
    let result = screen_tca_conjunctions_from_tle_catalog_parallel(
        primary,
        &secondary_tles,
        window,
        miss_distance_threshold_km,
        options,
        pc,
    )
    .map(|hits| {
        hits.into_iter()
            .map(
                |TcaScreeningConjunctionHit {
                     secondary_index,
                     conjunction,
                 }| { (secondary_index as u64, conjunction_term(conjunction)) },
            )
            .collect::<Vec<ScreeningConjunctionHitTerm>>()
    });
    Ok(encode_result(env, result))
}

// --- 4.7 All-against-all TCA catalog screening ------------------------------

#[derive(NifMap)]
#[rustler(encode)]
struct CatalogHitTerm {
    primary_index: usize,
    primary_name: String,
    secondary_index: usize,
    secondary_name: String,
    candidate: CandidateTerm,
}

#[derive(NifMap)]
#[rustler(encode)]
struct CatalogSatelliteErrorTerm {
    index: usize,
    name: String,
    error: String,
}

#[derive(NifMap)]
#[rustler(encode)]
struct CatalogStageCountsTerm {
    pairs_total: u64,
    discarded_radial: u64,
    discarded_orbit_geometry: u64,
    discarded_time_window: u64,
    discarded_grid: u64,
    searched_pairs: u64,
    unbounded_satellites: usize,
    time_tiles: usize,
}

#[derive(NifMap)]
#[rustler(encode)]
struct CatalogScreeningReportTerm {
    hits: Vec<CatalogHitTerm>,
    errors: Vec<CatalogSatelliteErrorTerm>,
    stats: CatalogStageCountsTerm,
}

impl From<TcaCatalogStageCounts> for CatalogStageCountsTerm {
    fn from(s: TcaCatalogStageCounts) -> Self {
        Self {
            pairs_total: s.pairs_total,
            discarded_radial: s.discarded_radial,
            discarded_orbit_geometry: s.discarded_orbit_geometry,
            discarded_time_window: s.discarded_time_window,
            discarded_grid: s.discarded_grid,
            searched_pairs: s.searched_pairs,
            unbounded_satellites: s.unbounded_satellites,
            time_tiles: s.time_tiles,
        }
    }
}

impl From<TcaCatalogScreeningReport> for CatalogScreeningReportTerm {
    fn from(report: TcaCatalogScreeningReport) -> Self {
        Self {
            hits: report
                .hits
                .into_iter()
                .map(
                    |TcaCatalogHit {
                         primary_index,
                         primary_name,
                         secondary_index,
                         secondary_name,
                         candidate,
                         ..
                     }| CatalogHitTerm {
                        primary_index,
                        primary_name,
                        secondary_index,
                        secondary_name,
                        candidate: candidate_term(candidate),
                    },
                )
                .collect(),
            errors: report
                .errors
                .into_iter()
                .map(
                    |TcaCatalogSatelliteError {
                         index, name, error, ..
                     }| CatalogSatelliteErrorTerm {
                        index,
                        name,
                        error: error.to_string(),
                    },
                )
                .collect(),
            stats: CatalogStageCountsTerm::from(report.stats),
        }
    }
}

fn decode_catalog_entries<'a>(
    env: Env<'a>,
    entries: Vec<(String, Term<'a>, Term<'a>)>,
) -> Result<Vec<TcaCatalogEntry>, String> {
    let mut out = Vec::with_capacity(entries.len());
    for (idx, (name, source, opsmode_term)) in entries.into_iter().enumerate() {
        let opsmode = opsmode_from_term(env, opsmode_term)
            .map_err(|_| format!("invalid opsmode at catalog entry {idx}"))?;
        let elements = if let Ok((line1, line2)) = source.decode::<(String, String)>() {
            let parsed = tle::parse_with_policy(line1.trim(), line2.trim(), tle::TlePolicy::Strict)
                .map_err(|e| format!("invalid TLE at catalog entry {idx} ({name}): {e}"))?;
            parsed
                .elements
                .to_element_set()
                .map_err(|e| format!("invalid TLE elements at catalog entry {idx} ({name}): {e}"))?
        } else {
            elements_from_map(env, source)
                .map_err(|_| format!("invalid elements map at catalog entry {idx} ({name})"))?
        };
        out.push(TcaCatalogEntry::new(name, elements).with_opsmode(opsmode));
    }
    Ok(out)
}

#[rustler::nif]
fn tca_default_catalog_grid_memory_bytes() -> usize {
    DEFAULT_CATALOG_GRID_MEMORY_BYTES
}

#[allow(clippy::too_many_arguments)]
fn screen_tca_catalog_nif<'a>(
    env: Env<'a>,
    entries: Vec<(String, Term<'a>, Term<'a>)>,
    start_whole: f64,
    start_fraction: f64,
    end_whole: f64,
    end_fraction: f64,
    miss_distance_threshold_km: f64,
    coarse_step_seconds: f64,
    time_tolerance_seconds: f64,
    max_grid_memory_bytes: usize,
    parallel: bool,
) -> Term<'a> {
    let catalog = match decode_catalog_entries(env, entries) {
        Ok(c) => c,
        Err(msg) => return (atoms::error(), msg).encode(env),
    };
    let window = tca_window(start_whole, start_fraction, end_whole, end_fraction);
    let options = TcaCatalogScreeningOptions::new()
        .with_finder(finder_options(coarse_step_seconds, time_tolerance_seconds))
        .with_max_grid_memory_bytes(max_grid_memory_bytes);
    let result = if parallel {
        screen_tca_catalog_parallel(&catalog, window, miss_distance_threshold_km, options)
    } else {
        screen_tca_catalog_serial(&catalog, window, miss_distance_threshold_km, options)
    };
    encode_result(env, result.map(CatalogScreeningReportTerm::from))
}

#[rustler::nif(schedule = "DirtyCpu")]
#[allow(clippy::too_many_arguments)]
fn tca_screen_catalog_serial<'a>(
    env: Env<'a>,
    entries: Vec<(String, Term<'a>, Term<'a>)>,
    start_whole: f64,
    start_fraction: f64,
    end_whole: f64,
    end_fraction: f64,
    miss_distance_threshold_km: f64,
    coarse_step_seconds: f64,
    time_tolerance_seconds: f64,
    max_grid_memory_bytes: usize,
) -> Term<'a> {
    screen_tca_catalog_nif(
        env,
        entries,
        start_whole,
        start_fraction,
        end_whole,
        end_fraction,
        miss_distance_threshold_km,
        coarse_step_seconds,
        time_tolerance_seconds,
        max_grid_memory_bytes,
        false,
    )
}

#[rustler::nif(schedule = "DirtyCpu")]
#[allow(clippy::too_many_arguments)]
fn tca_screen_catalog_parallel<'a>(
    env: Env<'a>,
    entries: Vec<(String, Term<'a>, Term<'a>)>,
    start_whole: f64,
    start_fraction: f64,
    end_whole: f64,
    end_fraction: f64,
    miss_distance_threshold_km: f64,
    coarse_step_seconds: f64,
    time_tolerance_seconds: f64,
    max_grid_memory_bytes: usize,
) -> Term<'a> {
    screen_tca_catalog_nif(
        env,
        entries,
        start_whole,
        start_fraction,
        end_whole,
        end_fraction,
        miss_distance_threshold_km,
        coarse_step_seconds,
        time_tolerance_seconds,
        max_grid_memory_bytes,
        true,
    )
}

#[rustler::nif]
fn tca_teme_to_gcrs_position_covariance<'a>(
    env: Env<'a>,
    covariance_teme_km2: Vec<Vec<f64>>,
    jd_whole: f64,
    jd_fraction: f64,
) -> NifResult<Term<'a>> {
    let cov = mat3(Some(covariance_teme_km2))?.expect("Some input yields Some matrix");
    let result = core_teme_to_gcrs_position_covariance(cov, JulianDate(jd_whole, jd_fraction)).map(
        |rotated| {
            rotated
                .into_iter()
                .map(|row| row.to_vec())
                .collect::<Vec<_>>()
        },
    );
    Ok(encode_result(env, result))
}

// --- Covariances propagated to the closest approach --------------------------

fn candidate_from_term(term: StatedCandidateTerm) -> TcaCandidate {
    let (whole, fraction, since_start_s, miss_km, r, v) = term;
    TcaCandidate {
        tca_time: JulianDate(whole, fraction),
        tca_seconds_since_window_start: since_start_s,
        miss_distance_km: miss_km,
        relative_position_km: [r.0, r.1, r.2],
        relative_velocity_km_s: [v.0, v.1, v.2],
    }
}

/// Collision probability of an approach that was already found, with position
/// covariances in GCRS at its time.
#[rustler::nif]
fn tca_collision_probability<'a>(
    env: Env<'a>,
    candidate: StatedCandidateTerm,
    hard_body_radius_km: f64,
    method: Atom,
    primary_covariance_km2: Option<Vec<Vec<f64>>>,
    secondary_covariance_km2: Option<Vec<Vec<f64>>>,
) -> NifResult<Term<'a>> {
    let options = pc_options(
        hard_body_radius_km,
        method,
        primary_covariance_km2,
        secondary_covariance_km2,
    )?;
    let result = core_tca_collision_probability(candidate_from_term(candidate), options);
    Ok(encode_result(env, result.map(conjunction_term)))
}

/// How the covariances are propagated. What is `nil` is left to the core.
#[derive(NifMap)]
struct TransportTerm {
    forces: Option<Vec<String>>,
    integrator: Option<String>,
    integration: crate::variational::Options,
    process_noise: ProcessNoiseTerm,
}

struct Transport {
    force_model: ForceModelKind,
    integrator: IntegratorKind,
    options: IntegratorOptions,
}

/// The settings of a call for a radius and a method of the probability.
fn propagated_options(
    hard_body_radius_km: f64,
    method: Atom,
    term: TransportTerm,
) -> NifResult<TcaPropagatedCovarianceOptions> {
    let defaults =
        TcaPropagatedCovarianceOptions::new(hard_body_radius_km, method_from_atom(method)?);
    let mut transport = Transport {
        force_model: defaults.force_model,
        integrator: defaults.integrator,
        options: term.integration.into(),
    };
    if let Some(forces) = term.forces {
        transport.force_model = crate::propagation::covariance_force_model_kind(&forces)?;
    }
    if let Some(label) = term.integrator {
        let (kind, method) = integrator(&label).ok_or(rustler::Error::BadArg)?;
        transport.integrator = kind;
        transport.options = transport.options.with_method(Some(method));
    }
    let noise = process_noise(term.process_noise).ok_or(rustler::Error::BadArg)?;
    Ok(defaults
        .with_covariance_propagator(
            transport.force_model,
            transport.integrator,
            transport.options,
        )
        .with_process_noise(noise))
}

/// `{satellite, covariance}`, the satellite as an elements map or two lines and
/// the 6x6 covariance in TEME at the epoch of the elements.
type ObjectTerm<'a> = (Term<'a>, Vec<Vec<f64>>);

/// The satellite and its covariance, or `{:error, {object, reason}}`.
fn object<'a>(
    env: Env<'a>,
    name: Term<'a>,
    term: ObjectTerm<'a>,
) -> NifResult<Result<(Satellite, Covariance6), Term<'a>>> {
    let (satellite, covariance) = term;
    let refused = |reason: Term<'a>| Ok(Err((atoms::error(), (name, reason)).encode(env)));
    let covariance = match decode_covariance(covariance) {
        Ok(covariance) => covariance,
        Err(reason) => return refused((atoms::invalid_covariance(), reason).encode(env)),
    };
    let satellite = if let Ok((line1, line2)) = satellite.decode::<(String, String)>() {
        Satellite::from_tle(&line1, &line2)
    } else {
        Satellite::from_elements(&elements_from_map(env, satellite)?)
    };
    match satellite {
        Ok(satellite) => Ok(Ok((satellite, covariance))),
        Err(error) => refused(crate::ndm_errors::sgp4_error_term(env, &error)),
    }
}

macro_rules! object {
    ($env:expr, $name:expr, $term:expr) => {
        match object($env, $name.encode($env), $term)? {
            Ok(object) => object,
            Err(refused) => return Ok(refused),
        }
    };
}

fn with_covariances(
    options: TcaPropagatedCovarianceOptions,
    primary: Covariance6,
    secondary: Covariance6,
) -> TcaPropagatedCovariancePcOptions {
    TcaPropagatedCovariancePcOptions::new(
        options.hard_body_radius_km,
        options.method,
        primary,
        secondary,
    )
    .with_covariance_propagator(
        options.force_model,
        options.integrator,
        options.integrator_options,
    )
    .with_process_noise(options.process_noise)
}

type JulianDateTerm = (f64, f64);

/// As `tca_collision_probability`, with the covariances of both satellites
/// propagated from the epochs of their elements to the approach.
#[rustler::nif(schedule = "DirtyCpu")]
fn tca_collision_probability_propagated<'a>(
    env: Env<'a>,
    candidate: StatedCandidateTerm,
    primary: ObjectTerm<'a>,
    secondary: ObjectTerm<'a>,
    hard_body_radius_km: f64,
    method: Atom,
    transport: TransportTerm,
) -> NifResult<Term<'a>> {
    let options = propagated_options(hard_body_radius_km, method, transport)?;
    let (primary, primary_covariance) = object!(env, atoms::primary(), primary);
    let (secondary, secondary_covariance) = object!(env, atoms::secondary(), secondary);
    let result = tca_collision_probability_with_propagated_covariance(
        &primary,
        &secondary,
        candidate_from_term(candidate),
        with_covariances(options, primary_covariance, secondary_covariance),
    );
    Ok(encode_result(env, result.map(conjunction_term)))
}

#[rustler::nif(schedule = "DirtyCpu")]
#[allow(clippy::too_many_arguments)]
fn tca_find_conjunctions_propagated<'a>(
    env: Env<'a>,
    primary: ObjectTerm<'a>,
    secondary: ObjectTerm<'a>,
    window: (JulianDateTerm, JulianDateTerm),
    finder: (f64, f64),
    hard_body_radius_km: f64,
    method: Atom,
    transport: TransportTerm,
) -> NifResult<Term<'a>> {
    let options = propagated_options(hard_body_radius_km, method, transport)?;
    let (primary, primary_covariance) = object!(env, atoms::primary(), primary);
    let (secondary, secondary_covariance) = object!(env, atoms::secondary(), secondary);
    let (start, end) = window;
    let result = find_tca_conjunctions_with_propagated_covariance(
        &primary,
        &secondary,
        JulianDate(start.0, start.1),
        JulianDate(end.0, end.1),
        finder_options(finder.0, finder.1),
        with_covariances(options, primary_covariance, secondary_covariance),
    );
    Ok(encode_result(
        env,
        result.map(|found| found.into_iter().map(conjunction_term).collect::<Vec<_>>()),
    ))
}

#[rustler::nif(schedule = "DirtyCpu")]
#[allow(clippy::too_many_arguments)]
fn tca_screen_conjunctions_propagated<'a>(
    env: Env<'a>,
    primary: ObjectTerm<'a>,
    secondaries: Vec<ObjectTerm<'a>>,
    window: (JulianDateTerm, JulianDateTerm),
    miss_distance_threshold_km: f64,
    finder: (f64, f64),
    hard_body_radius_km: f64,
    method: Atom,
    transport: TransportTerm,
    parallel: bool,
) -> NifResult<Term<'a>> {
    let options = propagated_options(hard_body_radius_km, method, transport)?;
    let (primary, primary_covariance) = object!(env, atoms::primary(), primary);
    let mut catalog = Vec::with_capacity(secondaries.len());
    for (index, secondary) in secondaries.into_iter().enumerate() {
        catalog.push(object!(env, (atoms::secondary(), index), secondary));
    }
    let secondaries: Vec<_> = catalog
        .iter()
        .map(|(satellite, covariance)| TcaSatelliteWithCovariance::new(satellite, *covariance))
        .collect();
    let (start, end) = window;
    let screen = if parallel {
        screen_tca_conjunctions_with_propagated_covariance_parallel
    } else {
        screen_tca_conjunctions_with_propagated_covariance_serial
    };
    let result = screen(
        TcaSatelliteWithCovariance::new(&primary, primary_covariance),
        &secondaries,
        tca_window(start.0, start.1, end.0, end.1),
        miss_distance_threshold_km,
        finder_options(finder.0, finder.1),
        options,
    );
    let hits = result.map(|hits| {
        hits.into_iter()
            .map(|hit| {
                (
                    hit.secondary_index as u64,
                    conjunction_term(hit.conjunction),
                )
            })
            .collect::<Vec<ScreeningConjunctionHitTerm>>()
    });
    Ok(encode_result(env, hits))
}

// --- Screening of state vectors at one epoch ---------------------------------

/// `{id | nil, position_km, velocity_km_s, covariance_km2, hard_body_radius_km}`.
type StateVectorTerm = (Option<String>, Vec3, Vec3, Vec<Vec<f64>>, f64);

/// The pairs of positions at most `miss_threshold_km` apart, as `{i, j, miss_km}`.
#[rustler::nif(schedule = "DirtyCpu")]
fn tca_screen_positions(
    positions_km: Vec<Vec3>,
    miss_threshold_km: Option<f64>,
) -> Vec<(usize, usize, f64)> {
    let positions: Vec<[f64; 3]> = positions_km.iter().map(|p| [p.0, p.1, p.2]).collect();
    let threshold =
        miss_threshold_km.unwrap_or(CatalogScreeningOptions::default().miss_threshold_km);
    screen_catalog_pairs(&positions, threshold)
}

/// `{i, j, miss_km, {:ok, {pc, relative_speed_km_s, sigma_x_km, sigma_z_km}} |
/// {:error, reason}}` for each pair within the thresholds, likeliest first.
#[rustler::nif(schedule = "DirtyCpu")]
fn tca_screen_states<'a>(
    env: Env<'a>,
    objects: Vec<StateVectorTerm>,
    miss_threshold_km: Option<f64>,
    pc_threshold: Option<f64>,
    method: Atom,
) -> NifResult<Term<'a>> {
    let mut catalog = Vec::with_capacity(objects.len());
    for (id, r, v, covariance, hard_body_radius_km) in objects {
        catalog.push(CatalogStateVector {
            id,
            position_km: [r.0, r.1, r.2],
            velocity_km_s: [v.0, v.1, v.2],
            covariance_km2: mat3(Some(covariance))?.expect("Some input yields Some matrix"),
            hard_body_radius_km,
        });
    }
    let mut options = CatalogScreeningOptions::default();
    options.method = method_from_atom(method)?;
    if let Some(threshold) = miss_threshold_km {
        options.miss_threshold_km = threshold;
    }
    if let Some(threshold) = pc_threshold {
        options.pc_threshold = threshold;
    }
    let rows: Vec<Term<'a>> = screen_state_vector_catalog(&catalog, options)
        .into_iter()
        .map(|row| {
            let outcome = match (row.collision, row.error) {
                (Some(collision), _) => {
                    let p = collision.probability;
                    let values = (p.pc, p.relative_speed_km_s, p.sigma_x_km, p.sigma_z_km);
                    (atoms::ok(), values).encode(env)
                }
                (None, error) => {
                    let reason = error.map(|error| error.to_string());
                    (atoms::error(), reason).encode(env)
                }
            };
            let pair = row.candidate;
            (pair.i, pair.j, pair.miss_km, outcome).encode(env)
        })
        .collect();
    Ok(rows.encode(env))
}

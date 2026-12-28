//! Rustler boundary for deterministic synthetic GNSS scenarios.
//!
//! This module accepts the core scenario JSON schema, delegates generation to
//! `sidereon_core::scenario`, and returns the core's deterministic serialized
//! output bytes. Scenario validation, satellite dynamics, observables, and term
//! ledger math stay in the core crate.

use rustler::{Encoder, Env, NifResult, OwnedBinary, ResourceArc, Term};
use sidereon_core::scenario::{
    ionex_content_fingerprint, scenario_source_transcript_fingerprint_with_limit,
    simulate_scenario_with_media_and_limit, simulate_scenario_with_source_media_and_limit,
    DeclaredIonexSource, DeclaredScenarioSource, Scenario, ScenarioConstellation, ScenarioError,
    ScenarioExternalProduct, ScenarioExternalProductKind, ScenarioIonosphereModel,
    ScenarioMediaSources, SyntheticObservationSet,
};

use crate::callback::nif_with_functions;
use crate::ephemeris_source::with_observable_source;
use crate::iono::IonexResource;
use crate::rinex_obs::RinexObsResource;

mod atoms {
    rustler::atoms! {
        ok,
        error,
        invalid_input,
        external_source_required,
        external_source_mismatch,
        external_ionosphere_required,
        ionosphere,
        no_ephemeris,
        observable,
        frame,
        json,
        ut1_outside_coverage
    }
}

/// The scenario of a JSON document in the schema of the core.
fn scenario(text: &str) -> Result<Scenario, ScenarioFailure> {
    serde_json::from_str(text).map_err(|error| ScenarioFailure::Json(error.to_string()))
}

/// The observation set of the bytes that a simulation returned.
fn observation_set(bytes: &[u8]) -> Result<SyntheticObservationSet, ScenarioFailure> {
    serde_json::from_slice(bytes).map_err(|error| ScenarioFailure::Json(error.to_string()))
}

enum ScenarioFailure {
    Json(String),
    Scenario(ScenarioError),
}

impl From<ScenarioError> for ScenarioFailure {
    fn from(error: ScenarioError) -> Self {
        Self::Scenario(error)
    }
}

fn answer<'a, T: Encoder>(env: Env<'a>, result: Result<T, ScenarioFailure>) -> Term<'a> {
    match result {
        Ok(value) => (atoms::ok(), value).encode(env),
        Err(ScenarioFailure::Json(message)) => {
            (atoms::error(), (atoms::json(), message)).encode(env)
        }
        Err(ScenarioFailure::Scenario(error)) => {
            (atoms::error(), encode_error(env, error)).encode(env)
        }
    }
}

/// The identity of a loaded product: kind, product id and digest of the content.
type IdentityTerm = (String, String, String);

fn identity(
    (kind, product_id, content_digest): IdentityTerm,
) -> NifResult<ScenarioExternalProduct> {
    let kind = match kind.as_str() {
        "sp3" => ScenarioExternalProductKind::Sp3,
        "broadcast" => ScenarioExternalProductKind::Broadcast,
        "tle" => ScenarioExternalProductKind::Tle,
        "ionex" => ScenarioExternalProductKind::Ionex,
        _ => return Err(rustler::Error::BadArg),
    };
    Ok(ScenarioExternalProduct {
        kind,
        product_id,
        content_digest,
    })
}

/// A declared IONEX product, which the media of a simulation borrow.
struct DeclaredIonex {
    handle: ResourceArc<IonexResource>,
    identity: ScenarioExternalProduct,
}

fn declared_ionex(
    term: Option<(ResourceArc<IonexResource>, IdentityTerm)>,
) -> NifResult<Option<DeclaredIonex>> {
    term.map(|(handle, declared)| {
        Ok(DeclaredIonex {
            handle,
            identity: identity(declared)?,
        })
    })
    .transpose()
}

/// The media products of a simulation. A scenario with another ionosphere would not read the
/// IONEX product, so it is refused.
fn media<'a>(
    scenario: &Scenario,
    ionex: &'a Option<DeclaredIonex>,
) -> Result<ScenarioMediaSources<'a>, ScenarioError> {
    let read = matches!(
        scenario.error_budget.ionosphere,
        ScenarioIonosphereModel::SuppliedIonex { .. }
    );
    if ionex.is_some() && !read {
        return Err(ScenarioError::InvalidInput {
            field: "error_budget.ionosphere.kind",
            reason: "IONEX product supplied for another ionosphere model",
        });
    }
    Ok(ScenarioMediaSources {
        ionex: ionex
            .as_ref()
            .map(|ionex| DeclaredIonexSource::new(&ionex.handle.ionex, &ionex.identity)),
    })
}

fn simulated(set: SyntheticObservationSet) -> Result<(Vec<u8>, u64), ScenarioFailure> {
    let bytes =
        serde_json::to_vec(&set).map_err(|error| ScenarioFailure::Json(error.to_string()))?;
    Ok((bytes, set.determinism_fingerprint()))
}

fn simulated_term<'a>(env: Env<'a>, result: Result<(Vec<u8>, u64), ScenarioFailure>) -> Term<'a> {
    match result {
        Ok((bytes, fingerprint)) => {
            (atoms::ok(), bytes_to_binary(env, &bytes), fingerprint).encode(env)
        }
        Err(failure) => answer::<()>(env, Err(failure)),
    }
}

/// Simulate a scenario of synthetic orbits from a JSON document in the schema of the core.
#[rustler::nif(schedule = "DirtyCpu")]
fn scenario_simulate_json<'a>(
    env: Env<'a>,
    text: &str,
    ionex: Option<(ResourceArc<IonexResource>, IdentityTerm)>,
    max_epochs: u64,
) -> NifResult<Term<'a>> {
    let ionex = declared_ionex(ionex)?;
    let result = scenario(text).and_then(|scenario| {
        let media = media(&scenario, &ionex)?;
        let set = simulate_scenario_with_media_and_limit(&scenario, &media, max_epochs)?;
        simulated(set)
    });
    Ok(simulated_term(env, result))
}

/// Simulate a scenario over the satellites of a declared ephemeris source.
fn scenario_simulate_with_source<'a>(
    env: Env<'a>,
    text: &str,
    source: Term<'a>,
    source_identity: IdentityTerm,
    ionex: Option<(ResourceArc<IonexResource>, IdentityTerm)>,
    max_epochs: u64,
) -> NifResult<Term<'a>> {
    let source_identity = identity(source_identity)?;
    let ionex = declared_ionex(ionex)?;
    let scenario = match scenario(text) {
        Ok(scenario) => scenario,
        Err(failure) => return Ok(answer::<()>(env, Err(failure))),
    };
    with_observable_source(source, |states, _source| {
        let declared = DeclaredScenarioSource::new(states, source_identity);
        let result = media(&scenario, &ionex).and_then(|media| {
            simulate_scenario_with_source_media_and_limit(&scenario, &declared, &media, max_epochs)
        });
        Ok(simulated_term(
            env,
            result.map_err(ScenarioFailure::from).and_then(simulated),
        ))
    })
}

nif_with_functions!(scenario_simulate_with_source(
    text,
    source,
    source_identity,
    ionex,
    max_epochs
));

/// The digest of the states a scenario reads from an ephemeris source.
fn scenario_source_fingerprint<'a>(
    env: Env<'a>,
    text: &str,
    source: Term<'a>,
    ionex: Option<(ResourceArc<IonexResource>, IdentityTerm)>,
    max_epochs: u64,
) -> NifResult<Term<'a>> {
    let ionex = declared_ionex(ionex)?;
    let scenario = match scenario(text) {
        Ok(scenario) => scenario,
        Err(failure) => return Ok(answer::<()>(env, Err(failure))),
    };
    // The digest is what the caller asks for, so the product is the one the scenario names.
    let product = match &scenario.constellation {
        ScenarioConstellation::ExternalProducts { source, .. } => source.clone(),
        ScenarioConstellation::SyntheticKeplerian { .. } => {
            let error = ScenarioError::InvalidInput {
                field: "constellation.kind",
                reason: "external source fingerprint requires external products",
            };
            return Ok(answer::<()>(env, Err(error.into())));
        }
    };
    with_observable_source(source, |states, _source| {
        let declared = DeclaredScenarioSource::new(states, product);
        let digest = media(&scenario, &ionex).and_then(|media| {
            scenario_source_transcript_fingerprint_with_limit(
                &scenario, &declared, &media, max_epochs,
            )
        });
        Ok(answer(env, digest.map_err(ScenarioFailure::from)))
    })
}

nif_with_functions!(scenario_source_fingerprint(text, source, ionex, max_epochs));

/// The digest of an IONEX product.
#[rustler::nif(schedule = "DirtyCpu")]
fn scenario_ionex_fingerprint(env: Env<'_>, handle: ResourceArc<IonexResource>) -> Term<'_> {
    let digest = ionex_content_fingerprint(&handle.ionex);
    answer(env, digest.map_err(ScenarioFailure::from))
}

/// Check a scenario without simulating it.
#[rustler::nif(schedule = "DirtyCpu")]
fn scenario_validate<'a>(env: Env<'a>, text: &str) -> Term<'a> {
    let checked = scenario(text).and_then(|scenario| Ok(scenario.validate()?));
    match checked {
        Ok(()) => atoms::ok().encode(env),
        Err(failure) => answer::<()>(env, Err(failure)),
    }
}

/// The epochs of a scenario in seconds since J2000.
#[rustler::nif(schedule = "DirtyCpu")]
fn scenario_epochs<'a>(env: Env<'a>, text: &str, max_epochs: u64) -> Term<'a> {
    let epochs = scenario(text).and_then(|scenario| {
        scenario.epochs.validate()?;
        Ok(scenario.epochs.try_epochs_j2000_s(max_epochs)?)
    });
    answer(env, epochs)
}

/// The satellites of a scenario in its own order.
#[rustler::nif(schedule = "DirtyCpu")]
fn scenario_satellites<'a>(env: Env<'a>, text: &str) -> Term<'a> {
    let satellites = scenario(text).and_then(|scenario| {
        scenario.constellation.validate()?;
        let names = scenario.satellites().into_iter().map(|sat| sat.to_string());
        Ok(names.collect::<Vec<_>>())
    });
    answer(env, satellites)
}

/// One pseudorange per satellite at an epoch of a simulation, `nil` for an epoch it has not.
#[rustler::nif(schedule = "DirtyCpu")]
fn scenario_spp_observations<'a>(
    env: Env<'a>,
    bytes: rustler::Binary<'a>,
    epoch_index: usize,
) -> Term<'a> {
    let rows = observation_set(bytes.as_slice()).map(|set| {
        (epoch_index < set.receiver_truth.len()).then(|| {
            set.spp_observations_for_epoch(epoch_index)
                .into_iter()
                .map(|row| (row.satellite_id.to_string(), row.pseudorange_m))
                .collect::<Vec<_>>()
        })
    });
    answer(env, rows)
}

/// The simulated observations as a RINEX observation product.
#[rustler::nif(schedule = "DirtyCpu")]
fn scenario_rinex_obs<'a>(env: Env<'a>, bytes: rustler::Binary<'a>) -> Term<'a> {
    let product = observation_set(bytes.as_slice()).map(|set| {
        ResourceArc::new(RinexObsResource {
            obs: set.to_rinex_observation_file(),
        })
    });
    answer(env, product)
}

fn bytes_to_binary<'a>(env: Env<'a>, bytes: &[u8]) -> Term<'a> {
    let mut binary = OwnedBinary::new(bytes.len()).expect("allocate scenario binary");
    binary.as_mut_slice().copy_from_slice(bytes);
    binary.release(env).encode(env)
}

fn encode_error<'a>(env: Env<'a>, error: ScenarioError) -> Term<'a> {
    match error {
        ScenarioError::InvalidInput { field, reason } => {
            (atoms::invalid_input(), field, reason).encode(env)
        }
        ScenarioError::ExternalSourceRequired => atoms::external_source_required().encode(env),
        ScenarioError::ExternalSourceMismatch {
            field,
            expected,
            actual,
        } => (atoms::external_source_mismatch(), field, expected, actual).encode(env),
        ScenarioError::ExternalIonosphereRequired => {
            atoms::external_ionosphere_required().encode(env)
        }
        ScenarioError::Ionosphere(message) => (atoms::ionosphere(), message).encode(env),
        ScenarioError::NoEphemeris { satellite } => {
            (atoms::no_ephemeris(), satellite.to_string()).encode(env)
        }
        ScenarioError::Observable(error) => (atoms::observable(), error.to_string()).encode(env),
        ScenarioError::Frame(message) => (atoms::frame(), message).encode(env),
        ScenarioError::Ut1OutsideCoverage { satellite, reason } => (
            atoms::ut1_outside_coverage(),
            satellite.to_string(),
            crate::errors::degrade_reason_atom(reason),
        )
            .encode(env),
    }
}

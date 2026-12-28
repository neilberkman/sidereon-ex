//! Rustler boundary for batched SGP4 propagation.
//!
//! Pure glue over `sidereon_core::astro::sgp4::{propagate_batch,
//! propagate_batch_parallel}`: it decodes a list of element-set maps and a shared
//! list of minutes-since-epoch times, initializes one [`Satellite`] per element
//! set (opsmode-preserving), and forwards to the core batch kernels. No SGP4 math
//! lives here. The per-satellite `Result` from the core is preserved: each
//! satellite's arc crosses as `{:ok, [{pos, vel}, ...]}` or `{:error, reason}`,
//! so one bad satellite never collapses the batch.

use crate::propagation::{elements_from_map, opsmode_from_term};
use rustler::{Atom, Encoder, Env, NifResult, ResourceArc, Term};
use sidereon_core::astro::passes::{propagate_teme_batch_parallel, propagate_teme_batch_serial};
use sidereon_core::astro::sgp4::{
    propagate_batch, propagate_batch_parallel, DecayLatch, DecayLatchedError, Error as Sgp4Error,
    JulianDate, MinutesSinceEpoch, OpsMode, Prediction, Satellite,
};
use std::sync::{Mutex, MutexGuard, PoisonError};

mod atoms {
    rustler::atoms! {
        ok,
        error,
        decayed
    }
}

type Vec3 = (f64, f64, f64);

fn encode_arc<'a>(env: Env<'a>, arc: Result<Vec<Prediction>, Sgp4Error>) -> Term<'a> {
    match arc {
        Ok(states) => {
            let states: Vec<(Vec3, Vec3)> = states
                .into_iter()
                .map(|p| {
                    (
                        (p.position[0], p.position[1], p.position[2]),
                        (p.velocity[0], p.velocity[1], p.velocity[2]),
                    )
                })
                .collect();
            (atoms::ok(), states).encode(env)
        }
        Err(e) => (atoms::error(), e.to_string()).encode(env),
    }
}

fn encode_prediction(prediction: Prediction) -> (Vec3, Vec3) {
    (
        (
            prediction.position[0],
            prediction.position[1],
            prediction.position[2],
        ),
        (
            prediction.velocity[0],
            prediction.velocity[1],
            prediction.velocity[2],
        ),
    )
}

fn encode_latched_result<'a>(
    env: Env<'a>,
    result: Result<Prediction, DecayLatchedError>,
) -> Term<'a> {
    match result {
        Ok(prediction) => (atoms::ok(), encode_prediction(prediction)).encode(env),
        Err(DecayLatchedError::Decayed {
            first_failing_epoch,
            requested_epoch,
        }) => (
            atoms::error(),
            (atoms::decayed(), first_failing_epoch.0, requested_epoch.0),
        )
            .encode(env),
        Err(DecayLatchedError::Propagation(error)) => {
            (atoms::error(), error.to_string()).encode(env)
        }
    }
}

/// Initialize the satellites shared by both batch entry points. A single bad
/// element set aborts the whole batch with `{:error, index, reason}` so the caller
/// can pinpoint which input failed initialization.
fn satellites_from_maps<'a>(
    env: Env<'a>,
    tle_maps: Vec<Term<'a>>,
    opsmode: Term<'a>,
) -> Result<Vec<Satellite>, Term<'a>> {
    let opsmode = opsmode_from_term(env, opsmode)
        .map_err(|_| (atoms::error(), "invalid opsmode").encode(env))?;
    let mut satellites = Vec::with_capacity(tle_maps.len());
    for (index, tle_map) in tle_maps.into_iter().enumerate() {
        let elements = elements_from_map(env, tle_map)
            .map_err(|_| (atoms::error(), index as u64, "invalid elements").encode(env))?;
        let satellite = Satellite::from_elements_with_opsmode(&elements, opsmode)
            .map_err(|e| (atoms::error(), index as u64, e.to_string()).encode(env))?;
        satellites.push(satellite);
    }
    Ok(satellites)
}

fn batch_impl<'a>(
    env: Env<'a>,
    tle_maps: Vec<Term<'a>>,
    times_minutes: Vec<f64>,
    opsmode: Term<'a>,
    parallel: bool,
) -> NifResult<Term<'a>> {
    let satellites = match satellites_from_maps(env, tle_maps, opsmode) {
        Ok(satellites) => satellites,
        Err(error_term) => return Ok(error_term),
    };
    let times: Vec<MinutesSinceEpoch> = times_minutes.into_iter().map(MinutesSinceEpoch).collect();

    let arcs = if parallel {
        propagate_batch_parallel(&satellites, &times)
    } else {
        propagate_batch(&satellites, &times)
    };

    let encoded: Vec<Term<'a>> = arcs.into_iter().map(|arc| encode_arc(env, arc)).collect();
    Ok((atoms::ok(), encoded).encode(env))
}

/// The SGP4 mode the core uses when the caller states none, as `:improved` or
/// `:afspc`.
#[rustler::nif]
fn sgp4_default_opsmode(env: Env<'_>) -> NifResult<Atom> {
    Atom::from_str(env, OpsMode::default().label())
}

/// Serial batch SGP4: propagate every satellite across the shared time list.
#[rustler::nif(schedule = "DirtyCpu")]
fn sgp4_propagate_batch<'a>(
    env: Env<'a>,
    tle_maps: Vec<Term<'a>>,
    times_minutes: Vec<f64>,
    opsmode: Term<'a>,
) -> NifResult<Term<'a>> {
    batch_impl(env, tle_maps, times_minutes, opsmode, false)
}

/// Data-parallel batch SGP4: identical results to [`sgp4_propagate_batch`], fanned
/// across a rayon thread pool.
#[rustler::nif(schedule = "DirtyCpu")]
fn sgp4_propagate_batch_parallel<'a>(
    env: Env<'a>,
    tle_maps: Vec<Term<'a>>,
    times_minutes: Vec<f64>,
    opsmode: Term<'a>,
) -> NifResult<Term<'a>> {
    batch_impl(env, tle_maps, times_minutes, opsmode, true)
}

/// The first decay of one satellite in each direction of time, kept between calls.
pub struct DecayLatchResource(Mutex<DecayLatch>);

#[rustler::resource_impl]
impl rustler::Resource for DecayLatchResource {}

impl DecayLatchResource {
    fn lock(&self) -> MutexGuard<'_, DecayLatch> {
        self.0.lock().unwrap_or_else(PoisonError::into_inner)
    }
}

#[rustler::nif]
fn sgp4_decay_latch_new() -> ResourceArc<DecayLatchResource> {
    ResourceArc::new(DecayLatchResource(Mutex::new(DecayLatch::new())))
}

// Waits for a propagation that holds the latch.
#[rustler::nif(schedule = "DirtyCpu")]
fn sgp4_decay_latch_first_failing_minutes(latch: ResourceArc<DecayLatchResource>) -> Option<f64> {
    latch.lock().first_failing_epoch().map(|epoch| epoch.0)
}

// Waits for a propagation that holds the latch.
#[rustler::nif(schedule = "DirtyCpu")]
fn sgp4_decay_latch_clear(latch: ResourceArc<DecayLatchResource>) -> Atom {
    latch.lock().clear();
    atoms::ok()
}

/// A time of a latched propagation: minutes since the epoch of the elements, or
/// a UTC Julian date `{whole, fraction}`.
#[derive(rustler::NifUntaggedEnum)]
enum LatchedTime {
    Minutes(f64),
    JulianDate((f64, f64)),
}

/// The Julian date `{whole, fraction}` of a UTC instant as SGP4 takes it.
#[rustler::nif]
fn sgp4_julian_date(unix_microseconds: i64) -> (f64, f64) {
    let jd = JulianDate::from_unix_microseconds(unix_microseconds);
    (jd.0, jd.1)
}

/// Propagate one satellite to UTC Julian dates `{whole, fraction}`. The first
/// one that SGP4 refuses ends the call.
#[rustler::nif(schedule = "DirtyCpu")]
fn sgp4_propagate_jd<'a>(
    env: Env<'a>,
    tle_map: Term<'a>,
    dates: Vec<(f64, f64)>,
    opsmode: Term<'a>,
) -> NifResult<Term<'a>> {
    let opsmode = opsmode_from_term(env, opsmode)?;
    let elements = elements_from_map(env, tle_map)?;
    let satellite = match Satellite::from_elements_with_opsmode(&elements, opsmode) {
        Ok(satellite) => satellite,
        Err(e) => return Ok((atoms::error(), format!("SGP4 init: {e}")).encode(env)),
    };
    let states: Result<Vec<_>, _> = dates
        .into_iter()
        .map(|jd| {
            satellite
                .propagate_jd(JulianDate(jd.0, jd.1))
                .map(encode_prediction)
        })
        .collect();
    Ok(match states {
        Ok(states) => (atoms::ok(), states).encode(env),
        Err(e) => (atoms::error(), format!("SGP4 propagate: {e}")).encode(env),
    })
}

/// Propagate every satellite to the same UTC instants, serially or on several
/// threads with the same results.
#[rustler::nif(schedule = "DirtyCpu")]
fn sgp4_propagate_utc_batch<'a>(
    env: Env<'a>,
    tle_maps: Vec<Term<'a>>,
    datetimes: Vec<Term<'a>>,
    opsmode: Term<'a>,
    parallel: bool,
) -> NifResult<Term<'a>> {
    let satellites = match satellites_from_maps(env, tle_maps, opsmode) {
        Ok(satellites) => satellites,
        Err(error_term) => return Ok(error_term),
    };
    let instants = datetimes
        .into_iter()
        .map(crate::passes::instant_from_datetime_tuple)
        .collect::<NifResult<Vec<_>>>()?;
    let arcs = if parallel {
        propagate_teme_batch_parallel(&satellites, &instants)
    } else {
        propagate_teme_batch_serial(&satellites, &instants)
    };
    let encoded: Vec<Term<'a>> = arcs.into_iter().map(|arc| encode_arc(env, arc)).collect();
    Ok((atoms::ok(), encoded).encode(env))
}

/// Propagate one satellite through a decay latch across a time sequence. Without a latch
/// of the caller the sequence has one of its own.
#[rustler::nif(schedule = "DirtyCpu")]
fn sgp4_propagate_with_decay_latch<'a>(
    env: Env<'a>,
    tle_map: Term<'a>,
    times: Vec<LatchedTime>,
    opsmode: Term<'a>,
    latch: Option<ResourceArc<DecayLatchResource>>,
) -> NifResult<Term<'a>> {
    let opsmode = opsmode_from_term(env, opsmode)?;
    let elements = elements_from_map(env, tle_map)?;
    let satellite = Satellite::from_elements_with_opsmode(&elements, opsmode)
        .map_err(crate::errors::invalid_input)?;
    let mut own = DecayLatch::new();
    let mut kept = latch.as_ref().map(|latch| latch.lock());
    let latch = kept.as_deref_mut().unwrap_or(&mut own);
    let states: Vec<Term<'a>> = times
        .into_iter()
        .map(|time| match time {
            LatchedTime::Minutes(minutes) => {
                satellite.propagate_with_decay_latch(MinutesSinceEpoch(minutes), latch)
            }
            LatchedTime::JulianDate(jd) => {
                satellite.propagate_jd_with_decay_latch(JulianDate(jd.0, jd.1), latch)
            }
        })
        .map(|result| encode_latched_result(env, result))
        .collect();
    Ok((atoms::ok(), states).encode(env))
}

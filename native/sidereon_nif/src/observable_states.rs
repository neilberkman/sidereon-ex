//! Rustler boundary for 0.13 precise-ephemeris state batches.
//!
//! This module only owns resource lifetime and term encoding. Satellite-state
//! interpolation, gap classification, and batch contracts stay in
//! `sidereon-core`.

use std::ops::Deref;
use std::sync::{OnceLock, RwLock, RwLockReadGuard, RwLockWriteGuard};

use crate::narrow::Int;
use rustler::{Binary, Encoder, Env, Error, NifResult, OwnedBinary, ResourceArc, Term};
use sidereon_core::astro::time::model::{Instant, TimeScale};
use sidereon_core::astro::time::ExactEpochQuery;
use sidereon_core::ephemeris::{
    compare_position_series as core_compare_position_series,
    observable_states_at_j2000_s as core_states_at_j2000_s,
    observable_states_at_shared_j2000_s as core_states_at_shared_j2000_s,
    precise_interpolant_store_checksum64, MmapPreciseEphemerisInterpolant,
    ObservableEphemerisSource, ObservableStateBatch, ObservableStateElementStatus,
    ObservablesError, PreciseEphemerisInterpolant, PreciseEphemerisSamples,
    PreciseInterpolantError, PreciseInterpolantStoreError, PreciseStoreEpochError, ReferenceState,
    Sp3, Sp3InterpolationOptions, Sp3State, OBSERVABLE_STATE_MISSING_POSITION_ECEF_M,
};
use sidereon_core::observables::ObservableState;
use sidereon_core::positioning::{ClockRelativity, EphemerisSource};
use sidereon_core::DigestProvenance;
use sidereon_core::{Error as CoreError, GnssSatelliteId};

use crate::callback::nif_with_functions;
use crate::ephemeris_source::with_source_beyond_records;
use crate::observables::detailed_observables_error_term;
use crate::precise_samples::{
    decode_sample, epoch_fields, samples_error_term, EpochTerm, SampleSourceResource, SampleTerm,
};
use crate::sp3::{
    instant_from_civil_grid, interpolation_options_error_term, system_from_letter,
    unique_civil_epoch, uses_civil_grid, Sp3Resource,
};
use crate::sp3_store_grid::{sample_epochs, store_epochs};
use crate::time::ExactEpochQueryResource;

type SatTerm = (String, Int<u8>);

mod atoms {
    rustler::atoms! {
        ok,
        error,
        valid,
        gap,
        invalid_input,
        no_ephemeris,
        epoch_out_of_range,
        unknown_satellite,
        insufficient_precise_nodes,
        missing_broadcast_group_delay,
        nan,
        corrupt,
        truncated,
        io,
        parse,
        unsupported_version,
        unsupported_time_scale,
        unsupported_satellite_system,
        duplicate_satellite,
        checksum,
        satellite_checksum,
        attested_checksum_mismatch,
        verified,
        attested,
        no_product_epochs,
        unknown_label,
        not_applicable,
        unavailable,
        term,
        unhandled
    }
}

/// Resource handle holding a cached precise-ephemeris interpolant.
pub struct PreciseInterpolantResource {
    pub interpolant: PreciseEphemerisInterpolant,
    extrapolating: OnceLock<PreciseEphemerisInterpolant>,
    civil_epochs: Vec<Instant>,
}

impl PreciseInterpolantResource {
    fn shared(
        interpolant: PreciseEphemerisInterpolant,
        civil_epochs: Vec<Instant>,
    ) -> ResourceArc<Self> {
        ResourceArc::new(Self {
            interpolant,
            extrapolating: OnceLock::new(),
            civil_epochs,
        })
    }

    /// The interpolant, or a copy whose state functions extrapolate.
    pub(crate) fn source(&self, extrapolate: bool) -> &PreciseEphemerisInterpolant {
        if !extrapolate {
            return &self.interpolant;
        }
        self.extrapolating.get_or_init(|| {
            let options = self
                .interpolant
                .interpolation_options()
                .with_extrapolate(true);
            self.interpolant.clone().with_interpolation_options(options)
        })
    }
}

#[rustler::resource_impl]
impl rustler::Resource for PreciseInterpolantResource {}

type MappedInterpolant = MmapPreciseEphemerisInterpolant<'static>;

/// Resource handle holding an opened memory-mappable precise-interpolant store.
pub struct MappedPreciseInterpolantResource {
    // Empty only while `with_extrapolating` changes the option of the reader.
    interpolant: RwLock<Option<MappedInterpolant>>,
    civil_epochs: Vec<Instant>,
}

/// Shared access to the opened reader.
struct MappedInterpolantGuard<'a>(RwLockReadGuard<'a, Option<MappedInterpolant>>);

impl Deref for MappedInterpolantGuard<'_> {
    type Target = MappedInterpolant;

    fn deref(&self) -> &Self::Target {
        self.0.as_ref().expect("mapped precise interpolant is open")
    }
}

impl MappedPreciseInterpolantResource {
    fn new(interpolant: MappedInterpolant) -> Self {
        Self {
            civil_epochs: store_epochs(&interpolant),
            interpolant: RwLock::new(Some(interpolant)),
        }
    }

    fn read(&self) -> MappedInterpolantGuard<'_> {
        MappedInterpolantGuard(
            self.interpolant
                .read()
                .expect("mapped precise interpolant resource lock poisoned"),
        )
    }

    fn write(&self) -> RwLockWriteGuard<'_, Option<MappedInterpolant>> {
        self.interpolant
            .write()
            .expect("mapped precise interpolant resource lock poisoned")
    }

    /// Run `f` with the reader, extrapolating or not. A calculation with functions of the
    /// caller reads a copy and holds no lock, since one of them could use the same store.
    pub(crate) fn with_reader<R>(
        &self,
        extrapolate: bool,
        f: impl FnOnce(&MappedInterpolant) -> R,
    ) -> R {
        if crate::callback::asks_caller() {
            let bytes = self.read().as_bytes().to_vec();
            let copy = MappedInterpolant::from_vec(bytes).expect("the bytes of an opened store");
            f(&copy.with_extrapolate(extrapolate))
        } else if extrapolate {
            self.with_extrapolating(f)
        } else {
            f(&self.read())
        }
    }

    /// Run `f` with the reader extrapolating. Its arrays cannot be copied, so the
    /// option is set for the time of the call and other callers wait.
    fn with_extrapolating<R>(&self, f: impl FnOnce(&MappedInterpolant) -> R) -> R {
        let mut slot = self.write();
        *slot = slot.take().map(|reader| reader.with_extrapolate(true));
        let result = f(slot.as_ref().expect("mapped precise interpolant is open"));
        *slot = slot.take().map(|reader| reader.with_extrapolate(false));
        result
    }
}

#[rustler::resource_impl]
impl rustler::Resource for MappedPreciseInterpolantResource {}

/// The functions the state calls read from every kind of precise source.
trait PreciseSource: ObservableEphemerisSource {
    fn observable(&self) -> &(dyn ObservableEphemerisSource + Sync);
    fn scale(&self) -> TimeScale;
    fn state(&self, sat: GnssSatelliteId, epoch: Instant) -> Result<Sp3State, CoreError>;
    fn state_at_query(
        &self,
        sat: GnssSatelliteId,
        query: &ExactEpochQuery,
    ) -> Result<Sp3State, CoreError>;
}

macro_rules! precise_source {
    ($source:ty, $scale:expr, $at_query:expr) => {
        impl PreciseSource for $source {
            fn observable(&self) -> &(dyn ObservableEphemerisSource + Sync) {
                self
            }

            fn scale(&self) -> TimeScale {
                $scale(self)
            }

            fn state(&self, sat: GnssSatelliteId, epoch: Instant) -> Result<Sp3State, CoreError> {
                self.position(sat, epoch)
            }

            fn state_at_query(
                &self,
                sat: GnssSatelliteId,
                query: &ExactEpochQuery,
            ) -> Result<Sp3State, CoreError> {
                $at_query(self, sat, query)
            }
        }
    };
}

precise_source!(
    Sp3,
    |sp3: &Sp3| sp3.header.time_scale,
    Sp3::position_at_epoch_query
);
precise_source!(
    PreciseEphemerisSamples,
    PreciseEphemerisSamples::time_scale,
    |samples, sat, query| {
        PreciseEphemerisInterpolant::from_precise_ephemeris_samples(samples)
            .position_at_epoch_query(sat, query)
    }
);
precise_source!(
    PreciseEphemerisInterpolant,
    PreciseEphemerisInterpolant::time_scale,
    PreciseEphemerisInterpolant::position_at_epoch_query
);
precise_source!(
    MappedInterpolant,
    MappedInterpolant::time_scale,
    MappedInterpolant::position_at_epoch_query
);

/// Run `f` with a precise source and its epochs on the civil UTC or GLO grid.
/// `extrapolate` lets the state functions leave the records of a satellite.
fn with_precise<R>(
    source: Term<'_>,
    extrapolate: bool,
    f: impl FnOnce(&dyn PreciseSource, &[Instant]) -> R,
) -> NifResult<R> {
    if let Ok(handle) = source.decode::<ResourceArc<Sp3Resource>>() {
        let sp3 = handle.source(extrapolate);
        Ok(f(sp3, &sp3.epochs))
    } else if let Ok(handle) = source.decode::<ResourceArc<SampleSourceResource>>() {
        Ok(f(handle.source(extrapolate), &handle.civil_epochs))
    } else if let Ok(handle) = source.decode::<ResourceArc<PreciseInterpolantResource>>() {
        Ok(f(handle.source(extrapolate), &handle.civil_epochs))
    } else if let Ok(handle) = source.decode::<ResourceArc<MappedPreciseInterpolantResource>>() {
        Ok(handle.with_reader(extrapolate, |reader| f(reader, &handle.civil_epochs)))
    } else {
        Err(Error::Term(Box::new(
            "expected an SP3, precise-sample, or precise-interpolant source handle",
        )))
    }
}

/// Run `f` with any ephemeris source. With `sp3_civil_grid` the source is a precise one,
/// and scalar epochs are read on the civil grid of its product.
fn with_states<R>(
    source: Term<'_>,
    extrapolate: bool,
    sp3_civil_grid: bool,
    f: impl FnOnce(&dyn ObservableEphemerisSource) -> R,
) -> NifResult<R> {
    if sp3_civil_grid {
        return with_precise(source, extrapolate, |source, epochs| {
            with_epoch_grid(source, epochs, f)
        });
    }
    with_source_beyond_records(source, extrapolate, |source| Ok(f(source.states)))
}

/// Build a cached interpolant from a parsed SP3 product.
#[rustler::nif(schedule = "DirtyCpu")]
pub fn precise_interpolant_from_sp3<'a>(
    env: Env<'a>,
    handle: ResourceArc<Sp3Resource>,
    gap_threshold_factor: Option<f64>,
) -> NifResult<Term<'a>> {
    let mut interpolant = PreciseEphemerisInterpolant::from_sp3(&handle.sp3);
    if let Some(factor) = gap_threshold_factor {
        let opts = Sp3InterpolationOptions::new(factor).map_err(|error| {
            Error::Term(Box::new(interpolation_options_error_term(factor, error)))
        })?;
        interpolant = interpolant.with_interpolation_options(opts);
    }
    Ok((
        atoms::ok(),
        PreciseInterpolantResource::shared(interpolant, sample_epochs(handle.sp3.epochs.clone())),
    )
        .encode(env))
}

/// Build a cached interpolant from sample tuples.
#[rustler::nif(schedule = "DirtyCpu")]
pub fn precise_interpolant_from_samples<'a>(
    env: Env<'a>,
    samples: Vec<SampleTerm>,
    gap_threshold_factor: Option<f64>,
) -> NifResult<Term<'a>> {
    let mut built = Vec::with_capacity(samples.len());
    for sample in samples {
        built.push(decode_sample(sample)?);
    }

    let epochs = built.iter().map(|sample| sample.epoch).collect();
    let mut interpolant = match PreciseEphemerisInterpolant::from_samples(built) {
        Ok(interpolant) => interpolant,
        Err(PreciseInterpolantError::Samples(error)) => {
            return Ok((atoms::error(), samples_error_term(env, error)).encode(env))
        }
    };
    if let Some(factor) = gap_threshold_factor {
        let opts = Sp3InterpolationOptions::new(factor).map_err(|error| {
            Error::Term(Box::new(interpolation_options_error_term(factor, error)))
        })?;
        interpolant = interpolant.with_interpolation_options(opts);
    }
    Ok((
        atoms::ok(),
        PreciseInterpolantResource::shared(interpolant, sample_epochs(epochs)),
    )
        .encode(env))
}

/// Build a cached interpolant from an existing sample-backed source handle.
#[rustler::nif(schedule = "DirtyCpu")]
pub fn precise_interpolant_from_precise_samples<'a>(
    env: Env<'a>,
    handle: ResourceArc<SampleSourceResource>,
    gap_threshold_factor: Option<f64>,
) -> NifResult<Term<'a>> {
    let mut interpolant =
        PreciseEphemerisInterpolant::from_precise_ephemeris_samples(&handle.source);
    if let Some(factor) = gap_threshold_factor {
        let opts = Sp3InterpolationOptions::new(factor).map_err(|error| {
            Error::Term(Box::new(interpolation_options_error_term(factor, error)))
        })?;
        interpolant = interpolant.with_interpolation_options(opts);
    }
    Ok((
        atoms::ok(),
        PreciseInterpolantResource::shared(interpolant, handle.civil_epochs.clone()),
    )
        .encode(env))
}

#[rustler::nif(schedule = "DirtyCpu")]
pub fn precise_interpolant_position_at_epoch_query<'a>(
    env: Env<'a>,
    source: Term<'a>,
    system_letter: String,
    Int(prn): Int<u8>,
    query: ResourceArc<ExactEpochQueryResource>,
    extrapolate: bool,
) -> NifResult<Term<'a>> {
    let system = system_from_letter(&system_letter)?;
    let satellite = GnssSatelliteId::new(system, prn).map_err(crate::errors::invalid_input)?;
    let result = with_precise(source, extrapolate, |source, _| {
        source.state_at_query(satellite, &query.query)
    })?;

    match result {
        Ok(state) => {
            let clock = state
                .clock_s
                .map(|value| value.encode(env))
                .unwrap_or_else(|| rustler::types::atom::nil().encode(env));
            Ok((
                atoms::ok(),
                (
                    state.position.x_m,
                    state.position.y_m,
                    state.position.z_m,
                    clock,
                ),
            )
                .encode(env))
        }
        Err(CoreError::EpochOutOfRange) => {
            Ok((atoms::error(), atoms::epoch_out_of_range()).encode(env))
        }
        Err(CoreError::UnknownSatellite(satellite)) => Ok((
            atoms::error(),
            (atoms::unknown_satellite(), satellite.to_string()),
        )
            .encode(env)),
        Err(CoreError::MissingBroadcastGroupDelay(message)) => Ok((
            atoms::error(),
            (atoms::missing_broadcast_group_delay(), message),
        )
            .encode(env)),
        Err(error) => Ok((atoms::error(), error.to_string()).encode(env)),
    }
}

pub(crate) fn source_hook_result<'a, S: EphemerisSource>(
    env: Env<'a>,
    source: &S,
    satellite: GnssSatelliteId,
    state_epoch: &sidereon_core::astro::time::ExactEpochQuery,
    selection_epoch: &sidereon_core::astro::time::ExactEpochQuery,
    hook: &str,
    position_m: Option<[f64; 3]>,
) -> Term<'a> {
    match hook {
        "selected_state" => match source.try_position_clock_group_delay_selected_at_epoch_query(
            satellite,
            state_epoch,
            selection_epoch,
        ) {
            Ok(Some(state)) => {
                let ([position_x, position_y, position_z], clock_s, group_delay_s) = state.value;
                let degraded = state.degraded.map(crate::errors::degrade_reason_atom);
                (
                    atoms::ok(),
                    Some((
                        position_x,
                        position_y,
                        position_z,
                        clock_s,
                        group_delay_s,
                        degraded,
                    )),
                )
                    .encode(env)
            }
            Ok(None) => (atoms::ok(), rustler::types::atom::nil()).encode(env),
            Err(error) => source_hook_error(env, error),
        },
        "transmit_clock" => match source.try_transmit_epoch_clock_at_epoch_query(
            satellite,
            state_epoch,
            selection_epoch,
        ) {
            Ok(Some(clock)) => (
                atoms::ok(),
                (
                    clock.value,
                    clock.degraded.map(crate::errors::degrade_reason_atom),
                ),
            )
                .encode(env),
            Ok(None) => (atoms::ok(), rustler::types::atom::nil()).encode(env),
            Err(error) => source_hook_error(env, error),
        },
        "clock_relativity" => match source.clock_relativity_for_state_at_epoch_query(
            satellite,
            state_epoch,
            position_m.unwrap_or([f64::NAN; 3]),
        ) {
            ClockRelativity::NotApplicable => atoms::not_applicable().encode(env),
            ClockRelativity::Unavailable => atoms::unavailable().encode(env),
            ClockRelativity::Term(value) => (atoms::term(), value).encode(env),
        },
        "ephemeris_variance" => source
            .ephemeris_variance_at_epoch_query(satellite, state_epoch, selection_epoch)
            .encode(env),
        _ => (atoms::error(), "unknown source hook").encode(env),
    }
}

fn source_hook_error<'a>(env: Env<'a>, error: CoreError) -> Term<'a> {
    match error {
        CoreError::EpochOutOfRange => (atoms::error(), atoms::epoch_out_of_range()).encode(env),
        CoreError::UnknownSatellite(satellite) => (
            atoms::error(),
            (atoms::unknown_satellite(), satellite.to_string()),
        )
            .encode(env),
        CoreError::InsufficientPreciseNodes {
            sat,
            nodes,
            required,
        } => (
            atoms::error(),
            (
                atoms::insufficient_precise_nodes(),
                sat.to_string(),
                nodes,
                required,
            ),
        )
            .encode(env),
        CoreError::Ut1OutsideCoverage(reason) => (
            atoms::error(),
            crate::errors::ut1_outside_coverage_term(env, reason),
        )
            .encode(env),
        CoreError::MissingBroadcastGroupDelay(message) => (
            atoms::error(),
            (atoms::missing_broadcast_group_delay(), message),
        )
            .encode(env),
        other => (atoms::error(), other.to_string()).encode(env),
    }
}

/// Keeps the established Elixir positional call contract intact.
#[rustler::nif]
#[allow(clippy::too_many_arguments)]
pub fn precise_source_exact_epoch_hook<'a>(
    env: Env<'a>,
    source: Term<'a>,
    system_letter: String,
    Int(prn): Int<u8>,
    state_epoch: ResourceArc<ExactEpochQueryResource>,
    selection_epoch: ResourceArc<ExactEpochQueryResource>,
    hook: String,
    position_m: Option<(f64, f64, f64)>,
) -> NifResult<Term<'a>> {
    let system = system_from_letter(&system_letter)?;
    let satellite = GnssSatelliteId::new(system, prn).map_err(crate::errors::invalid_input)?;
    let position =
        position_m.map(|(position_x, position_y, position_z)| [position_x, position_y, position_z]);
    if hook == "clock_relativity" && position.is_none() {
        return Err(Error::Term(Box::new(
            "state position is required for clock relativity",
        )));
    }
    if let Ok(handle) = source.decode::<ResourceArc<Sp3Resource>>() {
        return Ok(source_hook_result(
            env,
            &handle.sp3,
            satellite,
            &state_epoch.query,
            &selection_epoch.query,
            &hook,
            position,
        ));
    }
    if let Ok(handle) = source.decode::<ResourceArc<crate::broadcast::BroadcastResource>>() {
        return Ok(source_hook_result(
            env,
            &handle.store,
            satellite,
            &state_epoch.query,
            &selection_epoch.query,
            &hook,
            position,
        ));
    }
    if let Ok(handle) = source.decode::<ResourceArc<SampleSourceResource>>() {
        return Ok(source_hook_result(
            env,
            handle.interpolant(false),
            satellite,
            &state_epoch.query,
            &selection_epoch.query,
            &hook,
            position,
        ));
    }
    if let Ok(handle) = source.decode::<ResourceArc<PreciseInterpolantResource>>() {
        return Ok(source_hook_result(
            env,
            &handle.interpolant,
            satellite,
            &state_epoch.query,
            &selection_epoch.query,
            &hook,
            position,
        ));
    }
    if let Ok(handle) = source.decode::<ResourceArc<MappedPreciseInterpolantResource>>() {
        let interpolant = handle.read();
        return Ok(source_hook_result(
            env,
            &*interpolant,
            satellite,
            &state_epoch.query,
            &selection_epoch.query,
            &hook,
            position,
        ));
    }
    Err(Error::Term(Box::new(
        "expected a precise ephemeris source handle",
    )))
}

#[rustler::nif]
pub fn precise_source_query_time_scale(source: Term<'_>) -> NifResult<Option<String>> {
    if let Ok(handle) = source.decode::<ResourceArc<Sp3Resource>>() {
        return Ok(handle
            .sp3
            .query_time_scale()
            .map(|scale| scale.abbrev().to_string()));
    }
    if let Ok(handle) = source.decode::<ResourceArc<crate::broadcast::BroadcastResource>>() {
        return Ok(handle
            .store
            .query_time_scale()
            .map(|scale| scale.abbrev().to_string()));
    }
    if let Ok(handle) = source.decode::<ResourceArc<SampleSourceResource>>() {
        return Ok(handle
            .interpolant(false)
            .query_time_scale()
            .map(|scale| scale.abbrev().to_string()));
    }
    if let Ok(handle) = source.decode::<ResourceArc<PreciseInterpolantResource>>() {
        return Ok(handle
            .interpolant
            .query_time_scale()
            .map(|scale| scale.abbrev().to_string()));
    }
    if let Ok(handle) = source.decode::<ResourceArc<MappedPreciseInterpolantResource>>() {
        return Ok(handle
            .read()
            .query_time_scale()
            .map(|scale| scale.abbrev().to_string()));
    }
    Err(Error::Term(Box::new(
        "expected a precise ephemeris source handle",
    )))
}

#[rustler::nif]
pub fn precise_source_velocity_selected_at_epoch_query<'a>(
    env: Env<'a>,
    source: Term<'a>,
    system_letter: String,
    Int(prn): Int<u8>,
    epoch: ResourceArc<ExactEpochQueryResource>,
    selection_j2000_s: f64,
) -> NifResult<Term<'a>> {
    let system = system_from_letter(&system_letter)?;
    let satellite = GnssSatelliteId::new(system, prn).map_err(crate::errors::invalid_input)?;
    let result = if let Ok(handle) = source.decode::<ResourceArc<Sp3Resource>>() {
        handle
            .sp3
            .velocity_selected_at_epoch_query(satellite, &epoch.query, selection_j2000_s)
    } else if let Ok(handle) = source.decode::<ResourceArc<crate::broadcast::BroadcastResource>>() {
        handle
            .store
            .velocity_selected_at_epoch_query(satellite, &epoch.query, selection_j2000_s)
    } else if let Ok(handle) = source.decode::<ResourceArc<SampleSourceResource>>() {
        handle
            .source
            .velocity_selected_at_epoch_query(satellite, &epoch.query, selection_j2000_s)
    } else if let Ok(handle) = source.decode::<ResourceArc<PreciseInterpolantResource>>() {
        handle.interpolant.velocity_selected_at_epoch_query(
            satellite,
            &epoch.query,
            selection_j2000_s,
        )
    } else if let Ok(handle) = source.decode::<ResourceArc<MappedPreciseInterpolantResource>>() {
        handle
            .read()
            .velocity_selected_at_epoch_query(satellite, &epoch.query, selection_j2000_s)
    } else {
        return Err(Error::Term(Box::new(
            "expected a precise ephemeris source handle",
        )));
    };
    match result {
        Ok([vx, vy, vz]) => Ok((atoms::ok(), (vx, vy, vz)).encode(env)),
        Err(error) => {
            Ok((atoms::error(), detailed_observables_error_term(env, &error)).encode(env))
        }
    }
}

/// Position-interpolation gap threshold factor carried by the interpolant or opened artifact.
#[rustler::nif]
pub fn precise_interpolant_gap_threshold_factor(source: Term<'_>) -> NifResult<f64> {
    if let Ok(handle) = source.decode::<ResourceArc<PreciseInterpolantResource>>() {
        Ok(handle
            .interpolant
            .interpolation_options()
            .gap_threshold_factor())
    } else if let Ok(handle) = source.decode::<ResourceArc<MappedPreciseInterpolantResource>>() {
        Ok(handle.read().interpolation_options().gap_threshold_factor())
    } else {
        Err(Error::Term(Box::new(
            "expected a precise-interpolant handle",
        )))
    }
}

/// Time-scale abbreviation for the interpolant's source epochs.
#[rustler::nif]
pub fn precise_interpolant_time_scale(source: Term<'_>) -> NifResult<String> {
    if let Ok(handle) = source.decode::<ResourceArc<PreciseInterpolantResource>>() {
        Ok(handle.interpolant.time_scale().abbrev().to_string())
    } else if let Ok(handle) = source.decode::<ResourceArc<MappedPreciseInterpolantResource>>() {
        Ok(handle.read().time_scale().abbrev().to_string())
    } else {
        Err(Error::Term(Box::new(
            "expected a precise-interpolant handle",
        )))
    }
}

/// Satellite ids available in the cached interpolant.
#[rustler::nif]
pub fn precise_interpolant_satellite_ids(source: Term<'_>) -> NifResult<Vec<String>> {
    if let Ok(handle) = source.decode::<ResourceArc<PreciseInterpolantResource>>() {
        Ok(handle
            .interpolant
            .satellites()
            .map(|sat| sat.to_string())
            .collect())
    } else if let Ok(handle) = source.decode::<ResourceArc<MappedPreciseInterpolantResource>>() {
        Ok(handle
            .read()
            .satellites()
            .iter()
            .map(|sat| sat.to_string())
            .collect())
    } else {
        Err(Error::Term(Box::new(
            "expected a precise-interpolant handle",
        )))
    }
}

/// Build canonical precise-interpolant store bytes from a parsed SP3 product.
#[rustler::nif(schedule = "DirtyCpu")]
pub fn precise_interpolant_store_bytes_from_sp3<'a>(
    env: Env<'a>,
    handle: ResourceArc<Sp3Resource>,
    gap_threshold_factor: Option<f64>,
) -> NifResult<Term<'a>> {
    let mut interpolant = PreciseEphemerisInterpolant::from_sp3(&handle.sp3);
    if let Some(factor) = gap_threshold_factor {
        let opts = Sp3InterpolationOptions::new(factor).map_err(|error| {
            Error::Term(Box::new(interpolation_options_error_term(factor, error)))
        })?;
        interpolant = interpolant.with_interpolation_options(opts);
    }
    Ok(match interpolant.to_mmap_store_bytes() {
        Ok(bytes) => (atoms::ok(), bytes_to_binary(env, &bytes)).encode(env),
        Err(error) => (atoms::error(), store_error_term(env, error)).encode(env),
    })
}

/// Build canonical precise-interpolant store bytes from a fitted interpolant.
#[rustler::nif(schedule = "DirtyCpu")]
pub fn precise_interpolant_store_bytes_from_interpolant<'a>(
    env: Env<'a>,
    handle: ResourceArc<PreciseInterpolantResource>,
    gap_threshold_factor: Option<f64>,
) -> NifResult<Term<'a>> {
    let mut interpolant = handle.interpolant.clone();
    if let Some(factor) = gap_threshold_factor {
        let opts = Sp3InterpolationOptions::new(factor).map_err(|error| {
            Error::Term(Box::new(interpolation_options_error_term(factor, error)))
        })?;
        interpolant = interpolant.with_interpolation_options(opts);
    }
    Ok(match interpolant.to_mmap_store_bytes() {
        Ok(bytes) => (atoms::ok(), bytes_to_binary(env, &bytes)).encode(env),
        Err(error) => (atoms::error(), store_error_term(env, error)).encode(env),
    })
}

/// Open canonical precise-interpolant store bytes into an evaluation handle.
#[rustler::nif(schedule = "DirtyCpu")]
pub fn precise_interpolant_store_open<'a>(env: Env<'a>, bytes: Binary<'a>) -> Term<'a> {
    match MmapPreciseEphemerisInterpolant::from_vec(bytes.as_slice().to_vec()) {
        Ok(interpolant) => (
            atoms::ok(),
            ResourceArc::new(MappedPreciseInterpolantResource::new(interpolant)),
        )
            .encode(env),
        Err(error) => (atoms::error(), store_error_term(env, error)).encode(env),
    }
}

/// Open a precise-interpolant artifact using a caller-attested checksum.
#[rustler::nif(schedule = "DirtyCpu")]
pub fn precise_interpolant_store_from_path_attested<'a>(
    env: Env<'a>,
    path: String,
    claimed_checksum64: u64,
) -> Term<'a> {
    match MmapPreciseEphemerisInterpolant::from_path_attested(path, claimed_checksum64) {
        Ok(interpolant) => (
            atoms::ok(),
            ResourceArc::new(MappedPreciseInterpolantResource::new(interpolant)),
        )
            .encode(env),
        Err(error) => (atoms::error(), store_error_term(env, error)).encode(env),
    }
}

/// Return the checksum for precise-interpolant store bytes.
#[rustler::nif(schedule = "DirtyCpu")]
pub fn precise_interpolant_store_checksum64_bytes(bytes: Binary<'_>) -> u64 {
    precise_interpolant_store_checksum64(bytes.as_slice())
}

/// Return the checksum for an opened precise-interpolant store handle.
#[rustler::nif(schedule = "DirtyCpu")]
pub fn precise_interpolant_store_checksum64_handle(
    handle: ResourceArc<MappedPreciseInterpolantResource>,
) -> u64 {
    handle.read().checksum64()
}

/// Return who computed the checksum carried by an opened artifact handle.
#[rustler::nif]
pub fn precise_interpolant_store_digest_provenance(
    handle: ResourceArc<MappedPreciseInterpolantResource>,
) -> rustler::Atom {
    match handle.read().digest_provenance() {
        DigestProvenance::Verified => atoms::verified(),
        DigestProvenance::Attested => atoms::attested(),
    }
}

/// Verify the file-level and per-satellite payload checksums.
#[rustler::nif(schedule = "DirtyCpu")]
pub fn precise_interpolant_store_verify<'a>(
    env: Env<'a>,
    handle: ResourceArc<MappedPreciseInterpolantResource>,
) -> Term<'a> {
    match handle
        .write()
        .as_mut()
        .expect("mapped precise interpolant is open")
        .verify()
    {
        Ok(()) => atoms::ok().encode(env),
        Err(error) => (atoms::error(), store_error_term(env, error)).encode(env),
    }
}

/// Return the bytes backing an opened artifact handle.
#[rustler::nif(schedule = "DirtyCpu")]
pub fn precise_interpolant_store_bytes_handle<'a>(
    env: Env<'a>,
    handle: ResourceArc<MappedPreciseInterpolantResource>,
) -> Term<'a> {
    bytes_to_binary(env, handle.read().as_bytes())
}

/// Return the byte length of an opened artifact handle.
#[rustler::nif]
pub fn precise_interpolant_store_byte_len_handle(
    handle: ResourceArc<MappedPreciseInterpolantResource>,
) -> u64 {
    handle.read().as_bytes().len() as u64
}

/// Whether an opened artifact is mapped from its file.
#[rustler::nif]
pub fn precise_interpolant_store_memory_mapped(
    handle: ResourceArc<MappedPreciseInterpolantResource>,
) -> bool {
    handle.read().is_memory_mapped()
}

fn store_epoch_error_term(env: Env<'_>, error: PreciseStoreEpochError) -> Term<'_> {
    match error {
        PreciseStoreEpochError::NoProductEpochs { version } => {
            (atoms::no_product_epochs(), version).encode(env)
        }
        PreciseStoreEpochError::UnknownLabel { index } => {
            (atoms::unknown_label(), index).encode(env)
        }
        PreciseStoreEpochError::UnknownSatellite(sat) => {
            (atoms::unknown_satellite(), sat.to_string()).encode(env)
        }
        other => other.to_string().encode(env),
    }
}

/// The epochs of the product an opened artifact was written from.
#[rustler::nif(schedule = "DirtyCpu")]
pub fn precise_interpolant_store_product_epochs<'a>(
    env: Env<'a>,
    handle: ResourceArc<MappedPreciseInterpolantResource>,
) -> Term<'a> {
    match handle.read().product_epochs() {
        Ok(epochs) => {
            let epochs: Vec<EpochTerm> = epochs.into_iter().map(epoch_fields).collect();
            (atoms::ok(), epochs).encode(env)
        }
        Err(error) => (atoms::error(), store_epoch_error_term(env, error)).encode(env),
    }
}

#[derive(rustler::NifMap)]
#[rustler(encode)]
struct StoreRecordTerm {
    epoch_index: usize,
    position_ecef_m: Option<(f64, f64, f64)>,
    clock_s: Option<f64>,
    clock_event: bool,
}

/// The records of one satellite in an opened artifact, in the order of the epochs.
#[rustler::nif(schedule = "DirtyCpu")]
pub fn precise_interpolant_store_product_records<'a>(
    env: Env<'a>,
    handle: ResourceArc<MappedPreciseInterpolantResource>,
    satellite: SatTerm,
) -> NifResult<Term<'a>> {
    let satellite = decode_satellites(vec![satellite])?[0];
    let records = handle.read().product_records(satellite);
    Ok(match records {
        Ok(records) => {
            let records: Vec<StoreRecordTerm> = records
                .into_iter()
                .map(|record| StoreRecordTerm {
                    epoch_index: record.epoch_index,
                    position_ecef_m: record.position_ecef_m.map(|[x, y, z]| (x, y, z)),
                    clock_s: record.clock_s,
                    clock_event: record.clock_event,
                })
                .collect();
            (atoms::ok(), records).encode(env)
        }
        Err(error) => (atoms::error(), store_epoch_error_term(env, error)).encode(env),
    })
}

/// Position sentinel used by failed observable-state batch rows.
#[rustler::nif]
pub fn observable_state_missing_position_ecef_m<'a>(env: Env<'a>) -> Term<'a> {
    encode_position(env, OBSERVABLE_STATE_MISSING_POSITION_ECEF_M)
}

/// Evaluate satellite states for parallel satellite and epoch arrays.
fn observable_states_at_j2000_s<'a>(
    env: Env<'a>,
    source: Term<'a>,
    satellites: Vec<SatTerm>,
    epochs_j2000_s: Vec<f64>,
    sp3_civil_grid: bool,
    extrapolate: bool,
) -> NifResult<Term<'a>> {
    let satellites = decode_satellites(satellites)?;
    let result = with_states(source, extrapolate, sp3_civil_grid, |source| {
        core_states_at_j2000_s(source, &satellites, &epochs_j2000_s)
    })?;

    Ok(match result {
        Ok(batch) => (atoms::ok(), encode_batch(env, &batch)).encode(env),
        Err(error) => (atoms::error(), observables_error_reason(env, &error)).encode(env),
    })
}

nif_with_functions!(observable_states_at_j2000_s(
    source,
    satellites,
    epochs_j2000_s,
    sp3_civil_grid,
    extrapolate
));

#[derive(rustler::NifMap)]
struct DivergenceTerm {
    query_j2000_s: f64,
    interpolated_position_m: (f64, f64, f64),
    reference_position_m: (f64, f64, f64),
    position_diff_m: (f64, f64, f64),
    position_norm_m: f64,
    interpolated_clock_s: Option<f64>,
    reference_clock_s: Option<f64>,
    clock_diff_s: Option<f64>,
}

#[derive(rustler::NifMap)]
struct ComparisonTerm {
    per_epoch: Vec<DivergenceTerm>,
    max_position_norm_m: f64,
    rms_position_norm_m: f64,
    max_abs_clock_diff_s: Option<f64>,
}

/// A state of the reference: the time in seconds since J2000, the position in metres and the
/// clock in seconds.
type ReferenceStateTerm = (f64, (f64, f64, f64), Option<f64>);

/// Difference the states of one satellite with a reference series.
fn compare_position_series<'a>(
    env: Env<'a>,
    source: Term<'a>,
    satellite: SatTerm,
    reference: Vec<ReferenceStateTerm>,
    extrapolate: bool,
) -> NifResult<Term<'a>> {
    let satellite = decode_satellites(vec![satellite])?[0];
    let reference: Vec<ReferenceState> = reference
        .into_iter()
        .map(|(query_j2000_s, (x, y, z), clock_s)| ReferenceState {
            query_j2000_s,
            position_ecef_m: [x, y, z],
            clock_s,
        })
        .collect();
    let result = with_states(source, extrapolate, false, |source| {
        core_compare_position_series(source, satellite, &reference)
    })?;
    Ok(match result {
        Ok(comparison) => {
            let vector = |[x, y, z]: [f64; 3]| (x, y, z);
            let comparison = ComparisonTerm {
                per_epoch: comparison
                    .per_epoch
                    .into_iter()
                    .map(|row| DivergenceTerm {
                        query_j2000_s: row.query_j2000_s,
                        interpolated_position_m: vector(row.interpolated_position_m),
                        reference_position_m: vector(row.reference_position_m),
                        position_diff_m: vector(row.position_diff_m),
                        position_norm_m: row.position_norm_m,
                        interpolated_clock_s: row.interpolated_clock_s,
                        reference_clock_s: row.reference_clock_s,
                        clock_diff_s: row.clock_diff_s,
                    })
                    .collect(),
                max_position_norm_m: comparison.max_position_norm_m,
                rms_position_norm_m: comparison.rms_position_norm_m,
                max_abs_clock_diff_s: comparison.max_abs_clock_diff_s,
            };
            (atoms::ok(), comparison).encode(env)
        }
        Err(error) => (atoms::error(), observables_error_reason(env, &error)).encode(env),
    })
}

nif_with_functions!(compare_position_series(
    source,
    satellite,
    reference,
    extrapolate
));

/// Evaluate satellite states and preserve the typed cause of each row failure.
fn observable_states_at_j2000_s_detailed<'a>(
    env: Env<'a>,
    source: Term<'a>,
    satellites: Vec<SatTerm>,
    epochs_j2000_s: Vec<f64>,
    extrapolate: bool,
) -> NifResult<Term<'a>> {
    let satellites = decode_satellites(satellites)?;
    let result = with_states(source, extrapolate, false, |source| {
        core_states_at_j2000_s(source, &satellites, &epochs_j2000_s)
    })?;

    Ok(match result {
        Ok(batch) => (atoms::ok(), encode_batch_detailed(env, &batch)).encode(env),
        Err(error) => (atoms::error(), detailed_observables_error_term(env, &error)).encode(env),
    })
}

nif_with_functions!(observable_states_at_j2000_s_detailed(
    source,
    satellites,
    epochs_j2000_s,
    extrapolate
));

/// Evaluate satellite states for many satellites at one shared epoch.
fn observable_states_at_shared_j2000_s<'a>(
    env: Env<'a>,
    source: Term<'a>,
    satellites: Vec<SatTerm>,
    epoch_j2000_s: f64,
    extrapolate: bool,
) -> NifResult<Term<'a>> {
    let satellites = decode_satellites(satellites)?;
    let batch = with_states(source, extrapolate, false, |source| {
        core_states_at_shared_j2000_s(source, &satellites, epoch_j2000_s)
    })?;
    Ok((atoms::ok(), encode_batch(env, &batch)).encode(env))
}

nif_with_functions!(observable_states_at_shared_j2000_s(
    source,
    satellites,
    epoch_j2000_s,
    extrapolate
));

struct StateSource<F>(F);

impl<F> ObservableEphemerisSource for StateSource<F>
where
    F: Fn(GnssSatelliteId, f64) -> Result<ObservableState, ObservablesError>,
{
    fn observable_state_at_j2000_s(
        &self,
        sat: GnssSatelliteId,
        seconds: f64,
    ) -> Result<ObservableState, ObservablesError> {
        (self.0)(sat, seconds)
    }
}

/// Read scalar epochs on the civil UTC or GLO grid, where an epoch of the product
/// stands for its own label. The other scales have one number per epoch.
fn with_epoch_grid<R>(
    source: &dyn PreciseSource,
    civil_epochs: &[Instant],
    f: impl FnOnce(&dyn ObservableEphemerisSource) -> R,
) -> R {
    let scale = source.scale();
    if !uses_civil_grid(scale) {
        return f(source.observable());
    }
    f(&StateSource(|sat, seconds| {
        let epoch = match unique_civil_epoch(civil_epochs, seconds) {
            Some(epoch) => Some(epoch),
            None => instant_from_civil_grid(scale, seconds).map_err(ObservablesError::Ephemeris)?,
        };
        let Some(epoch) = epoch else {
            if !source.allows_extrapolation() && source.extrapolates_at_j2000_s(sat, seconds) {
                return Err(ObservablesError::Ephemeris(CoreError::EpochOutOfRange));
            }
            return source.observable_state_at_j2000_s(sat, seconds);
        };
        let state = source
            .state(sat, epoch)
            .map_err(ObservablesError::Ephemeris)?;
        Ok(ObservableState {
            position_ecef_m: state.position.as_array(),
            clock_s: state.clock_s,
        })
    }))
}

pub(crate) fn decode_satellites(satellites: Vec<SatTerm>) -> NifResult<Vec<GnssSatelliteId>> {
    let mut decoded = Vec::with_capacity(satellites.len());
    for (letter, Int(prn)) in satellites {
        let system = system_from_letter(&letter)?;
        decoded.push(GnssSatelliteId::new(system, prn).map_err(crate::errors::invalid_input)?);
    }
    Ok(decoded)
}

fn encode_batch<'a>(env: Env<'a>, batch: &ObservableStateBatch) -> Term<'a> {
    let positions: Vec<Term<'a>> = batch
        .positions_ecef_m
        .iter()
        .map(|position| encode_position(env, *position))
        .collect();
    let statuses: Vec<Term<'a>> = (0..batch.len())
        .map(|index| {
            match batch.element_status(index) {
                Some(ObservableStateElementStatus::Valid) => atoms::valid(),
                Some(ObservableStateElementStatus::Gap) => atoms::gap(),
                Some(ObservableStateElementStatus::Error) | None => atoms::error(),
            }
            .encode(env)
        })
        .collect();
    let results: Vec<Term<'a>> = batch
        .element_results
        .iter()
        .map(|result| match result {
            Ok(()) => atoms::ok().encode(env),
            Err(error) => (atoms::error(), observables_error_reason(env, error)).encode(env),
        })
        .collect();

    (positions, batch.clocks_s.clone(), statuses, results).encode(env)
}

fn encode_batch_detailed<'a>(env: Env<'a>, batch: &ObservableStateBatch) -> Term<'a> {
    let positions: Vec<Term<'a>> = batch
        .positions_ecef_m
        .iter()
        .map(|position| encode_position(env, *position))
        .collect();
    let statuses: Vec<Term<'a>> = (0..batch.len())
        .map(|index| {
            match batch.element_status(index) {
                Some(ObservableStateElementStatus::Valid) => atoms::valid(),
                Some(ObservableStateElementStatus::Gap) => atoms::gap(),
                Some(ObservableStateElementStatus::Error) | None => atoms::error(),
            }
            .encode(env)
        })
        .collect();
    let results: Vec<Term<'a>> = batch
        .element_results
        .iter()
        .map(|result| match result {
            Ok(()) => atoms::ok().encode(env),
            Err(error) => (atoms::error(), detailed_observables_error_term(env, error)).encode(env),
        })
        .collect();
    (positions, batch.clocks_s.clone(), statuses, results).encode(env)
}

pub(crate) fn observables_error_reason<'a>(env: Env<'a>, error: &ObservablesError) -> Term<'a> {
    match error {
        ObservablesError::InvalidInput { field, kind } => {
            (atoms::invalid_input(), field.to_string(), kind.to_string()).encode(env)
        }
        ObservablesError::NoEphemeris => atoms::no_ephemeris().encode(env),
        ObservablesError::Media(err) => {
            (atoms::invalid_input(), "media".to_string(), err.to_string()).encode(env)
        }
        ObservablesError::Ephemeris(CoreError::EpochOutOfRange) => {
            atoms::epoch_out_of_range().encode(env)
        }
        ObservablesError::Ephemeris(CoreError::UnknownSatellite(sat)) => {
            (atoms::unknown_satellite(), sat.to_string()).encode(env)
        }
        ObservablesError::Ephemeris(CoreError::MissingBroadcastGroupDelay(message)) => {
            (atoms::missing_broadcast_group_delay(), message.clone()).encode(env)
        }
        ObservablesError::Ephemeris(CoreError::Ut1OutsideCoverage(reason)) => {
            crate::errors::ut1_outside_coverage_term(env, *reason)
        }
        ObservablesError::Ephemeris(error) => error.to_string().encode(env),
    }
}

fn encode_position<'a>(env: Env<'a>, array: [f64; 3]) -> Term<'a> {
    (
        encode_float_or_nan(env, array[0]),
        encode_float_or_nan(env, array[1]),
        encode_float_or_nan(env, array[2]),
    )
        .encode(env)
}

fn encode_float_or_nan<'a>(env: Env<'a>, value: f64) -> Term<'a> {
    if value.is_nan() {
        atoms::nan().encode(env)
    } else {
        value.encode(env)
    }
}

fn bytes_to_binary<'a>(env: Env<'a>, bytes: &[u8]) -> Term<'a> {
    let mut binary =
        OwnedBinary::new(bytes.len()).expect("allocate precise interpolant store binary");
    binary.as_mut_slice().copy_from_slice(bytes);
    binary.release(env).encode(env)
}

fn store_error_term<'a>(env: Env<'a>, error: PreciseInterpolantStoreError) -> Term<'a> {
    match error {
        PreciseInterpolantStoreError::Io { path, message } => {
            (atoms::io(), path.display().to_string(), message).encode(env)
        }
        PreciseInterpolantStoreError::Parse { reason } if parse_reason_is_truncated(&reason) => {
            (atoms::truncated(), reason).encode(env)
        }
        PreciseInterpolantStoreError::Parse { reason } => {
            (atoms::corrupt(), (atoms::parse(), reason)).encode(env)
        }
        PreciseInterpolantStoreError::UnsupportedVersion { version } => {
            (atoms::corrupt(), (atoms::unsupported_version(), version)).encode(env)
        }
        PreciseInterpolantStoreError::UnsupportedTimeScale { tag } => {
            (atoms::corrupt(), (atoms::unsupported_time_scale(), tag)).encode(env)
        }
        PreciseInterpolantStoreError::UnsupportedSatelliteSystem { tag } => (
            atoms::corrupt(),
            (atoms::unsupported_satellite_system(), tag),
        )
            .encode(env),
        PreciseInterpolantStoreError::DuplicateSatellite { sat } => (
            atoms::corrupt(),
            (atoms::duplicate_satellite(), sat.to_string()),
        )
            .encode(env),
        PreciseInterpolantStoreError::Checksum { expected, found } => {
            (atoms::corrupt(), (atoms::checksum(), expected, found)).encode(env)
        }
        PreciseInterpolantStoreError::SatelliteChecksum {
            sat,
            expected,
            found,
        } => (
            atoms::corrupt(),
            (
                atoms::satellite_checksum(),
                sat.to_string(),
                expected,
                found,
            ),
        )
            .encode(env),
        PreciseInterpolantStoreError::AttestedChecksumMismatch { claimed, declared } => {
            (atoms::attested_checksum_mismatch(), claimed, declared).encode(env)
        }
        other => (atoms::unhandled(), other.to_string()).encode(env),
    }
}

fn parse_reason_is_truncated(reason: &str) -> bool {
    let lower = reason.to_ascii_lowercase();
    lower.contains("trunc")
        || lower.contains("short")
        || lower.contains("needs at least")
        || lower.contains("out of bounds")
        || lower.contains("past end")
}

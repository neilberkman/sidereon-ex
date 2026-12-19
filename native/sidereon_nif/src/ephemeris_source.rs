//! Shared Rustler dispatch over exposed `EphemerisSource`,
//! `ObservableEphemerisSource`, and `RinexSppAssemblySource` handles.

use rustler::{Atom, Encoder, Env, Error, NifMap, NifResult, NifTuple, ResourceArc, Term};
use sidereon_core::ephemeris::{
    BroadcastEphemeris, EphemerisSource, ObservableEphemerisSource, PreciseEphemerisInterpolant,
    Sp3,
};
use sidereon_core::positioning::{RinexSppAssemblySource, RinexSppSource};
use sidereon_core::GnssSatelliteId;

use crate::antex::AntexResource;
use crate::broadcast::BroadcastResource;
use crate::errors::{degrade_reason_atom, ut1_outside_coverage_term};
use crate::observable_states::{MappedPreciseInterpolantResource, PreciseInterpolantResource};
use crate::precise_samples::SampleSourceResource;
use crate::sbas::{corrected_source as sbas_corrected_source, sbas_geo, SbasStoreResource};
use crate::sp3::Sp3Resource;
use crate::ssr::{
    configured_source as ssr_configured_source, correction_size_policy, fallback_policy,
    lock_store, satellite_attitude, SsrStoreResource,
};

mod atoms {
    rustler::atoms! {
        ok,
        error,
        ssr,
        sbas,
        rinex_spp
    }
}

#[derive(NifTuple)]
struct SsrSourceTuple {
    tag: Atom,
    broadcast: ResourceArc<BroadcastResource>,
    store: ResourceArc<SsrStoreResource>,
    fallback_to_broadcast: bool,
    regional_providers: Vec<u16>,
    size_policy: String,
    satellite_antex: Option<ResourceArc<AntexResource>>,
    attitude: String,
}

#[derive(NifTuple)]
struct SbasSourceTuple {
    tag: Atom,
    broadcast: ResourceArc<BroadcastResource>,
    store: ResourceArc<SbasStoreResource>,
    geo_id: String,
    mode: String,
}

#[derive(NifTuple)]
struct RinexSppSourceTuple<'a> {
    tag: Atom,
    inner: Term<'a>,
    broadcast: Option<ResourceArc<BroadcastResource>>,
}

/// Dispatch a decoded Elixir ephemeris source term to any callback accepting
/// `&dyn EphemerisSource`.
///
/// Supports `SP3`, `Broadcast`, `PreciseEphemeris` (sample-backed),
/// `PreciseEphemeris.Interpolant`, `PreciseEphemeris.InterpolantArtifact`,
/// `SSR.CorrectedEphemeris`, `SBAS.CorrectedEphemeris`, and `SPP.RinexSppSource`.
pub(crate) fn with_ephemeris_source<R>(
    term: Term<'_>,
    f: impl FnOnce(&dyn EphemerisSource) -> NifResult<R>,
) -> NifResult<R> {
    let mut slot = Some(f);
    with_ephemeris_source_dyn(term, &mut |source| {
        slot.take().expect("ephemeris callback invoked once")(source)
    })
}

fn with_ephemeris_source_dyn<R>(
    term: Term<'_>,
    f: &mut dyn FnMut(&dyn EphemerisSource) -> NifResult<R>,
) -> NifResult<R> {
    if let Ok(handle) = term.decode::<ResourceArc<Sp3Resource>>() {
        return f(&handle.sp3);
    }
    if let Ok(handle) = term.decode::<ResourceArc<BroadcastResource>>() {
        return f(&handle.store);
    }
    if let Ok(handle) = term.decode::<ResourceArc<SampleSourceResource>>() {
        let interpolant =
            PreciseEphemerisInterpolant::from_precise_ephemeris_samples(&handle.source);
        return f(&interpolant);
    }
    if let Ok(handle) = term.decode::<ResourceArc<PreciseInterpolantResource>>() {
        return f(&handle.interpolant);
    }
    if let Ok(handle) = term.decode::<ResourceArc<MappedPreciseInterpolantResource>>() {
        let guard = handle.read();
        return f(&*guard);
    }
    if let Ok(tuple) = term.decode::<SsrSourceTuple>() {
        if tuple.tag == atoms::ssr() {
            let size_policy = correction_size_policy(&tuple.size_policy)?;
            let attitude = satellite_attitude(&tuple.attitude)?;
            let cloned_store = lock_store(&tuple.store)?.clone();
            let source = ssr_configured_source(
                &tuple.broadcast,
                &cloned_store,
                fallback_policy(tuple.fallback_to_broadcast, tuple.regional_providers),
                size_policy,
                attitude,
                tuple.satellite_antex.as_deref(),
            );
            return f(&source);
        }
    }
    if let Ok(tuple) = term.decode::<SbasSourceTuple>() {
        if tuple.tag == atoms::sbas() {
            let geo = sbas_geo(&tuple.geo_id)?;
            let source = sbas_corrected_source(&tuple.broadcast, &tuple.store, geo, &tuple.mode)?;
            return f(&source);
        }
    }
    if let Ok(tuple) = term.decode::<RinexSppSourceTuple<'_>>() {
        if tuple.tag == atoms::rinex_spp() {
            return with_ephemeris_source_dyn(tuple.inner, &mut |inner_source| {
                let wrapped = match tuple.broadcast.as_deref() {
                    Some(nav) => RinexSppSource::with_broadcast_context(inner_source, &nav.store),
                    None => RinexSppSource::new(inner_source),
                };
                f(&wrapped)
            });
        }
    }
    Err(Error::Term(Box::new("expected an ephemeris source handle")))
}

/// Callback trait for polymorphic operations needing both `EphemerisSource` and
/// `ObservableEphemerisSource`.
pub(crate) trait ObservableEphemerisOp<R> {
    fn run<S>(self, source: &S, sp3: Option<&Sp3>) -> NifResult<R>
    where
        S: EphemerisSource + ObservableEphemerisSource;
}

/// Dispatch an Elixir ephemeris source term to an operation requiring both
/// `EphemerisSource` and `ObservableEphemerisSource`.
pub(crate) fn with_observable_ephemeris_source<R>(
    term: Term<'_>,
    op: impl ObservableEphemerisOp<R>,
) -> NifResult<R> {
    if let Ok(handle) = term.decode::<ResourceArc<Sp3Resource>>() {
        return op.run(&handle.sp3, Some(&handle.sp3));
    }
    if let Ok(handle) = term.decode::<ResourceArc<BroadcastResource>>() {
        return op.run(&handle.store, None);
    }
    if let Ok(handle) = term.decode::<ResourceArc<SampleSourceResource>>() {
        let interpolant =
            PreciseEphemerisInterpolant::from_precise_ephemeris_samples(&handle.source);
        return op.run(&interpolant, None);
    }
    if let Ok(handle) = term.decode::<ResourceArc<PreciseInterpolantResource>>() {
        return op.run(&handle.interpolant, None);
    }
    if let Ok(handle) = term.decode::<ResourceArc<MappedPreciseInterpolantResource>>() {
        let guard = handle.read();
        return op.run(&*guard, None);
    }
    if let Ok(tuple) = term.decode::<SsrSourceTuple>() {
        if tuple.tag == atoms::ssr() {
            let size_policy = correction_size_policy(&tuple.size_policy)?;
            let attitude = satellite_attitude(&tuple.attitude)?;
            let cloned_store = lock_store(&tuple.store)?.clone();
            let source = ssr_configured_source(
                &tuple.broadcast,
                &cloned_store,
                fallback_policy(tuple.fallback_to_broadcast, tuple.regional_providers),
                size_policy,
                attitude,
                tuple.satellite_antex.as_deref(),
            );
            return op.run(&source, None);
        }
    }
    if let Ok(tuple) = term.decode::<SbasSourceTuple>() {
        if tuple.tag == atoms::sbas() {
            let geo = sbas_geo(&tuple.geo_id)?;
            let source = sbas_corrected_source(&tuple.broadcast, &tuple.store, geo, &tuple.mode)?;
            return op.run(&source, None);
        }
    }
    Err(Error::Term(Box::new(
        "expected an observable ephemeris source handle",
    )))
}

/// Callback trait for polymorphic operations needing `RinexSppAssemblySource`.
pub(crate) trait RinexSppAssemblyOp<R> {
    fn run<S>(self, source: &S) -> NifResult<R>
    where
        S: EphemerisSource + RinexSppAssemblySource;
}

/// Dispatch a `Broadcast`, `Sp3`, or `RinexSppSource` term to an operation
/// requiring `RinexSppAssemblySource`.
pub(crate) fn with_rinex_spp_assembly_source<R>(
    term: Term<'_>,
    op: impl RinexSppAssemblyOp<R>,
) -> NifResult<R> {
    if let Ok(handle) = term.decode::<ResourceArc<BroadcastResource>>() {
        let store: &BroadcastEphemeris = &handle.store;
        return op.run(store);
    }
    if let Ok(handle) = term.decode::<ResourceArc<Sp3Resource>>() {
        return op.run(&handle.sp3);
    }
    if let Ok(tuple) = term.decode::<RinexSppSourceTuple<'_>>() {
        if tuple.tag == atoms::rinex_spp() {
            return with_ephemeris_source(tuple.inner, |inner_source| {
                let wrapped = match tuple.broadcast.as_deref() {
                    Some(nav) => RinexSppSource::with_broadcast_context(inner_source, &nav.store),
                    None => RinexSppSource::new(inner_source),
                };
                op.run(&wrapped)
            });
        }
    }
    Err(Error::Term(Box::new(
        "expected a broadcast, SP3, or RINEX SPP source handle",
    )))
}

#[derive(NifMap)]
struct OptionalClockStateTerm {
    position_m: (f64, f64, f64),
    clock_s: Option<f64>,
    degraded: Option<Atom>,
}

#[rustler::nif]
fn ephemeris_source_try_position_optional_clock_selected_at_j2000_s<'a>(
    env: Env<'a>,
    source: Term<'a>,
    satellite_id: String,
    t_j2000_s: f64,
    selection_j2000_s: f64,
) -> NifResult<Term<'a>> {
    let satellite = satellite_id
        .parse::<GnssSatelliteId>()
        .map_err(|_| Error::Term(Box::new(format!("invalid satellite {satellite_id:?}"))))?;
    let outcome = with_ephemeris_source(source, |ephem| {
        Ok(ephem.try_position_optional_clock_selected_at_j2000_s(
            satellite,
            t_j2000_s,
            selection_j2000_s,
        ))
    })?;
    Ok(match outcome {
        Ok(None) => (atoms::ok(), None::<OptionalClockStateTerm>).encode(env),
        Ok(Some(validated)) => {
            let ([x, y, z], clock_s) = validated.value;
            let state = OptionalClockStateTerm {
                position_m: (x, y, z),
                clock_s,
                degraded: validated.degraded.map(degrade_reason_atom),
            };
            (atoms::ok(), state).encode(env)
        }
        Err(sidereon_core::Error::Ut1OutsideCoverage(reason)) => {
            (atoms::error(), ut1_outside_coverage_term(env, reason)).encode(env)
        }
        Err(err) => (atoms::error(), err.to_string()).encode(env),
    })
}

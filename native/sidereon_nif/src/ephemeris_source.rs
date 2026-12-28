//! Shared Rustler dispatch over exposed `EphemerisSource`,
//! `ObservableEphemerisSource`, and `RinexSppAssemblySource` handles.

use rustler::{Atom, Encoder, Env, Error, NifMap, NifResult, NifTuple, ResourceArc, Term};
use sidereon_core::atmosphere::ionosphere::{GalileoNequickCoeffs, NequickGArithmetic};
use sidereon_core::ephemeris::{
    BroadcastEphemeris, EphemerisSource, ObservableEphemerisSource, PreciseEphemerisInterpolant,
    Sp3,
};
use sidereon_core::positioning::{
    BroadcastIonosphere, KlobucharArea, KlobucharCoeffs, NavicL1Klobuchar,
    NequickGArithmeticSource, RinexSppAssemblySource, RinexSppSource,
};
use sidereon_core::sbas::SbasCorrectedEphemeris;
use sidereon_core::GnssSatelliteId;

use crate::antex::AntexResource;
use crate::broadcast::BroadcastResource;
use crate::callback::nif_with_functions;
use crate::errors::{degrade_reason_atom, ut1_outside_coverage_term};
use crate::function_source::{FunctionSource, FunctionSourceTuple};
use crate::observable_states::{MappedPreciseInterpolantResource, PreciseInterpolantResource};
use crate::precise_samples::SampleSourceResource;
use crate::sbas::{corrected_source as sbas_corrected_source, sbas_geo, SbasStoreResource};
use crate::solve_inputs::{klobuchar_coeffs, KlobucharPair};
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
        rinex_spp,
        function,
        with_ionosphere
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

#[derive(NifTuple)]
#[rustler(decode)]
struct WithIonosphereTuple<'a> {
    tag: Atom,
    inner: Term<'a>,
    sets: IonosphereSetsTerm,
}

/// A set with the least and the greatest longitude and latitude of its area.
type NavicL1Term = (KlobucharPair, (f64, f64), (f64, f64));

/// The ionosphere coefficients of a `Sidereon.GNSS.EphemerisSource.WithIonosphere`.
#[derive(NifMap)]
#[rustler(decode)]
struct IonosphereSetsTerm {
    gps: Option<KlobucharPair>,
    beidou: Option<KlobucharPair>,
    galileo: Option<(f64, f64, f64)>,
    qzss_wide_area: Option<KlobucharPair>,
    qzss_japan_area: Option<KlobucharPair>,
    navic: Option<KlobucharPair>,
    /// The set, and the least and greatest longitude and latitude of its area in degrees.
    navic_l1: Option<NavicL1Term>,
}

impl From<IonosphereSetsTerm> for BroadcastIonosphere {
    fn from(term: IonosphereSetsTerm) -> Self {
        let klobuchar =
            |pair: Option<KlobucharPair>| -> Option<KlobucharCoeffs> { pair.map(klobuchar_coeffs) };
        let mut sets = Self::default();
        sets.gps = klobuchar(term.gps);
        sets.beidou = klobuchar(term.beidou);
        sets.galileo = term
            .galileo
            .map(|(ai0, ai1, ai2)| GalileoNequickCoeffs { ai0, ai1, ai2 });
        sets.qzss_wide_area = klobuchar(term.qzss_wide_area);
        sets.qzss_japan_area = klobuchar(term.qzss_japan_area);
        sets.navic = klobuchar(term.navic);
        sets.navic_l1 = term.navic_l1.map(|(pair, longitude, latitude)| {
            NavicL1Klobuchar::new(
                klobuchar_coeffs(pair),
                KlobucharArea::new(longitude.into(), latitude.into()),
            )
        });
        sets
    }
}

/// `source` with ionosphere coefficients of the caller. The arithmetic is that of every
/// source until a solve states its own.
fn with_sets<S: ?Sized>(source: &S, sets: BroadcastIonosphere) -> NequickGArithmeticSource<'_, S> {
    NequickGArithmeticSource::new(source, NequickGArithmetic::Exact).with_broadcast_ionosphere(sets)
}

fn with_ionosphere_tuple(term: Term<'_>) -> Option<WithIonosphereTuple<'_>> {
    term.decode::<WithIonosphereTuple<'_>>()
        .ok()
        .filter(|tuple| tuple.tag == atoms::with_ionosphere())
}

/// A source of satellite states that serves the solves and the predictions.
pub(crate) trait AnySource: EphemerisSource + ObservableEphemerisSource {}

impl<S: EphemerisSource + ObservableEphemerisSource + ?Sized> AnySource for S {}

/// The core source behind an Elixir ephemeris source.
#[derive(Clone, Copy)]
pub(crate) struct Source<'a> {
    /// The source of a position solve. It has the navigation context of an
    /// `SPP.RinexSppSource`.
    pub(crate) states: &'a (dyn EphemerisSource + 'a),
    /// The same source for several threads, where they can share it.
    pub(crate) shared: Option<&'a (dyn EphemerisSource + Sync + 'a)>,
    /// The same source for predictions. An `SPP.RinexSppSource` has none: the core
    /// predicts from its ephemeris alone.
    pub(crate) any: Option<&'a (dyn AnySource + 'a)>,
    /// The source with SBAS corrections, whose GEO broadcasts an ionosphere grid.
    pub(crate) sbas: Option<&'a SbasCorrectedEphemeris<'a>>,
    assembly: Assembly<'a>,
}

/// What a source supplies when observation files are assembled.
#[derive(Clone, Copy)]
enum Assembly<'a> {
    Broadcast(&'a BroadcastEphemeris),
    Sp3(&'a Sp3),
    Other,
}

impl<'a> Source<'a> {
    fn new<S: AnySource + Sync>(source: &'a S) -> Self {
        Self {
            shared: Some(source),
            ..Self::of_one_thread(source)
        }
    }

    fn of_one_thread<S: AnySource>(source: &'a S) -> Self {
        Self {
            states: source,
            shared: None,
            any: Some(source),
            sbas: None,
            assembly: Assembly::Other,
        }
    }

    /// The source without the ionosphere grid of its GEO.
    pub(crate) fn without_grid(self) -> Self {
        Self { sbas: None, ..self }
    }

    /// The source for predictions, or a refusal of one that has none.
    pub(crate) fn observable(&self) -> NifResult<&'a (dyn AnySource + 'a)> {
        self.any
            .ok_or_else(|| Error::Term(Box::new("expected an observable ephemeris source handle")))
    }
}

/// Call `f` with the source behind any ephemeris source term.
pub(crate) fn with_source<R>(
    term: Term<'_>,
    f: impl FnOnce(Source<'_>) -> NifResult<R>,
) -> NifResult<R> {
    let Some(WithIonosphereTuple { inner, sets, .. }) = with_ionosphere_tuple(term) else {
        return with_navigation(term, f);
    };
    let sets = sets.into();
    // The sets stand in the place of the grid of a GEO too.
    with_navigation(inner, |inner| {
        let outer = Source {
            sbas: None,
            ..inner
        };
        let any = inner.any.map(|any| with_sets(any, sets));
        let any = any.as_ref().map(|any| any as &dyn AnySource);
        match inner.shared {
            Some(shared) => {
                let source = with_sets(shared, sets);
                f(Source {
                    states: &source,
                    shared: Some(&source),
                    any,
                    ..outer
                })
            }
            None => f(Source {
                states: &with_sets(inner.states, sets),
                any,
                ..outer
            }),
        }
    })
}

/// [`with_source`] for a source without ionosphere coefficients of the caller.
fn with_navigation<R>(term: Term<'_>, f: impl FnOnce(Source<'_>) -> NifResult<R>) -> NifResult<R> {
    if let Ok(tuple) = term.decode::<RinexSppSourceTuple<'_>>() {
        if tuple.tag == atoms::rinex_spp() {
            return with_product(tuple.inner, |inner| {
                let context = tuple.broadcast.as_deref().map(|nav| &nav.store);
                let outer = Source {
                    any: None,
                    assembly: Assembly::Other,
                    ..inner
                };
                match inner.shared {
                    Some(shared) => {
                        let source = in_context(shared, context);
                        f(Source {
                            states: &source,
                            shared: Some(&source),
                            ..outer
                        })
                    }
                    None => f(Source {
                        states: &in_context(inner.states, context),
                        ..outer
                    }),
                }
            });
        }
    }
    with_product(term, f)
}

fn in_context<'a, S: EphemerisSource + ?Sized>(
    ephemeris: &'a S,
    context: Option<&'a BroadcastEphemeris>,
) -> RinexSppSource<'a, S> {
    match context {
        Some(nav) => RinexSppSource::with_broadcast_context(ephemeris, nav),
        None => RinexSppSource::new(ephemeris),
    }
}

/// [`with_source`] without the sources that wrap another one, so that none is wrapped twice.
fn with_product<R>(term: Term<'_>, f: impl FnOnce(Source<'_>) -> NifResult<R>) -> NifResult<R> {
    if let Ok(handle) = term.decode::<ResourceArc<Sp3Resource>>() {
        return f(Source {
            assembly: Assembly::Sp3(&handle.sp3),
            ..Source::new(&handle.sp3)
        });
    }
    if let Ok(handle) = term.decode::<ResourceArc<BroadcastResource>>() {
        return f(Source {
            assembly: Assembly::Broadcast(&handle.store),
            ..Source::new(&handle.store)
        });
    }
    if let Ok(handle) = term.decode::<ResourceArc<SampleSourceResource>>() {
        let interpolant =
            PreciseEphemerisInterpolant::from_precise_ephemeris_samples(&handle.source);
        return f(Source::new(&interpolant));
    }
    if let Ok(handle) = term.decode::<ResourceArc<PreciseInterpolantResource>>() {
        return f(Source::new(&handle.interpolant));
    }
    if let Ok(handle) = term.decode::<ResourceArc<MappedPreciseInterpolantResource>>() {
        let guard = handle.read();
        return f(Source::new(&*guard));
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
            return f(Source::new(&source));
        }
    }
    if let Ok(tuple) = term.decode::<SbasSourceTuple>() {
        if tuple.tag == atoms::sbas() {
            let geo = sbas_geo(&tuple.geo_id)?;
            let source = sbas_corrected_source(&tuple.broadcast, &tuple.store, geo, &tuple.mode)?;
            return f(Source {
                sbas: Some(&source),
                ..Source::of_one_thread(&source)
            });
        }
    }
    if let Ok(tuple) = term.decode::<FunctionSourceTuple<'_>>() {
        if tuple.tag == atoms::function() {
            let source = FunctionSource::decode(&tuple)?;
            return f(Source::of_one_thread(&source));
        }
    }
    Err(Error::Term(Box::new("expected an ephemeris source handle")))
}

/// Call `f` with the source of a position solve.
pub(crate) fn with_ephemeris_source<R>(
    term: Term<'_>,
    f: impl FnOnce(&dyn EphemerisSource) -> NifResult<R>,
) -> NifResult<R> {
    with_source(term, |source| f(source.states))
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
    with_source(term, |source| {
        let sp3 = match source.assembly {
            Assembly::Sp3(sp3) => Some(sp3),
            _ => None,
        };
        // The core asks for a source of known size. The wrapper adds nothing but that: exact is
        // the arithmetic of every source.
        op.run(
            &crate::solve_inputs::with_nequick_arithmetic(
                source.observable()?,
                NequickGArithmetic::Exact,
            ),
            sp3,
        )
    })
}

/// Callback trait for polymorphic operations needing `RinexSppAssemblySource`.
pub(crate) trait RinexSppAssemblyOp<R> {
    fn run<S>(self, source: &S) -> NifResult<R>
    where
        S: EphemerisSource + RinexSppAssemblySource;
}

/// Dispatch an ephemeris source term to an operation requiring `RinexSppAssemblySource`.
/// A source that is no navigation product and has none beside it supplies its time scale
/// alone.
pub(crate) fn with_rinex_spp_assembly_source<R>(
    term: Term<'_>,
    op: impl RinexSppAssemblyOp<R>,
) -> NifResult<R> {
    if let Some(WithIonosphereTuple { inner, sets, .. }) = with_ionosphere_tuple(term) {
        return with_navigation_for_assembly(
            inner,
            OverSets {
                sets: sets.into(),
                op,
            },
        );
    }
    with_navigation_for_assembly(term, op)
}

/// An operation over the source with ionosphere coefficients of the caller.
struct OverSets<Op> {
    sets: BroadcastIonosphere,
    op: Op,
}

impl<R, Op: RinexSppAssemblyOp<R>> RinexSppAssemblyOp<R> for OverSets<Op> {
    fn run<S>(self, source: &S) -> NifResult<R>
    where
        S: EphemerisSource + RinexSppAssemblySource,
    {
        self.op.run(&with_sets(source, self.sets))
    }
}

/// [`with_rinex_spp_assembly_source`] for a source without such coefficients.
fn with_navigation_for_assembly<R>(term: Term<'_>, op: impl RinexSppAssemblyOp<R>) -> NifResult<R> {
    if let Ok(tuple) = term.decode::<RinexSppSourceTuple<'_>>() {
        if tuple.tag == atoms::rinex_spp() {
            return with_product(tuple.inner, |inner| {
                let context = tuple.broadcast.as_deref().map(|nav| &nav.store);
                op.run(&in_context(inner.states, context))
            });
        }
    }
    with_product(term, |source| match source.assembly {
        Assembly::Broadcast(store) => op.run(store),
        Assembly::Sp3(sp3) => op.run(sp3),
        Assembly::Other => op.run(&RinexSppSource::new(source.states)),
    })
}

#[derive(NifMap)]
struct OptionalClockStateTerm {
    position_m: (f64, f64, f64),
    clock_s: Option<f64>,
    degraded: Option<Atom>,
}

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

nif_with_functions!(
    short ephemeris_source_try_position_optional_clock_selected_at_j2000_s(
        source,
        satellite_id,
        t_j2000_s,
        selection_j2000_s
    )
);

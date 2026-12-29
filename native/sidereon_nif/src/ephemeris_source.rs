//! Shared Rustler dispatch over exposed `EphemerisSource`,
//! `ObservableEphemerisSource`, and `RinexSppAssemblySource` handles.

use std::collections::BTreeSet;

use crate::narrow::{values, Int};
use rustler::{Atom, Encoder, Env, Error, NifMap, NifResult, NifTuple, ResourceArc, Term};
use sidereon_core::atmosphere::ionosphere::{GalileoNequickCoeffs, NequickGArithmetic};
use sidereon_core::ephemeris::{
    sample_with_limit, BroadcastEphemeris, EphemerisSampleRow, EphemerisSource,
    ObservableEphemerisSource, PreciseEphemerisInterpolant, Sp3,
};
use sidereon_core::observables::{ObservableState, ObservablesError};
use sidereon_core::positioning::{
    BroadcastIonosphere, KlobucharArea, KlobucharCoeffs, NavicL1Klobuchar,
    NequickGArithmeticSource, RinexSppAssemblySource, RinexSppSource,
};
use sidereon_core::sbas::SbasIonoGrid;
use sidereon_core::ssr::SsrCorrectedEphemeris;
use sidereon_core::GnssSatelliteId;

use crate::antex::AntexResource;
use crate::broadcast::BroadcastResource;
use crate::callback::nif_with_functions;
use crate::errors::{degrade_reason_atom, ut1_outside_coverage_term};
use crate::function_source::{FunctionSource, FunctionSourceTuple};
use crate::observable_states::{
    decode_satellites, observables_error_reason, MappedPreciseInterpolantResource,
    PreciseInterpolantResource,
};
use crate::precise_samples::SampleSourceResource;
use crate::sbas::{corrected_source as sbas_corrected_source, sbas_geo, SbasStoreResource};
use crate::solve_inputs::{klobuchar_coeffs, KlobucharPair};
use crate::sp3::Sp3Resource;
use crate::ssr::{
    configured_source as ssr_configured_source, correction_size_policy, fallback_policy,
    lock_store, satellite_attitude, SatelliteModelTerm, SsrStoreResource,
};

mod atoms {
    rustler::atoms! {
        ok,
        error,
        ssr,
        sbas,
        rinex_spp,
        function,
        with_ionosphere,
        too_many_samples
    }
}

#[derive(NifTuple)]
struct SsrSourceTuple {
    tag: Atom,
    broadcast: ResourceArc<BroadcastResource>,
    store: ResourceArc<SsrStoreResource>,
    fallback_to_broadcast: bool,
    regional_providers: Vec<Int<u16>>,
    size_policy: String,
    satellite_antex: Option<ResourceArc<AntexResource>>,
    attitude: SatelliteModelTerm,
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
    /// The source, with the navigation context of an `SPP.RinexSppSource`.
    pub(crate) states: &'a (dyn AnySource + 'a),
    /// The same source for several threads, where they can share it.
    pub(crate) shared: Option<&'a (dyn AnySource + Sync + 'a)>,
    /// The source with SSR corrections, whose store holds biases of the signals too.
    pub(crate) ssr: Option<&'a SsrCorrectedEphemeris<'a>>,
    /// Whether a solve over the source leaves the ionosphere grid of its GEO.
    leaves_grid: bool,
    listed: Listed<'a>,
    assembly: Assembly<'a>,
}

/// The satellites that a source has records of.
#[derive(Clone, Copy)]
enum Listed<'a> {
    Slice(&'a [GnssSatelliteId]),
    Interpolant(&'a PreciseEphemerisInterpolant),
    /// A navigation product, also with SSR or SBAS corrections.
    Broadcast(&'a BroadcastEphemeris),
    /// A function of the caller.
    Unknown,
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
            ssr: None,
            leaves_grid: false,
            listed: Listed::Unknown,
            assembly: Assembly::Other,
        }
    }

    /// The satellites that the source has records of, or `None` where it is a function of
    /// the caller, which lists none.
    pub(crate) fn satellites(&self) -> Option<Vec<GnssSatelliteId>> {
        match self.listed {
            Listed::Slice(satellites) => Some(satellites.to_vec()),
            Listed::Interpolant(interpolant) => Some(interpolant.satellites().collect()),
            Listed::Broadcast(store) => {
                let mut found = BTreeSet::new();
                found.extend(store.records().iter().map(|r| r.satellite_id));
                found.extend(store.modern_records().iter().map(|r| r.satellite_id));
                found.extend(store.glonass_records().iter().map(|r| r.satellite_id));
                found.extend(store.sbas_records().iter().map(|r| r.satellite_id));
                Some(found.into_iter().collect())
            }
            Listed::Unknown => None,
        }
    }

    fn of_interpolant(interpolant: &'a PreciseEphemerisInterpolant) -> Self {
        Self {
            listed: Listed::Interpolant(interpolant),
            ..Self::new(interpolant)
        }
    }

    /// The source for the solve on other orbits and clocks, which takes the ionosphere
    /// coefficients of the source and not the grid of its GEO.
    pub(crate) fn without_grid(self) -> Self {
        Self {
            leaves_grid: true,
            ..self
        }
    }

    /// The ionosphere grid that a solve for reception at `t_gpst_j2000_s` takes from the
    /// source where its inputs state neither a grid nor coefficients.
    pub(crate) fn grid_at(&self, t_gpst_j2000_s: f64) -> Option<SbasIonoGrid> {
        if self.leaves_grid {
            return None;
        }
        self.states.sbas_iono_grid_at_gpst_j2000_s(t_gpst_j2000_s)
    }

    /// The navigation product that the source corrects.
    fn corrected_product(&self) -> Option<&'a BroadcastEphemeris> {
        match (self.assembly, self.listed) {
            (Assembly::Other, Listed::Broadcast(store)) => Some(store),
            _ => None,
        }
    }

    /// The SP3 product, where the source is one, also with ionosphere coefficients or a
    /// navigation context around it.
    pub(crate) fn sp3(&self) -> Option<&'a Sp3> {
        match self.assembly {
            Assembly::Sp3(sp3) => Some(sp3),
            _ => None,
        }
    }
}

/// Call `f` with the source behind any ephemeris source term.
pub(crate) fn with_source<R>(
    term: Term<'_>,
    f: impl FnOnce(Source<'_>) -> NifResult<R>,
) -> NifResult<R> {
    with_source_beyond_records(term, false, f)
}

/// [`with_source`], and with `extrapolate` the states of a precise product also outside the
/// records of a satellite. The other sources have no records to leave.
pub(crate) fn with_source_beyond_records<R>(
    term: Term<'_>,
    extrapolate: bool,
    f: impl FnOnce(Source<'_>) -> NifResult<R>,
) -> NifResult<R> {
    let Some(WithIonosphereTuple { inner, sets, .. }) = with_ionosphere_tuple(term) else {
        return with_navigation(term, extrapolate, f);
    };
    let sets = sets.into();
    // The sets stand in the place of the grid of a GEO too.
    with_navigation(inner, extrapolate, |inner| match inner.shared {
        Some(shared) => {
            let source = with_sets(shared, sets);
            f(Source {
                states: &source,
                shared: Some(&source),
                ..inner
            })
        }
        None => f(Source {
            states: &with_sets(inner.states, sets),
            ..inner
        }),
    })
}

/// [`with_source`] for a source without ionosphere coefficients of the caller.
fn with_navigation<R>(
    term: Term<'_>,
    extrapolate: bool,
    f: impl FnOnce(Source<'_>) -> NifResult<R>,
) -> NifResult<R> {
    if let Ok(tuple) = term.decode::<RinexSppSourceTuple<'_>>() {
        if tuple.tag == atoms::rinex_spp() {
            return with_product(tuple.inner, extrapolate, |inner| {
                let context = tuple.broadcast.as_deref().map(|nav| &nav.store);
                match inner.shared {
                    Some(shared) => {
                        let source = in_context(shared, context);
                        f(Source {
                            states: &source,
                            shared: Some(&source),
                            ..inner
                        })
                    }
                    None => f(Source {
                        states: &in_context(inner.states, context),
                        ..inner
                    }),
                }
            });
        }
    }
    with_product(term, extrapolate, f)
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
fn with_product<R>(
    term: Term<'_>,
    extrapolate: bool,
    f: impl FnOnce(Source<'_>) -> NifResult<R>,
) -> NifResult<R> {
    if let Ok(handle) = term.decode::<ResourceArc<Sp3Resource>>() {
        let sp3 = handle.source(extrapolate);
        return f(Source {
            listed: Listed::Slice(sp3.satellites()),
            assembly: Assembly::Sp3(sp3),
            ..Source::new(sp3)
        });
    }
    if let Ok(handle) = term.decode::<ResourceArc<BroadcastResource>>() {
        return f(Source {
            listed: Listed::Broadcast(&handle.store),
            assembly: Assembly::Broadcast(&handle.store),
            ..Source::new(&handle.store)
        });
    }
    if let Ok(handle) = term.decode::<ResourceArc<SampleSourceResource>>() {
        return f(Source::of_interpolant(handle.interpolant(extrapolate)));
    }
    if let Ok(handle) = term.decode::<ResourceArc<PreciseInterpolantResource>>() {
        return f(Source::of_interpolant(handle.source(extrapolate)));
    }
    if let Ok(handle) = term.decode::<ResourceArc<MappedPreciseInterpolantResource>>() {
        return handle.with_reader(extrapolate, |reader| {
            f(Source {
                listed: Listed::Slice(reader.satellites()),
                ..Source::new(reader)
            })
        });
    }
    if let Ok(tuple) = term.decode::<SsrSourceTuple>() {
        if tuple.tag == atoms::ssr() {
            let size_policy = correction_size_policy(&tuple.size_policy)?;
            let attitude = satellite_attitude(&tuple.attitude)?;
            let cloned_store = lock_store(&tuple.store)?.clone();
            let source = ssr_configured_source(
                &tuple.broadcast,
                &cloned_store,
                fallback_policy(
                    tuple.fallback_to_broadcast,
                    values(tuple.regional_providers),
                ),
                size_policy,
                attitude,
                tuple.satellite_antex.as_deref(),
            );
            return f(Source {
                ssr: Some(&source),
                listed: Listed::Broadcast(&tuple.broadcast.store),
                ..Source::new(&source)
            });
        }
    }
    if let Ok(tuple) = term.decode::<SbasSourceTuple>() {
        if tuple.tag == atoms::sbas() {
            let geo = sbas_geo(&tuple.geo_id)?;
            let source = sbas_corrected_source(&tuple.broadcast, &tuple.store, geo, &tuple.mode)?;
            return f(Source {
                listed: Listed::Broadcast(&tuple.broadcast.store),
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

/// An ephemeris source of known size, which the generic functions of the core ask for.
pub(crate) type SizedSource<'a> = NequickGArithmeticSource<'a, dyn AnySource + 'a>;

/// Call `f` with the states of a source, and with the source itself, which knows its product.
pub(crate) fn with_observable_source<R>(
    term: Term<'_>,
    f: impl FnOnce(&SizedSource<'_>, &Source<'_>) -> NifResult<R>,
) -> NifResult<R> {
    with_source(term, |source| {
        // The wrapper adds nothing but its size: exact is the arithmetic of every source.
        let exact = NequickGArithmetic::Exact;
        f(
            &crate::solve_inputs::with_nequick_arithmetic(source.states, exact),
            &source,
        )
    })
}

/// Callback trait for polymorphic operations needing `RinexSppAssemblySource`.
pub(crate) trait RinexSppAssemblyOp<R> {
    fn run<S>(self, source: &S) -> NifResult<R>
    where
        S: AnySource + RinexSppAssemblySource;
}

/// Dispatch an ephemeris source term to an operation requiring `RinexSppAssemblySource`.
/// A navigation product with SSR or SBAS corrections supplies its coefficients and channels
/// and the ionosphere grid of its GEO. A source that is no navigation product and has none
/// beside it supplies its time scale alone.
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
        S: AnySource + RinexSppAssemblySource,
    {
        self.op.run(&with_sets(source, self.sets))
    }
}

/// [`with_rinex_spp_assembly_source`] for a source without such coefficients.
fn with_navigation_for_assembly<R>(term: Term<'_>, op: impl RinexSppAssemblyOp<R>) -> NifResult<R> {
    if let Ok(tuple) = term.decode::<RinexSppSourceTuple<'_>>() {
        if tuple.tag == atoms::rinex_spp() {
            return with_product(tuple.inner, false, |inner| {
                let context = tuple.broadcast.as_deref().map(|nav| &nav.store);
                op.run(&in_context(
                    inner.states,
                    context.or(inner.corrected_product()),
                ))
            });
        }
    }
    with_product(term, false, |source| match source.assembly {
        Assembly::Broadcast(store) => op.run(store),
        Assembly::Sp3(sp3) => op.run(sp3),
        Assembly::Other => op.run(&in_context(source.states, source.corrected_product())),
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

/// `{:ok, {group_delay_s | nil, variance_m2}}` of a satellite, as a position solve reads them.
fn ephemeris_source_code_terms<'a>(
    env: Env<'a>,
    source: Term<'a>,
    satellite_id: String,
    t_j2000_s: f64,
    selection_j2000_s: f64,
) -> NifResult<Term<'a>> {
    let satellite = satellite_id
        .parse::<GnssSatelliteId>()
        .map_err(crate::errors::invalid_input)?;
    with_ephemeris_source(source, |source| {
        let terms = (
            source.single_frequency_group_delay_s(satellite, t_j2000_s),
            source.ephemeris_variance_m2(satellite, t_j2000_s, selection_j2000_s),
        );
        Ok((atoms::ok(), terms).encode(env))
    })
}

nif_with_functions!(
    short ephemeris_source_code_terms(source, satellite_id, t_j2000_s, selection_j2000_s)
);

/// The satellites that a source has records of, or `nil` for a function of the caller.
fn ephemeris_source_satellites<'a>(
    _env: Env<'a>,
    source: Term<'a>,
) -> NifResult<Option<Vec<String>>> {
    with_source(source, |source| {
        let satellites = source.satellites();
        Ok(satellites.map(|satellites| satellites.iter().map(ToString::to_string).collect()))
    })
}

nif_with_functions!(ephemeris_source_satellites(source));

/// A source without states outside the records of a satellite, unless its own options
/// state that it extrapolates.
struct WithinRecords<'a>(&'a dyn ObservableEphemerisSource);

impl ObservableEphemerisSource for WithinRecords<'_> {
    fn observable_state_at_j2000_s(
        &self,
        sat: GnssSatelliteId,
        t_j2000_s: f64,
    ) -> Result<ObservableState, ObservablesError> {
        if !self.0.allows_extrapolation() && self.0.extrapolates_at_j2000_s(sat, t_j2000_s) {
            return Err(ObservablesError::Ephemeris(
                sidereon_core::Error::EpochOutOfRange,
            ));
        }
        self.0.observable_state_at_j2000_s(sat, t_j2000_s)
    }
}

/// `{satellite, epoch_j2000_s, position_ecef_m, clock_s}`, a gap without a position.
type SampleTerm = (String, f64, Option<(f64, f64, f64)>, Option<f64>);

#[derive(Clone, Copy, NifMap)]
#[rustler(decode)]
struct SampleGridTerm {
    start_j2000_s: f64,
    stop_j2000_s: f64,
    step_s: f64,
    max_rows: u64,
}

fn ephemeris_source_sample<'a>(
    env: Env<'a>,
    source: Term<'a>,
    satellites: Vec<(String, Int<u8>)>,
    grid: SampleGridTerm,
    extrapolate: bool,
) -> NifResult<Term<'a>> {
    let satellites = decode_satellites(satellites)?;
    let rows = with_source_beyond_records(source, extrapolate, |source| {
        Ok(sample_with_limit(
            &WithinRecords(source.states),
            &satellites,
            grid.start_j2000_s,
            grid.stop_j2000_s,
            grid.step_s,
            grid.max_rows,
        ))
    })?;
    let row = |row: &EphemerisSampleRow| -> SampleTerm {
        (
            row.sat.to_string(),
            row.epoch_j2000_s,
            row.position_ecef_m.map(Into::into),
            row.clock_s,
        )
    };
    Ok(match rows {
        Ok(rows) => (atoms::ok(), rows.iter().map(row).collect::<Vec<_>>()).encode(env),
        Err(ObservablesError::InvalidInput {
            field: "max_rows", ..
        }) => (atoms::error(), atoms::too_many_samples()).encode(env),
        Err(error) => (atoms::error(), observables_error_reason(env, &error)).encode(env),
    })
}

nif_with_functions!(ephemeris_source_sample(
    source,
    satellites,
    grid,
    extrapolate
));

//! A function of the caller as an ephemeris source.

use std::cell::Cell;

use rustler::{NifMap, NifResult, NifTuple, Term};
use sidereon_core::astro::time::{ExactEpoch, ExactEpochQuery, TimeScale, Validated};
use sidereon_core::ephemeris::{EphemerisSource, ObservableEphemerisSource};
use sidereon_core::observables::{ObservableState, ObservablesError};
use sidereon_core::positioning::ClockRelativity;
use sidereon_core::GnssSatelliteId;

use crate::callback::Function;
use crate::time::parse_time_scale_all;

type Vec3 = (f64, f64, f64);

/// `{:function, function, clock_includes_relativity, time_scale}`.
#[derive(NifTuple)]
#[rustler(decode)]
pub(crate) struct FunctionSourceTuple<'a> {
    pub(crate) tag: rustler::Atom,
    function: Term<'a>,
    clock_includes_relativity: bool,
    time_scale: Option<String>,
}

/// What the function returns, checked by `Sidereon.GNSS.EphemerisSource.Function`.
#[derive(Clone, Copy, NifMap)]
#[rustler(decode)]
struct State {
    position_m: Vec3,
    clock_s: Option<f64>,
    velocity_m_s: Option<Vec3>,
    group_delay_s: Option<f64>,
    clock_relativity_s: Option<f64>,
    variance_m2: f64,
}

impl State {
    fn position(&self) -> [f64; 3] {
        self.position_m.into()
    }

    fn relativity(&self) -> ClockRelativity {
        self.clock_relativity_s
            .map_or(ClockRelativity::NotApplicable, ClockRelativity::Term)
    }
}

/// One satellite at one instant, by the bits of its two parts.
type Query = (GnssSatelliteId, u64, u64);

pub(crate) struct FunctionSource {
    function: Function,
    clock_includes_relativity: bool,
    time_scale: Option<TimeScale>,
    /// The last answer. The engine reads position, group delay and variance of one state
    /// one after the other.
    last: Cell<Option<(Query, Option<State>)>>,
}

impl FunctionSource {
    pub(crate) fn decode(tuple: &FunctionSourceTuple<'_>) -> NifResult<Self> {
        let time_scale = tuple
            .time_scale
            .as_deref()
            .map(|name| parse_time_scale_all(name).ok_or(rustler::Error::BadArg))
            .transpose()?;
        Ok(Self {
            function: Function::decode(tuple.function)?,
            clock_includes_relativity: tuple.clock_includes_relativity,
            time_scale,
            last: Cell::new(None),
        })
    }

    fn at(&self, sat: GnssSatelliteId, t_j2000_s: f64) -> Option<State> {
        self.at_split(sat, t_j2000_s, 0.0)
    }

    /// The state at the instant of `epoch`, stated to the function in two parts.
    fn at_query(&self, sat: GnssSatelliteId, epoch: &ExactEpochQuery) -> Option<State> {
        let t_j2000_s = epoch.j2000_seconds();
        let remainder_s = ExactEpoch::from_binary_j2000_seconds(t_j2000_s)
            .map_or(0.0, |rounded| epoch.seconds_since_query(&rounded));
        self.at_split(sat, t_j2000_s, remainder_s)
    }

    fn at_split(&self, sat: GnssSatelliteId, t_j2000_s: f64, remainder_s: f64) -> Option<State> {
        let query = (sat, t_j2000_s.to_bits(), remainder_s.to_bits());
        if let Some((_, state)) = self.last.get().filter(|(last, _)| *last == query) {
            return state;
        }
        let state = self
            .function
            .ask::<Option<State>>((sat.to_string(), t_j2000_s, remainder_s));
        self.last.set(Some((query, state)));
        state
    }
}

impl EphemerisSource for FunctionSource {
    fn position_clock_at_j2000_s(
        &self,
        sat: GnssSatelliteId,
        t_j2000_s: f64,
    ) -> Option<([f64; 3], f64)> {
        let state = self.at(sat, t_j2000_s)?;
        Some((state.position(), state.clock_s?))
    }

    fn try_position_clock_group_delay_selected_at_epoch_query(
        &self,
        sat: GnssSatelliteId,
        epoch: &ExactEpochQuery,
        _selection_epoch: &ExactEpochQuery,
    ) -> Result<Option<Validated<([f64; 3], f64, Option<f64>)>>, sidereon_core::Error> {
        Ok(self.at_query(sat, epoch).and_then(|state| {
            Some(Validated::ok((
                state.position(),
                state.clock_s?,
                state.group_delay_s,
            )))
        }))
    }

    fn try_transmit_epoch_clock_at_epoch_query(
        &self,
        sat: GnssSatelliteId,
        epoch: &ExactEpochQuery,
        _selection_epoch: &ExactEpochQuery,
    ) -> Result<Option<Validated<f64>>, sidereon_core::Error> {
        Ok(self
            .at_query(sat, epoch)
            .and_then(|state| state.clock_s)
            .map(Validated::ok))
    }

    fn try_position_optional_clock_selected_at_j2000_s(
        &self,
        sat: GnssSatelliteId,
        t_j2000_s: f64,
        _selection_j2000_s: f64,
    ) -> Result<Option<Validated<([f64; 3], Option<f64>)>>, sidereon_core::Error> {
        Ok(self
            .at(sat, t_j2000_s)
            .map(|state| Validated::ok((state.position(), state.clock_s))))
    }

    fn single_frequency_group_delay_s(&self, sat: GnssSatelliteId, t_j2000_s: f64) -> Option<f64> {
        self.at(sat, t_j2000_s)?.group_delay_s
    }

    fn clock_relativity_s(&self, sat: GnssSatelliteId, t_j2000_s: f64) -> ClockRelativity {
        self.at(sat, t_j2000_s)
            .map_or(ClockRelativity::NotApplicable, |state| state.relativity())
    }

    fn clock_relativity_for_state_at_epoch_query(
        &self,
        sat: GnssSatelliteId,
        epoch: &ExactEpochQuery,
        _position_m: [f64; 3],
    ) -> ClockRelativity {
        self.at_query(sat, epoch)
            .map_or(ClockRelativity::NotApplicable, |state| state.relativity())
    }

    fn query_time_scale(&self) -> Option<TimeScale> {
        self.time_scale
    }

    fn ephemeris_variance_m2(
        &self,
        sat: GnssSatelliteId,
        t_j2000_s: f64,
        _selection_j2000_s: f64,
    ) -> f64 {
        self.at(sat, t_j2000_s)
            .map_or(0.0, |state| state.variance_m2)
    }

    fn ephemeris_variance_at_epoch_query(
        &self,
        sat: GnssSatelliteId,
        state_epoch: &ExactEpochQuery,
        _selection_epoch: &ExactEpochQuery,
    ) -> f64 {
        self.at_query(sat, state_epoch)
            .map_or(0.0, |state| state.variance_m2)
    }
}

/// The positions of the function without its velocities: the engine takes the velocity
/// from them.
struct Positions<'a>(&'a FunctionSource);

impl ObservableEphemerisSource for Positions<'_> {
    fn observable_state_at_j2000_s(
        &self,
        sat: GnssSatelliteId,
        t_j2000_s: f64,
    ) -> Result<ObservableState, ObservablesError> {
        self.0.observable_state_at_j2000_s(sat, t_j2000_s)
    }
}

impl ObservableEphemerisSource for FunctionSource {
    fn observable_state_at_j2000_s(
        &self,
        sat: GnssSatelliteId,
        t_j2000_s: f64,
    ) -> Result<ObservableState, ObservablesError> {
        self.at(sat, t_j2000_s)
            .map(|state| ObservableState {
                position_ecef_m: state.position(),
                clock_s: state.clock_s,
            })
            .ok_or(ObservablesError::NoEphemeris)
    }

    fn observable_time_scale(&self) -> Option<TimeScale> {
        self.time_scale
    }

    fn velocity_at_j2000_s(
        &self,
        sat: GnssSatelliteId,
        t_j2000_s: f64,
    ) -> Option<Result<[f64; 3], ObservablesError>> {
        let velocity = self.at(sat, t_j2000_s)?.velocity_m_s?;
        Some(Ok(velocity.into()))
    }

    fn velocity_selected_at_epoch_query(
        &self,
        sat: GnssSatelliteId,
        epoch: &ExactEpochQuery,
        selection_j2000_s: f64,
    ) -> Result<[f64; 3], ObservablesError> {
        let state = self
            .at_query(sat, epoch)
            .ok_or(ObservablesError::NoEphemeris)?;
        match state.velocity_m_s {
            Some(velocity) => Ok(velocity.into()),
            None => Positions(self).velocity_selected_at_epoch_query(sat, epoch, selection_j2000_s),
        }
    }

    fn clock_includes_relativity(&self) -> bool {
        self.clock_includes_relativity
    }

    fn single_frequency_group_delay_s(&self, sat: GnssSatelliteId, t_j2000_s: f64) -> Option<f64> {
        EphemerisSource::single_frequency_group_delay_s(self, sat, t_j2000_s)
    }

    fn clock_relativity_s(&self, sat: GnssSatelliteId, t_j2000_s: f64) -> ClockRelativity {
        EphemerisSource::clock_relativity_s(self, sat, t_j2000_s)
    }
}

//! Crossings, extrema and state changes of a function of the caller.

use crate::callback::{nif_with_functions, Function};
use rustler::{Atom, Encoder, Env, NifResult, NifTaggedEnum, Term};
use sidereon_core::astro::events::r#trait::{
    CrossingDirection, EventFinder, EventFinderError, ExtremumKind,
};
use sidereon_core::astro::events::root::{
    bisect_crossing_by_iterations, bisect_crossing_until, sign_change_bracketed, RootError,
};

mod atoms {
    rustler::atoms! {
        ok, error, invalid_input, not_bracketed, ut1_outside_coverage, rising, falling, maximum,
        minimum
    }
}

/// Start, end, step and time tolerance of a search in seconds.
type Window = (f64, f64, f64, f64);

fn finder((start, end, step, tolerance): Window) -> Result<EventFinder, EventFinderError> {
    EventFinder::new(start, end, step, tolerance)
}

fn answer<T: Encoder>(env: Env<'_>, result: Result<T, EventFinderError>) -> Term<'_> {
    match result {
        Ok(value) => (atoms::ok(), value).encode(env),
        Err(EventFinderError::InvalidInput { field, reason }) => {
            (atoms::error(), (atoms::invalid_input(), field, reason)).encode(env)
        }
        Err(EventFinderError::Ut1OutsideCoverage(side)) => (
            atoms::error(),
            crate::errors::ut1_outside_coverage_term(env, side),
        )
            .encode(env),
    }
}

fn event_crossings<'a>(
    env: Env<'a>,
    function: Term<'a>,
    window: Window,
    threshold: f64,
) -> NifResult<Term<'a>> {
    let function = Function::decode(function)?;
    let events = finder(window).and_then(|finder| {
        finder.find_crossings(|time: f64| -> f64 { function.ask((time,)) }, threshold)
    });
    Ok(answer(
        env,
        events.map(|events| {
            events
                .into_iter()
                .map(|event| {
                    let direction = match event.direction {
                        CrossingDirection::Rising => atoms::rising(),
                        CrossingDirection::Falling => atoms::falling(),
                    };
                    (event.time_seconds, event.value, event.threshold, direction)
                })
                .collect::<Vec<_>>()
        }),
    ))
}

nif_with_functions!(event_crossings(function, window, threshold));

fn event_extrema<'a>(env: Env<'a>, function: Term<'a>, window: Window) -> NifResult<Term<'a>> {
    let function = Function::decode(function)?;
    let events = finder(window)
        .and_then(|finder| finder.find_extrema(|time: f64| -> f64 { function.ask((time,)) }));
    Ok(answer(
        env,
        events.map(|events| {
            events
                .into_iter()
                .map(|event| {
                    let kind = match event.kind {
                        ExtremumKind::Maximum => atoms::maximum(),
                        ExtremumKind::Minimum => atoms::minimum(),
                    };
                    (event.time_seconds, event.value, kind)
                })
                .collect::<Vec<_>>()
        }),
    ))
}

nif_with_functions!(event_extrema(function, window));

fn event_state_changes<'a>(
    env: Env<'a>,
    function: Term<'a>,
    window: Window,
) -> NifResult<Term<'a>> {
    let function = Function::decode(function)?;
    let events = finder(window).and_then(|finder| {
        finder.find_state_changes(|time: f64| -> bool { function.ask((time,)) })
    });
    Ok(answer(
        env,
        events.map(|events| {
            events
                .into_iter()
                .map(|event| (event.time_seconds, event.previous_state, event.next_state))
                .collect::<Vec<_>>()
        }),
    ))
}

nif_with_functions!(event_state_changes(function, window));

/// When a bisection ends: after a number of halvings, or with a bracket so short.
#[derive(NifTaggedEnum)]
enum Refinement {
    Iterations(u32),
    Tolerance(f64),
}

fn event_bisect<'a>(
    env: Env<'a>,
    function: Term<'a>,
    low: f64,
    high: f64,
    refinement: Refinement,
) -> NifResult<Term<'a>> {
    let function = Function::decode(function)?;
    let value_at = |time: f64| -> f64 { function.ask((time,)) };
    let middle = |low: f64, high: f64| (low + high) * 0.5;
    let bracketed = match sign_change_bracketed(value_at(low), value_at(high)) {
        Ok(bracketed) => bracketed,
        Err(error) => return Ok(root_error(env, error)),
    };
    if !bracketed {
        return Ok((atoms::error(), atoms::not_bracketed()).encode(env));
    }
    let found = match refinement {
        Refinement::Iterations(count) => {
            bisect_crossing_by_iterations(low, high, count as usize, value_at, middle)
        }
        Refinement::Tolerance(tolerance) => {
            bisect_crossing_until(low, high, value_at, middle, |low, high| {
                (high - low).abs() <= tolerance
            })
        }
    };
    Ok(match found {
        Ok(time) => (atoms::ok(), time).encode(env),
        Err(error) => root_error(env, error),
    })
}

nif_with_functions!(event_bisect(function, low, high, refinement));

fn root_error(env: Env<'_>, error: RootError) -> Term<'_> {
    let reason = match error {
        RootError::InvalidInput { field, reason } => (atoms::invalid_input(), field, reason),
        RootError::Predicate(never) => match never {},
    };
    (atoms::error(), reason).encode(env)
}

#[rustler::nif]
fn event_sign_change_bracketed(first: f64, second: f64) -> Result<bool, Atom> {
    sign_change_bracketed(first, second).map_err(|_| atoms::invalid_input())
}

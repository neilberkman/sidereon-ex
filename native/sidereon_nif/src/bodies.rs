//! Rustler boundary for ground-observer Sun/Moon geometry.
//!
//! Pure glue over `sidereon_core::astro::bodies`: it decodes a ground station
//! (geodetic degrees / km altitude) and UTC datetime tuples, calls the crate's
//! observe/rise-set helpers, and encodes the look-angle, illumination, and
//! event results. The ephemeris, topocentric reduction, phase-angle geometry,
//! and event refinement all live in the core; no astronomy lives here.

use crate::earth_orientation::Validity;
use crate::errors::{degrade_reason_atom, ut1_outside_coverage_term};
use rustler::{Atom, Encoder, Env, NifUnitEnum, Term};
use sidereon_core::astro::bodies::observe::{
    moon_az_el_with_validity, moon_illumination_with_validity, sun_az_el_with_validity, BodyAzEl,
    BodyObservationError,
};
use sidereon_core::astro::bodies::rise_set::{
    find_moon_elevation_crossings_with_validity, find_moon_transits_with_validity,
    find_sun_elevation_crossings_with_validity, moon_elevation_deg_with_validity,
    sun_elevation_deg_with_validity, MoonElevationCrossing, MoonElevationCrossingKind,
    MoonElevationOptions, MoonTransit, MoonTransitKind, SunElevationCrossing,
    SunElevationCrossingKind, SunElevationOptions,
};
use sidereon_core::astro::bodies::sun_moon::SunMoonError;
use sidereon_core::astro::events::EventFinderError;
use sidereon_core::astro::frames::transforms::{FrameTransformError, GeodeticStationKm};
use sidereon_core::astro::passes::UtcInstant;
use sidereon_core::astro::time::{DegradeReason, Validated};

type DateTuple = (i32, i32, i32);
type TimeTuple = (i32, i32, i32, i32);
type AzElTerm = (f64, f64, f64);
// (unix_microseconds, kind_atom, elevation_deg)
type EventTerm = (i64, Atom, f64);

#[derive(Clone, Copy, NifUnitEnum)]
enum Body {
    Sun,
    Moon,
}

mod atoms {
    rustler::atoms! {
        ok,
        error,
        invalid_input,
        rising,
        setting,
        upper,
        lower
    }
}

fn station(lat_deg: f64, lon_deg: f64, alt_km: f64) -> GeodeticStationKm {
    GeodeticStationKm {
        latitude_deg: lat_deg,
        longitude_deg: lon_deg,
        altitude_km: alt_km,
    }
}

/// Decode an Elixir `{{y,m,d},{h,min,s,us}}` UTC datetime into a [`UtcInstant`].
fn instant(datetime: Term) -> Option<UtcInstant> {
    let ((year, month, day), (hour, minute, second, microsecond)): (DateTuple, TimeTuple) =
        datetime.decode().ok()?;
    UtcInstant::from_utc(year, month, day, hour, minute, second, microsecond)
}

fn az_el_term(body: BodyAzEl) -> AzElTerm {
    (body.azimuth_deg, body.elevation_deg, body.range_km)
}

fn invalid_input(env: Env<'_>) -> Term<'_> {
    (atoms::error(), atoms::invalid_input()).encode(env)
}

fn outside(env: Env<'_>, side: DegradeReason) -> Term<'_> {
    (atoms::error(), ut1_outside_coverage_term(env, side)).encode(env)
}

fn observation_error(env: Env<'_>, error: BodyObservationError) -> Term<'_> {
    match error {
        BodyObservationError::FrameTransform(FrameTransformError::Ut1OutsideCoverage {
            reason,
        })
        | BodyObservationError::Ephemeris(SunMoonError::FrameTransform(
            FrameTransformError::Ut1OutsideCoverage { reason },
        )) => outside(env, reason),
        _ => invalid_input(env),
    }
}

fn finder_error(env: Env<'_>, error: EventFinderError) -> Term<'_> {
    match error {
        EventFinderError::Ut1OutsideCoverage(side) => outside(env, side),
        _ => invalid_input(env),
    }
}

/// `{:ok, {value, side}}`, where `side` is that of the UT1 table a result
/// departs from.
fn answer<'a, T, E, V: Encoder>(
    env: Env<'a>,
    result: Result<Validated<T>, E>,
    term: impl FnOnce(T) -> V,
    refused: impl FnOnce(Env<'a>, E) -> Term<'a>,
) -> Term<'a> {
    match result {
        Ok(value) => (
            atoms::ok(),
            (term(value.value), value.degraded.map(degrade_reason_atom)),
        )
            .encode(env),
        Err(error) => refused(env, error),
    }
}

/// The body whose name is `body`; the wrapper has no other names.
#[rustler::nif]
fn bodies_az_el<'a>(
    env: Env<'a>,
    body: Body,
    station: (f64, f64, f64),
    datetime: Term<'a>,
    validity: Validity,
) -> Term<'a> {
    let Some(time) = instant(datetime) else {
        return invalid_input(env);
    };
    let station = self::station(station.0, station.1, station.2);
    let result = match body {
        Body::Sun => sun_az_el_with_validity(&station, time, validity.into()),
        Body::Moon => moon_az_el_with_validity(&station, time, validity.into()),
    };
    answer(env, result, az_el_term, observation_error)
}

#[rustler::nif]
fn bodies_elevation_deg<'a>(
    env: Env<'a>,
    body: Body,
    station: (f64, f64, f64),
    datetime: Term<'a>,
    validity: Validity,
) -> Term<'a> {
    let Some(time) = instant(datetime) else {
        return invalid_input(env);
    };
    let station = self::station(station.0, station.1, station.2);
    let result = match body {
        Body::Sun => sun_elevation_deg_with_validity(&station, time, validity.into()),
        Body::Moon => moon_elevation_deg_with_validity(&station, time, validity.into()),
    };
    answer(env, result, |elevation| elevation, observation_error)
}

#[rustler::nif]
fn bodies_moon_illumination<'a>(
    env: Env<'a>,
    station: (f64, f64, f64),
    datetime: Term<'a>,
    validity: Validity,
) -> Term<'a> {
    let Some(time) = instant(datetime) else {
        return invalid_input(env);
    };
    let station = self::station(station.0, station.1, station.2);
    answer(
        env,
        moon_illumination_with_validity(&station, time, validity.into()),
        |illum| (illum.illuminated_fraction, illum.phase_angle_deg),
        observation_error,
    )
}

#[rustler::nif(schedule = "DirtyCpu")]
#[allow(clippy::too_many_arguments)]
fn bodies_find_elevation_crossings<'a>(
    env: Env<'a>,
    body: Body,
    station: (f64, f64, f64),
    start_datetime: Term<'a>,
    end_datetime: Term<'a>,
    elevation_threshold_deg: f64,
    step_seconds: f64,
    time_tolerance_seconds: f64,
    validity: Validity,
) -> Term<'a> {
    let (Some(start), Some(end)) = (instant(start_datetime), instant(end_datetime)) else {
        return invalid_input(env);
    };
    let station = self::station(station.0, station.1, station.2);
    match body {
        Body::Sun => {
            let mut options = SunElevationOptions::default();
            options.elevation_threshold_deg = elevation_threshold_deg;
            options.step_seconds = step_seconds;
            options.time_tolerance_seconds = time_tolerance_seconds;
            answer(
                env,
                find_sun_elevation_crossings_with_validity(
                    &station,
                    start,
                    end,
                    options,
                    validity.into(),
                ),
                |rows| rows.into_iter().map(sun_crossing).collect::<Vec<_>>(),
                finder_error,
            )
        }
        Body::Moon => {
            let mut options = MoonElevationOptions::default();
            options.elevation_threshold_deg = elevation_threshold_deg;
            options.step_seconds = step_seconds;
            options.time_tolerance_seconds = time_tolerance_seconds;
            answer(
                env,
                find_moon_elevation_crossings_with_validity(
                    &station,
                    start,
                    end,
                    options,
                    validity.into(),
                ),
                |rows| rows.into_iter().map(moon_crossing).collect::<Vec<_>>(),
                finder_error,
            )
        }
    }
}

fn sun_crossing(crossing: SunElevationCrossing) -> EventTerm {
    let kind = match crossing.kind {
        SunElevationCrossingKind::Rising => atoms::rising(),
        SunElevationCrossingKind::Setting => atoms::setting(),
    };
    (
        crossing.time.unix_microseconds(),
        kind,
        crossing.elevation_deg,
    )
}

fn moon_crossing(crossing: MoonElevationCrossing) -> EventTerm {
    let kind = match crossing.kind {
        MoonElevationCrossingKind::Rising => atoms::rising(),
        MoonElevationCrossingKind::Setting => atoms::setting(),
    };
    (
        crossing.time.unix_microseconds(),
        kind,
        crossing.elevation_deg,
    )
}

fn moon_transit(transit: MoonTransit) -> EventTerm {
    let kind = match transit.kind {
        MoonTransitKind::Upper => atoms::upper(),
        MoonTransitKind::Lower => atoms::lower(),
    };
    (
        transit.time.unix_microseconds(),
        kind,
        transit.elevation_deg,
    )
}

#[rustler::nif(schedule = "DirtyCpu")]
fn bodies_find_moon_transits<'a>(
    env: Env<'a>,
    station: (f64, f64, f64),
    start_datetime: Term<'a>,
    end_datetime: Term<'a>,
    step_seconds: f64,
    time_tolerance_seconds: f64,
    validity: Validity,
) -> Term<'a> {
    let (Some(start), Some(end)) = (instant(start_datetime), instant(end_datetime)) else {
        return invalid_input(env);
    };
    let station = self::station(station.0, station.1, station.2);
    answer(
        env,
        find_moon_transits_with_validity(
            &station,
            start,
            end,
            step_seconds,
            time_tolerance_seconds,
            validity.into(),
        ),
        |rows| rows.into_iter().map(moon_transit).collect::<Vec<_>>(),
        finder_error,
    )
}

fn gcrs_result(
    env: Env<'_>,
    positions: Result<sidereon_core::astro::bodies::sun_moon::SunMoon, SunMoonError>,
) -> Term<'_> {
    use crate::errors::{detail_map, encode_result, Refusal};
    rustler::atoms! { field, reason }
    encode_result(
        env,
        positions
            .map(|positions| {
                (
                    crate::vector_tuple(positions.sun),
                    crate::vector_tuple(positions.moon),
                )
            })
            .map_err(|error| match error {
                SunMoonError::InvalidInput {
                    field: label,
                    reason: message,
                } => Refusal {
                    kind: atoms::invalid_input(),
                    detail: detail_map(
                        env,
                        &[
                            (field(), label.encode(env)),
                            (reason(), message.encode(env)),
                        ],
                    ),
                    message: error.to_string(),
                },
                SunMoonError::FrameTransform(frame) => Refusal {
                    message: error.to_string(),
                    ..crate::earth_orientation::frame_error(env, frame)
                },
            }),
    )
}

#[rustler::nif]
fn bodies_sun_moon_gcrs(env: Env<'_>, epoch: f64) -> Term<'_> {
    gcrs_result(
        env,
        sidereon_core::astro::bodies::sun_moon::sun_moon_gcrs(epoch),
    )
}

#[rustler::nif]
fn bodies_sun_moon_gcrs_at<'a>(env: Env<'a>, datetime: Term<'a>) -> rustler::NifResult<Term<'a>> {
    let scales = match crate::try_time_scales_from_tuple(datetime)? {
        Ok(scales) => scales,
        Err(error) => {
            return Ok(crate::errors::encode_result(
                env,
                Err::<(), _>(crate::earth_orientation::time_error(env, error)),
            ))
        }
    };
    let positions: Result<_, SunMoonError> =
        sidereon_core::astro::bodies::sun_moon::sun_moon_gcrs_at(&scales);
    Ok(gcrs_result(env, positions))
}

#[rustler::nif]
fn bodies_sun_moon_gcrs_at_tdb_seconds(env: Env<'_>, epoch: f64) -> Term<'_> {
    gcrs_result(
        env,
        sidereon_core::astro::bodies::sun_moon::sun_moon_gcrs_at_tdb_seconds(epoch),
    )
}

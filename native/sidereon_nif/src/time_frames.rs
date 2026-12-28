//! Rustler boundary for the rotations of the Earth at stated time scales.
//!
//! Pure glue over `sidereon_core::astro::frames`, `astro::apparent` and
//! `astro::almanac`: the caller hands over the time scales of an instant, and a
//! result comes back with the side of the UT1 table that it departs from.

use crate::astro_observe_almanac::almanac_error;
use crate::earth_orientation::{frame_error, EarthOrientationResource, Orientation, Validity};
use crate::eop::TimeScalesTerm;
use crate::ephemeris::SpkResource;
use crate::errors::{degrade_reason_atom, encode_result};
use crate::{vector_tuple, Vec3};
use rustler::{Atom, Encoder, Env, NifMap, ResourceArc, Term};
use sidereon_core::astro::almanac::{geocentric_ecliptic, AlmanacError, EphemerisSource};
use sidereon_core::astro::apparent::{apparent_geocentric, topocentric_apparent};
use sidereon_core::astro::frames::transforms::{
    self, with_ut1_validity, FrameTransformError, GeodeticStationKm, PolarMotion, TemeStateKm,
};
use sidereon_core::astro::frames::EarthOrientation;
use sidereon_core::astro::time::scales::TimeScales;
use sidereon_core::astro::time::{DegradeReason, Validated};

mod atoms {
    rustler::atoms! { ok, error, gcrs, itrs, mean_of_date, true_of_date, unsupported_rotation }
}

/// The fields of `Sidereon.EOP.TimeScales`.
#[derive(NifMap)]
#[rustler(decode)]
pub(crate) struct TimeScalesInput {
    jd_whole: f64,
    ut1_fraction: f64,
    tt_fraction: f64,
    tdb_fraction: f64,
    jd_ut1: f64,
    jd_tt: f64,
    jd_tdb: f64,
    ut1_degraded: Option<Atom>,
}

impl TimeScalesInput {
    pub(crate) fn into_core(self) -> Result<TimeScales, FrameTransformError> {
        let ut1_degraded = match self.ut1_degraded {
            None => None,
            // An `Option<Atom>` takes `nil` for an atom.
            Some(side) if side == rustler::types::atom::nil() => None,
            Some(side) => Some(
                [DegradeReason::BeforeCoverage, DegradeReason::AfterCoverage]
                    .into_iter()
                    .find(|reason| degrade_reason_atom(*reason) == side)
                    .ok_or(FrameTransformError::InvalidInput {
                        field: "ut1_degraded",
                        reason: "must be nil, :before_coverage, or :after_coverage",
                    })?,
            ),
        };
        Ok(TimeScales {
            jd_whole: self.jd_whole,
            ut1_fraction: self.ut1_fraction,
            tt_fraction: self.tt_fraction,
            tdb_fraction: self.tdb_fraction,
            jd_ut1: self.jd_ut1,
            jd_tt: self.jd_tt,
            jd_tdb: self.jd_tdb,
            ut1_degraded,
        })
    }
}

pub(crate) fn pole(pole: Option<(f64, f64)>) -> Result<PolarMotion, FrameTransformError> {
    pole.map_or(Ok(PolarMotion::ZERO), |(xp, yp)| {
        PolarMotion::from_radians(xp, yp)
    })
}

fn array((x, y, z): Vec3) -> [f64; 3] {
    [x, y, z]
}

/// `{:ok, {value, side}}` of a computation under the rule for the UT1 table.
fn validated<T: Encoder>(
    env: Env<'_>,
    scales: TimeScalesInput,
    validity: Validity,
    compute: impl FnOnce(&TimeScales) -> Result<T, FrameTransformError>,
) -> Term<'_> {
    encode_result(
        env,
        scales
            .into_core()
            .and_then(|ts| with_ut1_validity(&ts, validity.into(), compute))
            .map(with_side)
            .map_err(|error| frame_error(env, error)),
    )
}

fn with_side<T>(value: Validated<T>) -> (T, Option<Atom>) {
    (value.value, value.degraded.map(degrade_reason_atom))
}

#[rustler::nif]
fn frame_rotation<'a>(
    env: Env<'a>,
    scales: TimeScalesInput,
    from: Atom,
    to: Atom,
    polar_motion: Option<(f64, f64)>,
    validity: Validity,
) -> Term<'a> {
    use atoms::{gcrs, itrs, mean_of_date, true_of_date};
    let pairs = [
        (gcrs(), itrs()),
        (itrs(), gcrs()),
        (gcrs(), mean_of_date()),
        (mean_of_date(), gcrs()),
        (mean_of_date(), itrs()),
        (gcrs(), true_of_date()),
    ];
    let Some(pair) = pairs.iter().position(|pair| *pair == (from, to)) else {
        return (atoms::error(), (atoms::unsupported_rotation(), from, to)).encode(env);
    };
    validated(env, scales, validity, |ts| {
        let pole = pole(polar_motion)?;
        let matrix = match pair {
            0 => transforms::gcrs_to_itrs_matrix_with_polar_motion(ts, pole)?,
            1 => transforms::itrs_to_gcrs_matrix_with_polar_motion(ts, pole)?,
            2 => transforms::gcrs_to_mean_of_date_matrix(ts)?,
            3 => transforms::mean_of_date_to_gcrs_matrix(ts)?,
            4 => transforms::mean_of_date_to_itrs_matrix_with_polar_motion(ts, pole)?,
            _ => transforms::gcrs_to_true_of_date_matrix(ts)?,
        };
        Ok(matrix.map(vector_tuple).to_vec())
    })
}

/// A position from the GCRS to the ITRS, or back.
#[rustler::nif]
#[allow(clippy::too_many_arguments)]
fn frame_position(
    env: Env<'_>,
    scales: TimeScalesInput,
    to_itrs: bool,
    position_km: Vec3,
    polar_motion: Option<(f64, f64)>,
    skyfield_compat: bool,
    validity: Validity,
) -> Term<'_> {
    let (x, y, z) = position_km;
    validated(env, scales, validity, |ts| {
        let pole = pole(polar_motion)?;
        if to_itrs {
            transforms::gcrs_to_itrs_compute_with_polar_motion(x, y, z, ts, skyfield_compat, pole)
        } else {
            transforms::itrs_to_gcrs_compute_with_polar_motion(x, y, z, ts, pole)
        }
    })
}

#[rustler::nif]
fn gcrs_to_teme(
    env: Env<'_>,
    scales: TimeScalesInput,
    position_km: Vec3,
    velocity_km_s: Vec3,
    skyfield_compat: bool,
    validity: Validity,
) -> Term<'_> {
    let state = TemeStateKm {
        position_km: array(position_km),
        velocity_km_s: array(velocity_km_s),
    };
    validated(env, scales, validity, |ts| {
        transforms::gcrs_to_teme_compute(&state, ts, skyfield_compat)
    })
}

#[rustler::nif]
fn greenwich_sidereal_time(env: Env<'_>, scales: TimeScalesInput, validity: Validity) -> Term<'_> {
    validated(env, scales, validity, |ts| {
        Ok((
            transforms::greenwich_mean_sidereal_time_radians(ts)?,
            transforms::greenwich_apparent_sidereal_time_radians(ts)?,
        ))
    })
}

#[rustler::nif]
fn greenwich_mean_sidereal_time_from_j2000_seconds(env: Env<'_>, seconds: f64) -> Term<'_> {
    encode_result(
        env,
        transforms::greenwich_mean_sidereal_time_radians_from_j2000_seconds(seconds)
            .map_err(|error| frame_error(env, error)),
    )
}

#[rustler::nif]
fn itrs_to_topocentric(env: Env<'_>, target_itrs_km: Vec3, station: Vec3) -> Term<'_> {
    encode_result(
        env,
        transforms::itrs_to_topocentric(array(target_itrs_km), &geodetic(station))
            .map_err(|error| frame_error(env, error)),
    )
}

fn geodetic((latitude_deg, longitude_deg, altitude_km): Vec3) -> GeodeticStationKm {
    GeodeticStationKm {
        latitude_deg,
        longitude_deg,
        altitude_km,
    }
}

#[rustler::nif]
fn earth_orientation_at(
    env: Env<'_>,
    scales: TimeScalesInput,
    polar_motion: Option<(f64, f64)>,
    validity: Validity,
) -> Term<'_> {
    encode_result(
        env,
        scales
            .into_core()
            .and_then(|ts| {
                EarthOrientation::from_time_scales_with_validity(
                    &ts,
                    pole(polar_motion)?,
                    validity.into(),
                )
            })
            .map(|orientation| ResourceArc::new(EarthOrientationResource(orientation.value)))
            .map_err(|error| frame_error(env, error)),
    )
}

#[rustler::nif]
fn earth_orientation_describe(
    handle: ResourceArc<EarthOrientationResource>,
) -> (Orientation, (f64, f64), TimeScalesTerm) {
    let pole = handle.0.polar_motion();
    (
        Orientation::from(handle.0),
        (pole.xp_rad, pole.yp_rad),
        TimeScalesTerm::from(handle.0.time_scales()),
    )
}

#[rustler::nif]
fn earth_orientation_position_km(
    env: Env<'_>,
    handle: ResourceArc<EarthOrientationResource>,
    to_itrf: bool,
    position_km: Vec3,
) -> Term<'_> {
    encode_result(
        env,
        if to_itrf {
            handle.0.gcrf_to_itrf_position_km(array(position_km))
        } else {
            handle.0.itrf_to_gcrf_position_km(array(position_km))
        }
        .map(vector_tuple)
        .map_err(|error| frame_error(env, error)),
    )
}

#[rustler::nif]
fn earth_orientation_state_km(
    env: Env<'_>,
    handle: ResourceArc<EarthOrientationResource>,
    to_itrf: bool,
    position_km: Vec3,
    velocity_km_s: Vec3,
) -> Term<'_> {
    let (r, v) = (array(position_km), array(velocity_km_s));
    encode_result(
        env,
        if to_itrf {
            handle.0.gcrf_to_itrf_state_km(r, v)
        } else {
            handle.0.itrf_to_gcrf_state_km(r, v)
        }
        .map(|(r, v)| (vector_tuple(r), vector_tuple(v)))
        .map_err(|error| frame_error(env, error)),
    )
}

fn almanac_answer<T: Encoder>(
    env: Env<'_>,
    scales: TimeScalesInput,
    validity: Validity,
    compute: impl FnOnce(&TimeScales) -> Result<T, AlmanacError>,
) -> Term<'_> {
    let result = scales
        .into_core()
        .map_err(AlmanacError::from)
        .and_then(|ts| with_ut1_validity(&ts, validity.into(), compute));
    match result {
        Ok(value) => (atoms::ok(), with_side(value)).encode(env),
        Err(error) => almanac_error(env, error),
    }
}

fn source(kernel: &Option<ResourceArc<SpkResource>>) -> EphemerisSource<'_> {
    kernel.as_ref().map_or(EphemerisSource::Analytic, |kernel| {
        EphemerisSource::Spk(&kernel.spk)
    })
}

#[rustler::nif]
fn almanac_geocentric_ecliptic(
    env: Env<'_>,
    scales: TimeScalesInput,
    position_true_of_date_m: Vec3,
    validity: Validity,
) -> Term<'_> {
    almanac_answer(env, scales, validity, |ts| {
        geocentric_ecliptic(array(position_true_of_date_m), ts)
            .map(|place| (place.longitude_deg, place.latitude_deg))
    })
}

#[rustler::nif(schedule = "DirtyCpu")]
fn body_apparent_geocentric(
    env: Env<'_>,
    kernel: Option<ResourceArc<SpkResource>>,
    scales: TimeScalesInput,
    target_naif: i32,
    validity: Validity,
) -> Term<'_> {
    almanac_answer(env, scales, validity, |ts| {
        apparent_geocentric(target_naif, ts, source(&kernel)).map(vector_tuple)
    })
}

#[rustler::nif(schedule = "DirtyCpu")]
fn body_apparent_topocentric(
    env: Env<'_>,
    kernel: Option<ResourceArc<SpkResource>>,
    scales: TimeScalesInput,
    target_naif: i32,
    station: Vec3,
    validity: Validity,
) -> Term<'_> {
    almanac_answer(env, scales, validity, |ts| {
        topocentric_apparent(target_naif, &geodetic(station), ts, source(&kernel)).map(|place| {
            (
                (
                    place.radec.right_ascension_deg,
                    place.radec.declination_deg,
                    place.radec.distance_km,
                ),
                place.hour_angle_deg,
                place.altitude_deg,
            )
        })
    })
}

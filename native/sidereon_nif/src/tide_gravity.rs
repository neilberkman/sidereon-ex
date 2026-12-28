//! The corrections of the gravity coefficients for the solid Earth and the pole tide.

use crate::earth_orientation::{frame_error, ContextResource};
use crate::errors::encode_result;
use crate::force_models::{force_result, propagation_error};
use crate::gravity_field::{Coefficient, HarmonicGravity, TidalConvention};
use crate::time_frames::{pole, TimeScalesInput};
use crate::Vec3;
use rustler::{Env, NifMap, ResourceArc, Term};
use sidereon_core::astro::error::PropagationError;
use sidereon_core::astro::forces::{
    SolidEarthPoleTideGravity, SolidEarthTideGravity, SphericalHarmonicCoefficient,
};

/// The fields of `Sidereon.Forces.SolidEarthTideGravity`.
#[derive(NifMap)]
pub(crate) struct SolidTide {
    mu_earth_km3_s2: f64,
    reference_radius_km: f64,
    gm_sun_km3_s2: f64,
    gm_moon_km3_s2: f64,
    frequency_dependent: bool,
    tide_system: TidalConvention,
}

impl From<SolidTide> for SolidEarthTideGravity {
    fn from(tide: SolidTide) -> Self {
        Self {
            mu_earth_km3_s2: tide.mu_earth_km3_s2,
            reference_radius_km: tide.reference_radius_km,
            gm_sun_km3_s2: tide.gm_sun_km3_s2,
            gm_moon_km3_s2: tide.gm_moon_km3_s2,
            frequency_dependent: tide.frequency_dependent,
            tide_system: tide.tide_system.into(),
        }
    }
}

impl From<SolidEarthTideGravity> for SolidTide {
    fn from(tide: SolidEarthTideGravity) -> Self {
        Self {
            mu_earth_km3_s2: tide.mu_earth_km3_s2,
            reference_radius_km: tide.reference_radius_km,
            gm_sun_km3_s2: tide.gm_sun_km3_s2,
            gm_moon_km3_s2: tide.gm_moon_km3_s2,
            frequency_dependent: tide.frequency_dependent,
            tide_system: tide.tide_system.into(),
        }
    }
}

/// The tide with its default constants, or with those of a gravity model.
#[rustler::nif]
fn solid_earth_tide_defaults(gravity: Option<ResourceArc<HarmonicGravity>>) -> SolidTide {
    gravity
        .map_or_else(SolidEarthTideGravity::default, |gravity| {
            SolidEarthTideGravity::for_geopotential(&gravity.0)
        })
        .into()
}

fn corrections(
    env: Env<'_>,
    result: Result<[SphericalHarmonicCoefficient; 10], PropagationError>,
) -> Term<'_> {
    force_result(
        env,
        result.map(|values| {
            values
                .map(Coefficient::from)
                .into_iter()
                .collect::<Vec<_>>()
        }),
    )
}

#[rustler::nif(schedule = "DirtyCpu")]
fn solid_earth_tide_corrections_at_epoch(
    env: Env<'_>,
    tide: SolidTide,
    epoch_tdb_seconds: f64,
    context: ResourceArc<ContextResource>,
) -> Term<'_> {
    corrections(
        env,
        SolidEarthTideGravity::from(tide)
            .coefficient_corrections_at_epoch(epoch_tdb_seconds, &context.0),
    )
}

#[rustler::nif]
fn solid_earth_tide_corrections_for_bodies(
    env: Env<'_>,
    tide: SolidTide,
    sun_itrf_km: Vec3,
    moon_itrf_km: Vec3,
) -> Term<'_> {
    corrections(
        env,
        SolidEarthTideGravity::from(tide)
            .coefficient_corrections_for_body_fixed_bodies(sun_itrf_km.into(), moon_itrf_km.into()),
    )
}

#[rustler::nif]
fn solid_earth_pole_tide_defaults() -> (f64, f64) {
    let tide = SolidEarthPoleTideGravity::default();
    (tide.mu_earth_km3_s2, tide.reference_radius_km)
}

#[rustler::nif]
fn solid_earth_pole_tide_correction(
    env: Env<'_>,
    mu_earth_km3_s2: f64,
    reference_radius_km: f64,
    scales: TimeScalesInput,
    polar_motion: (f64, f64),
) -> Term<'_> {
    let inputs = scales
        .into_core()
        .and_then(|scales| Ok((scales, pole(Some(polar_motion))?)));
    encode_result(
        env,
        match inputs {
            Ok((scales, polar_motion)) => {
                SolidEarthPoleTideGravity::new(mu_earth_km3_s2, reference_radius_km)
                    .coefficient_correction(scales, polar_motion)
                    .map(Coefficient::from)
                    .map_err(|error| propagation_error(env, error))
            }
            Err(error) => Err(frame_error(env, error)),
        },
    )
}

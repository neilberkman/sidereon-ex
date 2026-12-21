//! Rustler boundary for the `sidereon-core` tropospheric delay model.
//!
//! This module is **pure glue**: it decodes Erlang terms, calls the
//! `sidereon_core::atmosphere::troposphere` public APIs, and encodes the results back. No
//! Saastamoinen zenith formula and no Niell mapping numerics live here; those
//! are the crate's responsibility. This is the neutral-atmosphere signal delay
//! and is distinct from `Sidereon.Atmosphere` (NRLMSISE-00 mass density).
//!
//! - `tropo_zenith/5` returns the hydrostatic and wet zenith delays from
//!   supplied surface meteorology.
//! - `tropo_mapping/6` returns the Niell hydrostatic and wet mapping factors at
//!   an elevation.
//! - `tropo_slant/8` composes the zenith delays and the mapping into the full
//!   line-of-sight delay.
//!
//! Angles arrive in degrees at the boundary; the NIF converts them to the core's
//! radians. The epoch is a split Julian date used for the Niell seasonal
//! day-of-year term.

use crate::time::RtklibEpochResource;
use rustler::{Atom, Error as RustlerError, NifMap, NifResult, ResourceArc, Term};
use sidereon_core::astro::frames::transforms::itrs_to_geodetic_compute;
use sidereon_core::astro::time::model::{Instant, JulianDateSplit, TimeModelError, TimeScale};
use sidereon_core::atmosphere::troposphere::{
    tropo_mapping, tropo_mapping_at_rtklib_epoch as core_tropo_mapping_at_rtklib_epoch,
    tropo_slant, tropo_slant_at_rtklib_epoch as core_tropo_slant_at_rtklib_epoch, tropo_zenith,
    tropo_zwd_delay_xyz as core_tropo_zwd_delay_xyz,
    zwd_zenith_wet_delay as core_zwd_zenith_wet_delay, AltitudeClamp, MappingModel, Met,
    TropoModel, ZwdEpoch, ZwdProfile, ZwdSlantOptions,
};
use sidereon_core::{FrameValueError, Wgs84Geodetic};

mod atoms {
    rustler::atoms! {
        invalid_input,
        below_mapping_elevation,
        above_mapping_elevation,
        outside_mapping_height,
        niell,
        vmf1,
        saastamoinen,
        zwd_altitude_scaled
    }
}

fn decode_tropo_model(term: Term<'_>) -> Result<TropoModel, sidereon_core::Error> {
    if let Ok(atom) = term.decode::<Atom>() {
        if atom == atoms::saastamoinen() {
            return Ok(TropoModel::Saastamoinen);
        }
        if atom == atoms::zwd_altitude_scaled() {
            return Ok(TropoModel::ZwdAltitudeScaled(ZwdProfile::default()));
        }
    }
    if let Ok((tag, min_m, max_m, sea_level_zwd_m, scale_height_m)) =
        term.decode::<(Atom, f64, f64, f64, f64)>()
    {
        if tag == atoms::zwd_altitude_scaled() {
            return Ok(TropoModel::ZwdAltitudeScaled(ZwdProfile {
                altitude_clamp: AltitudeClamp { min_m, max_m },
                sea_level_zenith_wet_delay_m: sea_level_zwd_m,
                wet_scale_height_m: scale_height_m,
            }));
        }
    }
    Err(sidereon_core::Error::InvalidInput(
        "tropo model must be :saastamoinen or {:zwd_altitude_scaled, min_m, max_m, sea_level_zwd_m, scale_height_m}".to_owned(),
    ))
}

fn decode_mapping_model(term: Term<'_>) -> Result<MappingModel, sidereon_core::Error> {
    if let Ok(atom) = term.decode::<Atom>() {
        if atom == atoms::niell() {
            return Ok(MappingModel::Niell);
        }
    }
    if let Ok((tag, ah, aw)) = term.decode::<(Atom, f64, f64)>() {
        if tag == atoms::vmf1() {
            return Ok(MappingModel::Vmf1 { ah, aw });
        }
    }
    Err(sidereon_core::Error::InvalidInput(
        "mapping model must be :niell or {:vmf1, ah, aw}".to_owned(),
    ))
}

#[derive(NifMap)]
struct CoreErrorDetailTerm {
    family: String,
    kind: String,
    message: String,
    field: Option<String>,
    reason: Option<String>,
    debug: Option<String>,
}

fn core_error_detail(error: sidereon_core::Error) -> RustlerError {
    let debug = format!("{error:?}");
    let (kind, message) = match error {
        sidereon_core::Error::InvalidInput(message) => ("INVALID_INPUT", message),
        other => ("CORE_ERROR", other.to_string()),
    };
    RustlerError::Term(Box::new((
        atoms::invalid_input(),
        CoreErrorDetailTerm {
            family: "CoreError".to_owned(),
            kind: kind.to_owned(),
            message,
            field: None,
            reason: None,
            debug: Some(debug),
        },
    )))
}

fn frame_value_error_detail(error: FrameValueError) -> RustlerError {
    let message = error.to_string();
    match error {
        FrameValueError::InvalidInput { field, reason } => RustlerError::Term(Box::new((
            atoms::invalid_input(),
            CoreErrorDetailTerm {
                family: "FrameValueError".to_owned(),
                kind: "FRAME_VALUE_INVALID_INPUT".to_owned(),
                message,
                field: Some(field.to_owned()),
                reason: Some(reason.to_owned()),
                debug: None,
            },
        ))),
    }
}

pub(crate) fn time_model_error_detail(error: TimeModelError) -> RustlerError {
    let message = error.to_string();
    match error {
        TimeModelError::InvalidInput { field, reason } => RustlerError::Term(Box::new((
            atoms::invalid_input(),
            CoreErrorDetailTerm {
                family: "TimeModelError".to_owned(),
                kind: "TIME_MODEL_INVALID_INPUT".to_owned(),
                message,
                field: Some(field.to_owned()),
                reason: Some(reason.to_owned()),
                debug: None,
            },
        ))),
    }
}

fn mapping_error(error: sidereon_core::Error) -> rustler::Error {
    let message = error.to_string();
    let atom = if message.contains("elevation_rad below mapping validity") {
        atoms::below_mapping_elevation()
    } else if message.contains("elevation_rad above mapping validity") {
        atoms::above_mapping_elevation()
    } else if message.contains("receiver.height_m outside mapping validity") {
        atoms::outside_mapping_height()
    } else {
        atoms::invalid_input()
    };
    rustler::Error::Term(Box::new(atom))
}

/// Zenith hydrostatic and wet tropospheric delays (positive meters).
///
/// The receiver geodetic latitude and ellipsoidal height set the zenith
/// hydrostatic delay's gravity correction; pressure, temperature, and humidity
/// drive the Saastamoinen formulas. Returns `{dry_m, wet_m}`.
#[rustler::nif]
fn tropo_zenith_delay(
    lat_deg: f64,
    height_m: f64,
    pressure_hpa: f64,
    temperature_k: f64,
    relative_humidity: f64,
) -> NifResult<(f64, f64)> {
    let receiver = Wgs84Geodetic::new(lat_deg.to_radians(), 0.0, height_m)
        .map_err(crate::errors::invalid_input)?;
    let met = Met::new(pressure_hpa, temperature_k, relative_humidity)
        .map_err(crate::errors::invalid_input)?;
    let z = tropo_zenith(TropoModel::Saastamoinen, receiver, met)
        .map_err(crate::errors::invalid_input)?;
    Ok((z.dry_m, z.wet_m))
}

/// Niell hydrostatic and wet mapping factors at an elevation (dimensionless).
///
/// The mapping depends on the elevation, the receiver geodetic latitude and
/// ellipsoidal height, and the fractional day-of-year taken from the epoch.
/// Returns `{dry, wet}`.
#[rustler::nif]
fn tropo_mapping_factors(
    elevation_deg: f64,
    lat_deg: f64,
    height_m: f64,
    jd_whole: f64,
    jd_fraction: f64,
) -> NifResult<(f64, f64)> {
    let receiver = Wgs84Geodetic::new(lat_deg.to_radians(), 0.0, height_m)
        .map_err(crate::errors::invalid_input)?;
    let epoch = Instant::from_julian_date(
        TimeScale::Gpst,
        JulianDateSplit::new(jd_whole, jd_fraction).map_err(crate::errors::invalid_input)?,
    );
    let m = tropo_mapping(
        MappingModel::Niell,
        elevation_deg.to_radians(),
        receiver,
        epoch,
    )
    .map_err(mapping_error)?;
    Ok((m.dry, m.wet))
}

/// Full slant tropospheric delay (positive meters).
///
/// Composes the Saastamoinen zenith delays with the Niell mapping. The receiver
/// geodetic latitude, longitude, and ellipsoidal height come from the first
/// three arguments; pressure, temperature, and humidity follow; the epoch sets
/// the seasonal day-of-year.
#[rustler::nif]
#[allow(clippy::too_many_arguments)]
fn tropo_slant_delay(
    elevation_deg: f64,
    lat_deg: f64,
    lon_deg: f64,
    height_m: f64,
    pressure_hpa: f64,
    temperature_k: f64,
    relative_humidity: f64,
    jd_whole: f64,
    jd_fraction: f64,
) -> NifResult<f64> {
    let receiver = Wgs84Geodetic::new(lat_deg.to_radians(), lon_deg.to_radians(), height_m)
        .map_err(crate::errors::invalid_input)?;
    let met = Met::new(pressure_hpa, temperature_k, relative_humidity)
        .map_err(crate::errors::invalid_input)?;
    let epoch = Instant::from_julian_date(
        TimeScale::Gpst,
        JulianDateSplit::new(jd_whole, jd_fraction).map_err(crate::errors::invalid_input)?,
    );
    tropo_slant(elevation_deg.to_radians(), receiver, met, epoch)
        .map_err(crate::errors::invalid_input)
}

/// Detailed sibling of `tropo_zenith_delay`; legacy NIF errors remain atoms.
#[rustler::nif]
fn tropo_zenith_delay_detailed(
    lat_deg: f64,
    height_m: f64,
    pressure_hpa: f64,
    temperature_k: f64,
    relative_humidity: f64,
) -> NifResult<(f64, f64)> {
    let receiver = Wgs84Geodetic::new(lat_deg.to_radians(), 0.0, height_m)
        .map_err(frame_value_error_detail)?;
    let met =
        Met::new(pressure_hpa, temperature_k, relative_humidity).map_err(core_error_detail)?;
    let z = tropo_zenith(TropoModel::Saastamoinen, receiver, met).map_err(core_error_detail)?;
    Ok((z.dry_m, z.wet_m))
}

/// Detailed sibling of `tropo_mapping_factors` with the core refusal attached.
#[rustler::nif]
fn tropo_mapping_factors_detailed(
    elevation_deg: f64,
    lat_deg: f64,
    height_m: f64,
    jd_whole: f64,
    jd_fraction: f64,
) -> NifResult<(f64, f64)> {
    let receiver = Wgs84Geodetic::new(lat_deg.to_radians(), 0.0, height_m)
        .map_err(frame_value_error_detail)?;
    let epoch = Instant::from_julian_date(
        TimeScale::Gpst,
        JulianDateSplit::new(jd_whole, jd_fraction).map_err(time_model_error_detail)?,
    );
    let factors = tropo_mapping(
        MappingModel::Niell,
        elevation_deg.to_radians(),
        receiver,
        epoch,
    )
    .map_err(core_error_detail)?;
    Ok((factors.dry, factors.wet))
}

/// Detailed sibling of `tropo_slant_delay` with the core refusal attached.
#[rustler::nif]
#[allow(clippy::too_many_arguments)]
fn tropo_slant_delay_detailed(
    elevation_deg: f64,
    lat_deg: f64,
    lon_deg: f64,
    height_m: f64,
    pressure_hpa: f64,
    temperature_k: f64,
    relative_humidity: f64,
    jd_whole: f64,
    jd_fraction: f64,
) -> NifResult<f64> {
    let receiver = Wgs84Geodetic::new(lat_deg.to_radians(), lon_deg.to_radians(), height_m)
        .map_err(frame_value_error_detail)?;
    let met =
        Met::new(pressure_hpa, temperature_k, relative_humidity).map_err(core_error_detail)?;
    let epoch = Instant::from_julian_date(
        TimeScale::Gpst,
        JulianDateSplit::new(jd_whole, jd_fraction).map_err(time_model_error_detail)?,
    );
    tropo_slant(elevation_deg.to_radians(), receiver, met, epoch).map_err(core_error_detail)
}

/// Hydrostatic and wet tropospheric mapping factors at an `RtklibEpoch`.
#[rustler::nif]
fn tropo_mapping_at_rtklib_epoch(
    model_term: Term<'_>,
    elevation_deg: f64,
    lat_deg: f64,
    height_m: f64,
    epoch: ResourceArc<RtklibEpochResource>,
) -> NifResult<(f64, f64)> {
    let model = decode_mapping_model(model_term).map_err(crate::errors::invalid_input)?;
    let receiver = Wgs84Geodetic::new(lat_deg.to_radians(), 0.0, height_m)
        .map_err(crate::errors::invalid_input)?;
    let m = core_tropo_mapping_at_rtklib_epoch(
        model,
        elevation_deg.to_radians(),
        receiver,
        epoch.epoch,
    )
    .map_err(mapping_error)?;
    Ok((m.dry, m.wet))
}

/// Detailed sibling of `tropo_mapping_at_rtklib_epoch` with the core refusal attached.
#[rustler::nif]
fn tropo_mapping_at_rtklib_epoch_detailed(
    model_term: Term<'_>,
    elevation_deg: f64,
    lat_deg: f64,
    height_m: f64,
    epoch: ResourceArc<RtklibEpochResource>,
) -> NifResult<(f64, f64)> {
    let model = decode_mapping_model(model_term).map_err(core_error_detail)?;
    let receiver = Wgs84Geodetic::new(lat_deg.to_radians(), 0.0, height_m)
        .map_err(frame_value_error_detail)?;
    let factors = core_tropo_mapping_at_rtklib_epoch(
        model,
        elevation_deg.to_radians(),
        receiver,
        epoch.epoch,
    )
    .map_err(core_error_detail)?;
    Ok((factors.dry, factors.wet))
}

/// Full slant tropospheric delay at an `RtklibEpoch` (positive meters).
#[rustler::nif]
#[allow(clippy::too_many_arguments)]
fn tropo_slant_at_rtklib_epoch(
    elevation_deg: f64,
    lat_deg: f64,
    lon_deg: f64,
    height_m: f64,
    pressure_hpa: f64,
    temperature_k: f64,
    relative_humidity: f64,
    epoch: ResourceArc<RtklibEpochResource>,
) -> NifResult<f64> {
    let receiver = Wgs84Geodetic::new(lat_deg.to_radians(), lon_deg.to_radians(), height_m)
        .map_err(crate::errors::invalid_input)?;
    let met = Met::new(pressure_hpa, temperature_k, relative_humidity)
        .map_err(crate::errors::invalid_input)?;
    core_tropo_slant_at_rtklib_epoch(elevation_deg.to_radians(), receiver, met, epoch.epoch)
        .map_err(crate::errors::invalid_input)
}

/// Detailed sibling of `tropo_slant_at_rtklib_epoch` with the core refusal attached.
#[rustler::nif]
#[allow(clippy::too_many_arguments)]
fn tropo_slant_at_rtklib_epoch_detailed(
    elevation_deg: f64,
    lat_deg: f64,
    lon_deg: f64,
    height_m: f64,
    pressure_hpa: f64,
    temperature_k: f64,
    relative_humidity: f64,
    epoch: ResourceArc<RtklibEpochResource>,
) -> NifResult<f64> {
    let receiver = Wgs84Geodetic::new(lat_deg.to_radians(), lon_deg.to_radians(), height_m)
        .map_err(frame_value_error_detail)?;
    let met =
        Met::new(pressure_hpa, temperature_k, relative_humidity).map_err(core_error_detail)?;
    core_tropo_slant_at_rtklib_epoch(elevation_deg.to_radians(), receiver, met, epoch.epoch)
        .map_err(core_error_detail)
}

#[rustler::nif]
fn tropo_zenith_delay_with_model(
    model_term: Term<'_>,
    lat_deg: f64,
    height_m: f64,
    pressure_hpa: f64,
    temperature_k: f64,
    relative_humidity: f64,
) -> NifResult<(f64, f64)> {
    let model = decode_tropo_model(model_term).map_err(crate::errors::invalid_input)?;
    let receiver = Wgs84Geodetic::new(lat_deg.to_radians(), 0.0, height_m)
        .map_err(crate::errors::invalid_input)?;
    let met = Met::new(pressure_hpa, temperature_k, relative_humidity)
        .map_err(crate::errors::invalid_input)?;
    let z = tropo_zenith(model, receiver, met).map_err(crate::errors::invalid_input)?;
    Ok((z.dry_m, z.wet_m))
}

#[rustler::nif]
fn tropo_zenith_delay_with_model_detailed(
    model_term: Term<'_>,
    lat_deg: f64,
    height_m: f64,
    pressure_hpa: f64,
    temperature_k: f64,
    relative_humidity: f64,
) -> NifResult<(f64, f64)> {
    let model = decode_tropo_model(model_term).map_err(core_error_detail)?;
    let receiver = Wgs84Geodetic::new(lat_deg.to_radians(), 0.0, height_m)
        .map_err(frame_value_error_detail)?;
    let met =
        Met::new(pressure_hpa, temperature_k, relative_humidity).map_err(core_error_detail)?;
    let z = tropo_zenith(model, receiver, met).map_err(core_error_detail)?;
    Ok((z.dry_m, z.wet_m))
}

#[rustler::nif]
fn tropo_mapping_factors_with_model(
    model_term: Term<'_>,
    elevation_deg: f64,
    lat_deg: f64,
    height_m: f64,
    jd_whole: f64,
    jd_fraction: f64,
) -> NifResult<(f64, f64)> {
    let model = decode_mapping_model(model_term).map_err(crate::errors::invalid_input)?;
    let receiver = Wgs84Geodetic::new(lat_deg.to_radians(), 0.0, height_m)
        .map_err(crate::errors::invalid_input)?;
    let epoch = Instant::from_julian_date(
        TimeScale::Gpst,
        JulianDateSplit::new(jd_whole, jd_fraction).map_err(crate::errors::invalid_input)?,
    );
    let m =
        tropo_mapping(model, elevation_deg.to_radians(), receiver, epoch).map_err(mapping_error)?;
    Ok((m.dry, m.wet))
}

#[rustler::nif]
fn tropo_mapping_factors_with_model_detailed(
    model_term: Term<'_>,
    elevation_deg: f64,
    lat_deg: f64,
    height_m: f64,
    jd_whole: f64,
    jd_fraction: f64,
) -> NifResult<(f64, f64)> {
    let model = decode_mapping_model(model_term).map_err(core_error_detail)?;
    let receiver = Wgs84Geodetic::new(lat_deg.to_radians(), 0.0, height_m)
        .map_err(frame_value_error_detail)?;
    let epoch = Instant::from_julian_date(
        TimeScale::Gpst,
        JulianDateSplit::new(jd_whole, jd_fraction).map_err(time_model_error_detail)?,
    );
    let factors = tropo_mapping(model, elevation_deg.to_radians(), receiver, epoch)
        .map_err(core_error_detail)?;
    Ok((factors.dry, factors.wet))
}

#[rustler::nif]
fn tropo_zwd_zenith_wet_delay(
    height_m: f64,
    min_m: f64,
    max_m: f64,
    sea_level_zwd_m: f64,
    scale_height_m: f64,
) -> NifResult<f64> {
    let profile = ZwdProfile {
        altitude_clamp: AltitudeClamp { min_m, max_m },
        sea_level_zenith_wet_delay_m: sea_level_zwd_m,
        wet_scale_height_m: scale_height_m,
    };
    core_zwd_zenith_wet_delay(profile, height_m).map_err(crate::errors::invalid_input)
}

#[rustler::nif]
fn tropo_zwd_zenith_wet_delay_detailed(
    height_m: f64,
    min_m: f64,
    max_m: f64,
    sea_level_zwd_m: f64,
    scale_height_m: f64,
) -> NifResult<f64> {
    let profile = ZwdProfile {
        altitude_clamp: AltitudeClamp { min_m, max_m },
        sea_level_zenith_wet_delay_m: sea_level_zwd_m,
        wet_scale_height_m: scale_height_m,
    };
    core_zwd_zenith_wet_delay(profile, height_m).map_err(core_error_detail)
}

#[allow(clippy::too_many_arguments)]
fn eval_zwd_delay_xyz(
    sat_xyz: (f64, f64, f64),
    receiver_xyz: (f64, f64, f64),
    unix_nanos: i64,
    day_of_year: u16,
    min_m: f64,
    max_m: f64,
    sea_level_zwd_m: f64,
    scale_height_m: f64,
    receiver_lla: Option<(f64, f64, f64)>,
) -> Result<f64, sidereon_core::Error> {
    let epoch = ZwdEpoch::new(unix_nanos, day_of_year)?;
    let profile = ZwdProfile {
        altitude_clamp: AltitudeClamp { min_m, max_m },
        sea_level_zenith_wet_delay_m: sea_level_zwd_m,
        wet_scale_height_m: scale_height_m,
    };
    let options = ZwdSlantOptions::new(epoch, profile)?;
    let sat = [sat_xyz.0, sat_xyz.1, sat_xyz.2];
    let rx = [receiver_xyz.0, receiver_xyz.1, receiver_xyz.2];
    core_tropo_zwd_delay_xyz(options, &sat, &rx, |ecef| match receiver_lla {
        Some((lon_deg, lat_deg, height_m)) => [lon_deg, lat_deg, height_m],
        None => {
            match itrs_to_geodetic_compute(ecef[0] / 1000.0, ecef[1] / 1000.0, ecef[2] / 1000.0) {
                Ok((lat_deg, lon_deg, alt_km)) => [lon_deg, lat_deg, alt_km * 1000.0],
                Err(_) => [f64::NAN, f64::NAN, f64::NAN],
            }
        }
    })
}

#[rustler::nif]
#[allow(clippy::too_many_arguments)]
fn tropo_zwd_delay_xyz(
    sat_xyz: (f64, f64, f64),
    receiver_xyz: (f64, f64, f64),
    unix_nanos: i64,
    day_of_year: u16,
    min_m: f64,
    max_m: f64,
    sea_level_zwd_m: f64,
    scale_height_m: f64,
    receiver_lla: Option<(f64, f64, f64)>,
) -> NifResult<f64> {
    eval_zwd_delay_xyz(
        sat_xyz,
        receiver_xyz,
        unix_nanos,
        day_of_year,
        min_m,
        max_m,
        sea_level_zwd_m,
        scale_height_m,
        receiver_lla,
    )
    .map_err(crate::errors::invalid_input)
}

#[rustler::nif]
#[allow(clippy::too_many_arguments)]
fn tropo_zwd_delay_xyz_detailed(
    sat_xyz: (f64, f64, f64),
    receiver_xyz: (f64, f64, f64),
    unix_nanos: i64,
    day_of_year: u16,
    min_m: f64,
    max_m: f64,
    sea_level_zwd_m: f64,
    scale_height_m: f64,
    receiver_lla: Option<(f64, f64, f64)>,
) -> NifResult<f64> {
    eval_zwd_delay_xyz(
        sat_xyz,
        receiver_xyz,
        unix_nanos,
        day_of_year,
        min_m,
        max_m,
        sea_level_zwd_m,
        scale_height_m,
        receiver_lla,
    )
    .map_err(core_error_detail)
}

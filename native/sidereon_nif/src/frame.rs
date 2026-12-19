//! Rustler boundary for `sidereon_core::frame`.

use rustler::{Encoder, Env, NifMap, Term};
use sidereon_core::frame::{
    geocentric_east, geocentric_neu_basis, geocentric_up, geodetic_to_itrf, itrf_to_geodetic,
    FrameValueError, ItrfPositionM, ItrfVelocityMS, Wgs84Geodetic,
};

use crate::earth_orientation::frame_error;
use crate::errors::encode_result;
use crate::Vec3;

mod atoms {
    rustler::atoms! {
        ok,
        error,
    }
}

#[derive(Debug, Clone, NifMap)]
struct ItrfPositionTerm {
    x_m: f64,
    y_m: f64,
    z_m: f64,
}

#[derive(Debug, Clone, NifMap)]
struct ItrfVelocityTerm {
    vx_m_s: f64,
    vy_m_s: f64,
    vz_m_s: f64,
}

#[derive(Debug, Clone, NifMap)]
struct Wgs84GeodeticTerm {
    lat_rad: f64,
    lon_rad: f64,
    height_m: f64,
}

#[derive(Debug, Clone, NifMap)]
struct FrameValueErrorTerm {
    field: String,
    reason: String,
    message: String,
}

fn decode_maybe_non_finite(term: Term<'_>) -> Result<f64, &'static str> {
    if let Ok(value) = term.decode::<f64>() {
        return Ok(value);
    }
    if let Ok(value) = term.decode::<i64>() {
        return Ok(value as f64);
    }
    if term.is_atom() {
        match term.atom_to_string().as_deref() {
            Ok("infinity") => return Ok(f64::INFINITY),
            Ok("neg_infinity") => return Ok(f64::NEG_INFINITY),
            Ok("nan") => return Ok(f64::NAN),
            _ => {}
        }
    }
    Err("expected a finite number or :infinity, :neg_infinity, or :nan")
}

fn decode_component<'a>(
    env: Env<'a>,
    field: &'static str,
    term: Term<'a>,
) -> Result<f64, Term<'a>> {
    decode_maybe_non_finite(term)
        .map_err(|reason| encode_value_error(env, FrameValueError::InvalidInput { field, reason }))
}

fn encode_value_error<'a>(env: Env<'a>, err: FrameValueError) -> Term<'a> {
    let FrameValueError::InvalidInput { field, reason } = err;
    (
        atoms::error(),
        FrameValueErrorTerm {
            field: field.to_string(),
            reason: reason.to_string(),
            message: err.to_string(),
        },
    )
        .encode(env)
}

#[rustler::nif]
fn frame_itrf_position_new<'a>(
    env: Env<'a>,
    x_m: Term<'a>,
    y_m: Term<'a>,
    z_m: Term<'a>,
) -> Term<'a> {
    let x = match decode_component(env, "x_m", x_m) {
        Ok(v) => v,
        Err(err) => return err,
    };
    let y = match decode_component(env, "y_m", y_m) {
        Ok(v) => v,
        Err(err) => return err,
    };
    let z = match decode_component(env, "z_m", z_m) {
        Ok(v) => v,
        Err(err) => return err,
    };
    match ItrfPositionM::new(x, y, z) {
        Ok(pos) => (
            atoms::ok(),
            ItrfPositionTerm {
                x_m: pos.x_m,
                y_m: pos.y_m,
                z_m: pos.z_m,
            },
        )
            .encode(env),
        Err(err) => encode_value_error(env, err),
    }
}

#[rustler::nif]
fn frame_itrf_position_to_string(x_m: f64, y_m: f64, z_m: f64) -> String {
    ItrfPositionM { x_m, y_m, z_m }.to_string()
}

#[rustler::nif]
fn frame_itrf_velocity_new<'a>(
    env: Env<'a>,
    vx_m_s: Term<'a>,
    vy_m_s: Term<'a>,
    vz_m_s: Term<'a>,
) -> Term<'a> {
    let vx = match decode_component(env, "vx_m_s", vx_m_s) {
        Ok(v) => v,
        Err(err) => return err,
    };
    let vy = match decode_component(env, "vy_m_s", vy_m_s) {
        Ok(v) => v,
        Err(err) => return err,
    };
    let vz = match decode_component(env, "vz_m_s", vz_m_s) {
        Ok(v) => v,
        Err(err) => return err,
    };
    match ItrfVelocityMS::new(vx, vy, vz) {
        Ok(vel) => (
            atoms::ok(),
            ItrfVelocityTerm {
                vx_m_s: vel.vx_m_s,
                vy_m_s: vel.vy_m_s,
                vz_m_s: vel.vz_m_s,
            },
        )
            .encode(env),
        Err(err) => encode_value_error(env, err),
    }
}

#[rustler::nif]
fn frame_wgs84_geodetic_new<'a>(
    env: Env<'a>,
    lat_rad: Term<'a>,
    lon_rad: Term<'a>,
    height_m: Term<'a>,
) -> Term<'a> {
    let lat = match decode_component(env, "lat_rad", lat_rad) {
        Ok(v) => v,
        Err(err) => return err,
    };
    let lon = match decode_component(env, "lon_rad", lon_rad) {
        Ok(v) => v,
        Err(err) => return err,
    };
    let height = match decode_component(env, "height_m", height_m) {
        Ok(v) => v,
        Err(err) => return err,
    };
    match Wgs84Geodetic::new(lat, lon, height) {
        Ok(geo) => (
            atoms::ok(),
            Wgs84GeodeticTerm {
                lat_rad: geo.lat_rad,
                lon_rad: geo.lon_rad,
                height_m: geo.height_m,
            },
        )
            .encode(env),
        Err(err) => encode_value_error(env, err),
    }
}

#[rustler::nif]
fn frame_wgs84_geodetic_to_string(lat_rad: f64, lon_rad: f64, height_m: f64) -> String {
    Wgs84Geodetic {
        lat_rad,
        lon_rad,
        height_m,
    }
    .to_string()
}

#[rustler::nif]
fn frame_geodetic_to_itrf<'a>(env: Env<'a>, lat_rad: f64, lon_rad: f64, height_m: f64) -> Term<'a> {
    let result = geodetic_to_itrf(Wgs84Geodetic {
        lat_rad,
        lon_rad,
        height_m,
    })
    .map(|pos| ItrfPositionTerm {
        x_m: pos.x_m,
        y_m: pos.y_m,
        z_m: pos.z_m,
    })
    .map_err(|err| frame_error(env, err));
    encode_result(env, result)
}

#[rustler::nif]
fn frame_itrf_to_geodetic<'a>(env: Env<'a>, x_m: f64, y_m: f64, z_m: f64) -> Term<'a> {
    let result = itrf_to_geodetic(ItrfPositionM { x_m, y_m, z_m })
        .map(|geo| Wgs84GeodeticTerm {
            lat_rad: geo.lat_rad,
            lon_rad: geo.lon_rad,
            height_m: geo.height_m,
        })
        .map_err(|err| frame_error(env, err));
    encode_result(env, result)
}

#[rustler::nif]
fn frame_geocentric_up((x, y, z): Vec3) -> Vec3 {
    let out = geocentric_up([x, y, z]);
    (out[0], out[1], out[2])
}

#[rustler::nif]
fn frame_geocentric_east((x, y, z): Vec3) -> Vec3 {
    let out = geocentric_east([x, y, z]);
    (out[0], out[1], out[2])
}

#[rustler::nif]
fn frame_geocentric_neu_basis((x, y, z): Vec3) -> (Vec3, Vec3, Vec3) {
    let (n, e, u) = geocentric_neu_basis([x, y, z]);
    ((n[0], n[1], n[2]), (e[0], e[1], e[2]), (u[0], u[1], u[2]))
}

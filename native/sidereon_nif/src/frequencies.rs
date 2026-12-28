//! Rustler boundary for the canonical GNSS carrier-frequency table.
//!
//! This module is glue only: it decodes Elixir terms, calls
//! `sidereon_core::frequencies`, and encodes tagged `{:ok, _}` / `{:error, _}`
//! results. The carrier table itself lives only in the core crate.

use rustler::{Encoder, Env, Term};
use sidereon_core::frequencies::{self, CarrierBand};
use sidereon_core::GnssSystem;

mod atoms {
    rustler::atoms! {
        ok,
        error,
        unknown_system,
        unknown_band,
        no_default_pair,
        no_default_carrier,
        missing_glonass_channel,
        invalid_channel,
        unknown_observation_code
    }
}

/// Carrier frequency in hertz for a constellation and canonical carrier band.
#[rustler::nif]
fn frequencies_carrier_frequency_hz<'a>(env: Env<'a>, system: String, band: String) -> Term<'a> {
    let Some(system_id) = parse_system(&system) else {
        return error(env, atoms::unknown_system());
    };
    let Some(band_id) = CarrierBand::from_name(&band) else {
        return error(env, atoms::unknown_band());
    };

    match frequencies::frequency_hz(system_id, band_id) {
        Some(frequency_hz) => (atoms::ok(), frequency_hz).encode(env),
        None => error(env, atoms::unknown_band()),
    }
}

/// Carrier wavelength in metres for a constellation and canonical carrier band.
#[rustler::nif]
fn frequencies_wavelength_m<'a>(env: Env<'a>, system: String, band: String) -> Term<'a> {
    let Some(system_id) = parse_system(&system) else {
        return error(env, atoms::unknown_system());
    };
    let Some(band_id) = CarrierBand::from_name(&band) else {
        return error(env, atoms::unknown_band());
    };

    match frequencies::wavelength_m(system_id, band_id) {
        Some(wavelength_m) => (atoms::ok(), wavelength_m).encode(env),
        None => error(env, atoms::unknown_band()),
    }
}

/// RINEX observation band frequency in hertz for a system and band digit.
#[rustler::nif]
fn frequencies_rinex_band_frequency_hz<'a>(
    env: Env<'a>,
    system: String,
    band: String,
    glonass_channel: Option<i64>,
) -> Term<'a> {
    rinex_band_lookup(
        env,
        system,
        band,
        glonass_channel,
        frequencies::rinex_band_frequency_hz,
    )
}

/// RINEX observation band wavelength in metres for a system and band digit.
#[rustler::nif]
fn frequencies_rinex_band_wavelength_m<'a>(
    env: Env<'a>,
    system: String,
    band: String,
    glonass_channel: Option<i64>,
) -> Term<'a> {
    rinex_band_lookup(
        env,
        system,
        band,
        glonass_channel,
        frequencies::rinex_band_wavelength_m,
    )
}

/// RINEX observation-code frequency in hertz, including version-specific policy.
#[rustler::nif]
fn frequencies_rinex_observation_frequency_hz<'a>(
    env: Env<'a>,
    system: String,
    code: String,
    rinex_version: f64,
    glonass_channel: Option<i64>,
) -> Term<'a> {
    rinex_observation_lookup(
        env,
        system,
        code,
        rinex_version,
        glonass_channel,
        frequencies::rinex_observation_frequency_hz,
    )
}

/// RINEX observation-code wavelength in metres, including version-specific policy.
#[rustler::nif]
fn frequencies_rinex_observation_wavelength_m<'a>(
    env: Env<'a>,
    system: String,
    code: String,
    rinex_version: f64,
    glonass_channel: Option<i64>,
) -> Term<'a> {
    rinex_observation_lookup(
        env,
        system,
        code,
        rinex_version,
        glonass_channel,
        frequencies::rinex_observation_wavelength_m,
    )
}

/// Standard dual-frequency ionosphere-free carrier pair for a constellation.
#[rustler::nif]
fn frequencies_default_pair<'a>(env: Env<'a>, system: String) -> Term<'a> {
    let Some(system_id) = parse_system(&system) else {
        return error(env, atoms::unknown_system());
    };

    match frequencies::default_iono_free_pair(system_id) {
        Some(pair) => (
            atoms::ok(),
            (
                pair.band1.as_str().to_string(),
                pair.band2.as_str().to_string(),
            ),
        )
            .encode(env),
        None => error(env, atoms::no_default_pair()),
    }
}

/// The carrier that single-frequency positioning assumes for a constellation.
#[rustler::nif]
fn frequencies_default_spp_carrier<'a>(env: Env<'a>, system: String) -> Term<'a> {
    let Some(system_id) = parse_system(&system) else {
        return error(env, atoms::unknown_system());
    };
    match (
        frequencies::default_spp_carrier(system_id),
        frequencies::default_spp_frequency_hz(system_id),
    ) {
        (Some(band), Some(frequency_hz)) => {
            (atoms::ok(), (band.as_str().to_string(), frequency_hz)).encode(env)
        }
        _ => error(env, atoms::no_default_carrier()),
    }
}

fn rinex_band_lookup<'a>(
    env: Env<'a>,
    system: String,
    band: String,
    glonass_channel: Option<i64>,
    lookup: fn(GnssSystem, char, Option<i8>) -> Option<f64>,
) -> Term<'a> {
    let Some(system_id) = parse_system(&system) else {
        return error(env, atoms::unknown_system());
    };
    let Some(band_char) = single_char(&band) else {
        return error(env, atoms::unknown_band());
    };

    let channel = match glonass_channel {
        Some(value) => match i8::try_from(value) {
            Ok(value) => Some(value),
            Err(_) => return error(env, atoms::invalid_channel()),
        },
        None => None,
    };

    let glonass_fdma = system_id == GnssSystem::Glonass && matches!(band_char, '1' | '2');
    if glonass_fdma && channel.is_none() {
        return error(env, atoms::missing_glonass_channel());
    }

    match lookup(system_id, band_char, channel) {
        Some(value) => (atoms::ok(), value).encode(env),
        None if glonass_fdma && outside_fdma_allocation(channel) => {
            error(env, atoms::invalid_channel())
        }
        None => error(env, atoms::unknown_band()),
    }
}

/// Whether a GLONASS FDMA channel lies outside the `-7..=6` allocation, for
/// which the core resolves no G1 or G2 carrier (as RTKLIB `code2freq_GLO`).
fn outside_fdma_allocation(channel: Option<i8>) -> bool {
    channel.is_some_and(|channel| !(-7..=6).contains(&channel))
}

fn rinex_observation_lookup<'a>(
    env: Env<'a>,
    system: String,
    code: String,
    rinex_version: f64,
    glonass_channel: Option<i64>,
    lookup: fn(GnssSystem, &str, f64, Option<i8>) -> Option<f64>,
) -> Term<'a> {
    let Some(system_id) = parse_system(&system) else {
        return error(env, atoms::unknown_system());
    };

    let channel = match glonass_channel {
        Some(value) => match i8::try_from(value) {
            Ok(value) => Some(value),
            Err(_) => return error(env, atoms::invalid_channel()),
        },
        None => None,
    };

    let band = code.chars().nth(1);
    let glonass_fdma = system_id == GnssSystem::Glonass && matches!(band, Some('1' | '2'));
    if glonass_fdma && channel.is_none() {
        return error(env, atoms::missing_glonass_channel());
    }

    match lookup(system_id, &code, rinex_version, channel) {
        Some(value) => (atoms::ok(), value).encode(env),
        None if glonass_fdma && outside_fdma_allocation(channel) => {
            error(env, atoms::invalid_channel())
        }
        None => error(env, atoms::unknown_observation_code()),
    }
}

fn parse_system(value: &str) -> Option<GnssSystem> {
    value.chars().next().and_then(GnssSystem::from_letter)
}

fn single_char(value: &str) -> Option<char> {
    let mut chars = value.chars();
    let first = chars.next()?;
    if chars.next().is_none() {
        Some(first)
    } else {
        None
    }
}

fn error<'a>(env: Env<'a>, reason: rustler::Atom) -> Term<'a> {
    (atoms::error(), reason).encode(env)
}

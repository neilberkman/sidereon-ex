//! Neutral-atmosphere density marshaling.
//!
//! Thin wrapper over `sidereon_core::astro::atmosphere`. All numeric logic lives
//! in the core engine; this layer only assembles the input struct and unpacks
//! the result.

use rustler::{NifMap, NifResult};
use sidereon_core::astro::atmosphere::{
    gtd7, gtd7d, local_solar_time, nrlmsise00, ApArray, Flags, NrlmsiseInput,
};

/// NIF entry point for atmosphere_density.
///
/// Arguments: lat_deg, lon_deg, alt_km, year, doy, sec, f107, f107a, ap.
/// Returns: {density_kg_m3, temperature_K}.
#[allow(clippy::too_many_arguments)]
pub(crate) fn atmosphere_density_impl(
    lat_deg: f64,
    lon_deg: f64,
    alt_km: f64,
    year: i32,
    doy: i32,
    sec: f64,
    f107: f64,
    f107a: f64,
    ap: f64,
) -> NifResult<(f64, f64)> {
    let lst = local_solar_time(sec, lon_deg);

    let input = NrlmsiseInput {
        year,
        doy,
        sec,
        alt: alt_km,
        g_lat: lat_deg,
        g_long: lon_deg,
        lst,
        f107a,
        f107,
        ap,
        ap_array: None,
    };

    let output = nrlmsise00(&input).map_err(crate::errors::atmosphere)?;
    Ok((output.density(), output.temperature_alt()))
}

/// NIF entry point for atmosphere_density_with_ap_array.
///
/// Evaluates `gtd7d` with `Flags::metric()` and `switches[9] = -1` using the
/// seven-element geomagnetic Ap history array in `ApArray` order.
///
/// Arguments: lat_deg, lon_deg, alt_km, year, doy, sec, f107, f107a, ap, ap_array.
/// Returns: {density_kg_m3, temperature_K}.
#[allow(clippy::too_many_arguments)]
pub(crate) fn atmosphere_density_with_ap_array_impl(
    lat_deg: f64,
    lon_deg: f64,
    alt_km: f64,
    year: i32,
    doy: i32,
    sec: f64,
    f107: f64,
    f107a: f64,
    ap: f64,
    ap_array: Vec<f64>,
) -> NifResult<(f64, f64)> {
    let ap_array: ApArray = ap_array
        .try_into()
        .map_err(|_| crate::errors::invalid_input(()))?;
    let lst = local_solar_time(sec, lon_deg);

    let input = NrlmsiseInput {
        year,
        doy,
        sec,
        alt: alt_km,
        g_lat: lat_deg,
        g_long: lon_deg,
        lst,
        f107a,
        f107,
        ap,
        ap_array: Some(ap_array),
    };

    let mut switches = Flags::metric().switches;
    switches[9] = -1;
    let flags = Flags::new(switches);

    let output = gtd7d(&input, &flags).map_err(crate::errors::atmosphere)?;
    Ok((output.density(), output.temperature_alt()))
}

/// The inputs of a full evaluation, as `Sidereon.Atmosphere.nrlmsise00/3` checked them.
#[derive(NifMap)]
#[rustler(decode)]
struct Nrlmsise {
    latitude: f64,
    longitude: f64,
    altitude_km: f64,
    year: i32,
    doy: i32,
    seconds_of_day: f64,
    f107: f64,
    f107a: f64,
    ap: f64,
    ap_array: Option<Vec<f64>>,
    local_solar_time_h: Option<f64>,
    switches: Vec<i32>,
    anomalous_oxygen: bool,
}

/// The nine densities and the two temperatures of the model.
#[rustler::nif]
fn atmosphere_nrlmsise00(input: Nrlmsise) -> NifResult<(Vec<f64>, (f64, f64))> {
    let invalid = |_| crate::errors::invalid_input(());
    let switches: [i32; 24] = input.switches.try_into().map_err(invalid)?;
    let ap_array: Option<ApArray> = input
        .ap_array
        .map(TryInto::try_into)
        .transpose()
        .map_err(|_| crate::errors::invalid_input(()))?;
    let model = NrlmsiseInput {
        year: input.year,
        doy: input.doy,
        sec: input.seconds_of_day,
        alt: input.altitude_km,
        g_lat: input.latitude,
        g_long: input.longitude,
        lst: input
            .local_solar_time_h
            .unwrap_or_else(|| local_solar_time(input.seconds_of_day, input.longitude)),
        f107a: input.f107a,
        f107: input.f107,
        ap: input.ap,
        ap_array,
    };
    let evaluate = if input.anomalous_oxygen { gtd7d } else { gtd7 };
    let output = evaluate(&model, &Flags::new(switches)).map_err(crate::errors::atmosphere)?;
    Ok((
        output.d.to_vec(),
        (output.temperature_exo(), output.temperature_alt()),
    ))
}

#[rustler::nif]
fn atmosphere_metric_switches() -> Vec<i32> {
    Flags::metric().switches.to_vec()
}

#[rustler::nif]
fn atmosphere_local_solar_time(seconds_of_day: f64, longitude_deg: f64) -> f64 {
    local_solar_time(seconds_of_day, longitude_deg)
}

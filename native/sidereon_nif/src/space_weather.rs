//! Rustler boundary for core space-weather tables.
//!
//! Parsing, lookup, policy handling, and formatting stay in `sidereon-core`.
//! This module only moves terms across the BEAM boundary and keeps parsed
//! tables in resource handles.

use std::sync::Arc;

use crate::narrow::Int;
use rustler::{Binary, Encoder, Env, ResourceArc, Term};
use sidereon_core::astro::forces::SpaceWeather;
use sidereon_core::astro::forces::SpaceWeatherSource;
use sidereon_core::astro::propagator::decay::estimate_decay_with_source;
use sidereon_core::astro::space_weather::{
    encode_csv, encode_txt, parse, ApHistorySample, ObservationClass, SpaceWeatherCoverage,
    SpaceWeatherDay, SpaceWeatherError, SpaceWeatherPolicy, SpaceWeatherSample, SpaceWeatherTable,
};
use sidereon_core::nmea::Diagnostics;

use crate::drag::{
    decay_config_from_options, decode_decay_error, decode_drag_parameters_from_term,
    DecayEstimateTerm, DecayOptions, DragParametersTerm,
};

pub struct SpaceWeatherTableResource {
    pub table: Arc<SpaceWeatherTable>,
    /// The non-fatal findings of the parse that built the table.
    pub diagnostics: Diagnostics,
}

#[rustler::resource_impl]
impl rustler::Resource for SpaceWeatherTableResource {}

mod atoms {
    rustler::atoms! {
        ok,
        error,
        observed,
        interpolated,
        not_observed,
        daily_predicted,
        monthly_predicted,
        unrecognized_format,
        malformed,
        not_text,
        before_coverage,
        after_coverage,
        missing_data,
        rejected_by_policy,
        invalid_epoch,
    }
}

#[derive(Debug, Clone, rustler::NifMap)]
pub(crate) struct SpaceWeatherTerm {
    f107: f64,
    f107a: f64,
    ap: f64,
}

#[derive(Debug, Clone, rustler::NifMap)]
struct SpaceWeatherSampleTerm {
    space_weather: SpaceWeatherTerm,
    class: rustler::Atom,
    ap_defaulted: bool,
}

#[derive(Debug, Clone, rustler::NifMap)]
#[rustler(encode)]
struct ApHistorySampleTerm {
    ap: Vec<f64>,
    class: rustler::Atom,
    ap_defaulted: bool,
    bins_from_daily_ap: u8,
}

impl From<ApHistorySample> for ApHistorySampleTerm {
    fn from(sample: ApHistorySample) -> Self {
        Self {
            ap: sample.ap.to_vec(),
            class: class_atom(sample.class),
            ap_defaulted: sample.ap_defaulted,
            bins_from_daily_ap: sample.bins_from_daily_ap,
        }
    }
}

#[derive(Debug, Clone, rustler::NifMap)]
pub(crate) struct SpaceWeatherPolicyTerm {
    allow_interpolated: bool,
    allow_not_observed: bool,
    allow_daily_predicted: bool,
    allow_monthly_predicted: bool,
    require_geomagnetic: bool,
}

#[derive(Debug, Clone, rustler::NifMap)]
struct SpaceWeatherCoverageTerm {
    first_j2000_s: f64,
    last_observed_j2000_s: Option<f64>,
    last_daily_predicted_j2000_s: Option<f64>,
    end_j2000_s: f64,
}

impl From<SpaceWeather> for SpaceWeatherTerm {
    fn from(space_weather: SpaceWeather) -> Self {
        Self {
            f107: space_weather.f107,
            f107a: space_weather.f107a,
            ap: space_weather.ap,
        }
    }
}

impl From<SpaceWeatherTerm> for SpaceWeather {
    fn from(space_weather: SpaceWeatherTerm) -> Self {
        Self {
            f107: space_weather.f107,
            f107a: space_weather.f107a,
            ap: space_weather.ap,
        }
    }
}

impl From<SpaceWeatherPolicyTerm> for SpaceWeatherPolicy {
    fn from(policy: SpaceWeatherPolicyTerm) -> Self {
        Self {
            allow_interpolated: policy.allow_interpolated,
            allow_not_observed: policy.allow_not_observed,
            allow_daily_predicted: policy.allow_daily_predicted,
            allow_monthly_predicted: policy.allow_monthly_predicted,
            require_geomagnetic: policy.require_geomagnetic,
        }
    }
}

impl From<SpaceWeatherSample> for SpaceWeatherSampleTerm {
    fn from(sample: SpaceWeatherSample) -> Self {
        Self {
            space_weather: sample.space_weather.into(),
            class: class_atom(sample.class),
            ap_defaulted: sample.ap_defaulted,
        }
    }
}

impl From<SpaceWeatherCoverage> for SpaceWeatherCoverageTerm {
    fn from(coverage: SpaceWeatherCoverage) -> Self {
        Self {
            first_j2000_s: coverage.first_j2000_s,
            last_observed_j2000_s: coverage.last_observed_j2000_s,
            last_daily_predicted_j2000_s: coverage.last_daily_predicted_j2000_s,
            end_j2000_s: coverage.end_j2000_s,
        }
    }
}

/// The drag source for a table read under `policy`, or under the default
/// policy when none is given.
pub(crate) fn table_source(
    table: &SpaceWeatherTableResource,
    policy: Option<SpaceWeatherPolicyTerm>,
) -> SpaceWeatherSource {
    match policy {
        Some(policy) => SpaceWeatherSource::TableWithPolicy(table.table.clone(), policy.into()),
        None => SpaceWeatherSource::Table(table.table.clone()),
    }
}

fn class_atom(class: ObservationClass) -> rustler::Atom {
    match class {
        ObservationClass::Observed => atoms::observed(),
        ObservationClass::Interpolated => atoms::interpolated(),
        ObservationClass::NotObserved => atoms::not_observed(),
        ObservationClass::DailyPredicted => atoms::daily_predicted(),
        ObservationClass::MonthlyPredicted => atoms::monthly_predicted(),
    }
}

fn encode_error<'a>(env: Env<'a>, error: SpaceWeatherError) -> Term<'a> {
    match error {
        SpaceWeatherError::UnrecognizedFormat => {
            (atoms::error(), atoms::unrecognized_format()).encode(env)
        }
        SpaceWeatherError::Malformed { line, reason } => {
            (atoms::error(), (atoms::malformed(), line, reason)).encode(env)
        }
        SpaceWeatherError::NotText => (atoms::error(), atoms::not_text()).encode(env),
        SpaceWeatherError::BeforeCoverage {
            requested_j2000_s,
            first_j2000_s,
        } => (
            atoms::error(),
            (atoms::before_coverage(), requested_j2000_s, first_j2000_s),
        )
            .encode(env),
        SpaceWeatherError::AfterCoverage {
            requested_j2000_s,
            end_j2000_s,
        } => (
            atoms::error(),
            (atoms::after_coverage(), requested_j2000_s, end_j2000_s),
        )
            .encode(env),
        SpaceWeatherError::MissingData {
            year,
            month,
            day,
            field,
        } => (
            atoms::error(),
            (
                atoms::missing_data(),
                year,
                i64::from(month),
                i64::from(day),
                field,
            ),
        )
            .encode(env),
        SpaceWeatherError::RejectedByPolicy {
            class,
            year,
            month,
            day,
        } => (
            atoms::error(),
            (
                atoms::rejected_by_policy(),
                class_atom(class),
                year,
                i64::from(month),
                i64::from(day),
            ),
        )
            .encode(env),
        SpaceWeatherError::InvalidEpoch { epoch_j2000_s_bits } => (
            atoms::error(),
            (atoms::invalid_epoch(), f64::from_bits(epoch_j2000_s_bits)),
        )
            .encode(env),
    }
}

fn encode_lookup<'a, T, F>(
    env: Env<'a>,
    result: Result<T, SpaceWeatherError>,
    encode_ok: F,
) -> Term<'a>
where
    F: FnOnce(Env<'a>, T) -> Term<'a>,
{
    match result {
        Ok(value) => (atoms::ok(), encode_ok(env, value)).encode(env),
        Err(error) => encode_error(env, error),
    }
}

#[rustler::nif(schedule = "DirtyCpu")]
fn space_weather_parse<'a>(env: Env<'a>, bytes: Binary<'a>) -> Term<'a> {
    match parse(bytes.as_slice()) {
        Ok(parsed) => {
            let (table, diagnostics) = parsed.into_parts();
            (
                atoms::ok(),
                ResourceArc::new(SpaceWeatherTableResource {
                    table: Arc::new(table),
                    diagnostics,
                }),
            )
                .encode(env)
        }
        Err(error) => encode_error(env, error),
    }
}

#[rustler::nif]
fn space_weather_space_weather_at<'a>(
    env: Env<'a>,
    handle: ResourceArc<SpaceWeatherTableResource>,
    epoch_j2000_s: f64,
) -> Term<'a> {
    encode_lookup(
        env,
        handle.table.space_weather_at(epoch_j2000_s),
        |env, sw| SpaceWeatherTerm::from(sw).encode(env),
    )
}

#[rustler::nif]
fn space_weather_sample_at<'a>(
    env: Env<'a>,
    handle: ResourceArc<SpaceWeatherTableResource>,
    epoch_j2000_s: f64,
) -> Term<'a> {
    encode_lookup(env, handle.table.sample_at(epoch_j2000_s), |env, sample| {
        SpaceWeatherSampleTerm::from(sample).encode(env)
    })
}

#[rustler::nif]
fn space_weather_sample_at_with_policy<'a>(
    env: Env<'a>,
    handle: ResourceArc<SpaceWeatherTableResource>,
    epoch_j2000_s: f64,
    policy: SpaceWeatherPolicyTerm,
) -> Term<'a> {
    encode_lookup(
        env,
        handle
            .table
            .sample_at_with_policy(epoch_j2000_s, policy.into()),
        |env, sample| SpaceWeatherSampleTerm::from(sample).encode(env),
    )
}

#[rustler::nif]
fn space_weather_ap_array_at<'a>(
    env: Env<'a>,
    handle: ResourceArc<SpaceWeatherTableResource>,
    epoch_j2000_s: f64,
) -> Term<'a> {
    encode_lookup(env, handle.table.ap_array_at(epoch_j2000_s), |env, ap| {
        ap.to_vec().encode(env)
    })
}

#[rustler::nif]
fn space_weather_ap_history_at_with_policy<'a>(
    env: Env<'a>,
    handle: ResourceArc<SpaceWeatherTableResource>,
    epoch_j2000_s: f64,
    policy: SpaceWeatherPolicyTerm,
) -> Term<'a> {
    encode_lookup(
        env,
        handle
            .table
            .ap_history_at_with_policy(epoch_j2000_s, policy.into()),
        |env, sample| ApHistorySampleTerm::from(sample).encode(env),
    )
}

#[rustler::nif(schedule = "DirtyCpu")]
fn space_weather_diagnostics(
    handle: ResourceArc<SpaceWeatherTableResource>,
) -> crate::nmea::DiagnosticsTerm {
    crate::nmea::diagnostics_term(handle.diagnostics.clone())
}

#[rustler::nif]
fn space_weather_coverage<'a>(
    env: Env<'a>,
    handle: ResourceArc<SpaceWeatherTableResource>,
) -> Term<'a> {
    (
        atoms::ok(),
        SpaceWeatherCoverageTerm::from(handle.table.coverage()),
    )
        .encode(env)
}

#[rustler::nif(schedule = "DirtyCpu")]
fn space_weather_to_csv_text(handle: ResourceArc<SpaceWeatherTableResource>) -> String {
    encode_csv(&handle.table)
}

#[rustler::nif(schedule = "DirtyCpu")]
fn space_weather_to_txt_text(handle: ResourceArc<SpaceWeatherTableResource>) -> String {
    encode_txt(&handle.table)
}

#[rustler::nif(schedule = "DirtyCpu")]
fn drag_estimate_decay_with_space_weather_table<'a>(
    env: Env<'a>,
    state: crate::drag::CartesianStateTerm,
    params: DragParametersTerm,
    opts: DecayOptions,
    table: ResourceArc<SpaceWeatherTableResource>,
    policy: Option<SpaceWeatherPolicyTerm>,
) -> rustler::NifResult<Term<'a>> {
    let config = decay_config_from_options(decode_drag_parameters_from_term(params)?, opts)?;
    let source = table_source(&table, policy);

    Ok(
        match estimate_decay_with_source(crate::drag::state_from_term(state), &config, &source) {
            Ok(estimate) => (
                atoms::ok(),
                DecayEstimateTerm {
                    time_to_decay_s: estimate.time_to_decay_s,
                    reentry_state: crate::drag::state_to_term(estimate.reentry_state),
                    reentry_altitude_km: estimate.reentry_altitude_km,
                },
            )
                .encode(env),
            Err(error) => decode_decay_error(env, error),
        },
    )
}

/// The fields of `Sidereon.SpaceWeather.Day`.
#[derive(rustler::NifMap)]
#[rustler(encode)]
struct DayTerm {
    date: (i32, u8, u8),
    class: rustler::Atom,
    bsrn: Option<u16>,
    nd: Option<u8>,
    kp: Vec<Option<f64>>,
    kp_sum: Option<f64>,
    ap: Vec<Option<u16>>,
    ap_avg: Option<u16>,
    cp: Option<f64>,
    c9: Option<u8>,
    isn: Option<u16>,
    flux_qualifier: Option<u8>,
    f107_obs: Option<f64>,
    f107_adj: Option<f64>,
    f107_obs_center81: Option<f64>,
    f107_obs_last81: Option<f64>,
    f107_adj_center81: Option<f64>,
    f107_adj_last81: Option<f64>,
}

impl From<&SpaceWeatherDay> for DayTerm {
    fn from(day: &SpaceWeatherDay) -> Self {
        Self {
            date: (day.year, day.month, day.day),
            class: class_atom(day.class),
            bsrn: day.bsrn,
            nd: day.nd,
            kp: (0..day.kp_10.len()).map(|bin| day.kp(bin)).collect(),
            kp_sum: day.kp_sum_10.map(|tenths| f64::from(tenths) / 10.0),
            ap: day.ap.to_vec(),
            ap_avg: day.ap_avg,
            cp: day.cp(),
            c9: day.c9,
            isn: day.isn,
            flux_qualifier: day.flux_qualifier,
            f107_obs: day.f107_obs,
            f107_adj: day.f107_adj,
            f107_obs_center81: day.f107_obs_center81,
            f107_obs_last81: day.f107_obs_last81,
            f107_adj_center81: day.f107_adj_center81,
            f107_adj_last81: day.f107_adj_last81,
        }
    }
}

#[rustler::nif(schedule = "DirtyCpu")]
fn space_weather_days(handle: ResourceArc<SpaceWeatherTableResource>) -> Vec<DayTerm> {
    handle.table.days().iter().map(DayTerm::from).collect()
}

#[rustler::nif(schedule = "DirtyCpu")]
fn space_weather_monthly(handle: ResourceArc<SpaceWeatherTableResource>) -> Vec<DayTerm> {
    handle.table.monthly().iter().map(DayTerm::from).collect()
}

#[rustler::nif]
fn space_weather_day(
    handle: ResourceArc<SpaceWeatherTableResource>,
    (year, Int(month), Int(day)): (i32, Int<u8>, Int<u8>),
) -> Option<DayTerm> {
    handle.table.day(year, month, day).map(DayTerm::from)
}

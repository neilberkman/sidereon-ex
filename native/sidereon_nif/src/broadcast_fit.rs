//! Rustler boundary for `sidereon_core::broadcast_fit` (GPS LNAV/CNAV
//! broadcast ephemeris fitting, quantization, and accuracy assessment).

use crate::broadcast::{
    decode_record_detail, decode_week_tow, nav_message_label, record_detail_term,
    BroadcastRecordDetailTerm, WeekTowTerm,
};
use crate::callback::nif_with_functions;
use crate::ephemeris_source::with_ephemeris_source;
use crate::errors::{detail_map, encode_result, Refusal};
use rustler::{Encoder, Env, NifMap, NifResult, NifUnitEnum, Term};
use sidereon_core::broadcast_fit::{
    broadcast_record_fit_accuracy, fit_broadcast_ephemeris, quantize_broadcast_record,
    BroadcastFit, BroadcastFitAccuracy, BroadcastFitError, BroadcastFitMessage,
    BroadcastFitOptions, BroadcastFitSolution, BroadcastQuantizeError, GPS_CNAV_A_REF_M,
    GPS_CNAV_OMEGA_DOT_REF_SEMICIRCLES_S,
};
use sidereon_core::GnssSatelliteId;

mod atoms {
    rustler::atoms! {
        ok,
        error,
        // Non-finite markers
        infinity,
        neg_infinity,
        nan,
        // Quantize error kinds
        unsupported_record,
        reference_time,
        out_of_range,
        // Fit error kinds
        invalid_input,
        not_gps,
        reference_time_not_representable,
        source_time_undefined,
        too_few_samples,
        source_gap,
        source,
        clock_relativity_unavailable,
        not_elliptical,
        record_state,
        difference_not_finite,
        solver,
        did_not_converge,
        not_representable,
        // Detail keys
        satellite,
        message,
        field,
        tow_s,
        step_s,
        value,
        reason,
        time_scale,
        t_j2000_s,
        samples,
        needed,
        tk_s,
        result,
        float,
    }
}

fn encode_float_or_atom<'a>(env: Env<'a>, value: f64) -> Term<'a> {
    if value.is_finite() {
        value.encode(env)
    } else if value.is_nan() {
        atoms::nan().encode(env)
    } else if value.is_sign_positive() {
        atoms::infinity().encode(env)
    } else {
        atoms::neg_infinity().encode(env)
    }
}

#[derive(Debug, Clone, Copy, NifUnitEnum)]
enum BroadcastFitMessageTerm {
    GpsLnav,
    GpsCnav,
}

impl From<BroadcastFitMessageTerm> for BroadcastFitMessage {
    fn from(value: BroadcastFitMessageTerm) -> Self {
        match value {
            BroadcastFitMessageTerm::GpsLnav => Self::GpsLnav,
            BroadcastFitMessageTerm::GpsCnav => Self::GpsCnav,
        }
    }
}

impl From<BroadcastFitMessage> for BroadcastFitMessageTerm {
    fn from(value: BroadcastFitMessage) -> Self {
        match value {
            BroadcastFitMessage::GpsLnav => Self::GpsLnav,
            BroadcastFitMessage::GpsCnav => Self::GpsCnav,
            _ => unreachable!("unhandled BroadcastFitMessage variant"),
        }
    }
}

#[derive(Debug, Clone, NifMap)]
struct BroadcastFitOptionsTerm {
    message: BroadcastFitMessageTerm,
    fit_interval_s: f64,
    sample_step_s: f64,
    ftol: f64,
    xtol: f64,
    gtol: f64,
    max_nfev: usize,
    subproblem: crate::trls::SubproblemTerm,
}

impl From<BroadcastFitOptions> for BroadcastFitOptionsTerm {
    fn from(opts: BroadcastFitOptions) -> Self {
        Self {
            message: opts.message.into(),
            fit_interval_s: opts.fit_interval_s,
            sample_step_s: opts.sample_step_s,
            ftol: opts.ftol,
            xtol: opts.xtol,
            gtol: opts.gtol,
            max_nfev: opts.max_nfev,
            subproblem: opts.subproblem.into(),
        }
    }
}

impl From<BroadcastFitOptionsTerm> for BroadcastFitOptions {
    fn from(opts: BroadcastFitOptionsTerm) -> Self {
        Self::for_message(opts.message.into())
            .with_fit_interval_s(opts.fit_interval_s)
            .with_sample_step_s(opts.sample_step_s)
            .with_ftol(opts.ftol)
            .with_xtol(opts.xtol)
            .with_gtol(opts.gtol)
            .with_max_nfev(opts.max_nfev)
            .with_subproblem(opts.subproblem.into())
    }
}

#[derive(Debug, Clone, NifMap)]
struct BroadcastFitAccuracyTerm {
    position_max_m: f64,
    position_rms_m: f64,
    orbit_ure_max_m: f64,
    orbit_ure_rms_m: f64,
    clock_max_m: f64,
    clock_rms_m: f64,
    ure_max_m: f64,
    ure_rms_m: f64,
}

impl From<BroadcastFitAccuracy> for BroadcastFitAccuracyTerm {
    fn from(acc: BroadcastFitAccuracy) -> Self {
        Self {
            position_max_m: acc.position_max_m,
            position_rms_m: acc.position_rms_m,
            orbit_ure_max_m: acc.orbit_ure_max_m,
            orbit_ure_rms_m: acc.orbit_ure_rms_m,
            clock_max_m: acc.clock_max_m,
            clock_rms_m: acc.clock_rms_m,
            ure_max_m: acc.ure_max_m,
            ure_rms_m: acc.ure_rms_m,
        }
    }
}

#[derive(Debug, Clone, NifMap)]
struct BroadcastFitSolutionTerm {
    record: BroadcastRecordDetailTerm,
    accuracy: BroadcastFitAccuracyTerm,
}

impl From<&BroadcastFitSolution> for BroadcastFitSolutionTerm {
    fn from(sol: &BroadcastFitSolution) -> Self {
        Self {
            record: record_detail_term(&sol.record),
            accuracy: sol.accuracy.into(),
        }
    }
}

#[derive(Debug, Clone, NifMap)]
struct BroadcastFitTerm {
    float: BroadcastFitSolutionTerm,
    quantized: BroadcastFitSolutionTerm,
    sample_count: usize,
    status: i32,
    nfev: usize,
    njev: usize,
    cost: f64,
    optimality: f64,
}

impl From<&BroadcastFit> for BroadcastFitTerm {
    fn from(fit: &BroadcastFit) -> Self {
        Self {
            float: BroadcastFitSolutionTerm::from(&fit.float),
            quantized: BroadcastFitSolutionTerm::from(&fit.quantized),
            sample_count: fit.sample_count,
            status: fit.status,
            nfev: fit.nfev,
            njev: fit.njev,
            cost: fit.cost,
            optimality: fit.optimality,
        }
    }
}

fn encode_quantize_error<'a>(env: Env<'a>, error: BroadcastQuantizeError) -> Refusal<'a> {
    let message = error.to_string();
    let (kind, detail) = match error {
        BroadcastQuantizeError::UnsupportedRecord { satellite, message } => (
            atoms::unsupported_record(),
            detail_map(
                env,
                &[
                    (atoms::satellite(), satellite.to_string().encode(env)),
                    (atoms::message(), nav_message_label(message).encode(env)),
                ],
            ),
        ),
        BroadcastQuantizeError::ReferenceTime {
            field,
            tow_s,
            step_s,
        } => (
            atoms::reference_time(),
            detail_map(
                env,
                &[
                    (atoms::field(), field.encode(env)),
                    (atoms::tow_s(), encode_float_or_atom(env, tow_s)),
                    (atoms::step_s(), encode_float_or_atom(env, step_s)),
                ],
            ),
        ),
        BroadcastQuantizeError::OutOfRange { field, value } => (
            atoms::out_of_range(),
            detail_map(
                env,
                &[
                    (atoms::field(), field.encode(env)),
                    (atoms::value(), encode_float_or_atom(env, value)),
                ],
            ),
        ),
        _ => unreachable!("unhandled BroadcastQuantizeError variant"),
    };
    Refusal {
        kind,
        detail,
        message,
    }
}

fn encode_fit_error<'a>(env: Env<'a>, error: BroadcastFitError) -> Refusal<'a> {
    let message = error.to_string();
    let (kind, detail) = match error {
        BroadcastFitError::InvalidInput { field, reason } => (
            atoms::invalid_input(),
            detail_map(
                env,
                &[
                    (atoms::field(), field.encode(env)),
                    (atoms::reason(), reason.encode(env)),
                ],
            ),
        ),
        BroadcastFitError::NotGps(satellite) => (
            atoms::not_gps(),
            detail_map(
                env,
                &[(atoms::satellite(), satellite.to_string().encode(env))],
            ),
        ),
        BroadcastFitError::ReferenceTimeNotRepresentable { tow_s, step_s } => (
            atoms::reference_time_not_representable(),
            detail_map(
                env,
                &[
                    (atoms::tow_s(), encode_float_or_atom(env, tow_s)),
                    (atoms::step_s(), encode_float_or_atom(env, step_s)),
                ],
            ),
        ),
        BroadcastFitError::SourceTimeUndefined {
            time_scale,
            t_j2000_s,
        } => (
            atoms::source_time_undefined(),
            detail_map(
                env,
                &[
                    (atoms::time_scale(), time_scale.abbrev().encode(env)),
                    (atoms::t_j2000_s(), encode_float_or_atom(env, t_j2000_s)),
                ],
            ),
        ),
        BroadcastFitError::TooFewSamples { samples, needed } => (
            atoms::too_few_samples(),
            detail_map(
                env,
                &[
                    (atoms::samples(), samples.encode(env)),
                    (atoms::needed(), needed.encode(env)),
                ],
            ),
        ),
        BroadcastFitError::SourceGap {
            satellite,
            t_j2000_s,
        } => (
            atoms::source_gap(),
            detail_map(
                env,
                &[
                    (atoms::satellite(), satellite.to_string().encode(env)),
                    (atoms::t_j2000_s(), encode_float_or_atom(env, t_j2000_s)),
                ],
            ),
        ),
        BroadcastFitError::Source(err) => (
            atoms::source(),
            detail_map(env, &[(atoms::error(), err.to_string().encode(env))]),
        ),
        BroadcastFitError::ClockRelativityUnavailable {
            satellite,
            t_j2000_s,
        } => (
            atoms::clock_relativity_unavailable(),
            detail_map(
                env,
                &[
                    (atoms::satellite(), satellite.to_string().encode(env)),
                    (atoms::t_j2000_s(), encode_float_or_atom(env, t_j2000_s)),
                ],
            ),
        ),
        BroadcastFitError::NotElliptical => (atoms::not_elliptical(), detail_map(env, &[])),
        BroadcastFitError::RecordState { tk_s, source } => (
            atoms::record_state(),
            detail_map(
                env,
                &[
                    (atoms::tk_s(), encode_float_or_atom(env, tk_s)),
                    (atoms::source(), source.to_string().encode(env)),
                ],
            ),
        ),
        BroadcastFitError::DifferenceNotFinite { tk_s } => (
            atoms::difference_not_finite(),
            detail_map(env, &[(atoms::tk_s(), encode_float_or_atom(env, tk_s))]),
        ),
        BroadcastFitError::Solver(err) => (
            atoms::solver(),
            detail_map(env, &[(atoms::error(), err.to_string().encode(env))]),
        ),
        BroadcastFitError::DidNotConverge { result } => (
            atoms::did_not_converge(),
            detail_map(
                env,
                &[(
                    atoms::result(),
                    BroadcastFitTerm::from(&*result).encode(env),
                )],
            ),
        ),
        BroadcastFitError::NotRepresentable { source, float } => (
            atoms::not_representable(),
            detail_map(
                env,
                &[
                    (
                        atoms::source(),
                        encode_quantize_error(env, source).encode(env),
                    ),
                    (
                        atoms::float(),
                        BroadcastFitSolutionTerm::from(&*float).encode(env),
                    ),
                ],
            ),
        ),
        _ => unreachable!("unhandled BroadcastFitError variant"),
    };
    Refusal {
        kind,
        detail,
        message,
    }
}

#[rustler::nif]
fn broadcast_fit_gps_cnav_a_ref_m() -> f64 {
    GPS_CNAV_A_REF_M
}

#[rustler::nif]
fn broadcast_fit_gps_cnav_omega_dot_ref_semicircles_s() -> f64 {
    GPS_CNAV_OMEGA_DOT_REF_SEMICIRCLES_S
}

#[rustler::nif]
fn broadcast_fit_message_nominal_fit_interval_s(message: BroadcastFitMessageTerm) -> f64 {
    BroadcastFitMessage::from(message).nominal_fit_interval_s()
}

#[rustler::nif]
fn broadcast_fit_message_reference_time_step_s(message: BroadcastFitMessageTerm) -> f64 {
    BroadcastFitMessage::from(message).reference_time_step_s()
}

#[rustler::nif]
fn broadcast_fit_options_for_message(message: BroadcastFitMessageTerm) -> BroadcastFitOptionsTerm {
    BroadcastFitOptions::for_message(message.into()).into()
}

fn invalid_fit_input<'a>(
    env: Env<'a>,
    field: &'static str,
    reason: impl Into<String>,
) -> Refusal<'a> {
    let reason = reason.into();
    let message = format!("broadcast fit input invalid: {field}: {reason}");
    Refusal {
        kind: atoms::invalid_input(),
        detail: detail_map(
            env,
            &[
                (atoms::field(), field.encode(env)),
                (atoms::reason(), reason.encode(env)),
            ],
        ),
        message,
    }
}

fn invalid_quantize_input<'a>(
    env: Env<'a>,
    field: &'static str,
    reason: impl Into<String>,
) -> Refusal<'a> {
    let reason = reason.into();
    let message = format!("invalid broadcast {field}: {reason}");
    Refusal {
        kind: atoms::invalid_input(),
        detail: detail_map(
            env,
            &[
                (atoms::field(), field.encode(env)),
                (atoms::reason(), reason.encode(env)),
            ],
        ),
        message,
    }
}

#[rustler::nif]
fn broadcast_fit_quantize_record<'a>(env: Env<'a>, record: BroadcastRecordDetailTerm) -> Term<'a> {
    let record = match decode_record_detail(record) {
        Ok(record) => record,
        Err(msg) => {
            return encode_result(
                env,
                Err::<BroadcastRecordDetailTerm, _>(invalid_quantize_input(env, "record", msg)),
            );
        }
    };
    let result = quantize_broadcast_record(&record)
        .map(|quantized| record_detail_term(&quantized))
        .map_err(|err| encode_quantize_error(env, err));
    encode_result(env, result)
}

fn broadcast_fit_ephemeris<'a>(
    env: Env<'a>,
    source: Term<'a>,
    satellite_id: String,
    toe: WeekTowTerm,
    options: BroadcastFitOptionsTerm,
) -> NifResult<Term<'a>> {
    let satellite = match satellite_id.parse::<GnssSatelliteId>() {
        Ok(satellite) => satellite,
        Err(_) => {
            return Ok(encode_result(
                env,
                Err::<BroadcastFitTerm, _>(invalid_fit_input(
                    env,
                    "satellite",
                    format!("invalid satellite {satellite_id:?}"),
                )),
            ));
        }
    };
    let toe = match decode_week_tow(&toe) {
        Ok(toe) => toe,
        Err(msg) => {
            return Ok(encode_result(
                env,
                Err::<BroadcastFitTerm, _>(invalid_fit_input(env, "toe", msg)),
            ));
        }
    };
    let options: BroadcastFitOptions = options.into();
    let result = with_ephemeris_source(source, |ephem| {
        Ok(fit_broadcast_ephemeris(ephem, satellite, toe, &options))
    })?;
    let encoded = result
        .map(|fit| BroadcastFitTerm::from(&fit))
        .map_err(|err| encode_fit_error(env, err));
    Ok(encode_result(env, encoded))
}

nif_with_functions!(broadcast_fit_ephemeris(source, satellite_id, toe, options));

fn broadcast_fit_record_accuracy<'a>(
    env: Env<'a>,
    source: Term<'a>,
    record: BroadcastRecordDetailTerm,
    options: BroadcastFitOptionsTerm,
) -> NifResult<Term<'a>> {
    let record = match decode_record_detail(record) {
        Ok(record) => record,
        Err(msg) => {
            return Ok(encode_result(
                env,
                Err::<BroadcastFitAccuracyTerm, _>(invalid_fit_input(env, "record", msg)),
            ));
        }
    };
    let options: BroadcastFitOptions = options.into();
    let result = with_ephemeris_source(source, |ephem| {
        Ok(broadcast_record_fit_accuracy(ephem, &record, &options))
    })?;
    let encoded = result
        .map(BroadcastFitAccuracyTerm::from)
        .map_err(|err| encode_fit_error(env, err));
    Ok(encode_result(env, encoded))
}

nif_with_functions!(broadcast_fit_record_accuracy(source, record, options));

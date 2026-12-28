//! Rustler boundary for `sidereon::satellite_events`.

use std::collections::BTreeMap;
use std::sync::OnceLock;

use rustler::{Atom, Encoder, Env, Error, NifMap, NifResult, ResourceArc, Term};
use sidereon_core::astro::time::model::TimeScale;
use sidereon_core::astro::time::ValidityMode;
use sidereon_core::ephemeris::{BroadcastEphemeris, ContinuityOptionRejection, Sp3};
use sidereon_core::satellite_events::{
    broadcast_events, clock_series_jumps, post_event_broadcast_seed, sp3_clock_events,
    sp3_orbit_events, BroadcastEventOptions, ClockJumpOptions, ClockSample, EventEvidence,
    EventFreeArc, EventSize, FitTarget, GapFitOptions, PostEventSeed, SatelliteEvent,
    SatelliteEventError, SatelliteEventKind, SatelliteEventReport, SatelliteSelection,
    SatelliteTimeline, Sp3OrbitEventOptions, UntestedInterval, UntestedReason,
};
use sidereon_core::{GnssSatelliteId, GnssSystem};

use crate::broadcast::{nav_message_label, BroadcastResource};
use crate::earth_orientation::Validity;
use crate::errors::{detail_map, encode_result, Refusal};
use crate::orbit_determination::{options as decode_orbit_fit_options, OptionsTerm};
use crate::orbit_parameters::orbit_fit_options_error;
use crate::sp3::{OrbitResidualToleranceTerm, Sp3Resource};

mod atoms {
    rustler::atoms! {
        // Non-finite floats
        infinity,
        neg_infinity,
        nan,

        // SatelliteEventKind
        maneuver,
        clock_jump,
        outage,

        // EventEvidence tags & fields
        sp3_maneuver_flag,
        sp3_clock_event_flag,
        product_disagreement,
        hold_out_residual,
        arc_fit_residual,
        broadcast_health,
        broadcast_upload,
        broadcast_orbit_step,
        broadcast_clock_step,
        clock_series_step,
        records,
        separation_m,
        bound_m,
        residual_m,
        tolerance_m,
        rms_3d_m,
        samples,
        health,
        toe_offset_s,
        semi_major_axis_step_m,
        along_track_delta_v_m_s,
        step_s,
        bound_s,
        noise_s,
        threshold_sigmas,

        // EventSize tags
        position_m,
        along_track_delta_v_m_s_size = "along_track_delta_v_m_s",
        clock_s,

        // UntestedReason
        too_few_samples,
        gap_too_long,
        fit_failed,
        clock_gap,
        broadcast_extrapolation,
        isolated_data_set,
        run_end,
        tolerance_above_maximum,
        no_orbit_limits,

        // FitTarget
        orbit,
        clock,
        orbit_and_clock,

        // SatelliteSelection
        all,
        system,
        satellites,

        // GnssSystem atoms
        gps,
        glonass,
        galileo,
        beidou,
        qzss,
        navic,
        sbas,

        // ContinuityOptionRejection
        not_finite,
        negative,
        other,

        // SatelliteEventError kinds & detail keys
        no_products,
        empty_series,
        mixed_time_scales,
        invalid_option,
        invalid_sample,
        continuity,
        gap_fit_options,
        source,
        event_not_ended,
        no_post_event_ephemeris,
        seed_epoch_outside_ephemeris,
        unsupported_system,
        seed_state_unavailable,
        invalid_event,
        invalid_timeline,
        numeric_overflow,
        first,
        field,
        reason,
        index,
        value,
        satellite,
        epoch_j2000_s,
        distance_s,
        limit_s,
        quantity,
    }
}

type Vec3 = (f64, f64, f64);

struct Templates {
    report: SatelliteEventReport,
    timeline: SatelliteTimeline,
    event: SatelliteEvent,
    untested: UntestedInterval,
}

fn templates() -> &'static Templates {
    static TEMPLATES: OnceLock<Templates> = OnceLock::new();
    TEMPLATES.get_or_init(|| {
        let empty_nav = BroadcastEphemeris::new(Vec::new()).expect("empty broadcast store");
        let report = broadcast_events(&empty_nav, &BroadcastEventOptions::default())
            .expect("empty broadcast report template");

        let sat = GnssSatelliteId::new(GnssSystem::Gps, 1).expect("G01");
        let jump_samples: Vec<ClockSample> = (0..12)
            .map(|i| ClockSample::new(30.0 * f64::from(i), if i > 6 { 1.0 } else { 0.0 }))
            .collect();
        let jump_timeline = clock_series_jumps(sat, &jump_samples, &ClockJumpOptions::default())
            .expect("jump timeline template");
        let event = jump_timeline.events[0].clone();

        let short_samples = [ClockSample::new(0.0, 0.0), ClockSample::new(1.0, 0.0)];
        let short_timeline = clock_series_jumps(sat, &short_samples, &ClockJumpOptions::default())
            .expect("untested timeline template");
        let untested = short_timeline.untested[0];

        Templates {
            report,
            timeline: jump_timeline,
            event,
            untested,
        }
    })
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

fn decode_maybe_non_finite(term: Term<'_>) -> NifResult<f64> {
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
    Err(Error::Term(Box::new(
        "expected a finite number or :infinity, :neg_infinity, or :nan",
    )))
}

fn decode_optional_maybe_non_finite(term: Term<'_>) -> NifResult<Option<f64>> {
    if term.is_atom() && matches!(term.atom_to_string().as_deref(), Ok("nil")) {
        return Ok(None);
    }
    decode_maybe_non_finite(term).map(Some)
}

fn decode_satellite(text: &str) -> NifResult<GnssSatelliteId> {
    text.parse::<GnssSatelliteId>()
        .map_err(|_| Error::Term(Box::new(format!("invalid satellite identifier: {text:?}"))))
}

fn decode_system(text: &str) -> NifResult<GnssSystem> {
    match text.trim().to_ascii_uppercase().as_str() {
        "G" | "GPS" => Ok(GnssSystem::Gps),
        "R" | "GLONASS" | "GLO" => Ok(GnssSystem::Glonass),
        "E" | "GALILEO" | "GAL" => Ok(GnssSystem::Galileo),
        "C" | "BEIDOU" | "BDS" => Ok(GnssSystem::BeiDou),
        "J" | "QZSS" | "QZS" => Ok(GnssSystem::Qzss),
        "I" | "NAVIC" | "IRNSS" | "IRN" => Ok(GnssSystem::Navic),
        "S" | "SBAS" => Ok(GnssSystem::Sbas),
        _ => Err(Error::Term(Box::new(format!(
            "invalid GNSS system: {text:?}"
        )))),
    }
}

fn system_atom(system: GnssSystem) -> Atom {
    match system {
        GnssSystem::Gps => atoms::gps(),
        GnssSystem::Glonass => atoms::glonass(),
        GnssSystem::Galileo => atoms::galileo(),
        GnssSystem::BeiDou => atoms::beidou(),
        GnssSystem::Qzss => atoms::qzss(),
        GnssSystem::Navic => atoms::navic(),
        GnssSystem::Sbas => atoms::sbas(),
    }
}

fn decode_time_scale(text: &str) -> NifResult<TimeScale> {
    match text.trim().to_ascii_uppercase().as_str() {
        "UTC" => Ok(TimeScale::Utc),
        "TAI" => Ok(TimeScale::Tai),
        "TT" => Ok(TimeScale::Tt),
        "TCG" => Ok(TimeScale::Tcg),
        "TDB" => Ok(TimeScale::Tdb),
        "TCB" => Ok(TimeScale::Tcb),
        "GPST" | "GPS" => Ok(TimeScale::Gpst),
        "GST" | "GAL" => Ok(TimeScale::Gst),
        "BDT" => Ok(TimeScale::Bdt),
        "GLONASST" | "GLO" => Ok(TimeScale::Glonasst),
        "QZSST" | "QZS" => Ok(TimeScale::Qzsst),
        _ => Err(Error::Term(Box::new(format!(
            "invalid time scale: {text:?}"
        )))),
    }
}

fn decode_selection_checked(term: Term<'_>) -> Result<SatelliteSelection, SatelliteEventError> {
    if term.is_atom() {
        if let Ok("all") = term.atom_to_string().as_deref() {
            return Ok(SatelliteSelection::All);
        }
    }
    if let Ok((tag, sys)) = term.decode::<(Atom, String)>() {
        if tag == atoms::system() {
            return decode_system(&sys)
                .map(SatelliteSelection::System)
                .map_err(|_| SatelliteEventError::InvalidOption {
                    field: "satellites",
                    reason: "invalid GNSS system",
                });
        }
    }
    if let Ok((tag, sats)) = term.decode::<(Atom, Vec<String>)>() {
        if tag == atoms::satellites() {
            let parsed = sats
                .iter()
                .map(|s| {
                    decode_satellite(s).map_err(|_| SatelliteEventError::InvalidOption {
                        field: "satellites",
                        reason: "invalid satellite identifier",
                    })
                })
                .collect::<Result<Vec<_>, _>>()?;
            return Ok(SatelliteSelection::Satellites(parsed));
        }
    }
    Err(SatelliteEventError::InvalidOption {
        field: "satellites",
        reason: "invalid satellite selection",
    })
}

fn decode_selection(term: Term<'_>) -> NifResult<SatelliteSelection> {
    if term.is_atom() {
        if let Ok("all") = term.atom_to_string().as_deref() {
            return Ok(SatelliteSelection::All);
        }
    }
    if let Ok((tag, sys)) = term.decode::<(Atom, String)>() {
        if tag == atoms::system() {
            return Ok(SatelliteSelection::System(decode_system(&sys)?));
        }
    }
    if let Ok((tag, sats)) = term.decode::<(Atom, Vec<String>)>() {
        if tag == atoms::satellites() {
            let parsed = sats
                .iter()
                .map(|s| decode_satellite(s))
                .collect::<NifResult<Vec<_>>>()?;
            return Ok(SatelliteSelection::Satellites(parsed));
        }
    }
    Err(Error::Term(Box::new(
        "invalid satellite selection: expected :all, {:system, system}, or {:satellites, list}",
    )))
}

fn decode_kind(atom: Atom) -> NifResult<SatelliteEventKind> {
    if atom == atoms::maneuver() {
        Ok(SatelliteEventKind::Maneuver)
    } else if atom == atoms::clock_jump() {
        Ok(SatelliteEventKind::ClockJump)
    } else if atom == atoms::outage() {
        Ok(SatelliteEventKind::Outage)
    } else {
        Err(Error::Term(Box::new("invalid satellite event kind")))
    }
}

fn encode_kind(kind: SatelliteEventKind) -> Atom {
    match kind {
        SatelliteEventKind::Maneuver => atoms::maneuver(),
        SatelliteEventKind::ClockJump => atoms::clock_jump(),
        SatelliteEventKind::Outage => atoms::outage(),
        _ => atoms::other(),
    }
}

fn decode_untested_reason(atom: Atom) -> NifResult<UntestedReason> {
    if atom == atoms::too_few_samples() {
        Ok(UntestedReason::TooFewSamples)
    } else if atom == atoms::gap_too_long() {
        Ok(UntestedReason::GapTooLong)
    } else if atom == atoms::fit_failed() {
        Ok(UntestedReason::FitFailed)
    } else if atom == atoms::clock_gap() {
        Ok(UntestedReason::ClockGap)
    } else if atom == atoms::broadcast_extrapolation() {
        Ok(UntestedReason::BroadcastExtrapolation)
    } else if atom == atoms::isolated_data_set() {
        Ok(UntestedReason::IsolatedDataSet)
    } else if atom == atoms::run_end() {
        Ok(UntestedReason::RunEnd)
    } else if atom == atoms::tolerance_above_maximum() {
        Ok(UntestedReason::ToleranceAboveMaximum)
    } else if atom == atoms::no_orbit_limits() {
        Ok(UntestedReason::NoOrbitLimits)
    } else {
        Err(Error::Term(Box::new("invalid untested reason")))
    }
}

fn encode_untested_reason(reason: UntestedReason) -> Atom {
    match reason {
        UntestedReason::TooFewSamples => atoms::too_few_samples(),
        UntestedReason::GapTooLong => atoms::gap_too_long(),
        UntestedReason::FitFailed => atoms::fit_failed(),
        UntestedReason::ClockGap => atoms::clock_gap(),
        UntestedReason::BroadcastExtrapolation => atoms::broadcast_extrapolation(),
        UntestedReason::IsolatedDataSet => atoms::isolated_data_set(),
        UntestedReason::RunEnd => atoms::run_end(),
        UntestedReason::ToleranceAboveMaximum => atoms::tolerance_above_maximum(),
        UntestedReason::NoOrbitLimits => atoms::no_orbit_limits(),
        _ => atoms::other(),
    }
}

fn decode_fit_target(atom: Atom) -> NifResult<FitTarget> {
    if atom == atoms::orbit() {
        Ok(FitTarget::Orbit)
    } else if atom == atoms::clock() {
        Ok(FitTarget::Clock)
    } else if atom == atoms::orbit_and_clock() {
        Ok(FitTarget::OrbitAndClock)
    } else {
        Err(Error::Term(Box::new(
            "invalid fit target: expected :orbit, :clock, or :orbit_and_clock",
        )))
    }
}

fn get_map_field<'a>(env: Env<'a>, map: Term<'a>, key: Atom) -> NifResult<Term<'a>> {
    map.map_get(key.encode(env))
        .map_err(|_| Error::Term(Box::new("missing evidence field")))
}

fn encode_evidence<'a>(env: Env<'a>, evidence: EventEvidence) -> Term<'a> {
    match evidence {
        EventEvidence::Sp3ManeuverFlag { records } => (
            atoms::sp3_maneuver_flag(),
            detail_map(env, &[(atoms::records(), records.encode(env))]),
        )
            .encode(env),
        EventEvidence::Sp3ClockEventFlag { records } => (
            atoms::sp3_clock_event_flag(),
            detail_map(env, &[(atoms::records(), records.encode(env))]),
        )
            .encode(env),
        EventEvidence::ProductDisagreement {
            separation_m,
            bound_m,
        } => (
            atoms::product_disagreement(),
            detail_map(
                env,
                &[
                    (
                        atoms::separation_m(),
                        encode_float_or_atom(env, separation_m),
                    ),
                    (atoms::bound_m(), encode_float_or_atom(env, bound_m)),
                ],
            ),
        )
            .encode(env),
        EventEvidence::HoldOutResidual {
            residual_m,
            tolerance_m,
        } => (
            atoms::hold_out_residual(),
            detail_map(
                env,
                &[
                    (atoms::residual_m(), encode_float_or_atom(env, residual_m)),
                    (atoms::tolerance_m(), encode_float_or_atom(env, tolerance_m)),
                ],
            ),
        )
            .encode(env),
        EventEvidence::ArcFitResidual {
            rms_3d_m,
            bound_m,
            samples,
        } => (
            atoms::arc_fit_residual(),
            detail_map(
                env,
                &[
                    (atoms::rms_3d_m(), encode_float_or_atom(env, rms_3d_m)),
                    (atoms::bound_m(), encode_float_or_atom(env, bound_m)),
                    (atoms::samples(), samples.encode(env)),
                ],
            ),
        )
            .encode(env),
        EventEvidence::BroadcastHealth { health, records } => (
            atoms::broadcast_health(),
            detail_map(
                env,
                &[
                    (atoms::health(), health.encode(env)),
                    (atoms::records(), records.encode(env)),
                ],
            ),
        )
            .encode(env),
        EventEvidence::BroadcastUpload { toe_offset_s } => (
            atoms::broadcast_upload(),
            detail_map(
                env,
                &[(
                    atoms::toe_offset_s(),
                    encode_float_or_atom(env, toe_offset_s),
                )],
            ),
        )
            .encode(env),
        EventEvidence::BroadcastOrbitStep {
            separation_m,
            bound_m,
            semi_major_axis_step_m,
            along_track_delta_v_m_s,
        } => (
            atoms::broadcast_orbit_step(),
            detail_map(
                env,
                &[
                    (
                        atoms::separation_m(),
                        encode_float_or_atom(env, separation_m),
                    ),
                    (atoms::bound_m(), encode_float_or_atom(env, bound_m)),
                    (
                        atoms::semi_major_axis_step_m(),
                        encode_float_or_atom(env, semi_major_axis_step_m),
                    ),
                    (
                        atoms::along_track_delta_v_m_s(),
                        encode_float_or_atom(env, along_track_delta_v_m_s),
                    ),
                ],
            ),
        )
            .encode(env),
        EventEvidence::BroadcastClockStep { step_s, bound_s } => (
            atoms::broadcast_clock_step(),
            detail_map(
                env,
                &[
                    (atoms::step_s(), encode_float_or_atom(env, step_s)),
                    (atoms::bound_s(), encode_float_or_atom(env, bound_s)),
                ],
            ),
        )
            .encode(env),
        EventEvidence::ClockSeriesStep {
            step_s,
            noise_s,
            threshold_sigmas,
        } => (
            atoms::clock_series_step(),
            detail_map(
                env,
                &[
                    (atoms::step_s(), encode_float_or_atom(env, step_s)),
                    (atoms::noise_s(), encode_float_or_atom(env, noise_s)),
                    (
                        atoms::threshold_sigmas(),
                        encode_float_or_atom(env, threshold_sigmas),
                    ),
                ],
            ),
        )
            .encode(env),
        _ => atoms::other().encode(env),
    }
}

fn decode_evidence<'a>(env: Env<'a>, term: Term<'a>) -> NifResult<EventEvidence> {
    let (tag, fields): (Atom, Term<'a>) = term
        .decode()
        .map_err(|_| Error::Term(Box::new("invalid evidence tuple")))?;
    if tag == atoms::sp3_maneuver_flag() {
        let records: usize = get_map_field(env, fields, atoms::records())?.decode()?;
        Ok(EventEvidence::Sp3ManeuverFlag { records })
    } else if tag == atoms::sp3_clock_event_flag() {
        let records: usize = get_map_field(env, fields, atoms::records())?.decode()?;
        Ok(EventEvidence::Sp3ClockEventFlag { records })
    } else if tag == atoms::product_disagreement() {
        let separation_m =
            decode_maybe_non_finite(get_map_field(env, fields, atoms::separation_m())?)?;
        let bound_m = decode_maybe_non_finite(get_map_field(env, fields, atoms::bound_m())?)?;
        Ok(EventEvidence::ProductDisagreement {
            separation_m,
            bound_m,
        })
    } else if tag == atoms::hold_out_residual() {
        let residual_m = decode_maybe_non_finite(get_map_field(env, fields, atoms::residual_m())?)?;
        let tolerance_m =
            decode_maybe_non_finite(get_map_field(env, fields, atoms::tolerance_m())?)?;
        Ok(EventEvidence::HoldOutResidual {
            residual_m,
            tolerance_m,
        })
    } else if tag == atoms::arc_fit_residual() {
        let rms_3d_m = decode_maybe_non_finite(get_map_field(env, fields, atoms::rms_3d_m())?)?;
        let bound_m = decode_maybe_non_finite(get_map_field(env, fields, atoms::bound_m())?)?;
        let samples: usize = get_map_field(env, fields, atoms::samples())?.decode()?;
        Ok(EventEvidence::ArcFitResidual {
            rms_3d_m,
            bound_m,
            samples,
        })
    } else if tag == atoms::broadcast_health() {
        let health: u32 = get_map_field(env, fields, atoms::health())?.decode()?;
        let records: usize = get_map_field(env, fields, atoms::records())?.decode()?;
        Ok(EventEvidence::BroadcastHealth { health, records })
    } else if tag == atoms::broadcast_upload() {
        let toe_offset_s =
            decode_maybe_non_finite(get_map_field(env, fields, atoms::toe_offset_s())?)?;
        Ok(EventEvidence::BroadcastUpload { toe_offset_s })
    } else if tag == atoms::broadcast_orbit_step() {
        let separation_m =
            decode_maybe_non_finite(get_map_field(env, fields, atoms::separation_m())?)?;
        let bound_m = decode_maybe_non_finite(get_map_field(env, fields, atoms::bound_m())?)?;
        let semi_major_axis_step_m =
            decode_maybe_non_finite(get_map_field(env, fields, atoms::semi_major_axis_step_m())?)?;
        let along_track_delta_v_m_s = decode_maybe_non_finite(get_map_field(
            env,
            fields,
            atoms::along_track_delta_v_m_s(),
        )?)?;
        Ok(EventEvidence::BroadcastOrbitStep {
            separation_m,
            bound_m,
            semi_major_axis_step_m,
            along_track_delta_v_m_s,
        })
    } else if tag == atoms::broadcast_clock_step() {
        let step_s = decode_maybe_non_finite(get_map_field(env, fields, atoms::step_s())?)?;
        let bound_s = decode_maybe_non_finite(get_map_field(env, fields, atoms::bound_s())?)?;
        Ok(EventEvidence::BroadcastClockStep { step_s, bound_s })
    } else if tag == atoms::clock_series_step() {
        let step_s = decode_maybe_non_finite(get_map_field(env, fields, atoms::step_s())?)?;
        let noise_s = decode_maybe_non_finite(get_map_field(env, fields, atoms::noise_s())?)?;
        let threshold_sigmas =
            decode_maybe_non_finite(get_map_field(env, fields, atoms::threshold_sigmas())?)?;
        Ok(EventEvidence::ClockSeriesStep {
            step_s,
            noise_s,
            threshold_sigmas,
        })
    } else {
        Err(Error::Term(Box::new("unknown event evidence variant")))
    }
}

fn encode_event_size<'a>(env: Env<'a>, size: EventSize) -> Term<'a> {
    match size {
        EventSize::PositionM(v) => (atoms::position_m(), encode_float_or_atom(env, v)).encode(env),
        EventSize::AlongTrackDeltaVMS(v) => (
            atoms::along_track_delta_v_m_s_size(),
            encode_float_or_atom(env, v),
        )
            .encode(env),
        EventSize::ClockS(v) => (atoms::clock_s(), encode_float_or_atom(env, v)).encode(env),
        _ => atoms::other().encode(env),
    }
}

#[derive(NifMap)]
#[rustler(encode)]
struct SatelliteEventOut<'a> {
    satellite: String,
    kind: Atom,
    start_j2000_s: Term<'a>,
    end_j2000_s: Option<Term<'a>>,
    evidence: Vec<Term<'a>>,
}

#[derive(NifMap)]
#[rustler(decode)]
struct SatelliteEventIn<'a> {
    satellite: String,
    kind: Atom,
    start_j2000_s: Term<'a>,
    end_j2000_s: Term<'a>,
    evidence: Vec<Term<'a>>,
}

#[derive(NifMap)]
#[rustler(encode)]
struct UntestedIntervalOut<'a> {
    start_j2000_s: Term<'a>,
    end_j2000_s: Term<'a>,
    reason: Atom,
}

#[derive(NifMap)]
#[rustler(decode)]
struct UntestedIntervalIn<'a> {
    start_j2000_s: Term<'a>,
    end_j2000_s: Term<'a>,
    reason: Atom,
}

#[derive(NifMap)]
#[rustler(encode)]
struct EventFreeArcOut {
    satellite: String,
    start_j2000_s: f64,
    end_j2000_s: f64,
}

#[derive(NifMap)]
#[rustler(encode)]
struct SatelliteTimelineOut<'a> {
    satellite: String,
    first_j2000_s: Term<'a>,
    last_j2000_s: Term<'a>,
    events: Vec<SatelliteEventOut<'a>>,
    untested: Vec<UntestedIntervalOut<'a>>,
}

#[derive(NifMap)]
#[rustler(decode)]
struct SatelliteTimelineIn<'a> {
    satellite: String,
    first_j2000_s: Term<'a>,
    last_j2000_s: Term<'a>,
    events: Vec<SatelliteEventIn<'a>>,
    untested: Vec<UntestedIntervalIn<'a>>,
}

#[derive(NifMap)]
#[rustler(encode)]
struct SatelliteEventReportOut<'a> {
    time_scale: String,
    satellites: Vec<(String, SatelliteTimelineOut<'a>)>,
}

#[derive(NifMap)]
#[rustler(decode)]
struct SatelliteEventReportIn<'a> {
    time_scale: String,
    satellites: Vec<(String, SatelliteTimelineIn<'a>)>,
}

#[derive(NifMap)]
#[rustler(encode)]
struct BroadcastIssueOut {
    issue: u32,
    message: String,
}

#[derive(NifMap)]
#[rustler(encode)]
struct PostEventSeedOut {
    satellite: String,
    epoch_j2000_s: f64,
    position_ecef_m: Vec3,
    velocity_ecef_m_s: Vec3,
    clock_s: f64,
    clock_drift_s_s: f64,
    toe_j2000_s: f64,
    transmitted_j2000_s: f64,
    post_event_j2000_s: f64,
    issue_of_data: Option<BroadcastIssueOut>,
    sv_accuracy_m: Option<f64>,
    broadcast_history_s: f64,
}

#[derive(NifMap)]
#[rustler(decode)]
struct GapFitOptionsIn<'a> {
    side_s: Term<'a>,
    min_side_samples: usize,
    max_gap_s: Term<'a>,
    bound_m: Term<'a>,
    fit: Option<OptionsTerm>,
    validity: Validity,
}

#[derive(NifMap)]
#[rustler(decode)]
struct Sp3OrbitEventOptionsIn<'a> {
    satellites: Term<'a>,
    product_disagreement_bound_m: Term<'a>,
    hold_out_tolerance_m: Term<'a>,
    orbit_residual_tolerance: Option<OrbitResidualToleranceTerm>,
    gap_fit: Option<GapFitOptionsIn<'a>>,
}

#[derive(NifMap)]
#[rustler(decode)]
struct ClockJumpOptionsIn<'a> {
    satellites: Term<'a>,
    threshold_sigmas: Term<'a>,
    min_step_s: Term<'a>,
    min_differences: usize,
    gap_factor: Term<'a>,
}

#[derive(NifMap)]
#[rustler(decode)]
struct BroadcastEventOptionsIn<'a> {
    satellites: Term<'a>,
    orbit_step_bound_m: Term<'a>,
    clock_step_bound_s: Term<'a>,
    max_extrapolation_s: Term<'a>,
}

#[derive(NifMap)]
#[rustler(decode)]
struct ClockSampleIn<'a> {
    epoch_j2000_s: Term<'a>,
    clock_s: Term<'a>,
}

#[derive(NifMap)]
#[rustler(encode)]
struct GapFitOptionsDefaultsOut {
    side_s: f64,
    min_side_samples: usize,
    max_gap_s: f64,
    bound_m: f64,
    validity: Validity,
}

#[derive(NifMap)]
#[rustler(encode)]
struct Sp3OrbitEventOptionsDefaultsOut {
    product_disagreement_bound_m: Option<f64>,
    hold_out_tolerance_m: Option<f64>,
    gap_fit: Option<GapFitOptionsDefaultsOut>,
}

#[derive(NifMap)]
#[rustler(encode)]
struct ClockJumpOptionsDefaultsOut {
    threshold_sigmas: f64,
    min_step_s: f64,
    min_differences: usize,
    gap_factor: f64,
}

#[derive(NifMap)]
#[rustler(encode)]
struct BroadcastEventOptionsDefaultsOut {
    orbit_step_bound_m: f64,
    clock_step_bound_s: f64,
    max_extrapolation_s: f64,
}

fn encode_event<'a>(env: Env<'a>, event: SatelliteEvent) -> SatelliteEventOut<'a> {
    SatelliteEventOut {
        satellite: event.satellite.to_string(),
        kind: encode_kind(event.kind),
        start_j2000_s: encode_float_or_atom(env, event.start_j2000_s),
        end_j2000_s: event.end_j2000_s.map(|v| encode_float_or_atom(env, v)),
        evidence: event
            .evidence
            .into_iter()
            .map(|e| encode_evidence(env, e))
            .collect(),
    }
}

fn decode_event<'a>(env: Env<'a>, input: SatelliteEventIn<'a>) -> NifResult<SatelliteEvent> {
    let mut out = templates().event.clone();
    out.satellite = decode_satellite(&input.satellite)?;
    out.kind = decode_kind(input.kind)?;
    out.start_j2000_s = decode_maybe_non_finite(input.start_j2000_s)?;
    out.end_j2000_s = decode_optional_maybe_non_finite(input.end_j2000_s)?;
    out.evidence = input
        .evidence
        .into_iter()
        .map(|term| decode_evidence(env, term))
        .collect::<NifResult<Vec<_>>>()?;
    Ok(out)
}

fn encode_untested<'a>(env: Env<'a>, span: UntestedInterval) -> UntestedIntervalOut<'a> {
    UntestedIntervalOut {
        start_j2000_s: encode_float_or_atom(env, span.start_j2000_s),
        end_j2000_s: encode_float_or_atom(env, span.end_j2000_s),
        reason: encode_untested_reason(span.reason),
    }
}

fn decode_untested(input: UntestedIntervalIn<'_>) -> NifResult<UntestedInterval> {
    let mut out = templates().untested;
    out.start_j2000_s = decode_maybe_non_finite(input.start_j2000_s)?;
    out.end_j2000_s = decode_maybe_non_finite(input.end_j2000_s)?;
    out.reason = decode_untested_reason(input.reason)?;
    Ok(out)
}

fn encode_arc(arc: EventFreeArc) -> EventFreeArcOut {
    EventFreeArcOut {
        satellite: arc.satellite.to_string(),
        start_j2000_s: arc.start_j2000_s,
        end_j2000_s: arc.end_j2000_s,
    }
}

fn encode_timeline<'a>(env: Env<'a>, timeline: SatelliteTimeline) -> SatelliteTimelineOut<'a> {
    SatelliteTimelineOut {
        satellite: timeline.satellite.to_string(),
        first_j2000_s: encode_float_or_atom(env, timeline.first_j2000_s),
        last_j2000_s: encode_float_or_atom(env, timeline.last_j2000_s),
        events: timeline
            .events
            .into_iter()
            .map(|e| encode_event(env, e))
            .collect(),
        untested: timeline
            .untested
            .into_iter()
            .map(|u| encode_untested(env, u))
            .collect(),
    }
}

fn decode_timeline<'a>(
    env: Env<'a>,
    input: SatelliteTimelineIn<'a>,
) -> NifResult<SatelliteTimeline> {
    let mut out = templates().timeline.clone();
    out.satellite = decode_satellite(&input.satellite)?;
    out.first_j2000_s = decode_maybe_non_finite(input.first_j2000_s)?;
    out.last_j2000_s = decode_maybe_non_finite(input.last_j2000_s)?;
    out.events = input
        .events
        .into_iter()
        .map(|e| decode_event(env, e))
        .collect::<NifResult<Vec<_>>>()?;
    out.untested = input
        .untested
        .into_iter()
        .map(decode_untested)
        .collect::<NifResult<Vec<_>>>()?;
    Ok(out)
}

fn encode_report<'a>(env: Env<'a>, report: SatelliteEventReport) -> SatelliteEventReportOut<'a> {
    SatelliteEventReportOut {
        time_scale: report.time_scale.abbrev().to_string(),
        satellites: report
            .satellites
            .into_iter()
            .map(|(sat, tl)| (sat.to_string(), encode_timeline(env, tl)))
            .collect(),
    }
}

fn decode_report<'a>(
    env: Env<'a>,
    input: SatelliteEventReportIn<'a>,
) -> NifResult<SatelliteEventReport> {
    let mut out = templates().report.clone();
    out.time_scale = decode_time_scale(&input.time_scale)?;
    let mut satellites = BTreeMap::new();
    for (sat_str, tl_in) in input.satellites {
        let key = decode_satellite(&sat_str)?;
        let tl = decode_timeline(env, tl_in)?;
        satellites.insert(key, tl);
    }
    out.satellites = satellites;
    Ok(out)
}

fn encode_seed(seed: PostEventSeed) -> PostEventSeedOut {
    PostEventSeedOut {
        satellite: seed.satellite.to_string(),
        epoch_j2000_s: seed.epoch_j2000_s,
        position_ecef_m: (
            seed.position_ecef_m[0],
            seed.position_ecef_m[1],
            seed.position_ecef_m[2],
        ),
        velocity_ecef_m_s: (
            seed.velocity_ecef_m_s[0],
            seed.velocity_ecef_m_s[1],
            seed.velocity_ecef_m_s[2],
        ),
        clock_s: seed.clock_s,
        clock_drift_s_s: seed.clock_drift_s_s,
        toe_j2000_s: seed.toe_j2000_s,
        transmitted_j2000_s: seed.transmitted_j2000_s,
        post_event_j2000_s: seed.post_event_j2000_s,
        issue_of_data: seed.issue_of_data.map(|issue| BroadcastIssueOut {
            issue: issue.issue,
            message: nav_message_label(issue.message).to_string(),
        }),
        sv_accuracy_m: seed.sv_accuracy_m,
        broadcast_history_s: seed.broadcast_history_s,
    }
}

fn decode_gap_fit_options(
    input: GapFitOptionsIn<'_>,
) -> Result<GapFitOptions, SatelliteEventError> {
    let mut opts = GapFitOptions::default();
    opts.side_s =
        decode_maybe_non_finite(input.side_s).map_err(|_| SatelliteEventError::InvalidOption {
            field: "gap_fit.side_s",
            reason: "not a valid number",
        })?;
    opts.min_side_samples = input.min_side_samples;
    opts.max_gap_s = decode_maybe_non_finite(input.max_gap_s).map_err(|_| {
        SatelliteEventError::InvalidOption {
            field: "gap_fit.max_gap_s",
            reason: "not a valid number",
        }
    })?;
    opts.bound_m =
        decode_maybe_non_finite(input.bound_m).map_err(|_| SatelliteEventError::InvalidOption {
            field: "gap_fit.bound_m",
            reason: "not a valid number",
        })?;
    let validity: ValidityMode = input.validity.into();
    opts.validity = validity;
    if let Some(fit_term) = input.fit {
        opts.fit = decode_orbit_fit_options(fit_term, validity).map_err(|_| {
            SatelliteEventError::InvalidOption {
                field: "gap_fit.fit",
                reason: "invalid orbit fit options",
            }
        })?;
    }
    Ok(opts)
}

fn decode_sp3_orbit_options(
    input: Sp3OrbitEventOptionsIn<'_>,
) -> Result<Sp3OrbitEventOptions, SatelliteEventError> {
    let mut opts = Sp3OrbitEventOptions::default();
    opts.satellites = decode_selection_checked(input.satellites)?;
    opts.product_disagreement_bound_m =
        decode_optional_maybe_non_finite(input.product_disagreement_bound_m).map_err(|_| {
            SatelliteEventError::InvalidOption {
                field: "product_disagreement_bound_m",
                reason: "not a valid number",
            }
        })?;
    opts.hold_out_tolerance_m = decode_optional_maybe_non_finite(input.hold_out_tolerance_m)
        .map_err(|_| SatelliteEventError::InvalidOption {
            field: "hold_out_tolerance_m",
            reason: "not a valid number",
        })?;
    opts.orbit_residual_tolerance = input
        .orbit_residual_tolerance
        .map(|term| {
            term.into_core(
                |_name| SatelliteEventError::InvalidOption {
                    field: "orbit_residual_tolerance",
                    reason: "names an unknown satellite or system",
                },
                SatelliteEventError::Continuity,
            )
        })
        .transpose()?;
    opts.gap_fit = input.gap_fit.map(decode_gap_fit_options).transpose()?;
    Ok(opts)
}

fn decode_clock_jump_options(input: ClockJumpOptionsIn<'_>) -> NifResult<ClockJumpOptions> {
    let mut opts = ClockJumpOptions::default();
    opts.satellites = decode_selection(input.satellites)?;
    opts.threshold_sigmas = decode_maybe_non_finite(input.threshold_sigmas)?;
    opts.min_step_s = decode_maybe_non_finite(input.min_step_s)?;
    opts.min_differences = input.min_differences;
    opts.gap_factor = decode_maybe_non_finite(input.gap_factor)?;
    Ok(opts)
}

fn decode_broadcast_options(
    input: BroadcastEventOptionsIn<'_>,
) -> NifResult<BroadcastEventOptions> {
    let mut opts = BroadcastEventOptions::default();
    opts.satellites = decode_selection(input.satellites)?;
    opts.orbit_step_bound_m = decode_maybe_non_finite(input.orbit_step_bound_m)?;
    opts.clock_step_bound_s = decode_maybe_non_finite(input.clock_step_bound_s)?;
    opts.max_extrapolation_s = decode_maybe_non_finite(input.max_extrapolation_s)?;
    Ok(opts)
}

fn continuity_rejection_atom(reason: ContinuityOptionRejection) -> Atom {
    match reason {
        ContinuityOptionRejection::NotFinite => atoms::not_finite(),
        ContinuityOptionRejection::Negative => atoms::negative(),
        _ => atoms::other(),
    }
}

fn event_error<'a>(env: Env<'a>, err: SatelliteEventError) -> Refusal<'a> {
    let message = err.to_string();
    let (kind, detail) = match err {
        SatelliteEventError::NoProducts => (atoms::no_products(), detail_map(env, &[])),
        SatelliteEventError::EmptySeries => (atoms::empty_series(), detail_map(env, &[])),
        SatelliteEventError::MixedTimeScales { first, other } => (
            atoms::mixed_time_scales(),
            detail_map(
                env,
                &[
                    (atoms::first(), first.abbrev().encode(env)),
                    (atoms::other(), other.abbrev().encode(env)),
                ],
            ),
        ),
        SatelliteEventError::InvalidOption { field, reason } => (
            atoms::invalid_option(),
            detail_map(
                env,
                &[
                    (atoms::field(), field.encode(env)),
                    (atoms::reason(), reason.encode(env)),
                ],
            ),
        ),
        SatelliteEventError::InvalidSample { index, reason } => (
            atoms::invalid_sample(),
            detail_map(
                env,
                &[
                    (atoms::index(), index.encode(env)),
                    (atoms::reason(), reason.encode(env)),
                ],
            ),
        ),
        SatelliteEventError::Continuity(inner) => (
            atoms::continuity(),
            detail_map(
                env,
                &[
                    (atoms::field(), inner.field.encode(env)),
                    (atoms::value(), encode_float_or_atom(env, inner.value)),
                    (
                        atoms::reason(),
                        continuity_rejection_atom(inner.reason).encode(env),
                    ),
                ],
            ),
        ),
        SatelliteEventError::GapFitOptions(refusal) => (
            atoms::gap_fit_options(),
            detail_map(
                env,
                &[(
                    atoms::source(),
                    orbit_fit_options_error(env, &refusal).encode(env),
                )],
            ),
        ),
        SatelliteEventError::EventNotEnded { satellite } => (
            atoms::event_not_ended(),
            detail_map(
                env,
                &[(atoms::satellite(), satellite.to_string().encode(env))],
            ),
        ),
        SatelliteEventError::NoPostEventEphemeris { satellite } => (
            atoms::no_post_event_ephemeris(),
            detail_map(
                env,
                &[(atoms::satellite(), satellite.to_string().encode(env))],
            ),
        ),
        SatelliteEventError::SeedEpochOutsideEphemeris {
            epoch_j2000_s,
            distance_s,
            limit_s,
        } => (
            atoms::seed_epoch_outside_ephemeris(),
            detail_map(
                env,
                &[
                    (
                        atoms::epoch_j2000_s(),
                        encode_float_or_atom(env, epoch_j2000_s),
                    ),
                    (atoms::distance_s(), encode_float_or_atom(env, distance_s)),
                    (atoms::limit_s(), encode_float_or_atom(env, limit_s)),
                ],
            ),
        ),
        SatelliteEventError::UnsupportedSystem(system) => (
            atoms::unsupported_system(),
            detail_map(env, &[(atoms::system(), system_atom(system).encode(env))]),
        ),
        SatelliteEventError::SeedStateUnavailable { satellite } => (
            atoms::seed_state_unavailable(),
            detail_map(
                env,
                &[(atoms::satellite(), satellite.to_string().encode(env))],
            ),
        ),
        SatelliteEventError::InvalidEvent { satellite, reason } => (
            atoms::invalid_event(),
            detail_map(
                env,
                &[
                    (atoms::satellite(), satellite.to_string().encode(env)),
                    (atoms::reason(), reason.encode(env)),
                ],
            ),
        ),
        SatelliteEventError::InvalidTimeline { satellite, reason } => (
            atoms::invalid_timeline(),
            detail_map(
                env,
                &[
                    (atoms::satellite(), satellite.to_string().encode(env)),
                    (atoms::reason(), reason.encode(env)),
                ],
            ),
        ),
        SatelliteEventError::NumericOverflow {
            satellite,
            quantity,
        } => (
            atoms::numeric_overflow(),
            detail_map(
                env,
                &[
                    (atoms::satellite(), satellite.to_string().encode(env)),
                    (atoms::quantity(), quantity.encode(env)),
                ],
            ),
        ),
        _ => (atoms::other(), detail_map(env, &[])),
    };
    Refusal {
        kind,
        detail,
        message,
    }
}

fn encode_gap_fit_defaults(opts: GapFitOptions) -> GapFitOptionsDefaultsOut {
    GapFitOptionsDefaultsOut {
        side_s: opts.side_s,
        min_side_samples: opts.min_side_samples,
        max_gap_s: opts.max_gap_s,
        bound_m: opts.bound_m,
        validity: match opts.validity {
            ValidityMode::Strict => Validity::Strict,
            ValidityMode::Permissive => Validity::Permissive,
        },
    }
}

#[rustler::nif]
fn satellite_events_gap_fit_options_default() -> GapFitOptionsDefaultsOut {
    encode_gap_fit_defaults(GapFitOptions::default())
}

#[rustler::nif]
fn satellite_events_sp3_orbit_options_default() -> Sp3OrbitEventOptionsDefaultsOut {
    let opts = Sp3OrbitEventOptions::default();
    Sp3OrbitEventOptionsDefaultsOut {
        product_disagreement_bound_m: opts.product_disagreement_bound_m,
        hold_out_tolerance_m: opts.hold_out_tolerance_m,
        gap_fit: opts.gap_fit.map(encode_gap_fit_defaults),
    }
}

#[rustler::nif]
fn satellite_events_clock_jump_options_default() -> ClockJumpOptionsDefaultsOut {
    let opts = ClockJumpOptions::default();
    ClockJumpOptionsDefaultsOut {
        threshold_sigmas: opts.threshold_sigmas,
        min_step_s: opts.min_step_s,
        min_differences: opts.min_differences,
        gap_factor: opts.gap_factor,
    }
}

#[rustler::nif]
fn satellite_events_broadcast_options_default() -> BroadcastEventOptionsDefaultsOut {
    let opts = BroadcastEventOptions::default();
    BroadcastEventOptionsDefaultsOut {
        orbit_step_bound_m: opts.orbit_step_bound_m,
        clock_step_bound_s: opts.clock_step_bound_s,
        max_extrapolation_s: opts.max_extrapolation_s,
    }
}

#[rustler::nif(schedule = "DirtyCpu")]
fn satellite_events_sp3_orbit_events<'a>(
    env: Env<'a>,
    products: Vec<ResourceArc<Sp3Resource>>,
    options: Sp3OrbitEventOptionsIn<'a>,
) -> NifResult<Term<'a>> {
    let opts = match decode_sp3_orbit_options(options) {
        Ok(opts) => opts,
        Err(err) => return Ok(encode_result(env, Err::<(), _>(event_error(env, err)))),
    };
    let refs: Vec<&Sp3> = products.iter().map(|p| &p.sp3).collect();
    Ok(encode_result(
        env,
        sp3_orbit_events(&refs, &opts)
            .map(|r| encode_report(env, r))
            .map_err(|err| event_error(env, err)),
    ))
}

#[rustler::nif(schedule = "DirtyCpu")]
fn satellite_events_sp3_clock_events<'a>(
    env: Env<'a>,
    products: Vec<ResourceArc<Sp3Resource>>,
    options: ClockJumpOptionsIn<'a>,
) -> NifResult<Term<'a>> {
    let opts = decode_clock_jump_options(options)?;
    let refs: Vec<&Sp3> = products.iter().map(|p| &p.sp3).collect();
    Ok(encode_result(
        env,
        sp3_clock_events(&refs, &opts)
            .map(|r| encode_report(env, r))
            .map_err(|err| event_error(env, err)),
    ))
}

#[rustler::nif(schedule = "DirtyCpu")]
fn satellite_events_clock_series_jumps<'a>(
    env: Env<'a>,
    satellite: String,
    samples: Vec<ClockSampleIn<'a>>,
    options: ClockJumpOptionsIn<'a>,
) -> NifResult<Term<'a>> {
    let sat = decode_satellite(&satellite)?;
    let opts = decode_clock_jump_options(options)?;
    let decoded_samples = samples
        .into_iter()
        .map(|s| {
            Ok(ClockSample::new(
                decode_maybe_non_finite(s.epoch_j2000_s)?,
                decode_maybe_non_finite(s.clock_s)?,
            ))
        })
        .collect::<NifResult<Vec<_>>>()?;
    Ok(encode_result(
        env,
        clock_series_jumps(sat, &decoded_samples, &opts)
            .map(|tl| encode_timeline(env, tl))
            .map_err(|err| event_error(env, err)),
    ))
}

#[rustler::nif(schedule = "DirtyCpu")]
fn satellite_events_broadcast_events<'a>(
    env: Env<'a>,
    broadcast: ResourceArc<BroadcastResource>,
    options: BroadcastEventOptionsIn<'a>,
) -> NifResult<Term<'a>> {
    let opts = decode_broadcast_options(options)?;
    Ok(encode_result(
        env,
        broadcast_events(&broadcast.store, &opts)
            .map(|r| encode_report(env, r))
            .map_err(|err| event_error(env, err)),
    ))
}

#[rustler::nif(schedule = "DirtyCpu")]
fn satellite_events_post_event_broadcast_seed<'a>(
    env: Env<'a>,
    broadcast: ResourceArc<BroadcastResource>,
    event: SatelliteEventIn<'a>,
    epoch_j2000_s: Term<'a>,
    options: BroadcastEventOptionsIn<'a>,
) -> NifResult<Term<'a>> {
    let decoded_event = decode_event(env, event)?;
    let decoded_epoch = decode_optional_maybe_non_finite(epoch_j2000_s)?;
    let opts = decode_broadcast_options(options)?;
    Ok(encode_result(
        env,
        post_event_broadcast_seed(&broadcast.store, &decoded_event, decoded_epoch, &opts)
            .map(encode_seed)
            .map_err(|err| event_error(env, err)),
    ))
}

#[rustler::nif]
fn satellite_events_event_size<'a>(
    env: Env<'a>,
    event: SatelliteEventIn<'a>,
) -> NifResult<Option<Term<'a>>> {
    let decoded = decode_event(env, event).map_err(|_| Error::BadArg)?;
    Ok(decoded.size().map(|size| encode_event_size(env, size)))
}

#[rustler::nif(schedule = "DirtyCpu")]
fn satellite_events_timeline_clean_history_after_s<'a>(
    env: Env<'a>,
    timeline: SatelliteTimelineIn<'a>,
    index: usize,
) -> NifResult<Option<f64>> {
    let decoded = decode_timeline(env, timeline).map_err(|_| Error::BadArg)?;
    Ok(decoded.clean_history_after_s(index))
}

#[rustler::nif(schedule = "DirtyCpu")]
fn satellite_events_timeline_event_free_arcs<'a>(
    env: Env<'a>,
    timeline: SatelliteTimelineIn<'a>,
    target: Atom,
) -> NifResult<Vec<EventFreeArcOut>> {
    let decoded = decode_timeline(env, timeline).map_err(|_| Error::BadArg)?;
    let target = decode_fit_target(target).map_err(|_| Error::BadArg)?;
    Ok(decoded
        .event_free_arcs(target)
        .into_iter()
        .map(encode_arc)
        .collect())
}

#[rustler::nif(schedule = "DirtyCpu")]
fn satellite_events_report_event_free_arcs<'a>(
    env: Env<'a>,
    report: SatelliteEventReportIn<'a>,
    target: Atom,
) -> NifResult<Vec<EventFreeArcOut>> {
    let decoded = decode_report(env, report).map_err(|_| Error::BadArg)?;
    let target = decode_fit_target(target).map_err(|_| Error::BadArg)?;
    Ok(decoded
        .event_free_arcs(target)
        .into_iter()
        .map(encode_arc)
        .collect())
}

#[rustler::nif(schedule = "DirtyCpu")]
fn satellite_events_report_combine<'a>(
    env: Env<'a>,
    first: SatelliteEventReportIn<'a>,
    other: SatelliteEventReportIn<'a>,
) -> NifResult<Term<'a>> {
    let first = decode_report(env, first)?;
    let other = decode_report(env, other)?;
    Ok(encode_result(
        env,
        first
            .combine(other)
            .map(|combined| encode_report(env, combined))
            .map_err(|err| event_error(env, err)),
    ))
}

#[rustler::nif]
fn satellite_events_seed_history_s_at<'a>(
    env: Env<'a>,
    post_event_j2000_s: Term<'a>,
    epoch_j2000_s: Term<'a>,
) -> NifResult<Term<'a>> {
    let post = decode_maybe_non_finite(post_event_j2000_s).map_err(|_| Error::BadArg)?;
    let epoch = decode_maybe_non_finite(epoch_j2000_s).map_err(|_| Error::BadArg)?;
    Ok(encode_float_or_atom(env, (epoch - post).max(0.0)))
}

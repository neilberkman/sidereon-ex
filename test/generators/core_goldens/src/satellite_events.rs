use serde_json::{json, Value};
use sidereon_core::ephemeris::BroadcastEphemeris;
use sidereon_core::satellite_events::{
    broadcast_events, clock_series_jumps, post_event_broadcast_seed, sp3_clock_events,
    sp3_orbit_events, BroadcastEventOptions, ClockJumpOptions, ClockSample, EventEvidence,
    EventFreeArc, EventSize, FitTarget, GapFitOptions, PostEventSeed, SatelliteEvent,
    SatelliteEventKind, SatelliteEventReport, SatelliteSelection, SatelliteTimeline,
    Sp3OrbitEventOptions, UntestedInterval, UntestedReason,
};
use sidereon_core::{GnssSatelliteId, GnssSystem};

use crate::{goldens_dir, h, hex_to_f64, hv, load_sp3, source, write, Context};

fn kind_str(kind: SatelliteEventKind) -> &'static str {
    match kind {
        SatelliteEventKind::Maneuver => "maneuver",
        SatelliteEventKind::ClockJump => "clock_jump",
        SatelliteEventKind::Outage => "outage",
        _ => "other",
    }
}

fn untested_reason_str(reason: UntestedReason) -> &'static str {
    match reason {
        UntestedReason::TooFewSamples => "too_few_samples",
        UntestedReason::GapTooLong => "gap_too_long",
        UntestedReason::FitFailed => "fit_failed",
        UntestedReason::ClockGap => "clock_gap",
        UntestedReason::BroadcastExtrapolation => "broadcast_extrapolation",
        UntestedReason::IsolatedDataSet => "isolated_data_set",
        UntestedReason::RunEnd => "run_end",
        _ => "other",
    }
}

fn evidence_json(evidence: &EventEvidence) -> Value {
    match *evidence {
        EventEvidence::Sp3ManeuverFlag { records } => {
            json!({"tag": "sp3_maneuver_flag", "records": records})
        }
        EventEvidence::Sp3ClockEventFlag { records } => {
            json!({"tag": "sp3_clock_event_flag", "records": records})
        }
        EventEvidence::ProductDisagreement {
            separation_m,
            bound_m,
        } => json!({
            "tag": "product_disagreement",
            "separation_m": h(separation_m),
            "bound_m": h(bound_m),
        }),
        EventEvidence::HoldOutResidual {
            residual_m,
            tolerance_m,
        } => json!({
            "tag": "hold_out_residual",
            "residual_m": h(residual_m),
            "tolerance_m": h(tolerance_m),
        }),
        EventEvidence::ArcFitResidual {
            rms_3d_m,
            bound_m,
            samples,
        } => json!({
            "tag": "arc_fit_residual",
            "rms_3d_m": h(rms_3d_m),
            "bound_m": h(bound_m),
            "samples": samples,
        }),
        EventEvidence::BroadcastHealth { health, records } => {
            json!({"tag": "broadcast_health", "health": health, "records": records})
        }
        EventEvidence::BroadcastUpload { toe_offset_s } => {
            json!({"tag": "broadcast_upload", "toe_offset_s": h(toe_offset_s)})
        }
        EventEvidence::BroadcastOrbitStep {
            separation_m,
            bound_m,
            semi_major_axis_step_m,
            along_track_delta_v_m_s,
        } => json!({
            "tag": "broadcast_orbit_step",
            "separation_m": h(separation_m),
            "bound_m": h(bound_m),
            "semi_major_axis_step_m": h(semi_major_axis_step_m),
            "along_track_delta_v_m_s": h(along_track_delta_v_m_s),
        }),
        EventEvidence::BroadcastClockStep { step_s, bound_s } => json!({
            "tag": "broadcast_clock_step",
            "step_s": h(step_s),
            "bound_s": h(bound_s),
        }),
        EventEvidence::ClockSeriesStep {
            step_s,
            noise_s,
            threshold_sigmas,
        } => json!({
            "tag": "clock_series_step",
            "step_s": h(step_s),
            "noise_s": h(noise_s),
            "threshold_sigmas": h(threshold_sigmas),
        }),
        _ => json!({"tag": "other"}),
    }
}

fn size_json(size: Option<EventSize>) -> Value {
    match size {
        None => Value::Null,
        Some(EventSize::PositionM(v)) => json!({"tag": "position_m", "value": h(v)}),
        Some(EventSize::AlongTrackDeltaVMS(v)) => {
            json!({"tag": "along_track_delta_v_m_s", "value": h(v)})
        }
        Some(EventSize::ClockS(v)) => json!({"tag": "clock_s", "value": h(v)}),
        Some(_) => json!({"tag": "other"}),
    }
}

fn event_json(event: &SatelliteEvent) -> Value {
    json!({
        "satellite": event.satellite.to_string(),
        "kind": kind_str(event.kind),
        "start_j2000_s": h(event.start_j2000_s),
        "end_j2000_s": event.end_j2000_s.map(h),
        "evidence": event.evidence.iter().map(evidence_json).collect::<Vec<_>>(),
        "size": size_json(event.size()),
    })
}

fn untested_json(span: &UntestedInterval) -> Value {
    json!({
        "start_j2000_s": h(span.start_j2000_s),
        "end_j2000_s": h(span.end_j2000_s),
        "reason": untested_reason_str(span.reason),
    })
}

fn arc_json(arc: &EventFreeArc) -> Value {
    json!({
        "satellite": arc.satellite.to_string(),
        "start_j2000_s": h(arc.start_j2000_s),
        "end_j2000_s": h(arc.end_j2000_s),
        "duration_s": h(arc.duration_s()),
    })
}

fn timeline_json(tl: &SatelliteTimeline) -> Value {
    let clean_history: Vec<Option<String>> = (0..tl.events.len())
        .map(|i| tl.clean_history_after_s(i).map(h))
        .collect();
    json!({
        "satellite": tl.satellite.to_string(),
        "first_j2000_s": h(tl.first_j2000_s),
        "last_j2000_s": h(tl.last_j2000_s),
        "events": tl.events.iter().map(event_json).collect::<Vec<_>>(),
        "untested": tl.untested.iter().map(untested_json).collect::<Vec<_>>(),
        "clean_history_after_s": clean_history,
        "arcs_orbit": tl.event_free_arcs(FitTarget::Orbit).iter().map(arc_json).collect::<Vec<_>>(),
        "arcs_clock": tl.event_free_arcs(FitTarget::Clock).iter().map(arc_json).collect::<Vec<_>>(),
        "arcs_orbit_and_clock": tl.event_free_arcs(FitTarget::OrbitAndClock).iter().map(arc_json).collect::<Vec<_>>(),
    })
}

fn report_json(report: &SatelliteEventReport) -> Value {
    let mut sats = serde_json::Map::new();
    for (sat, tl) in &report.satellites {
        sats.insert(sat.to_string(), timeline_json(tl));
    }
    json!({
        "time_scale": report.time_scale.abbrev(),
        "satellites": Value::Object(sats),
        "all_events": report.events().map(event_json).collect::<Vec<_>>(),
        "arcs_orbit": report.event_free_arcs(FitTarget::Orbit).iter().map(arc_json).collect::<Vec<_>>(),
        "arcs_clock": report.event_free_arcs(FitTarget::Clock).iter().map(arc_json).collect::<Vec<_>>(),
        "arcs_orbit_and_clock": report.event_free_arcs(FitTarget::OrbitAndClock).iter().map(arc_json).collect::<Vec<_>>(),
    })
}

fn seed_json(seed: &PostEventSeed) -> Value {
    json!({
        "satellite": seed.satellite.to_string(),
        "epoch_j2000_s": h(seed.epoch_j2000_s),
        "position_ecef_m": hv(&seed.position_ecef_m),
        "velocity_ecef_m_s": hv(&seed.velocity_ecef_m_s),
        "clock_s": h(seed.clock_s),
        "clock_drift_s_s": h(seed.clock_drift_s_s),
        "toe_j2000_s": h(seed.toe_j2000_s),
        "transmitted_j2000_s": h(seed.transmitted_j2000_s),
        "post_event_j2000_s": h(seed.post_event_j2000_s),
        "issue_of_data": seed.issue_of_data.map(|issue| json!({
            "issue": issue.issue,
            "message": format!("{:?}", issue.message),
        })),
        "sv_accuracy_m": seed.sv_accuracy_m.map(h),
        "broadcast_history_s": h(seed.broadcast_history_s),
    })
}

pub(crate) fn write_goldens(ctx: &Context) {
    let sp3_004 = load_sp3(ctx, "IGS0OPSFIN_20240040000_01D_15M_ORB_G03_G04_G05.SP3");
    let sp3_005 = load_sp3(ctx, "IGS0OPSFIN_20240050000_01D_15M_ORB_G03_G04_G05.SP3");
    let sp3_006 = load_sp3(ctx, "IGS0OPSFIN_20240060000_01D_15M_ORB_G03_G04_G05.SP3");
    let nav_text = std::fs::read_to_string(
        ctx.fixtures
            .join("nav/BRDC00IGS_R_20240050000_01D_MN_G03_G04_G05.rnx"),
    )
    .expect("read G03 nav fixture");
    let nav = BroadcastEphemeris::from_nav(&nav_text).expect("parse G03 nav fixture");

    let sp3_refs = [&sp3_004, &sp3_005, &sp3_006];
    let orbit_opts = Sp3OrbitEventOptions::default();
    let clock_opts = ClockJumpOptions::default();
    let bcast_opts = BroadcastEventOptions::default();
    let gap_opts = GapFitOptions::default();

    let sp3_orbit = sp3_orbit_events(&sp3_refs, &orbit_opts).expect("sp3_orbit_events");
    let sp3_clock = sp3_clock_events(&sp3_refs, &clock_opts).expect("sp3_clock_events");
    let sp3_clock_day5 = sp3_clock_events(&[&sp3_005], &clock_opts).expect("sp3_clock_events day5");
    let broadcast_default = broadcast_events(&nav, &bcast_opts).expect("broadcast_events");

    let mut bcast_no_extrap = BroadcastEventOptions::default();
    bcast_no_extrap.max_extrapolation_s = 0.0;
    bcast_no_extrap.satellites = SatelliteSelection::System(GnssSystem::Gps);
    let broadcast_no_extrap =
        broadcast_events(&nav, &bcast_no_extrap).expect("broadcast_events no extrap");

    let combined_orbit_broadcast = sp3_orbit
        .clone()
        .combine(broadcast_default.clone())
        .expect("combine orbit + broadcast");
    let combined_orbit_clock = sp3_orbit
        .clone()
        .combine(sp3_clock.clone())
        .expect("combine orbit + clock");

    // Synthetic stepped clock series (5 ns step at index 20 -> 21)
    let g03 = GnssSatelliteId::new(GnssSystem::Gps, 3).expect("G03");
    let synth_samples: Vec<ClockSample> = (0..40)
        .map(|i| {
            let elapsed_s = 30.0 * f64::from(i);
            let step_s = if i > 20 { 5.0e-9 } else { 0.0 };
            ClockSample::new(7.5e8 + elapsed_s, 1.0e-4 + 1.0e-11 * elapsed_s + step_s)
        })
        .collect();
    let clock_series =
        clock_series_jumps(g03, &synth_samples, &clock_opts).expect("clock_series_jumps");

    // Post-event broadcast seeds at all four RTKLIB oracle epochs
    let oracle_text =
        std::fs::read_to_string(ctx.fixtures.join("rtk/rtklib_ephpos_post_event_seed.json"))
            .expect("read rtklib_ephpos_post_event_seed.json");
    let oracle: Value = serde_json::from_str(&oracle_text).expect("parse seed oracle");
    let cases = oracle["cases"].as_array().expect("oracle cases");
    let broadcast_g03_event = &broadcast_default.timeline(g03).unwrap().events[0];
    let sp3_g03_event = &sp3_orbit.timeline(g03).unwrap().events[0];

    let mut broadcast_seeds = Vec::new();
    for (idx, case) in cases.iter().enumerate() {
        let arr = case.as_array().unwrap();
        let epoch_s = arr[0].as_f64().unwrap() + hex_to_f64(arr[1].as_str().unwrap());
        let requested = (idx > 0).then_some(epoch_s);
        let seed = post_event_broadcast_seed(&nav, broadcast_g03_event, requested, &bcast_opts)
            .expect("post_event_broadcast_seed");
        broadcast_seeds.push(seed_json(&seed));
    }
    let sp3_seed =
        post_event_broadcast_seed(&nav, sp3_g03_event, None, &bcast_opts).expect("sp3 seed");

    write(
        &goldens_dir(ctx),
        "satellite_events.json",
        &json!({
            "source": source(ctx, "satellite_events around the 2024-01-05 G03 maneuver"),
            "defaults": {
                "sp3_orbit": {
                    "product_disagreement_bound_m": orbit_opts.product_disagreement_bound_m.map(h),
                    "hold_out_tolerance_m": orbit_opts.hold_out_tolerance_m.map(h),
                    "gap_fit": {
                        "side_s": h(gap_opts.side_s),
                        "min_side_samples": gap_opts.min_side_samples,
                        "max_gap_s": h(gap_opts.max_gap_s),
                        "bound_m": h(gap_opts.bound_m),
                    },
                },
                "clock_jump": {
                    "threshold_sigmas": h(clock_opts.threshold_sigmas),
                    "min_step_s": h(clock_opts.min_step_s),
                    "min_differences": clock_opts.min_differences,
                    "gap_factor": h(clock_opts.gap_factor),
                },
                "broadcast": {
                    "orbit_step_bound_m": h(bcast_opts.orbit_step_bound_m),
                    "clock_step_bound_s": h(bcast_opts.clock_step_bound_s),
                    "max_extrapolation_s": h(bcast_opts.max_extrapolation_s),
                },
            },
            "sp3_orbit": report_json(&sp3_orbit),
            "sp3_clock": report_json(&sp3_clock),
            "sp3_clock_day5": report_json(&sp3_clock_day5),
            "broadcast_default": report_json(&broadcast_default),
            "broadcast_no_extrap": report_json(&broadcast_no_extrap),
            "combined_orbit_broadcast": report_json(&combined_orbit_broadcast),
            "combined_orbit_clock": report_json(&combined_orbit_clock),
            "clock_series_5ns": timeline_json(&clock_series),
            "post_event_seeds_broadcast": broadcast_seeds,
            "post_event_seed_from_sp3": seed_json(&sp3_seed),
        }),
    );
}

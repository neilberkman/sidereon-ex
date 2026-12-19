use serde_json::json;

use crate::{goldens_dir, h, hv, source, write, Context};

pub(crate) fn write_goldens(ctx: &Context) {
    sat_metadata(ctx);
    broadcast_fit(ctx);
    eclipse_season(ctx);
    prediction_quality(ctx);
    frame_integrity_has_orbit_fit(ctx);
}

pub(crate) fn write_suite(ctx: &Context, suite: &str) {
    match suite {
        "sat_metadata" => sat_metadata(ctx),
        "broadcast_fit" => broadcast_fit(ctx),
        "eclipse_season" => eclipse_season(ctx),
        "prediction_quality" => prediction_quality(ctx),
        "frame_integrity_has_orbit_fit" => frame_integrity_has_orbit_fit(ctx),
        "all" => write_goldens(ctx),
        other => panic!("unknown gnss_surfaces golden suite: {other}"),
    }
}

fn sat_metadata(ctx: &Context) {
    use sidereon_core::astro::omm;
    use sidereon_core::constellation::{
        self, dated_records, from_sat_metadata_at, merge_sat_metadata_at,
    };
    use sidereon_core::sat_metadata::{MetadataEpoch, SatelliteMetadata, Svn};
    use sidereon_core::{GnssSatelliteId, GnssSystem};

    let snx_text =
        std::fs::read_to_string(ctx.fixtures.join("sat_metadata/igs_satellite_metadata.snx"))
            .expect("read igs_satellite_metadata.snx");
    let metadata = SatelliteMetadata::parse(&snx_text).expect("parse igs_satellite_metadata.snx");

    let header = metadata.header();
    let epoch = |s: &str| s.parse::<MetadataEpoch>().expect("epoch");
    let svn = |s: &str| s.parse::<Svn>().expect("svn");
    let prn = |s: &str| s.parse::<GnssSatelliteId>().expect("prn");

    let g074 = svn("G074");
    let g001 = svn("G001");
    let e101 = svn("E101");
    let e102 = svn("E102");
    let j001 = svn("J001");
    let r802 = svn("R802");

    let mass_g074 = metadata
        .mass_kg_at(g074, epoch("2018:357:00000"))
        .expect("G074 mass");
    let mass_e102_before = metadata
        .mass_kg_at(e102, epoch("2016:287:86399"))
        .expect("E102 mass before");
    let mass_e102_after = metadata
        .mass_kg_at(e102, epoch("2016:288:00000"))
        .expect("E102 mass after");
    let com_e101 = metadata
        .center_of_mass_at(e101, epoch("2020:001:00000"))
        .expect("E101 COM");
    let j001_eccs: Vec<_> = metadata
        .eccentricities_of(j001)
        .map(|row| {
            json!({
                "equipment": row.equipment,
                "technique": format!("{:?}", row.technique),
                "position_m": hv(&row.position_m),
                "line": row.line,
            })
        })
        .collect();

    let reassignments_2019: Vec<_> = metadata
        .prn_reassignments(epoch("2019:001:00000"), epoch("2020:001:00000"))
        .into_iter()
        .filter(|change| change.prn.system == GnssSystem::Gps)
        .map(|change| {
            json!({
                "prn": change.prn.to_string(),
                "epoch": change.epoch.to_string(),
                "from_svn": change.from_svn.to_string(),
                "from_end": change.from_end.to_string(),
                "to_svn": change.to_svn.to_string(),
            })
        })
        .collect();

    let all_reassignments =
        metadata.prn_reassignments(epoch("1978:001:00000"), epoch("2027:001:00000"));

    let gps_2026 = from_sat_metadata_at(GnssSystem::Gps, &metadata, epoch("2026:154:00000"));
    let glo_2026 = from_sat_metadata_at(GnssSystem::Glonass, &metadata, epoch("2026:154:00000"));
    let navic_2026 = from_sat_metadata_at(GnssSystem::Navic, &metadata, epoch("2026:154:00000"));
    let gps_jan = from_sat_metadata_at(GnssSystem::Gps, &metadata, epoch("2026:001:00000"));
    let gps_diff = constellation::diff(
        &dated_records(&gps_jan.records),
        &dated_records(&gps_2026.records),
    );

    let gps_ops_json =
        std::fs::read_to_string(ctx.fixtures.join("gnss_constellation/gps_ops_sample.json"))
            .expect("read gps_ops_sample.json");
    let mut raw_omms: Vec<serde_json::Map<String, serde_json::Value>> =
        serde_json::from_str(&gps_ops_json).expect("decode gps_ops_sample.json");
    for entry in &mut raw_omms {
        entry
            .entry("MEAN_MOTION".to_string())
            .or_insert_with(|| json!(2.00563771));
        entry
            .entry("ECCENTRICITY".to_string())
            .or_insert_with(|| json!(0.01));
        entry
            .entry("INCLINATION".to_string())
            .or_insert_with(|| json!(55.0));
        entry
            .entry("RA_OF_ASC_NODE".to_string())
            .or_insert_with(|| json!(98.0));
        entry
            .entry("ARG_OF_PERICENTER".to_string())
            .or_insert_with(|| json!(56.0));
        entry
            .entry("MEAN_ANOMALY".to_string())
            .or_insert_with(|| json!(304.0));
        entry
            .entry("BSTAR".to_string())
            .or_insert_with(|| json!(0.0));
    }
    let full_json = serde_json::to_string(&raw_omms).expect("encode full OMMs");
    let omms = omm::parse_json_array(&full_json).expect("parse gps_ops_sample.json");
    assert!(omms.skipped.is_empty(), "all sample OMMs must parse");
    let celestrak_records =
        constellation::from_celestrak_omm(GnssSystem::Gps, &omms.omms).expect("celestrak records");
    assert_eq!(celestrak_records.len(), 4);
    let overlaid_june =
        merge_sat_metadata_at(&celestrak_records, &metadata, epoch("2026:154:00000"));
    let overlaid_april =
        merge_sat_metadata_at(&celestrak_records, &metadata, epoch("2026:114:43200"));

    let encode_dated = |rows: &[constellation::DatedRecord]| -> Vec<_> {
        rows.iter()
            .map(|row| {
                json!({
                    "sp3_id": row.record.sp3_id,
                    "svn": row.record.svn,
                    "norad_id": row.record.norad_id,
                    "fdma_channel": row.record.fdma_channel,
                    "metadata": row.metadata.as_ref().map(|m| json!({
                        "svn": m.svn.to_string(),
                        "norad_id": m.norad_id,
                        "cospar_id": m.cospar_id,
                        "block": m.block,
                        "frequency_channel": m.frequency_channel,
                    })),
                    "metadata_conflict": row.metadata_conflict.as_ref().map(|m| json!({
                        "svn": m.svn.to_string(),
                        "norad_id": m.norad_id,
                        "cospar_id": m.cospar_id,
                        "block": m.block,
                        "frequency_channel": m.frequency_channel,
                    })),
                })
            })
            .collect()
    };

    let sats_2026 = metadata.satellites_at(epoch("2026:154:00000"));
    let g001_id = metadata
        .identity_at(g001, epoch("1980:001:00000"))
        .expect("G001 identity");

    write(
        &goldens_dir(ctx),
        "sat_metadata.json",
        &json!({
            "source": source(ctx, "IGS satellite metadata SINEX and dated constellation catalogs"),
            "header": {
                "version": header.version,
                "file_agency": header.file_agency,
                "created": header.created.map(|e| e.to_string()),
                "data_agency": header.data_agency,
                "data_start": header.data_start.map(|e| e.to_string()),
                "data_end": header.data_end.map(|e| e.to_string()),
                "line": header.line,
            },
            "counts": {
                "identifiers": metadata.identifiers().len(),
                "orbital_slots": metadata.orbital_slots().len(),
                "prn_assignments": metadata.prn_assignments().len(),
                "frequency_channels": metadata.frequency_channels().len(),
                "masses": metadata.masses().len(),
                "centers_of_mass": metadata.centers_of_mass().len(),
                "eccentricities": metadata.eccentricities().len(),
                "transmit_powers": metadata.transmit_powers().len(),
                "other_blocks": metadata.other_blocks().len(),
                "all_reassignments": all_reassignments.len(),
                "satellites_2026_154": sats_2026.len(),
            },
            "other_blocks": metadata.other_blocks().iter().map(|b| json!({
                "name": b.name,
                "line": b.line,
                "len": b.lines.len(),
            })).collect::<Vec<_>>(),
            "g074": {
                "cospar_id": metadata.cospar_id(g074),
                "norad_id": metadata.norad_id(g074),
                "block": metadata.block(g074),
                "launch_date": metadata.launch_date(g074).map(|e| e.to_string()),
                "decommission_epoch": metadata.decommission_epoch(g074).map(|e| e.to_string()),
                "prn_2026": metadata.prn_at(g074, epoch("2026:345:00000")).map(|p| p.to_string()),
                "mass_kg_bits": h(mass_g074),
                "tx_power_w": metadata.tx_power_w_at(g074, epoch("2020:001:00000")),
                "slot": metadata.orbital_slot_at(g074, epoch("2020:001:00000")).map(|s| json!({
                    "plane": s.plane.to_string(),
                    "slot": s.slot,
                    "comment": s.comment,
                })),
            },
            "g001_1980": {
                "svn": g001_id.svn.to_string(),
                "prn": g001_id.prn.map(|p| p.to_string()),
                "cospar_id": g001_id.cospar_id,
                "norad_id": g001_id.norad_id,
                "block": g001_id.block,
                "launch_date": g001_id.launch_date.map(|e| e.to_string()),
                "decommission_epoch": g001_id.decommission_epoch.map(|e| e.to_string()),
                "mass_kg_bits": g001_id.mass_kg.map(h),
                "tx_power_w": g001_id.tx_power_w,
                "frequency_channel": g001_id.frequency_channel,
            },
            "e102_mass_bits": {
                "before": h(mass_e102_before),
                "after": h(mass_e102_after),
            },
            "e101_com_bits": hv(&com_e101),
            "j001_eccentricities": j001_eccs,
            "r802_channel_2020": metadata.frequency_channel_at(r802, epoch("2020:001:00000")),
            "g04_history_svns": metadata.prn_history(prn("G04")).iter().map(|r| r.svn.to_string()).collect::<Vec<_>>(),
            "gps_reassignments_2019": reassignments_2019,
            "constellation": {
                "gps_2026_svns": gps_2026.records.iter().map(|d| d.record.svn).collect::<Vec<_>>(),
                "gps_2026_norads": gps_2026.records.iter().map(|d| d.record.norad_id).collect::<Vec<_>>(),
                "gps_2026_without_norad_id": gps_2026.without_norad_id.iter().map(ToString::to_string).collect::<Vec<_>>(),
                "glo_2026_channels": glo_2026.records.iter().map(|d| json!({
                    "sp3_id": d.record.sp3_id,
                    "fdma_channel": d.record.fdma_channel,
                    "frequency_channel": d.metadata.as_ref().and_then(|m| m.frequency_channel),
                })).collect::<Vec<_>>(),
                "navic_2026_count": navic_2026.records.len(),
                "navic_2026_without_norad_count": navic_2026.without_norad_id.len(),
                "gps_2026_diff_svn": gps_diff.svn_changed.iter().map(|c| json!({
                    "prn": c.prn,
                    "from": c.from,
                    "to": c.to,
                })).collect::<Vec<_>>(),
                "overlaid_june": encode_dated(&overlaid_june),
                "overlaid_april": encode_dated(&overlaid_april),
            }
        }),
    );
}

fn broadcast_fit(ctx: &Context) {
    use sidereon_core::broadcast_fit::{
        broadcast_record_fit_accuracy, fit_broadcast_ephemeris, BroadcastFitAccuracy,
        BroadcastFitMessage, BroadcastFitOptions, BroadcastFitSolution, GPS_CNAV_A_REF_M,
        GPS_CNAV_OMEGA_DOT_REF_SEMICIRCLES_S,
    };
    use sidereon_core::ephemeris::{BroadcastEphemeris, BroadcastRecord, NavMessage};
    use sidereon_core::GnssSystem;

    let encode_acc = |acc: &BroadcastFitAccuracy| {
        json!({
            "position_max_m": h(acc.position_max_m),
            "position_rms_m": h(acc.position_rms_m),
            "orbit_ure_max_m": h(acc.orbit_ure_max_m),
            "orbit_ure_rms_m": h(acc.orbit_ure_rms_m),
            "clock_max_m": h(acc.clock_max_m),
            "clock_rms_m": h(acc.clock_rms_m),
            "ure_max_m": h(acc.ure_max_m),
            "ure_rms_m": h(acc.ure_rms_m),
        })
    };
    let encode_record = |r: &BroadcastRecord| {
        let e = r.elements;
        let c = r.clock;
        json!({
            "satellite_id": r.satellite_id.to_string(),
            "message": format!("{:?}", r.message),
            "week": r.week,
            "toe_tow_s": h(r.toe.tow_s),
            "elements": hv(&[
                e.sqrt_a, e.e, e.m0, e.delta_n, e.omega0, e.i0, e.omega, e.omega_dot,
                e.idot, e.cuc, e.cus, e.crc, e.crs, e.cic, e.cis, e.toe_sow,
            ]),
            "clock": hv(&[c.af0, c.af1, c.af2, c.toc_sow]),
            "cnav": r.cnav.map(|cn| json!({
                "adot_m_s": h(cn.adot_m_s),
                "delta_n0_dot_rad_s2": h(cn.delta_n0_dot_rad_s2),
            })),
        })
    };
    let encode_sol = |sol: &BroadcastFitSolution| {
        json!({
            "record": encode_record(&sol.record),
            "accuracy": encode_acc(&sol.accuracy),
        })
    };

    let nav_180_text = std::fs::read_to_string(
        ctx.fixtures
            .join("nav/BRD400DLR_S_20261800000_01H_MN_trim.rnx"),
    )
    .expect("read BRD400DLR nav");
    let nav_180 = BroadcastEphemeris::from_nav(&nav_180_text).expect("parse BRD400DLR nav");
    let sp3_180 = crate::load_sp3(
        ctx,
        "IGS0OPSULT_20261791200_02D_15M_ORB_G01_G03_2130_0530.SP3",
    );

    let mut day_180_cases = Vec::new();
    for record in nav_180.records() {
        if record.satellite_id.system != GnssSystem::Gps {
            continue;
        }
        let message = match record.message {
            NavMessage::GpsLnav => BroadcastFitMessage::GpsLnav,
            NavMessage::GpsCnav => BroadcastFitMessage::GpsCnav,
            _ => continue,
        };
        let options = BroadcastFitOptions::for_message(message);
        let fit = fit_broadcast_ephemeris(&sp3_180, record.satellite_id, record.toe, &options)
            .expect("fit day 180");
        let transmitted =
            broadcast_record_fit_accuracy(&sp3_180, record, &options).expect("transmitted acc");
        day_180_cases.push(json!({
            "satellite_id": record.satellite_id.to_string(),
            "message": if message == BroadcastFitMessage::GpsCnav { "gps_cnav" } else { "gps_lnav" },
            "toe_week": record.toe.week,
            "toe_tow_s": h(record.toe.tow_s),
            "sample_count": fit.sample_count,
            "status": fit.status,
            "nfev": fit.nfev,
            "njev": fit.njev,
            "cost": h(fit.cost),
            "optimality": h(fit.optimality),
            "float": encode_sol(&fit.float),
            "quantized": encode_sol(&fit.quantized),
            "transmitted_accuracy": encode_acc(&transmitted),
        }));
    }

    let nav_177_text =
        std::fs::read_to_string(ctx.fixtures.join("nav/ESBC00DNK_R_20201770000_01D_MN.rnx"))
            .expect("read ESBC nav");
    let nav_177 = BroadcastEphemeris::from_nav(&nav_177_text).expect("parse ESBC nav");
    let sp3_177 = crate::load_sp3(ctx, "COD0MGXFIN_20201770000_01D_05M_ORB.SP3");
    let lnav_opts = BroadcastFitOptions::default();

    let mut day_177_cases = Vec::new();
    for sat_token in ["G01", "G05"] {
        let record = nav_177
            .records()
            .iter()
            .find(|r| {
                r.satellite_id.to_string() == sat_token
                    && r.message == NavMessage::GpsLnav
                    && r.toe.week == 2111
                    && (345_600.0 + 7_200.0..=345_600.0 + 78_900.0).contains(&r.toe.tow_s)
            })
            .expect("find day 177 record");
        let fit = fit_broadcast_ephemeris(&sp3_177, record.satellite_id, record.toe, &lnav_opts)
            .expect("fit day 177");
        let transmitted =
            broadcast_record_fit_accuracy(&sp3_177, record, &lnav_opts).expect("transmitted 177");
        day_177_cases.push(json!({
            "satellite_id": sat_token,
            "toe_week": record.toe.week,
            "toe_tow_s": h(record.toe.tow_s),
            "sample_count": fit.sample_count,
            "status": fit.status,
            "nfev": fit.nfev,
            "njev": fit.njev,
            "cost": h(fit.cost),
            "optimality": h(fit.optimality),
            "float": encode_sol(&fit.float),
            "quantized": encode_sol(&fit.quantized),
            "transmitted_accuracy": encode_acc(&transmitted),
        }));
    }

    write(
        &goldens_dir(ctx),
        "broadcast_fit.json",
        &json!({
            "source": source(ctx, "GPS LNAV and CNAV broadcast ephemeris fitting"),
            "constants": {
                "gps_cnav_a_ref_m": h(GPS_CNAV_A_REF_M),
                "gps_cnav_omega_dot_ref_semicircles_s": h(GPS_CNAV_OMEGA_DOT_REF_SEMICIRCLES_S),
                "lnav_nominal_fit_interval_s": h(BroadcastFitMessage::GpsLnav.nominal_fit_interval_s()),
                "cnav_nominal_fit_interval_s": h(BroadcastFitMessage::GpsCnav.nominal_fit_interval_s()),
                "lnav_reference_time_step_s": h(BroadcastFitMessage::GpsLnav.reference_time_step_s()),
                "cnav_reference_time_step_s": h(BroadcastFitMessage::GpsCnav.reference_time_step_s()),
            },
            "day_180_cases": day_180_cases,
            "day_177_cases": day_177_cases,
        }),
    );
}

fn eclipse_season(ctx: &Context) {
    use sidereon_core::astro::attitude::gnss::{
        GnssAttitudeLaw, GnssBlock, OrbitAttitudeTrajectory,
    };
    use sidereon_core::astro::events::season::{
        constellation_seasons_serial, eclipse_seasons, gnss_turn_seasons, yaw_rate_beta_limit_rad,
        EclipseSeasonLimit, SeasonOptions, SeasonSpan, ShadowPass,
    };
    use sidereon_core::astro::propagator::analytic::{
        CircularElements, EcksteinHechlerPropagator, ZonalHarmonics,
    };

    let encode_span = |s: &SeasonSpan| {
        json!({
            "entry_s": h(s.entry_s),
            "exit_s": h(s.exit_s),
            "entry_in_window": s.entry_in_window,
            "exit_in_window": s.exit_in_window,
            "entry_beta_rad": h(s.entry_beta_rad),
            "exit_beta_rad": h(s.exit_beta_rad),
            "min_abs_beta_rad": h(s.min_abs_beta_rad),
            "min_abs_beta_epoch_s": h(s.min_abs_beta_epoch_s),
        })
    };
    let encode_pass = |p: &ShadowPass| {
        json!({
            "penumbra_entry_s": h(p.penumbra_entry_s),
            "penumbra_exit_s": h(p.penumbra_exit_s),
            "umbra_entry_s": p.umbra_entry_s.map(h),
            "umbra_exit_s": p.umbra_exit_s.map(h),
            "deepest_s": h(p.deepest_s),
            "beta_rad": h(p.beta_rad),
            "duration_s": h(p.duration_s),
            "umbra_duration_s": h(p.umbra_duration_s),
        })
    };

    let start = 25.0 * 365.25 * 86_400.0;
    let end = start + 200.0 * 86_400.0;
    let gravity = ZonalHarmonics::earth();
    let orbits: Vec<EcksteinHechlerPropagator> = [0.0_f64, 60.0]
        .iter()
        .map(|raan_deg| {
            EcksteinHechlerPropagator::from_mean_elements(
                start,
                CircularElements {
                    a_km: 26_560.0,
                    ex: 0.0,
                    ey: 0.0,
                    i_rad: 55.0_f64.to_radians(),
                    raan_rad: raan_deg.to_radians(),
                    mean_latitude_argument_rad: 0.0,
                },
                &gravity,
            )
            .expect("build Eckstein-Hechler orbit")
        })
        .collect();

    let traj0 = OrbitAttitudeTrajectory::from_eckstein_hechler(&orbits[0]);
    let seasons =
        eclipse_seasons(&traj0, start, end, &SeasonOptions::default()).expect("eclipse seasons");
    let umbra_seasons = eclipse_seasons(
        &traj0,
        start,
        end,
        &SeasonOptions::default()
            .with_limit(EclipseSeasonLimit::Umbra)
            .with_shadow_passes(false),
    )
    .expect("umbra seasons");
    let beta_seasons = eclipse_seasons(
        &traj0,
        start,
        end,
        &SeasonOptions::default()
            .with_limit(EclipseSeasonLimit::Beta {
                limit_rad: 10.0_f64.to_radians(),
            })
            .with_shadow_passes(false),
    )
    .expect("beta seasons");

    let law_iif = GnssAttitudeLaw::for_block(GnssBlock::GpsIIF, None).expect("GPS IIF law");
    let law_iii = GnssAttitudeLaw::for_block(GnssBlock::GpsIII, None).expect("GPS III law");
    let law_bd2 = GnssAttitudeLaw::for_block(GnssBlock::Beidou2Meo, None).expect("BD2 MEO law");

    let turns_iif =
        gnss_turn_seasons(&law_iif, &traj0, start, end, &SeasonOptions::default()).expect("IIF");
    let turns_bd2 =
        gnss_turn_seasons(&law_bd2, &traj0, start, end, &SeasonOptions::default()).expect("BD2");

    let batch_opts = SeasonOptions::default().with_shadow_passes(false);
    let laws = [Some(law_iif), Some(law_iii)];
    let batch = constellation_seasons_serial(
        &laws,
        |i| OrbitAttitudeTrajectory::from_eckstein_hechler(&orbits[i]),
        start,
        end,
        &batch_opts,
    );

    let yaw_limit = yaw_rate_beta_limit_rad(0.00836_f64.to_radians(), 0.11_f64.to_radians())
        .expect("yaw rate beta limit");

    let first_season = &seasons[0];
    let longest = first_season.longest_pass().expect("longest pass");

    write(
        &goldens_dir(ctx),
        "eclipse_season.json",
        &json!({
            "source": source(ctx, "Eclipse seasons and GNSS yaw-turn seasons"),
            "start_s": h(start),
            "end_s": h(end),
            "yaw_rate_beta_limit_rad": h(yaw_limit),
            "penumbra_season_count": seasons.len(),
            "first_penumbra_span": encode_span(&first_season.span),
            "first_penumbra_pass_count": first_season.passes.len(),
            "first_penumbra_first_pass": encode_pass(&first_season.passes[0]),
            "first_penumbra_longest_pass": encode_pass(longest),
            "umbra_spans": umbra_seasons.iter().map(|s| encode_span(&s.span)).collect::<Vec<_>>(),
            "beta_10deg_spans": beta_seasons.iter().map(|s| encode_span(&s.span)).collect::<Vec<_>>(),
            "turns_iif": {
                "noon": turns_iif.noon.iter().map(|t| encode_span(&t.span)).collect::<Vec<_>>(),
                "midnight": turns_iif.midnight.iter().map(|t| encode_span(&t.span)).collect::<Vec<_>>(),
            },
            "turns_bd2_low_beta": turns_bd2.low_beta.iter().map(|t| encode_span(&t.span)).collect::<Vec<_>>(),
            "constellation_batch": batch.iter().map(|res| {
                let sat = res.as_ref().expect("constellation sat ok");
                json!({
                    "eclipse_spans": sat.eclipse.iter().map(|s| encode_span(&s.span)).collect::<Vec<_>>(),
                    "noon_spans": sat.turns.noon.iter().map(|t| encode_span(&t.span)).collect::<Vec<_>>(),
                    "midnight_spans": sat.turns.midnight.iter().map(|t| encode_span(&t.span)).collect::<Vec<_>>(),
                })
            }).collect::<Vec<_>>(),
        }),
    );
}

fn prediction_quality(ctx: &Context) {
    use sidereon_core::ephemeris::{BroadcastEphemeris, EphemerisSource};
    use sidereon_core::orbit_scoring::{ClockDatum, ErrorStats, TriadVelocity};
    use sidereon_core::prediction_quality::{
        assess_prediction, prediction_continuity, LineOfSightErrorStats, PredictionQualityOptions,
        PredictionSpan, ReceiverGrid, DEFAULT_GRID_LATITUDE_BANDS, DEFAULT_GRID_LONGITUDES,
        MAX_GRID_RECEIVERS, MAX_SPAN_EPOCHS,
    };
    use sidereon_core::GnssSatelliteId;

    let encode_err = |e: Option<ErrorStats>| {
        e.map(|s| {
            json!({
                "rms_m": h(s.rms_m),
                "mean_m": h(s.mean_m),
                "max_abs_m": h(s.max_abs_m),
            })
        })
    };
    let encode_los = |l: Option<LineOfSightErrorStats>| {
        l.map(|s| {
            json!({
                "count": s.count,
                "range_max_abs_m": h(s.range_max_abs_m),
                "range_rms_m": h(s.range_rms_m),
                "range_rate_max_abs_m_s": h(s.range_rate_max_abs_m_s),
                "range_rate_rms_m_s": h(s.range_rate_rms_m_s),
                "code_phase_max_abs_chips": h(s.code_phase_max_abs_chips),
                "code_phase_rms_chips": h(s.code_phase_rms_chips),
                "doppler_max_abs_hz": h(s.doppler_max_abs_hz),
                "doppler_rms_hz": h(s.doppler_rms_hz),
            })
        })
    };

    let final_sp3 = crate::load_sp3(ctx, "IGS0OPSFIN_20261330000_03H_15M_ORB.SP3");
    let ult_1800 = crate::load_sp3(ctx, "IGS0OPSULT_20261311800_02D_15M_ORB_2245_0415.SP3");
    let ult_0000 = crate::load_sp3(ctx, "IGS0OPSULT_20261320000_02D_15M_ORB_2145_0415.SP3");
    let brdc_2026_text = std::fs::read_to_string(
        ctx.fixtures
            .join("nav/BRDC00IGS_R_20261330000_ZIM2_GPS.rnx"),
    )
    .expect("read BRDC 2026");
    let brdc_2026 = BroadcastEphemeris::from_nav(&brdc_2026_text).expect("parse BRDC 2026");

    let start = 831_902_400.0;
    let step = 900.0;
    let span = PredictionSpan::new(start, start + 12.0 * step, step).expect("span");
    let sats: Vec<GnssSatelliteId> = ["G05", "G10", "G12"]
        .iter()
        .map(|s| s.parse().expect("sat"))
        .collect();

    let default_opts = PredictionQualityOptions::default();
    let ult_report =
        assess_prediction(&ult_1800, &final_sp3, &sats, &span, &default_opts).expect("ult assess");

    let mut ef_opts = PredictionQualityOptions::default();
    ef_opts.triad = TriadVelocity::EarthFixed;
    ef_opts.clock_datum = ClockDatum::Unadjusted;
    ef_opts.grid = ReceiverGrid::equal_area(4, 8).expect("small grid");
    let brdc_report =
        assess_prediction(&brdc_2026, &final_sp3, &sats, &span, &ef_opts).expect("brdc assess");

    let continuity_report =
        prediction_continuity(&ult_1800, &ult_0000, &sats, &span, &default_opts)
            .expect("continuity");

    // Orbit-only missing clock case: G21 on 2026-04-30
    let day120_sp3 = crate::load_sp3(ctx, "IGS0OPSFIN_20261200945_02H30M_15M_ORB.SP3");
    let day120_nav_text =
        std::fs::read_to_string(ctx.fixtures.join("nav/BRDC00WRD_R_20261200800_06H_MN.rnx"))
            .expect("read day 120 nav");
    let day120_nav = BroadcastEphemeris::from_nav(&day120_nav_text).expect("parse day 120 nav");
    let g21: GnssSatelliteId = "G21".parse().expect("G21");
    let g21_epoch = day120_sp3.epochs_j2000_seconds()[5];
    let g21_opt_state = day120_sp3
        .try_position_optional_clock_selected_at_j2000_s(g21, g21_epoch, g21_epoch)
        .expect("optional clock read")
        .expect("G21 position exists");
    assert!(g21_opt_state.value.1.is_none());

    let g21_span = PredictionSpan::new(
        day120_sp3.epochs_j2000_seconds()[2],
        day120_sp3.epochs_j2000_seconds()[8],
        900.0,
    )
    .expect("g21 span");
    let g21_report =
        assess_prediction(&day120_nav, &day120_sp3, &[g21], &g21_span, &ef_opts).expect("g21");

    let encode_sat_report = |s: &sidereon_core::prediction_quality::SatellitePredictionQuality| {
        json!({
            "satellite": s.satellite.to_string(),
            "orbit_regime": s.orbit_regime.map(|r| format!("{r:?}")),
            "coverage": {
                "epochs": s.coverage.epochs,
                "scored": s.coverage.scored,
                "clocked": s.coverage.clocked,
                "truth_missing": s.coverage.truth_missing,
                "predicted_missing": s.coverage.predicted_missing,
            },
            "radial": encode_err(s.radial),
            "transverse": encode_err(s.transverse),
            "normal": encode_err(s.normal),
            "orbit_3d": encode_err(s.orbit_3d),
            "sisre_orbit": encode_err(s.sisre_orbit),
            "clock": encode_err(s.clock),
            "sisre": encode_err(s.sisre),
            "line_of_sight_orbit": encode_los(s.line_of_sight_orbit),
            "line_of_sight": encode_los(s.line_of_sight),
            "first_epoch": s.epochs.first().map(|ep| json!({
                "epoch_index": ep.epoch_index,
                "t_j2000_s": h(ep.t_j2000_s),
                "radial_m": h(ep.components.radial_m),
                "transverse_m": h(ep.components.transverse_m),
                "normal_m": h(ep.components.normal_m),
                "orbit_3d_m": h(ep.orbit_3d_m),
                "clock_m": ep.clock_m.map(h),
                "clock_rate_m_s": ep.clock_rate_m_s.map(h),
                "sisre_orbit_m": h(ep.sisre_orbit_m),
                "sisre_m": ep.sisre_m.map(h),
            })),
        })
    };

    let encode_cont = |c: &sidereon_core::prediction_quality::PredictionContinuity| {
        json!({
            "satellite": c.satellite.to_string(),
            "overlap_epochs": c.overlap_epochs,
            "overlap_start_j2000_s": c.overlap_start_j2000_s.map(h),
            "overlap_end_j2000_s": c.overlap_end_j2000_s.map(h),
            "orbit_3d_max_m": c.orbit_3d_max_m.map(h),
            "clock_max_abs_m": c.clock_max_abs_m.map(h),
            "line_of_sight_orbit": encode_los(c.line_of_sight_orbit),
            "line_of_sight": encode_los(c.line_of_sight),
        })
    };

    let g05_sp3_state = final_sp3
        .try_position_optional_clock_selected_at_j2000_s(sats[0], start, start)
        .expect("G05 optional clock read")
        .expect("G05 state");
    let g05_brdc_state = brdc_2026
        .try_position_optional_clock_selected_at_j2000_s(sats[0], start, start)
        .expect("G05 brdc optional clock read")
        .expect("G05 brdc state");

    let sbas_nav_text =
        std::fs::read_to_string(ctx.fixtures.join("nav/ESBC00DNK_R_20201770000_01D_MN.rnx"))
            .expect("read sbas nav");
    let sbas_nav = BroadcastEphemeris::from_nav(&sbas_nav_text).expect("parse sbas nav");
    let sbas_log =
        std::fs::read_to_string(ctx.fixtures.join("sbas/g02.rtklib")).expect("read sbas log");
    let sbas_blocks = sidereon_core::sbas::parse_rtklib_lines(&sbas_log).expect("parse sbas log");
    let geo = sidereon_core::sbas::sbas_prn_to_sat(120).expect("geo 120");
    let g02: GnssSatelliteId = "G02".parse().expect("G02");
    let mut sbas_store = sidereon_core::sbas::SbasCorrectionStore::new().allow_partial(true);
    for block in &sbas_blocks {
        let message = sidereon_core::sbas::SbasBlock::decode(&block.bytes, block.form)
            .expect("decode sbas block")
            .message;
        sbas_store
            .ingest(&message, block.satellite_id, block.epoch)
            .expect("ingest sbas");
    }
    let sbas_t = sbas_store.fast(geo, g02).expect("sbas fast").t_of_j2000_s + 30.0;
    let sbas_src = sidereon_core::sbas::SbasCorrectedEphemeris::new(&sbas_nav, &sbas_store, geo)
        .with_mode(sidereon_core::sbas::SbasSolveMode::SbasOnly);
    let sbas_state = sbas_src
        .try_position_optional_clock_selected_at_j2000_s(g02, sbas_t, sbas_t)
        .expect("sbas optional clock read")
        .expect("sbas state");

    let small_grid = ReceiverGrid::equal_area(2, 3).expect("2x3 grid");
    let small_grid_positions: Vec<_> = small_grid.positions_ecef_m().map(|p| hv(&p)).collect();

    write(
        &goldens_dir(ctx),
        "prediction_quality.json",
        &json!({
            "source": source(ctx, "Prediction quality, continuity, and optional-clock reads"),
            "constants": {
                "max_span_epochs": MAX_SPAN_EPOCHS,
                "default_grid_latitude_bands": DEFAULT_GRID_LATITUDE_BANDS,
                "default_grid_longitudes": DEFAULT_GRID_LONGITUDES,
                "max_grid_receivers": MAX_GRID_RECEIVERS,
            },
            "small_grid_2x3_positions": small_grid_positions,
            "optional_clock": {
                "g21_epoch_j2000_s": h(g21_epoch),
                "g21_position_m": hv(&g21_opt_state.value.0),
                "g21_clock_s": g21_opt_state.value.1.map(h),
                "g05_epoch_j2000_s": h(start),
                "g05_sp3_position_m": hv(&g05_sp3_state.value.0),
                "g05_sp3_clock_s": g05_sp3_state.value.1.map(h),
                "g05_brdc_position_m": hv(&g05_brdc_state.value.0),
                "g05_brdc_clock_s": g05_brdc_state.value.1.map(h),
                "sbas_epoch_j2000_s": h(sbas_t),
                "sbas_position_m": hv(&sbas_state.value.0),
                "sbas_clock_s": sbas_state.value.1.map(h),
            },
            "ult_vs_final": ult_report.per_satellite.iter().map(encode_sat_report).collect::<Vec<_>>(),
            "brdc_vs_final_ef": brdc_report.per_satellite.iter().map(encode_sat_report).collect::<Vec<_>>(),
            "g21_orbit_only": {
                "start_j2000_s": h(g21_span.start_j2000_s()),
                "end_j2000_s": h(g21_span.end_j2000_s()),
                "report": encode_sat_report(&g21_report.per_satellite[0]),
            },
            "continuity_ult": continuity_report.per_satellite.iter().map(encode_cont).collect::<Vec<_>>(),
        }),
    );
}

fn frame_integrity_has_orbit_fit(ctx: &Context) {
    use sidereon_core::astro::frames::EarthOrientationProvider;
    use sidereon_core::astro::propagator::ForceModelKind;
    use sidereon_core::astro::time::model::{GnssWeekTow, TimeScale};
    use sidereon_core::astro::time::ValidityMode;
    use sidereon_core::ephemeris::PreciseEphemerisStateSample;
    use sidereon_core::frame::{
        geocentric_east, geocentric_neu_basis, geocentric_up, geodetic_to_itrf, itrf_to_geodetic,
        ItrfVelocityMS, Wgs84Geodetic,
    };
    use sidereon_core::has::{
        dcm_multiplier, has_mt1_reference_j2000_s, has_validity_interval_s, HasClockBlock,
        HasClockCorrection, HasClockSystem, HasCodeBias, HasCodeBiasBlock, HasGnssMask,
        HasMaskBlock, HasMt1Header, HasMt1Message, HasOrbitBlock, HasOrbitCorrection, HasPhaseBias,
        HasPhaseBiasBlock, HasPhaseBiasConversion, HAS_CLOCK_DO_NOT_USE, HAS_CLOCK_INVALID,
        HAS_CODE_BIAS_INVALID, HAS_ORBIT_ALONG_CROSS_INVALID, HAS_ORBIT_RADIAL_INVALID,
        HAS_PHASE_BIAS_INVALID,
    };
    use sidereon_core::integrity::{
        erfc_inv, error_ellipse_2x2, error_ellipse_2x2_unit, metric_cross, metric_sigma, normal_q,
        normal_q_inv,
    };
    use sidereon_core::observables::ObservableEphemerisSource;
    use sidereon_core::orbit_determination::{
        fit_all_sp3_ecef_precise_orbits_with_validity, fit_all_sp3_precise_orbits_with_validity,
        fit_precise_ephemeris_sample_orbit_with_initial_state, fit_precise_ephemeris_sample_orbits,
        fit_precise_ephemeris_state_sample_orbit, fit_precise_ephemeris_state_sample_orbits,
        fit_sp3_precise_orbit_with_initial_state, fit_sp3_precise_orbits, OrbitFitOptions,
        OrbitFitReport, OrientedPreciseEphemerisStateSample,
    };
    use sidereon_core::ssr::SsrCorrectionStore;
    use sidereon_core::tolerances;
    use sidereon_core::{GnssSatelliteId, GnssSystem, TdbEarthOrientationProvider};

    let bytes_hex = |bytes: &[u8]| -> String {
        let mut out = String::with_capacity(bytes.len() * 2);
        for b in bytes {
            use std::fmt::Write;
            let _ = write!(&mut out, "{b:02x}");
        }
        out
    };

    // 1. Tolerances
    let tol_json = json!({
        "pivot_epsilon": h(tolerances::PIVOT_EPSILON),
        "frequency_match_eps_hz": h(tolerances::FREQUENCY_MATCH_EPS_HZ),
        "frequency_denominator_eps_hz": h(tolerances::FREQUENCY_DENOMINATOR_EPS_HZ),
        "whole_second_eps_s": h(tolerances::WHOLE_SECOND_EPS_S),
        "eccentricity_zero_eps": h(tolerances::ECCENTRICITY_ZERO_EPS),
        "vector_norm_zero_eps": h(tolerances::VECTOR_NORM_ZERO_EPS),
        "yaw_singularity_eps_rad": h(tolerances::YAW_SINGULARITY_EPS_RAD),
        "glonass_time_eps_s": h(tolerances::GLONASS_TIME_EPS_S),
        "doppler_grid_edge_eps_hz": h(tolerances::DOPPLER_GRID_EDGE_EPS_HZ),
        "sbas_igp_coord_eps_deg": h(tolerances::SBAS_IGP_COORD_EPS_DEG),
        "ppp_frequency_rel_eps": h(tolerances::PPP_FREQUENCY_REL_EPS),
        "ppp_frequency_abs_eps_hz": h(tolerances::PPP_FREQUENCY_ABS_EPS_HZ),
        "lambda_reduction_eps": h(tolerances::LAMBDA_REDUCTION_EPS),
        "reduced_orbit_solver_tol": h(tolerances::REDUCED_ORBIT_SOLVER_TOL),
        "reduced_orbit_kepler_step_eps_rad": h(tolerances::REDUCED_ORBIT_KEPLER_STEP_EPS_RAD),
    });

    // 2. Frame
    let geo = Wgs84Geodetic::new(0.85, 0.13, 512.75).expect("geo");
    let itrf = geodetic_to_itrf(geo).expect("geodetic_to_itrf");
    let geo_rt = itrf_to_geodetic(itrf).expect("itrf_to_geodetic");
    let vel = ItrfVelocityMS::new(12.5, -34.25, 56.75).expect("vel");
    let pos_mid = [4_027_894.0, 307_045.0, 4_919_474.0];
    let up_mid = geocentric_up(pos_mid);
    let east_mid = geocentric_east(up_mid);
    let (n_mid, e_mid, u_mid) = geocentric_neu_basis(pos_mid);
    let (n_zero, e_zero, u_zero) = geocentric_neu_basis([0.0, 0.0, 0.0]);
    let frame_json = json!({
        "itrf_display": itrf.to_string(),
        "geo_display": geo.to_string(),
        "itrf_from_geo": hv(&itrf.as_array()),
        "geo_roundtrip": hv(&[geo_rt.lat_rad, geo_rt.lon_rad, geo_rt.height_m]),
        "vel_array": hv(&vel.as_array()),
        "mid_up": hv(&up_mid),
        "mid_east": hv(&east_mid),
        "mid_neu": [hv(&n_mid), hv(&e_mid), hv(&u_mid)],
        "zero_neu": [hv(&n_zero), hv(&e_zero), hv(&u_zero)],
    });

    // 3. Integrity
    let cov_asym = [[4.0, 1.2], [0.8, 2.5]];
    let ell_95 = error_ellipse_2x2(cov_asym, 0.95).expect("ell 95");
    let ell_unit = error_ellipse_2x2_unit(cov_asym).expect("ell unit");
    let gain_a = [0.4, -0.3, 0.5, 0.25];
    let gain_b = [-0.2, 0.6, 0.1, -0.35];
    let sigmas = [1.2, 0.8, 1.5, 2.0];
    let encode_ell = |e: sidereon_core::integrity::ErrorEllipse2| {
        json!({
            "confidence": h(e.confidence),
            "chi_square_scale": h(e.chi_square_scale),
            "semi_major": h(e.semi_major),
            "semi_minor": h(e.semi_minor),
            "orientation_rad": h(e.orientation_rad),
        })
    };
    let integrity_json = json!({
        "ellipse_95": encode_ell(ell_95),
        "ellipse_unit": encode_ell(ell_unit),
        "metric_sigma": h(metric_sigma(&gain_a, &sigmas)),
        "metric_cross": h(metric_cross(&gain_a, &gain_b, &sigmas)),
        "erfc_inv": [
            h(erfc_inv(0.5).unwrap()),
            h(erfc_inv(1.0).unwrap()),
            h(erfc_inv(1.0e-12).unwrap()),
            h(erfc_inv(1.75).unwrap()),
        ],
        "normal_q": [
            h(normal_q(-2.0)),
            h(normal_q(0.0)),
            h(normal_q(1.96)),
            h(normal_q(5.0)),
        ],
        "normal_q_inv": [
            h(normal_q_inv(1.0e-7).unwrap()),
            h(normal_q_inv(0.025).unwrap()),
            h(normal_q_inv(0.5).unwrap()),
            h(normal_q_inv(0.9).unwrap()),
        ],
    });

    // 4. HAS + SSR.ingest_has_mt1
    let g01: GnssSatelliteId = "G01".parse().unwrap();
    let e02: GnssSatelliteId = "E02".parse().unwrap();
    let inline_msg = HasMt1Message {
        header: HasMt1Header {
            toh_s: 120,
            mask: true,
            orbit: true,
            clock_full_set: true,
            clock_subset: false,
            code_bias: true,
            phase_bias: true,
            reserved: 0,
            mask_id: 3,
            iod_set_id: 7,
        },
        mask: Some(HasMaskBlock {
            systems: vec![
                HasGnssMask {
                    system: GnssSystem::Gps,
                    satellites: vec![1],
                    signals: vec![0, 4],
                    cell_mask: Some(vec![true, true]),
                    nav_message: 0,
                },
                HasGnssMask {
                    system: GnssSystem::Galileo,
                    satellites: vec![2],
                    signals: vec![0],
                    cell_mask: None,
                    nav_message: 0,
                },
            ],
            reserved: 0,
        }),
        orbit: Some(HasOrbitBlock {
            validity_interval: 5,
            records: vec![
                HasOrbitCorrection {
                    sat: g01,
                    nav_message: 0,
                    iode: 42,
                    radial_m: Some(0.125),
                    along_m: Some(-0.24),
                    cross_m: Some(0.18),
                },
                HasOrbitCorrection {
                    sat: e02,
                    nav_message: 0,
                    iode: 105,
                    radial_m: None,
                    along_m: Some(0.06),
                    cross_m: Some(-0.06),
                },
            ],
        }),
        clock_full_set: Some(HasClockBlock {
            validity_interval: 4,
            systems: vec![
                HasClockSystem {
                    system: GnssSystem::Gps,
                    multiplier_index: 1,
                },
                HasClockSystem {
                    system: GnssSystem::Galileo,
                    multiplier_index: 0,
                },
            ],
            records: vec![
                HasClockCorrection {
                    sat: g01,
                    nav_message: 0,
                    correction_m: Some(0.25),
                    do_not_use: false,
                },
                HasClockCorrection {
                    sat: e02,
                    nav_message: 0,
                    correction_m: None,
                    do_not_use: true,
                },
            ],
        }),
        clock_subset: None,
        code_bias: Some(HasCodeBiasBlock {
            validity_interval: 5,
            records: vec![
                HasCodeBias {
                    sat: g01,
                    signal_id: 0,
                    bias_m: Some(-0.4),
                },
                HasCodeBias {
                    sat: g01,
                    signal_id: 4,
                    bias_m: None,
                },
                HasCodeBias {
                    sat: e02,
                    signal_id: 0,
                    bias_m: Some(0.8),
                },
            ],
        }),
        phase_bias: Some(HasPhaseBiasBlock {
            validity_interval: 5,
            records: vec![
                HasPhaseBias {
                    sat: g01,
                    signal_id: 0,
                    bias_cycles: Some(0.25),
                    discontinuity_indicator: 1,
                },
                HasPhaseBias {
                    sat: g01,
                    signal_id: 4,
                    bias_cycles: None,
                    discontinuity_indicator: 0,
                },
                HasPhaseBias {
                    sat: e02,
                    signal_id: 0,
                    bias_cycles: Some(-0.5),
                    discontinuity_indicator: 2,
                },
            ],
        }),
        padding_bits: vec![],
    };
    let inline_bytes = inline_msg.encode().expect("encode inline HAS MT1");
    let (decoded_inline, ctx_opt) =
        HasMt1Message::decode_with_context(&inline_bytes, None).expect("decode inline with ctx");
    let has_ctx = ctx_opt.expect("inline context");

    let maskless_msg = HasMt1Message {
        header: HasMt1Header {
            toh_s: 150,
            mask: false,
            orbit: false,
            clock_full_set: true,
            clock_subset: false,
            code_bias: false,
            phase_bias: false,
            reserved: 0,
            mask_id: 3,
            iod_set_id: 7,
        },
        mask: None,
        orbit: None,
        clock_full_set: Some(HasClockBlock {
            validity_interval: 2,
            systems: vec![
                HasClockSystem {
                    system: GnssSystem::Gps,
                    multiplier_index: 0,
                },
                HasClockSystem {
                    system: GnssSystem::Galileo,
                    multiplier_index: 2,
                },
            ],
            records: vec![
                HasClockCorrection {
                    sat: g01,
                    nav_message: 0,
                    correction_m: Some(-0.125),
                    do_not_use: false,
                },
                HasClockCorrection {
                    sat: e02,
                    nav_message: 0,
                    correction_m: Some(0.375),
                    do_not_use: false,
                },
            ],
        }),
        clock_subset: None,
        code_bias: None,
        phase_bias: None,
        padding_bits: vec![],
    };
    let maskless_bytes = maskless_msg
        .encode_with_context(Some(&has_ctx))
        .expect("encode maskless HAS MT1");

    let pb_g01 = &decoded_inline.phase_bias.as_ref().unwrap().records[0];
    let (pb_m, pb_freq) = match pb_g01.conversion() {
        HasPhaseBiasConversion::Available {
            bias_m,
            frequency_hz,
        } => (bias_m, frequency_hz),
        other => panic!("unexpected conversion: {other:?}"),
    };

    let reception_same = GnssWeekTow::new(TimeScale::Gst, 2300, 3720.0).unwrap();
    let reception_prev = GnssWeekTow::new(TimeScale::Gst, 2300, 3660.0).unwrap();
    let ref_same = has_mt1_reference_j2000_s(reception_same, 120).unwrap();
    let ref_prev = has_mt1_reference_j2000_s(reception_prev, 3540).unwrap();

    let mut ssr_store = SsrCorrectionStore::new();
    let ingest_report = ssr_store
        .ingest_has_mt1_with_report(&decoded_inline, reception_same)
        .expect("ingest HAS MT1");
    let g01_orb = ssr_store.orbit(g01).expect("g01 orbit");
    let g01_clk = ssr_store.clock(g01).expect("g01 clock");

    let source_str = |src: sidereon_core::ssr::SsrSource| match src {
        sidereon_core::ssr::SsrSource::RtcmSsr => "rtcm_ssr",
        sidereon_core::ssr::SsrSource::GalileoHas => "galileo_has",
        sidereon_core::ssr::SsrSource::IgsSsr => "igs_ssr",
    };
    let encode_signal_key = |key: sidereon_core::ssr::SsrSignalKey| match key {
        sidereon_core::ssr::SsrSignalKey::Physical(sig) => json!({
            "kind": "physical",
            "system": sig.system().letter().to_string(),
            "code": sig.code().to_string(),
        }),
        sidereon_core::ssr::SsrSignalKey::Unknown(raw) => json!({
            "kind": "unknown",
            "source": source_str(raw.source()),
            "system": raw.system().letter().to_string(),
            "index": raw.index(),
        }),
    };
    let ingest_code_report: Vec<_> = ingest_report
        .code_records
        .iter()
        .map(|r| {
            json!({
                "sat": r.sat.to_string(),
                "signal_id": r.signal.index(),
                "source": source_str(r.source),
                "key": encode_signal_key(r.key),
            })
        })
        .collect();
    let ingest_phase_report: Vec<_> = ingest_report
        .phase_records
        .iter()
        .map(|r| {
            json!({
                "sat": r.sat.to_string(),
                "signal_id": r.signal.index(),
                "source": source_str(r.source),
                "key": encode_signal_key(r.key),
                "continuity_token": r.continuity_token.map(|tok| json!({
                    "satellite": tok.satellite().to_string(),
                    "signal": encode_signal_key(tok.signal()),
                    "source": source_str(tok.source()),
                    "provider_id": tok.provider_id(),
                    "solution_id": tok.solution_id(),
                    "continuity_ref_epoch_j2000_s": h(tok.continuity_ref_epoch_j2000_s()),
                    "raw_indicator": tok.raw_indicator(),
                    "generation": tok.generation(),
                })),
            })
        })
        .collect();

    let has_json = json!({
        "constants": {
            "orbit_radial_invalid": HAS_ORBIT_RADIAL_INVALID,
            "orbit_along_cross_invalid": HAS_ORBIT_ALONG_CROSS_INVALID,
            "clock_invalid": HAS_CLOCK_INVALID,
            "clock_do_not_use": HAS_CLOCK_DO_NOT_USE,
            "code_bias_invalid": HAS_CODE_BIAS_INVALID,
            "phase_bias_invalid": HAS_PHASE_BIAS_INVALID,
        },
        "validity_intervals": (0u8..=15).map(|i| has_validity_interval_s(i).map(h)).collect::<Vec<_>>(),
        "dcm_multipliers": (0u8..=3).map(|i| h(dcm_multiplier(i))).collect::<Vec<_>>(),
        "ref_same_hour_j2000_s": h(ref_same),
        "ref_prev_hour_j2000_s": h(ref_prev),
        "inline_bytes_hex": bytes_hex(&inline_bytes),
        "maskless_bytes_hex": bytes_hex(&maskless_bytes),
        "phase_bias_g01_l1_bias_m": h(pb_m),
        "phase_bias_g01_l1_freq_hz": h(pb_freq),
        "ingest_code_records": ingest_report.code_records.len(),
        "ingest_phase_records": ingest_report.phase_records.len(),
        "ingest_has_refusals": ingest_report.has_refusals(),
        "ingest_code_report": ingest_code_report,
        "ingest_phase_report": ingest_phase_report,
        "ingested_g01_orbit": {
            "iode": g01_orb.iode,
            "radial_m": h(g01_orb.radial_m),
            "along_m": h(g01_orb.along_m),
            "cross_m": h(g01_orb.cross_m),
            "ref_epoch_j2000_s": h(g01_orb.ref_epoch_j2000_s),
        },
        "ingested_g01_clock": {
            "c0_m": h(g01_clk.c0_m),
            "ref_epoch_j2000_s": h(g01_clk.ref_epoch_j2000_s),
        },
    });

    // 5. Orbit determination (new state-only entry points)
    let sp3_bds_raw = std::fs::read_to_string(ctx.fixtures.join("sp3/GBM_BDS_C21_C08_trim.sp3"))
        .expect("read GBM_BDS_C21_C08_trim.sp3");
    let sp3_bds_two_sat: String = {
        let mut out = String::new();
        let mut lines = sp3_bds_raw.lines();
        out.push_str(lines.next().unwrap());
        out.push('\n');
        out.push_str(lines.next().unwrap());
        out.push('\n');
        out.push_str("+    2   C08C21  0  0  0  0  0  0  0  0  0  0  0  0  0  0  0\n");
        for _ in 0..4 {
            out.push_str("+          0  0  0  0  0  0  0  0  0  0  0  0  0  0  0  0  0\n");
        }
        out.push_str("++         8  8  0  0  0  0  0  0  0  0  0  0  0  0  0  0  0\n");
        for _ in 0..4 {
            out.push_str("++         0  0  0  0  0  0  0  0  0  0  0  0  0  0  0  0  0\n");
        }
        for line in lines {
            if line.starts_with("+ ") || line.starts_with("++") {
                continue;
            }
            out.push_str(line);
            out.push('\n');
        }
        out
    };
    let sp3_bds =
        sidereon_core::ephemeris::Sp3::parse(sp3_bds_two_sat.as_bytes()).expect("parse 2-sat SP3");
    let c08: GnssSatelliteId = "C08".parse().unwrap();
    let c21: GnssSatelliteId = "C21".parse().unwrap();
    let mut od_opts = OrbitFitOptions::default();
    od_opts.force_model = ForceModelKind::two_body();

    let encode_od_report = |rep: &OrbitFitReport| {
        json!({
            "fits": rep.fits.values().map(|sol| json!({
                "satellite": sol.satellite.to_string(),
                "epoch_tdb_seconds": h(sol.initial_state.epoch_tdb_seconds),
                "position_km": hv(&sol.initial_state.position_array()),
                "velocity_km_s": hv(&sol.initial_state.velocity_array()),
                "seed_rms_3d_m": h(sol.seed_rms_3d_m),
                "fit_rms_3d_m": h(sol.fit_rms_3d_m),
                "iterations": sol.iterations,
            })).collect::<Vec<_>>(),
            "arc_span": {
                "time_scale": rep.ledger.arc_span.time_scale.abbrev(),
                "start_j2000_s": h(rep.ledger.arc_span.start_j2000_s),
                "end_j2000_s": h(rep.ledger.arc_span.end_j2000_s),
                "duration_s": h(rep.ledger.arc_span.duration_s),
            },
        })
    };

    let sp3_all =
        fit_all_sp3_precise_orbits_with_validity(&sp3_bds, &od_opts, ValidityMode::Strict)
            .expect("fit_all_sp3_precise_orbits");
    let sp3_pair =
        fit_sp3_precise_orbits(&sp3_bds, &[c08, c21], &od_opts).expect("fit_sp3_precise_orbits");
    let c21_seed = sp3_all.value.fits[&c21].initial_state;
    let sp3_seeded = fit_sp3_precise_orbit_with_initial_state(&sp3_bds, c21, c21_seed, &od_opts)
        .expect("fit_sp3_precise_orbit_with_initial_state");

    let provider = TdbEarthOrientationProvider::new().with_validity(ValidityMode::Strict);
    let sp3_ecef_all = fit_all_sp3_ecef_precise_orbits_with_validity(
        &sp3_bds,
        &provider,
        &od_opts,
        ValidityMode::Strict,
    )
    .expect("fit_all_sp3_ecef_precise_orbits");

    let samples_bds = sp3_bds.precise_ephemeris_samples();
    let samples_pair = fit_precise_ephemeris_sample_orbits(&samples_bds, &[c08, c21], &od_opts)
        .expect("fit_precise_ephemeris_sample_orbits");
    let samples_seeded = fit_precise_ephemeris_sample_orbit_with_initial_state(
        &samples_bds,
        c21,
        c21_seed,
        &od_opts,
    )
    .expect("fit_precise_ephemeris_sample_orbit_with_initial_state");

    // Oriented state samples constructed from the first 8 epochs of C08 and C21 using SP3 velocity
    let epochs_bds = sp3_bds.epochs_j2000_seconds();
    let mut oriented_samples = Vec::new();
    let mut state_sample_inputs = Vec::new();
    for sat in [c08, c21] {
        let sat_samples: Vec<_> = samples_bds
            .iter()
            .filter(|s| s.sat == sat)
            .take(8)
            .collect();
        for (idx, s) in sat_samples.into_iter().enumerate() {
            let t_j2000_s = epochs_bds[idx];
            let vel_ecef = sp3_bds
                .velocity_selected_at_j2000_s(sat, t_j2000_s, t_j2000_s)
                .expect("sp3 vel")
                .expect("sp3 vel ok");
            let tdb_s = sidereon_core::astro::time::tdb_from_tt_j2000_seconds(t_j2000_s + 51.184);
            let orient = provider
                .orientation_at_tdb_seconds(tdb_s)
                .expect("orientation");
            let state_sample = PreciseEphemerisStateSample::new(
                sat,
                s.epoch,
                s.position_ecef_m,
                vel_ecef,
                s.clock_s,
                None,
            );
            oriented_samples.push(OrientedPreciseEphemerisStateSample::new(
                state_sample,
                orient,
            ));
            state_sample_inputs.push(json!({
                "sat": sat.to_string(),
                "tdb_s": h(tdb_s),
                "velocity_ecef_m_s": hv(&vel_ecef),
            }));
        }
    }
    let state_one = fit_precise_ephemeris_state_sample_orbit(&oriented_samples, c21, &od_opts)
        .expect("fit_precise_ephemeris_state_sample_orbit");
    let state_pair =
        fit_precise_ephemeris_state_sample_orbits(&oriented_samples, &[c08, c21], &od_opts)
            .expect("fit_precise_ephemeris_state_sample_orbits");

    // Permissive UT1 departure case using C21 samples shifted +7300 days (year 2040, past UT1 table)
    let future_samples: Vec<_> = samples_bds
        .iter()
        .filter(|s| s.sat == c21)
        .take(6)
        .map(|s| {
            let mut copy = *s;
            let split = s.epoch.julian_date().expect("jd");
            let shifted = sidereon_core::astro::time::model::JulianDateSplit::new(
                split.jd_whole + 7300.0,
                split.fraction,
            )
            .expect("shifted jd");
            copy.epoch = sidereon_core::astro::time::model::Instant::from_julian_date(
                s.epoch.scale,
                shifted,
            );
            copy
        })
        .collect();
    let future_perm =
        sidereon_core::orbit_determination::fit_precise_ephemeris_sample_orbit_with_validity(
            &future_samples,
            c21,
            &od_opts,
            ValidityMode::Permissive,
        )
        .expect("permissive 2040 fit");
    assert!(future_perm.degraded.is_some());

    let od_json = json!({
        "sp3_all": encode_od_report(&sp3_all.value),
        "sp3_pair": encode_od_report(&sp3_pair),
        "sp3_seeded_c21": encode_od_report(&sp3_seeded),
        "sp3_ecef_all": encode_od_report(&sp3_ecef_all.value),
        "samples_pair": encode_od_report(&samples_pair),
        "samples_seeded_c21": encode_od_report(&samples_seeded),
        "state_sample_inputs": state_sample_inputs,
        "state_one_c21": encode_od_report(&state_one),
        "state_pair": encode_od_report(&state_pair),
        "future_permissive_degraded": future_perm.degraded.map(|d| format!("{d:?}")),
        "future_permissive": encode_od_report(&future_perm.value),
    });

    write(
        &goldens_dir(ctx),
        "frame_integrity_has_orbit_fit.json",
        &json!({
            "source": source(ctx, "Tolerances, frame, integrity, HAS, and orbit determination"),
            "tolerances": tol_json,
            "frame": frame_json,
            "integrity": integrity_json,
            "has": has_json,
            "orbit_determination": od_json,
        }),
    );
}

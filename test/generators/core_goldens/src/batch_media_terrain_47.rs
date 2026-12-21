//! Core-reference goldens for batch observable predictions with media,
//! direct MmapTerrain DTED builders, and DGNSS duplicate refusal checks.

use serde_json::{json, Value};
use sidereon_core::astro::time::civil;
use sidereon_core::atmosphere::ionosphere::{
    GalileoNequickCoeffs, Ionex, IonexCoveragePolicy, IonexSlantPolicy, IonoModel, KlobucharParams,
};
use sidereon_core::atmosphere::troposphere::{MappingModel, Met};
use sidereon_core::dgnss::{apply_corrections, pseudorange_corrections, CodeObservation};
use sidereon_core::ephemeris::{BroadcastEphemeris, Sp3};
use sidereon_core::observables::{
    j2000_seconds_from_split, predict, predict_batch, predict_batch_parallel,
    predict_batch_with_media, predict_batch_with_media_parallel, predict_with_media,
    MediaPredictOptions, MediaPredictedObservables, ObservableIonosphereCorrection,
    ObservableMediaOptions, ObservableTroposphereCorrection, PredictOptions, PredictRequest,
};
use sidereon_core::terrain::{DtedInterpolation, DtedLookupOptions};
use sidereon_core::terrain_store::{DtedTileListEntry, MmapTerrain, TerrainTileId};
use sidereon_core::{DigestProvenance, GnssSatelliteId, GnssSystem};
use std::collections::BTreeMap;

use super::{goldens_dir, h, hv, source, write, Context};

fn encode_media_obs(m: MediaPredictedObservables) -> Value {
    json!({
        "geometric_range_m": h(m.prediction.geometric_range_m),
        "range_rate_m_s": h(m.prediction.range_rate_m_s),
        "doppler_hz": h(m.prediction.doppler_hz),
        "sat_clock_s": m.prediction.sat_clock_s.map(h),
        "elevation_deg": h(m.prediction.elevation_deg),
        "azimuth_deg": h(m.prediction.azimuth_deg),
        "transmit_offset_us": m.prediction.transmit_offset_us,
        "los_unit": hv(&m.prediction.los_unit),
        "sat_pos_ecef_m": hv(&m.prediction.sat_pos_ecef_m),
        "sat_velocity_m_s": hv(&m.prediction.sat_velocity_m_s),
        "range_m": h(m.range_m),
        "troposphere_m": h(m.media.troposphere_m),
        "ionosphere_m": h(m.media.ionosphere_m),
        "total_m": h(m.media.total_m)
    })
}

pub(crate) fn write_goldens(ctx: &Context) {
    let sp3_bytes = std::fs::read(
        ctx.fixtures
            .join("sp3/GRG0MGXFIN_20201760000_01D_15M_ORB.SP3"),
    )
    .expect("sp3 fixture");
    let sp3 = Sp3::parse(&sp3_bytes).expect("parse sp3");

    let nav_text =
        std::fs::read_to_string(ctx.fixtures.join("nav/ESBC00DNK_R_20201770000_01D_MN.rnx"))
            .expect("nav fixture");
    let nav = BroadcastEphemeris::from_nav(&nav_text).expect("parse nav");

    let ionex_bytes =
        std::fs::read(ctx.fixtures.join("synthetic_2map_7x7.20i")).expect("ionex fixture");
    let ionex = Ionex::parse(&ionex_bytes).expect("parse ionex");

    // Receiver near Europe / Atlantic inside synthetic_2map_7x7.20i (-60..60 lat, -180..180 lon)
    // ~ (lat 35 deg, lon -15 deg, h 120 m)
    let rx = [5_054_601.5, -1_354_376.2, 3_637_935.0];
    let (jd_w, jd_f) = civil::split_julian_date(2020, 6, 24, 1, 0, 0.0);
    let t_sp3 = j2000_seconds_from_split(jd_w, jd_f).unwrap();
    let t_nav = civil::j2000_seconds(2020, 6, 25, 2, 0, 0.0);

    let pred_opts = PredictOptions::default();

    let sp3_sats: Vec<GnssSatelliteId> = (1..=32)
        .filter_map(|prn| GnssSatelliteId::new(GnssSystem::Gps, prn).ok())
        .filter(|&sat| {
            predict(&sp3, sat, rx, t_sp3, pred_opts)
                .map(|p| p.elevation_deg >= 15.0)
                .unwrap_or(false)
        })
        .take(3)
        .collect();
    assert_eq!(sp3_sats.len(), 3, "expected 3 visible GPS sats in SP3");
    let sp3_reqs: Vec<PredictRequest> = sp3_sats.iter().map(|&s| (s, rx, t_sp3)).collect();

    let nav_sats: Vec<GnssSatelliteId> = (1..=32)
        .filter_map(|prn| GnssSatelliteId::new(GnssSystem::Gps, prn).ok())
        .filter(|&sat| {
            predict(&nav, sat, rx, t_nav, pred_opts)
                .map(|p| p.elevation_deg >= 15.0)
                .unwrap_or(false)
        })
        .take(2)
        .collect();
    assert_eq!(nav_sats.len(), 2, "expected 2 visible GPS sats in Nav");
    let nav_reqs: Vec<PredictRequest> = nav_sats.iter().map(|&s| (s, rx, t_nav)).collect();

    // 1. Batch predict (serial == parallel == scalar)
    let sp3_batch_s = predict_batch(&sp3, &sp3_reqs, pred_opts);
    let sp3_batch_p = predict_batch_parallel(&sp3, &sp3_reqs, pred_opts);
    assert_eq!(sp3_batch_s, sp3_batch_p);
    for (req, row) in sp3_reqs.iter().zip(sp3_batch_s.iter()) {
        assert_eq!(row, &predict(&sp3, req.0, req.1, req.2, pred_opts));
    }

    let nav_batch_s = predict_batch(&nav, &nav_reqs, pred_opts);
    let nav_batch_p = predict_batch_parallel(&nav, &nav_reqs, pred_opts);
    assert_eq!(nav_batch_s, nav_batch_p);

    // 2. Media predict combinations
    let met = Met::new(1013.25, 288.15, 0.6).unwrap();
    let klob = IonoModel::Klobuchar(KlobucharParams {
        alpha: [1.0e-8, 1.5e-8, -5.9e-8, -5.9e-8],
        beta: [9.0e4, 1.3e5, -1.9e5, -1.9e5],
    });
    let nequick = IonoModel::GalileoNequickG(GalileoNequickCoeffs {
        ai0: 120.0,
        ai1: 0.4,
        ai2: 0.01,
    });

    let mut media_niell_klob = ObservableMediaOptions::default();
    media_niell_klob.troposphere = Some(ObservableTroposphereCorrection {
        met,
        mapping: MappingModel::Niell,
    });
    media_niell_klob.ionosphere = Some(ObservableIonosphereCorrection::Broadcast(klob));
    let mut opts_niell_klob = MediaPredictOptions::default();
    opts_niell_klob.prediction = pred_opts;
    opts_niell_klob.media = media_niell_klob;

    let mut media_vmf1_neq = ObservableMediaOptions::default();
    media_vmf1_neq.troposphere = Some(ObservableTroposphereCorrection {
        met,
        mapping: MappingModel::Vmf1 {
            ah: 0.00123,
            aw: 0.00056,
        },
    });
    media_vmf1_neq.ionosphere = Some(ObservableIonosphereCorrection::Broadcast(nequick));
    let mut opts_vmf1_neq = MediaPredictOptions::default();
    opts_vmf1_neq.prediction = pred_opts;
    opts_vmf1_neq.media = media_vmf1_neq;

    let mut hold_policy = IonexSlantPolicy::default();
    hold_policy.coverage = IonexCoveragePolicy::Hold;
    let mut media_ionex = ObservableMediaOptions::default();
    media_ionex.troposphere = Some(ObservableTroposphereCorrection {
        met,
        mapping: MappingModel::Niell,
    });
    media_ionex.ionosphere = Some(ObservableIonosphereCorrection::IonexWithPolicy(
        &ionex,
        hold_policy,
    ));
    let mut opts_ionex = MediaPredictOptions::default();
    opts_ionex.prediction = pred_opts;
    opts_ionex.media = media_ionex;

    let sp3_media_klob_s = predict_batch_with_media(&sp3, &sp3_reqs, opts_niell_klob);
    let sp3_media_klob_p = predict_batch_with_media_parallel(&sp3, &sp3_reqs, opts_niell_klob);
    assert_eq!(sp3_media_klob_s, sp3_media_klob_p);
    for (req, row) in sp3_reqs.iter().zip(sp3_media_klob_s.iter()) {
        assert_eq!(
            row,
            &predict_with_media(&sp3, req.0, req.1, req.2, opts_niell_klob)
        );
    }

    let sp3_media_vmf1 = predict_batch_with_media(&sp3, &sp3_reqs, opts_vmf1_neq);
    let sp3_media_ionex = predict_batch_with_media(&sp3, &sp3_reqs, opts_ionex);
    let nav_media_klob = predict_batch_with_media(&nav, &nav_reqs, opts_niell_klob);

    // 3. MmapTerrain::from_dted_tree & from_dted_tile_list
    let dted_dir = ctx.fixtures.join("dted/tiles");
    let tree_terrain = MmapTerrain::from_dted_tree(&dted_dir).expect("from_dted_tree");
    assert_eq!(tree_terrain.digest_provenance(), DigestProvenance::Verified);

    let tile_entries = [
        DtedTileListEntry::new(
            TerrainTileId::new(36, -106),
            dted_dir.join("n36_w106_1arc_v3.dt2"),
        ),
        DtedTileListEntry::new(
            TerrainTileId::new(36, -107),
            dted_dir.join("n36_w107_1arc_v3.dt2"),
        ),
    ];
    let list_terrain =
        MmapTerrain::from_dted_tile_list(&tile_entries).expect("from_dted_tile_list");
    assert_eq!(list_terrain.digest_provenance(), DigestProvenance::Verified);
    assert_eq!(tree_terrain.checksum64(), list_terrain.checksum64());

    let mut bil = DtedLookupOptions::default();
    bil.interpolation = DtedInterpolation::Bilinear;
    let h1 = tree_terrain
        .orthometric_height_m_with_options(-105.5, 36.5, bil)
        .expect("height 1")
        .metres();
    let h2 = tree_terrain
        .orthometric_height_m_with_options(-106.5, 36.5, bil)
        .expect("height 2")
        .metres();

    // 4. DGNSS duplicate base observation / duplicate correction refusal assertion
    let dup_base = [
        CodeObservation::new("G05", 21_000_000.0),
        CodeObservation::new("G5", 21_000_001.0),
    ];
    assert!(pseudorange_corrections(&sp3, rx, &dup_base, t_sp3).is_err());
    let mut dup_corr = BTreeMap::new();
    dup_corr.insert("G05".to_string(), 1.0);
    dup_corr.insert("G5".to_string(), 2.0);
    assert!(apply_corrections(&[CodeObservation::new("G05", 21_000_000.0)], &dup_corr).is_err());

    let doc = json!({
        "source": source(ctx, "batch_media_terrain_47"),
        "rx": hv(&rx),
        "sp3_sats": sp3_sats.iter().map(|s| s.to_string()).collect::<Vec<_>>(),
        "nav_sats": nav_sats.iter().map(|s| s.to_string()).collect::<Vec<_>>(),
        "sp3_media_klob": sp3_media_klob_s.into_iter().map(|r| encode_media_obs(r.expect("sp3 klob"))).collect::<Vec<_>>(),
        "sp3_media_vmf1": sp3_media_vmf1.into_iter().map(|r| encode_media_obs(r.expect("sp3 vmf1"))).collect::<Vec<_>>(),
        "sp3_media_ionex": sp3_media_ionex.into_iter().map(|r| encode_media_obs(r.expect("sp3 ionex"))).collect::<Vec<_>>(),
        "nav_media_klob": nav_media_klob.into_iter().map(|r| encode_media_obs(r.expect("nav klob"))).collect::<Vec<_>>(),
        "terrain": {
            "checksum64": tree_terrain.checksum64().to_string(),
            "tile_count": tree_terrain.tile_ids().len(),
            "h_36_m105_5": h(h1),
            "h_36_m106_5": h(h2)
        }
    });

    write(&goldens_dir(ctx), "batch_media_terrain_47.json", &doc);
}

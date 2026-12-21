//! Core-reference goldens for 4.7 SPK segment types (1, 5, 8, 9, 12, 13, 14,
//! 15, 17, 18, 19) in both little-endian and big-endian DAF byte orders, plus
//! Galileo Type 1 and the non-inertial/unknown frame error.

use std::path::Path;
use std::process::Command;

use serde_json::json;
use sidereon_core::astro::spk::{Spk, SpkError};

use super::{goldens_dir, h, hv, source, write, Context};

fn read_gzip(path: &Path) -> Vec<u8> {
    let out = Command::new("gzip")
        .arg("-dc")
        .arg(path)
        .output()
        .expect("run gzip -dc");
    assert!(
        out.status.success(),
        "gzip -dc {} failed: {}",
        path.display(),
        String::from_utf8_lossy(&out.stderr)
    );
    out.stdout
}

pub(crate) fn write_goldens(ctx: &Context) {
    let spk_dir = ctx.fixtures.join("spk");
    let little_bytes = read_gzip(&spk_dir.join("segment_types.bsp.gz"));
    let big_bytes = read_gzip(&spk_dir.join("segment_types_big.bsp.gz"));
    let galileo_bytes =
        std::fs::read(spk_dir.join("galileo_type1.bsp")).expect("read galileo_type1.bsp");

    let spk_little = Spk::from_bytes(&little_bytes).expect("parse little SPK");
    let spk_big = Spk::from_bytes(&big_bytes).expect("parse big SPK");
    let spk_galileo = Spk::from_bytes(&galileo_bytes).expect("parse galileo SPK");

    assert_eq!(spk_little.segments().len(), spk_big.segments().len());

    // Evaluate every segment at start, midpoint, and stop in both little- and
    // big-endian kernels and assert both byte orders produce identical bits.
    let mut segment_cases = Vec::new();
    for seg in spk_little.segments() {
        let mid_et = 0.5 * (seg.start_et + seg.stop_et);
        for &et in &[seg.start_et, mid_et, seg.stop_et] {
            let s_le = spk_little
                .spk_state(seg.target, seg.center, et)
                .expect("little spk_state");
            let s_be = spk_big
                .spk_state(seg.target, seg.center, et)
                .expect("big spk_state");
            assert_eq!(
                s_le.position_km.map(f64::to_bits),
                s_be.position_km.map(f64::to_bits),
                "LE vs BE position mismatch for type {} target {}",
                seg.data_type,
                seg.target
            );
            assert_eq!(
                s_le.velocity_km_s.map(f64::to_bits),
                s_be.velocity_km_s.map(f64::to_bits),
                "LE vs BE velocity mismatch for type {} target {}",
                seg.data_type,
                seg.target
            );
            assert_eq!(s_le.frame, s_be.frame);
            segment_cases.push(json!({
                "data_type": seg.data_type,
                "target": seg.target,
                "center": seg.center,
                "frame": s_le.frame,
                "et": h(et),
                "position_km": hv(&s_le.position_km),
                "velocity_km_s": hv(&s_le.velocity_km_s),
            }));
        }
    }

    // Cross-frame chained query (71041 wrt 71040 spans distinct inertial frames)
    let chain_seg = spk_little
        .segments()
        .iter()
        .find(|s| s.target == 71_041)
        .expect("71041 segment");
    let chain_et = 0.5 * (chain_seg.start_et + chain_seg.stop_et);
    let chain_le = spk_little.spk_state(71_041, 71_040, chain_et).unwrap();
    let chain_be = spk_big.spk_state(71_041, 71_040, chain_et).unwrap();
    assert_eq!(
        chain_le.position_km.map(f64::to_bits),
        chain_be.position_km.map(f64::to_bits)
    );
    assert_eq!(
        chain_le.velocity_km_s.map(f64::to_bits),
        chain_be.velocity_km_s.map(f64::to_bits)
    );
    let chained_case = json!({
        "target": 71_041,
        "center": 71_040,
        "frame": chain_le.frame,
        "et": h(chain_et),
        "position_km": hv(&chain_le.position_km),
        "velocity_km_s": hv(&chain_le.velocity_km_s),
    });

    // Galileo Type 1 real spacecraft kernel
    let mut galileo_cases = Vec::new();
    for seg in spk_galileo.segments() {
        let mid = 0.5 * (seg.start_et + seg.stop_et);
        for &et in &[seg.start_et, mid, seg.stop_et] {
            let st = spk_galileo.spk_state(seg.target, seg.center, et).unwrap();
            galileo_cases.push(json!({
                "data_type": seg.data_type,
                "target": seg.target,
                "center": seg.center,
                "frame": st.frame,
                "et": h(et),
                "position_km": hv(&st.position_km),
                "velocity_km_s": hv(&st.velocity_km_s),
            }));
        }
    }

    // Verify patching the first segment's frame ID to 100_001 triggers NonInertialFrameRotation
    let fr = spk_little.file_record();
    let summary_rec_off = (fr.forward_record as usize - 1) * 1024;
    let first_summary_off = summary_rec_off + 24;
    let frame_field_off = first_summary_off + (fr.double_components as usize) * 8 + 2 * 4;
    let mut patched = little_bytes.clone();
    patched[frame_field_off..frame_field_off + 4].copy_from_slice(&100_001i32.to_le_bytes());
    let patched_spk = Spk::from_bytes(&patched).expect("patched SPK parses");
    let seg0 = &patched_spk.segments()[0];
    assert_eq!(seg0.frame, 100_001);
    let err = patched_spk
        .spk_state(seg0.target, seg0.center, seg0.start_et)
        .unwrap_err();
    let (err_from, err_to) = match err {
        SpkError::NonInertialFrameRotation { from, to } => (from, to),
        other => panic!("expected NonInertialFrameRotation, got {other:?}"),
    };

    write(
        &goldens_dir(ctx),
        "spk_segments_47.json",
        &json!({
            "source": source(ctx, "astro::spk segment types 1, 5, 8, 9, 12-15, 17-19 (LE/BE) and Galileo Type 1"),
            "segment_count": spk_little.segments().len(),
            "segment_cases": segment_cases,
            "chained_case": chained_case,
            "galileo_cases": galileo_cases,
            "non_inertial_frame_patch": {
                "byte_offset": frame_field_off,
                "target": seg0.target,
                "center": seg0.center,
                "et": h(seg0.start_et),
                "from": err_from,
                "to": err_to,
            },
        }),
    );
}

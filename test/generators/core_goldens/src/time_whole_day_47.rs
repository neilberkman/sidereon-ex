//! Core-reference goldens verifying bit-exact time conversions over EVERY
//! second (0..86_400) of a whole day (2024-06-15), Jan 1 (2024-01-01), and a
//! leap second (2016-12-31 23:59:60) across time-taking entry points.

use serde_json::{json, Value};
use sidereon_core::astro::body_frames::{iau_orientation, IauBody};
use sidereon_core::astro::frames::transforms::teme_to_gcrs_matrix;
use sidereon_core::astro::passes::UtcInstant;
use sidereon_core::astro::time::iso8601::Iso8601Options;
use sidereon_core::astro::time::model::{Instant, InstantRepr, TimeScale};
use sidereon_core::astro::time::{civil, JulianDateSplit, TimeScales};
use sidereon_core::atmosphere::troposphere::{tropo_mapping, MappingModel};
use sidereon_core::frame::Wgs84Geodetic;
use sidereon_core::sat_metadata::MetadataEpoch;

use super::{goldens_dir, h, source, write, Context};

/// Minimal FIPS 180-4 SHA-256 hasher (zero extra dependencies) matching
/// Elixir's `:crypto.hash(:sha256, ...)` byte for byte.
struct Sha256 {
    state: [u32; 8],
    buf: [u8; 64],
    buf_len: usize,
    total_bits: u64,
}

impl Sha256 {
    const K: [u32; 64] = [
        0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4,
        0xab1c5ed5, 0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe,
        0x9bdc06a7, 0xc19bf174, 0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f,
        0x4a7484aa, 0x5cb0a9dc, 0x76f988da, 0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7,
        0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967, 0x27b70a85, 0x2e1b2138, 0x4d2c6dfc,
        0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85, 0xa2bfe8a1, 0xa81a664b,
        0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070, 0x19a4c116,
        0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
        0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7,
        0xc67178f2,
    ];

    fn new() -> Self {
        Self {
            state: [
                0x6a09e667, 0xbb67ae85, 0x3c6ef372, 0xa54ff53a, 0x510e527f, 0x9b05688c, 0x1f83d9ab,
                0x5be0cd19,
            ],
            buf: [0u8; 64],
            buf_len: 0,
            total_bits: 0,
        }
    }

    fn compress(state: &mut [u32; 8], block: &[u8; 64]) {
        let mut w = [0u32; 64];
        for i in 0..16 {
            w[i] = u32::from_be_bytes([
                block[4 * i],
                block[4 * i + 1],
                block[4 * i + 2],
                block[4 * i + 3],
            ]);
        }
        for i in 16..64 {
            let s0 = w[i - 15].rotate_right(7) ^ w[i - 15].rotate_right(18) ^ (w[i - 15] >> 3);
            let s1 = w[i - 2].rotate_right(17) ^ w[i - 2].rotate_right(19) ^ (w[i - 2] >> 10);
            w[i] = w[i - 16]
                .wrapping_add(s0)
                .wrapping_add(w[i - 7])
                .wrapping_add(s1);
        }
        let [mut a, mut b, mut c, mut d, mut e, mut f, mut g, mut h] = *state;
        for (k_i, w_i) in Self::K.iter().zip(w.iter()) {
            let s1 = e.rotate_right(6) ^ e.rotate_right(11) ^ e.rotate_right(25);
            let ch = (e & f) ^ ((!e) & g);
            let temp1 = h
                .wrapping_add(s1)
                .wrapping_add(ch)
                .wrapping_add(*k_i)
                .wrapping_add(*w_i);
            let s0 = a.rotate_right(2) ^ a.rotate_right(13) ^ a.rotate_right(22);
            let maj = (a & b) ^ (a & c) ^ (b & c);
            let temp2 = s0.wrapping_add(maj);

            h = g;
            g = f;
            f = e;
            e = d.wrapping_add(temp1);
            d = c;
            c = b;
            b = a;
            a = temp1.wrapping_add(temp2);
        }
        state[0] = state[0].wrapping_add(a);
        state[1] = state[1].wrapping_add(b);
        state[2] = state[2].wrapping_add(c);
        state[3] = state[3].wrapping_add(d);
        state[4] = state[4].wrapping_add(e);
        state[5] = state[5].wrapping_add(f);
        state[6] = state[6].wrapping_add(g);
        state[7] = state[7].wrapping_add(h);
    }

    fn update(&mut self, mut data: &[u8]) {
        self.total_bits += (data.len() as u64) * 8;
        if self.buf_len > 0 {
            let need = 64 - self.buf_len;
            if data.len() < need {
                self.buf[self.buf_len..self.buf_len + data.len()].copy_from_slice(data);
                self.buf_len += data.len();
                return;
            }
            self.buf[self.buf_len..64].copy_from_slice(&data[..need]);
            let block = self.buf;
            Self::compress(&mut self.state, &block);
            self.buf_len = 0;
            data = &data[need..];
        }
        while data.len() >= 64 {
            let block: [u8; 64] = data[..64].try_into().unwrap();
            Self::compress(&mut self.state, &block);
            data = &data[64..];
        }
        if !data.is_empty() {
            self.buf[..data.len()].copy_from_slice(data);
            self.buf_len = data.len();
        }
    }

    fn update_f64(&mut self, v: f64) {
        self.update(&v.to_be_bytes());
    }

    fn update_i64(&mut self, v: i64) {
        self.update(&v.to_be_bytes());
    }

    fn finalize_hex(mut self) -> String {
        let total_bits = self.total_bits;
        self.update(&[0x80]);
        while self.buf_len != 56 {
            self.update(&[0x00]);
        }
        self.update(&total_bits.to_be_bytes());
        let mut out = String::with_capacity(64);
        for word in self.state {
            use std::fmt::Write;
            let _ = write!(&mut out, "{word:08x}");
        }
        out
    }
}

fn hash_day(year: i32, month: i32, day: i32, day_start_unix_s: i64) -> Value {
    let mut h_split = Sha256::new();
    let mut h_utc_inst = Sha256::new();
    let mut h_mars = Sha256::new();
    let mut h_teme = Sha256::new();
    let mut h_meta = Sha256::new();
    let mut h_tropo = Sha256::new();

    let receiver = Wgs84Geodetic::new(40.0_f64.to_radians(), 0.0, 100.0).unwrap();
    let el_rad = 30.0_f64.to_radians();

    for sod in 0..86_400i32 {
        let hour = sod / 3600;
        let minute = (sod % 3600) / 60;
        let second = (sod % 60) as f64;

        let (jd_w, jd_f) = civil::split_julian_date(year, month, day, hour, minute, second);
        h_split.update_f64(jd_w);
        h_split.update_f64(jd_f);

        let inst_split = Instant::from_utc_civil(year, month, day, hour, minute, second)
            .expect("utc civil")
            .julian_date()
            .expect("jd");
        h_utc_inst.update_f64(inst_split.jd_whole);
        h_utc_inst.update_f64(inst_split.fraction);

        let ts = TimeScales::from_utc(year, month, day, hour, minute, second).expect("time scales");
        let et = civil::j2000_seconds_from_split(ts.jd_whole, ts.tdb_fraction);
        let mars = iau_orientation(IauBody::Mars, et).expect("mars orient");
        h_mars.update_f64(mars.et_tdb_s);
        for row in mars.rotation_icrf_to_fixed {
            for v in row {
                h_mars.update_f64(v);
            }
        }

        let teme = teme_to_gcrs_matrix(&ts).expect("teme matrix");
        for row in teme {
            for v in row {
                h_teme.update_f64(v);
            }
        }

        let unix_us = (day_start_unix_s + i64::from(sod)) * 1_000_000;
        let meta = MetadataEpoch::from_utc_instant(UtcInstant::from_unix_microseconds(unix_us))
            .expect("metadata epoch");
        h_meta.update_i64(i64::from(meta.year()));
        h_meta.update_i64(i64::from(meta.day_of_year()));
        h_meta.update_i64(i64::from(meta.second_of_day()));

        let tropo_epoch =
            Instant::from_julian_date(TimeScale::Gpst, JulianDateSplit::new(jd_w, jd_f).unwrap());
        let m = tropo_mapping(MappingModel::Niell, el_rad, receiver, tropo_epoch).unwrap();
        h_tropo.update_f64(m.dry);
        h_tropo.update_f64(m.wet);
    }

    json!({
        "split_jd_sha256": h_split.finalize_hex(),
        "utc_instant_split_sha256": h_utc_inst.finalize_hex(),
        "body_frames_mars_sha256": h_mars.finalize_hex(),
        "teme_to_gcrs_sha256": h_teme.finalize_hex(),
        "sat_metadata_unix_us_sha256": h_meta.finalize_hex(),
        "tropo_mapping_sha256": h_tropo.finalize_hex(),
    })
}

pub(crate) fn write_goldens(ctx: &Context) {
    // 2024-06-15T00:00:00Z = 1718409600
    let day_2024_06_15 = hash_day(2024, 6, 15, 1_718_409_600);
    // 2024-01-01T00:00:00Z = 1704067200
    let day_2024_01_01 = hash_day(2024, 1, 1, 1_704_067_200);

    // Explicit leap-second samples: 2016-12-31 23:59:58, 23:59:59, 23:59:60, 23:59:60.5, 2017-01-01 00:00:00
    let leap_specs = [
        ("2016-12-31T23:59:58Z", 2016, 12, 31, 23, 59, 58.0),
        ("2016-12-31T23:59:59Z", 2016, 12, 31, 23, 59, 59.0),
        ("2016-12-31T23:59:60Z", 2016, 12, 31, 23, 59, 60.0),
        ("2016-12-31T23:59:60.5Z", 2016, 12, 31, 23, 59, 60.5),
        ("2017-01-01T00:00:00Z", 2017, 1, 1, 0, 0, 0.0),
    ];
    let mut leap_cases = Vec::new();
    for &(iso, y, mo, d, hr, mi, sec) in &leap_specs {
        let civil_split = Instant::from_utc_civil(y, mo, d, hr, mi, sec)
            .ok()
            .and_then(|i| i.julian_date())
            .map(|s| json!([h(s.jd_whole), h(s.fraction)]));
        let iso_inst = Instant::parse_iso8601(iso, TimeScale::Utc, Iso8601Options::default())
            .expect("leap iso8601");
        let (iso_split, iso_nanos) = match iso_inst.repr {
            InstantRepr::JulianDate(s) => (Some(json!([h(s.jd_whole), h(s.fraction)])), None),
            InstantRepr::Nanos(n) => (None, Some(n.to_string())),
        };
        let ts = TimeScales::from_utc(y, mo, d, hr, mi, sec).expect("leap time scales");
        let et = civil::j2000_seconds_from_split(ts.jd_whole, ts.tdb_fraction);
        let mars = iau_orientation(IauBody::Mars, et).expect("leap mars");
        leap_cases.push(json!({
            "iso": iso,
            "civil": [y, mo, d, hr, mi, h(sec)],
            "utc_instant_split": civil_split,
            "iso_julian_date": iso_split,
            "iso_nanos": iso_nanos,
            "mars_et_tdb_s": h(mars.et_tdb_s),
            "mars_r00": h(mars.rotation_icrf_to_fixed[0][0]),
            "mars_r01": h(mars.rotation_icrf_to_fixed[0][1]),
            "mars_r22": h(mars.rotation_icrf_to_fixed[2][2]),
        }));
    }

    write(
        &goldens_dir(ctx),
        "time_whole_day_47.json",
        &json!({
            "source": source(ctx, "whole-day (86,400 s), Jan 1, and leap-second bit-exact time verification"),
            "day_2024_06_15": day_2024_06_15,
            "day_2024_01_01": day_2024_01_01,
            "leap_cases": leap_cases,
        }),
    );
}

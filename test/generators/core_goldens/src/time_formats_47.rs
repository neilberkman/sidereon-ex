//! Core-reference goldens for ISO 8601/RFC 3339, GPS coord seconds/days,
//! split MJD, CCSDS CDS/CUC, TimeScales::from_tt_split, and full-day,
//! Jan 1, and leap-second Unix-microsecond sun/moon bit checks.

use serde_json::{json, Value};
use sidereon_core::astro::bodies::{sun_moon_ecef, sun_moon_eci_at};
use sidereon_core::astro::passes::UtcInstant;
use sidereon_core::astro::time::{
    decode_ccsds_cds, decode_ccsds_cuc, encode_ccsds_cds, encode_ccsds_cuc, CcsdsCdsPField,
    CcsdsCdsTime, CcsdsCucPField, CcsdsCucTime, CdsDayWidth, CdsEpoch, CdsSubmillis,
    CdsSubmillisResolution, CucEpoch, GpsCoordDays, GpsCoordSeconds, Instant, InstantRepr,
    Iso8601DateFormat, Iso8601DateTime, Iso8601FormatOptions, Iso8601Options, Iso8601Separator,
    Iso8601UtcSuffix, ModifiedJulianDateSplit, TimeScale, TimeScales, ValidityMode,
    CCSDS_AGENCY_1950_EPOCH_MJD, CCSDS_EPOCH_JD, CCSDS_EPOCH_MJD, GPS_EPOCH_JD, GPS_EPOCH_JDN,
    GPS_EPOCH_MJD, ISO8601_GUARANTEED_FRACTIONAL_DIGITS,
    ISO8601_LEAP_SECOND_GUARANTEED_FRACTIONAL_DIGITS, ISO8601_MAX_FIXED_FRACTIONAL_DIGITS,
};

use super::{goldens_dir, h, hv, source, write, Context};

fn encode_instant_json(instant: Instant) -> Value {
    match instant.repr {
        InstantRepr::JulianDate(split) => json!({
            "kind": "julian_date",
            "scale": instant.scale.abbrev(),
            "jd_whole": h(split.jd_whole),
            "fraction": h(split.fraction)
        }),
        InstantRepr::Nanos(nanos) => json!({
            "kind": "nanos",
            "scale": instant.scale.abbrev(),
            "nanos": nanos.to_string()
        }),
    }
}

fn encode_ts_json(ts: TimeScales) -> Value {
    json!({
        "jd_whole": h(ts.jd_whole),
        "ut1_fraction": h(ts.ut1_fraction),
        "tt_fraction": h(ts.tt_fraction),
        "tdb_fraction": h(ts.tdb_fraction),
        "jd_ut1": h(ts.jd_ut1),
        "jd_tt": h(ts.jd_tt),
        "jd_tdb": h(ts.jd_tdb),
        "ut1_degraded": ts.ut1_degraded.map(|d| format!("{d:?}"))
    })
}

fn fnv1a_update_f64(hash: &mut u64, v: f64) {
    for b in v.to_bits().to_le_bytes() {
        *hash ^= u64::from(b);
        *hash = hash.wrapping_mul(0x100000001b3);
    }
}

fn bytes_hex(bytes: &[u8]) -> String {
    bytes.iter().map(|b| format!("{b:02x}")).collect()
}

pub(crate) fn write_goldens(ctx: &Context) {
    // 1. TimeScales::from_tt_split & from_tt_split_validated
    let ts_canon = TimeScales::from_tt_split(2_459_033.0, 0.228_272_370_692_795_07).unwrap();
    let ts_cancel = TimeScales::from_tt_split(2_459_033.0 + 1000.0, -1000.0 + 0.5).unwrap();
    let ts_val_perm =
        TimeScales::from_tt_split_validated(2_470_000.0, 0.25, ValidityMode::Permissive).unwrap();
    assert!(TimeScales::from_tt_split_validated(2_470_000.0, 0.25, ValidityMode::Strict).is_err());

    // 2. ISO 8601 / RFC 3339
    let dt_leap_offset = Iso8601DateTime::parse(
        "2017-01-01T01:59:60.5+02:00",
        TimeScale::Utc,
        Iso8601Options::default(),
    )
    .unwrap();
    let ts_leap_offset = dt_leap_offset.to_time_scales().unwrap();

    let dt_ordinal = Iso8601DateTime::parse(
        "2024-060 24:00:00.000",
        TimeScale::Tt,
        Iso8601Options::default(),
    )
    .unwrap();

    let dt_rfc = Iso8601DateTime::parse(
        "2024-07-04t12:34:56.12345678901z",
        TimeScale::Utc,
        Iso8601Options::rfc3339(),
    )
    .unwrap();

    let inst_y0 = Instant::parse_iso8601(
        "0000-01-01T00:00:00Z",
        TimeScale::Utc,
        Iso8601Options::default(),
    )
    .unwrap();
    let inst_y9999 = Instant::parse_iso8601(
        "9999-12-31T23:59:59.99999999999Z",
        TimeScale::Utc,
        Iso8601Options::default(),
    )
    .unwrap();

    let fmt_fixed_6 = dt_rfc.to_instant().to_iso8601(6).unwrap();
    let fmt_full = dt_rfc.to_instant().to_iso8601_full_precision().unwrap();
    let fmt_ord_space_nosuffix = dt_rfc
        .to_instant()
        .to_iso8601_with_options(
            Iso8601FormatOptions::fixed(3)
                .with_date_format(Iso8601DateFormat::Ordinal)
                .with_separator(Iso8601Separator::Space)
                .with_utc_suffix(Iso8601UtcSuffix::None),
        )
        .unwrap();
    let fmt_tt_full = dt_ordinal.to_instant().to_iso8601_full_precision().unwrap();

    let iso_error_cases = [
        (
            "unexpected_end",
            "2024-07",
            TimeScale::Utc,
            Iso8601Options::default(),
        ),
        (
            "unexpected_syntax",
            "2024/07/04T00:00:00Z",
            TimeScale::Utc,
            Iso8601Options::default(),
        ),
        (
            "trailing_characters",
            "2024-07-04T00:00:00Zfoo",
            TimeScale::Utc,
            Iso8601Options::default(),
        ),
        (
            "invalid_date",
            "2024-02-30T00:00:00Z",
            TimeScale::Utc,
            Iso8601Options::default(),
        ),
        (
            "invalid_time",
            "2024-07-04T23:59:60Z",
            TimeScale::Utc,
            Iso8601Options::default(),
        ),
        (
            "invalid_offset",
            "2024-07-04T00:00:00+25:00",
            TimeScale::Utc,
            Iso8601Options::default(),
        ),
        (
            "offset_requires_utc",
            "2024-07-04T00:00:00Z",
            TimeScale::Tai,
            Iso8601Options::default(),
        ),
        (
            "missing_utc_designator",
            "2024-07-04T00:00:00",
            TimeScale::Utc,
            Iso8601Options::rfc3339(),
        ),
    ];
    let iso_errors: Vec<Value> = iso_error_cases
        .iter()
        .map(|(name, text, scale, opts)| {
            let err = Iso8601DateTime::parse(text, *scale, *opts).unwrap_err();
            json!({
                "name": name,
                "text": text,
                "scale": scale.abbrev(),
                "position": err.position(),
                "message": err.to_string()
            })
        })
        .collect();

    // 3. GPS coordinate seconds / days & split MJD
    let gps_sec = GpsCoordSeconds::new(TimeScale::Tt, 1_234_567_890, 0.123_456_789).unwrap();
    let gps_sec_inst = Instant::from_gps_coord_seconds_split(gps_sec).unwrap();
    let gps_sec_back = gps_sec_inst.gps_coord_seconds_split().unwrap();
    let gps_sec_f64 = gps_sec.to_seconds();
    let gps_sec_from_f = GpsCoordSeconds::from_seconds(TimeScale::Gpst, 1_126_259_462.5).unwrap();
    let inst_from_f = Instant::from_gps_coord_seconds(TimeScale::Gpst, 1_126_259_462.5).unwrap();
    let f_from_inst = inst_from_f.gps_coord_seconds().unwrap();

    let gps_days = GpsCoordDays::new(TimeScale::Gpst, 7_300, 0.5).unwrap();
    let gps_days_inst = Instant::from_gps_coord_days(gps_days).unwrap();
    let gps_days_back = gps_days_inst.gps_coord_days().unwrap();

    let mjd_split = ModifiedJulianDateSplit::new(TimeScale::Tai, 60_310.0, 0.375).unwrap();
    let mjd_inst = Instant::from_mjd_split(mjd_split).unwrap();
    let mjd_back = mjd_inst.mjd_split().unwrap();

    // 4. CCSDS CDS & CUC
    let utc_leap = Instant::parse_iso8601(
        "2016-12-31T23:59:60.500250Z",
        TimeScale::Utc,
        Iso8601Options::default(),
    )
    .unwrap();
    let cds_leap = utc_leap
        .to_ccsds_cds(
            CdsEpoch::Standard1958,
            CdsDayWidth::Bits16,
            CdsSubmillisResolution::Microseconds,
        )
        .unwrap();
    let cds_leap_wire = encode_ccsds_cds(cds_leap, true).unwrap();
    let cds_leap_no_p = encode_ccsds_cds(cds_leap, false).unwrap();
    assert_eq!(
        decode_ccsds_cds(&cds_leap_wire, None, None).unwrap(),
        cds_leap
    );
    assert_eq!(
        decode_ccsds_cds(&cds_leap_no_p, Some(cds_leap.p_field_byte()), None).unwrap(),
        cds_leap
    );
    let cds_leap_inst = Instant::from_ccsds_cds(cds_leap).unwrap();

    let cds_agency = CcsdsCdsTime::new(
        CdsEpoch::Agency {
            mjd: CCSDS_AGENCY_1950_EPOCH_MJD,
        },
        CdsDayWidth::Bits24,
        2922,
        12_345,
        CdsSubmillis::Picoseconds(678_901_234),
    )
    .unwrap();
    let cds_agency_wire = encode_ccsds_cds(cds_agency, true).unwrap();
    let cds_agency_inst = cds_agency.to_instant().unwrap();
    let cds_p_decoded = CcsdsCdsPField::from_byte(cds_agency.p_field_byte()).unwrap();

    let tai_inst = Instant::parse_iso8601(
        "2017-01-01T00:00:36.5",
        TimeScale::Tai,
        Iso8601Options::default(),
    )
    .unwrap();
    let cuc_std = tai_inst
        .to_ccsds_cuc(CucEpoch::Standard1958Tai, 4, 2)
        .unwrap();
    let cuc_std_wire = encode_ccsds_cuc(cuc_std, true).unwrap();
    let cuc_std_no_p = encode_ccsds_cuc(cuc_std, false).unwrap();
    let cuc_std_inst = Instant::from_ccsds_cuc(cuc_std).unwrap();

    // Extended 2-octet P-field CUC (coarse=5, fine=4, agency GPST epoch)
    let mut cuc_ext_p = CcsdsCucPField::new(true, 5, 4).unwrap();
    cuc_ext_p.agency_reserved_bits = 2;
    let cuc_ext_p_bytes = cuc_ext_p.to_bytes().unwrap();
    let (cuc_ext_p_back, cuc_ext_p_len) = CcsdsCucPField::from_bytes(&cuc_ext_p_bytes).unwrap();
    assert_eq!(cuc_ext_p_back, cuc_ext_p);
    assert_eq!(cuc_ext_p_len, 2);

    let cuc_ext = CcsdsCucTime::new(
        CucEpoch::Agency {
            scale: TimeScale::Gpst,
            epoch_mjd: GPS_EPOCH_MJD,
        },
        5,
        4,
        1_400_000_000,
        0x1234_5678,
    )
    .unwrap();
    let cuc_ext_wire = encode_ccsds_cuc(cuc_ext, true).unwrap();
    let cuc_ext_inst = cuc_ext.to_instant().unwrap();
    assert_eq!(
        decode_ccsds_cuc(&cuc_ext_wire, None, Some((TimeScale::Gpst, GPS_EPOCH_MJD))).unwrap(),
        cuc_ext
    );

    // 5. Full-day (86,400 s), Jan 1, and leap-second bit check for UtcInstant::try_time_scales vs TimeScales::from_utc
    let day_start_us = UtcInstant::from_utc(2024, 6, 15, 0, 0, 0, 0)
        .unwrap()
        .unix_microseconds();
    let mut full_day_eci_hash: u64 = 0xcbf29ce484222325;
    let mut full_day_ecef_hash: u64 = 0xcbf29ce484222325;
    for sec in 0..86_400_i64 {
        let h_i = (sec / 3600) as i32;
        let m_i = ((sec % 3600) / 60) as i32;
        let s_i = (sec % 60) as i32;
        let ts_civil = TimeScales::from_utc(2024, 6, 15, h_i, m_i, s_i as f64).unwrap();
        let ts_unix = UtcInstant::from_unix_microseconds(day_start_us + sec * 1_000_000)
            .try_time_scales()
            .unwrap();
        assert_eq!(ts_civil.jd_whole.to_bits(), ts_unix.jd_whole.to_bits());
        assert_eq!(
            ts_civil.ut1_fraction.to_bits(),
            ts_unix.ut1_fraction.to_bits()
        );
        assert_eq!(
            ts_civil.tt_fraction.to_bits(),
            ts_unix.tt_fraction.to_bits()
        );
        assert_eq!(
            ts_civil.tdb_fraction.to_bits(),
            ts_unix.tdb_fraction.to_bits()
        );
        assert_eq!(ts_civil.jd_ut1.to_bits(), ts_unix.jd_ut1.to_bits());
        assert_eq!(ts_civil.jd_tt.to_bits(), ts_unix.jd_tt.to_bits());
        assert_eq!(ts_civil.jd_tdb.to_bits(), ts_unix.jd_tdb.to_bits());
        let eci = sun_moon_eci_at(&ts_civil).unwrap();
        let ecef = sun_moon_ecef(&ts_civil).unwrap();
        for v in eci.sun.iter().chain(eci.moon.iter()) {
            fnv1a_update_f64(&mut full_day_eci_hash, *v);
        }
        for v in ecef.sun.iter().chain(ecef.moon.iter()) {
            fnv1a_update_f64(&mut full_day_ecef_hash, *v);
        }
    }

    // Jan 1 (2025-01-01) and leap-second boundary (2016-12-31 23:59:58..2017-01-01 00:00:02)
    let boundary_dates = [
        (2025, 1, 1, 0, 0, 0),
        (2025, 1, 1, 12, 0, 0),
        (2025, 1, 1, 23, 59, 59),
        (2016, 12, 31, 23, 59, 58),
        (2016, 12, 31, 23, 59, 59),
        (2017, 1, 1, 0, 0, 0),
        (2017, 1, 1, 0, 0, 1),
    ];
    let boundary_samples: Vec<Value> = boundary_dates
        .iter()
        .map(|&(y, mo, d, hr, mi, se)| {
            let us = UtcInstant::from_utc(y, mo, d, hr, mi, se, 0)
                .unwrap()
                .unix_microseconds();
            let ts_civil = TimeScales::from_utc(y, mo, d, hr, mi, se as f64).unwrap();
            let ts_unix = UtcInstant::from_unix_microseconds(us)
                .try_time_scales()
                .unwrap();
            assert_eq!(ts_civil.jd_tt.to_bits(), ts_unix.jd_tt.to_bits());
            assert_eq!(ts_civil.jd_ut1.to_bits(), ts_unix.jd_ut1.to_bits());
            let eci = sun_moon_eci_at(&ts_civil).unwrap();
            let ecef = sun_moon_ecef(&ts_civil).unwrap();
            json!({
                "unix_us": us,
                "sun_eci": hv(&eci.sun),
                "moon_eci": hv(&eci.moon),
                "sun_ecef": hv(&ecef.sun),
                "moon_ecef": hv(&ecef.moon)
            })
        })
        .collect();

    let doc = json!({
        "source": source(ctx, "time_formats_47"),
        "time_scales_tt_split": {
            "canonical": encode_ts_json(ts_canon),
            "cancelling": encode_ts_json(ts_cancel),
            "validated_permissive": {
                "time_scales": encode_ts_json(ts_val_perm.value),
                "degraded": ts_val_perm.degraded.map(|d| format!("{d:?}"))
            }
        },
        "iso8601": {
            "constants": [
                ISO8601_GUARANTEED_FRACTIONAL_DIGITS,
                ISO8601_LEAP_SECOND_GUARANTEED_FRACTIONAL_DIGITS,
                ISO8601_MAX_FIXED_FRACTIONAL_DIGITS
            ],
            "leap_offset": {
                "scale": dt_leap_offset.scale.abbrev(),
                "year": dt_leap_offset.year,
                "month": dt_leap_offset.month,
                "day": dt_leap_offset.day,
                "hour": dt_leap_offset.hour,
                "minute": dt_leap_offset.minute,
                "second": dt_leap_offset.second,
                "attosecond": dt_leap_offset.attosecond,
                "offset_minutes": dt_leap_offset.offset_minutes,
                "was_ordinal": dt_leap_offset.was_ordinal,
                "was_end_of_day": dt_leap_offset.was_end_of_day,
                "day_of_year": dt_leap_offset.day_of_year(),
                "instant": encode_instant_json(dt_leap_offset.to_instant()),
                "time_scales": encode_ts_json(ts_leap_offset)
            },
            "ordinal_24h": {
                "year": dt_ordinal.year,
                "month": dt_ordinal.month,
                "day": dt_ordinal.day,
                "hour": dt_ordinal.hour,
                "was_ordinal": dt_ordinal.was_ordinal,
                "was_end_of_day": dt_ordinal.was_end_of_day,
                "day_of_year": dt_ordinal.day_of_year(),
                "instant": encode_instant_json(dt_ordinal.to_instant()),
                "fmt_tt_full": fmt_tt_full
            },
            "rfc3339": {
                "instant": encode_instant_json(dt_rfc.to_instant()),
                "fmt_fixed_6": fmt_fixed_6,
                "fmt_full": fmt_full,
                "fmt_ord_space_nosuffix": fmt_ord_space_nosuffix
            },
            "year_0000": encode_instant_json(inst_y0),
            "year_9999": encode_instant_json(inst_y9999),
            "errors": iso_errors
        },
        "gps_coord": {
            "constants": [h(GPS_EPOCH_JD), GPS_EPOCH_MJD, GPS_EPOCH_JDN],
            "seconds_inst": encode_instant_json(gps_sec_inst),
            "seconds_back": [gps_sec_back.scale.abbrev(), gps_sec_back.whole_s, h(gps_sec_back.frac_s)],
            "seconds_f64": h(gps_sec_f64),
            "seconds_from_f": [gps_sec_from_f.scale.abbrev(), gps_sec_from_f.whole_s, h(gps_sec_from_f.frac_s)],
            "inst_from_f": encode_instant_json(inst_from_f),
            "f_from_inst": h(f_from_inst),
            "days_inst": encode_instant_json(gps_days_inst),
            "days_back": [gps_days_back.scale.abbrev(), gps_days_back.days, h(gps_days_back.fraction)],
            "days_f64": h(gps_days.to_days()),
            "mjd_inst": encode_instant_json(mjd_inst),
            "mjd_back": [mjd_back.scale.abbrev(), h(mjd_back.mjd_whole), h(mjd_back.fraction)],
            "mjd_f64": h(mjd_split.to_mjd())
        },
        "ccsds": {
            "constants": [CCSDS_EPOCH_MJD, h(CCSDS_EPOCH_JD), CCSDS_AGENCY_1950_EPOCH_MJD],
            "cds_leap": {
                "days": cds_leap.days,
                "millis_of_day": cds_leap.millis_of_day,
                "p_field_byte": cds_leap.p_field_byte(),
                "epoch_mjd": cds_leap.epoch_mjd(),
                "wire_hex": bytes_hex(&cds_leap_wire),
                "no_p_hex": bytes_hex(&cds_leap_no_p),
                "instant": encode_instant_json(cds_leap_inst)
            },
            "cds_agency": {
                "p_field_byte": cds_agency.p_field_byte(),
                "t_field_len": cds_p_decoded.t_field_len(),
                "wire_hex": bytes_hex(&cds_agency_wire),
                "instant": encode_instant_json(cds_agency_inst)
            },
            "cuc_std": {
                "coarse_seconds": cuc_std.coarse_seconds,
                "fine_fraction": cuc_std.fine_fraction.to_string(),
                "wire_hex": bytes_hex(&cuc_std_wire),
                "no_p_hex": bytes_hex(&cuc_std_no_p),
                "instant": encode_instant_json(cuc_std_inst)
            },
            "cuc_ext": {
                "p_bytes_hex": bytes_hex(&cuc_ext_p_bytes),
                "t_field_len": cuc_ext_p.t_field_len(),
                "wire_hex": bytes_hex(&cuc_ext_wire),
                "instant": encode_instant_json(cuc_ext_inst)
            }
        },
        "unix_micros_audit": {
            "day_start_us": day_start_us,
            "full_day_eci_fnv1a": full_day_eci_hash.to_string(),
            "full_day_ecef_fnv1a": full_day_ecef_hash.to_string(),
            "boundary_samples": boundary_samples
        }
    });

    write(&goldens_dir(ctx), "time_formats_47.json", &doc);
}

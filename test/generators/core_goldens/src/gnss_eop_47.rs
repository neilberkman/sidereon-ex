//! Core-reference goldens for 4.7 NMEA extensions, GNSS almanacs, IGS ERP,
//! EOP/leap-second parsers, loaded time tables, and Earth-orientation data catalog.

use serde_json::json;
use sidereon_core::astro::frames::iau2006::Iau2006Rotation;
use sidereon_core::astro::frames::transforms::{
    gcrs_to_itrs_compute, gcrs_to_itrs_matrix, gcrs_to_topocentric_compute,
    greenwich_mean_sidereal_time_radians, itrs_to_gcrs_compute, teme_to_gcrs_compute,
    with_ut1_validity, GeodeticStationKm, TemeStateKm,
};
use sidereon_core::astro::frames::{
    EarthOrientationProvider, PolarMotionSeriesEarthOrientationProvider,
};
use sidereon_core::astro::time::eop::{
    parse_eop_14_c04, parse_eop_20_c04, parse_finals2000a, parse_finals_iau1980,
    parse_iers_leap_second_dat, parse_leap_seconds_list, parse_tai_utc_dat, C04ConversionOptions,
    FinalsConversionOptions, FinalsValueSource, MissingFieldPolicy,
};
use sidereon_core::astro::time::model::{Instant, InstantRepr, TimeScale};
use sidereon_core::astro::time::scales::{TimeScales, TimeTables};
use sidereon_core::astro::time::{DegradeReason, ValidityMode};
use sidereon_core::data::{
    earth_orientation_archive_url, earth_orientation_cache_relpath, earth_orientation_filename,
    EarthOrientationProduct,
};
use sidereon_core::gnss_almanac::{
    resolve_week_rollover, AlmanacFormat, AlmanacParseOptions, AlmanacRecord, AlmanacWriteOptions,
    GnssAlmanac, GpsAlmanacHealth, QzssAlmanacHealth,
};
use sidereon_core::igs_erp::{
    lunisolar_fundamental_arguments, zonal_tide_ut1r_correction, zonal_tide_ut1s_correction,
    ErpError, ErpEvalOptions, ErpOutOfRangePolicy, ErpZonalTidePolicy, IgsErpFile,
};
use sidereon_core::nmea::{
    parse_messages_str, write_gns, write_gst, write_hdt, write_proprietary, write_rot, write_ths,
    write_vtg, Gns, GnsMode, Gst, Hdt, NmeaTalker, NmeaTime, ProprietarySentence, RmcStatus, Rot,
    Ths, ThsMode, Vtg,
};
use sidereon_core::{GnssSatelliteId, GnssSystem};

use super::{goldens_dir, h, hv, source, write, Context};

fn hex_mat3(m: [[f64; 3]; 3]) -> Vec<Vec<String>> {
    m.iter().map(|row| hv(row)).collect()
}

fn hex_tuple3(t: (f64, f64, f64)) -> Vec<String> {
    hv(&[t.0, t.1, t.2])
}

fn finals_source_str(s: FinalsValueSource) -> &'static str {
    match s {
        FinalsValueSource::BulletinB => "bulletin_b",
        FinalsValueSource::BulletinAFinal => "bulletin_a_final",
        FinalsValueSource::BulletinAPredicted => "bulletin_a_predicted",
        other => panic!("unexpected FinalsValueSource: {other:?}"),
    }
}

fn shift_instant_seconds(instant: Instant, dt_s: i128) -> (Instant, i128) {
    match instant.repr {
        InstantRepr::Nanos(ns) => {
            let shifted = ns + dt_s * 1_000_000_000;
            (Instant::from_nanos(instant.scale, shifted), shifted)
        }
        InstantRepr::JulianDate(_) => panic!("expected nanos instant from toa_instant"),
    }
}

pub(crate) fn write_goldens(ctx: &Context) {
    // 1. NMEA 4.7
    let nmea_text = std::fs::read_to_string(ctx.fixtures.join("nmea/gpsd_325_excerpt.nmea"))
        .expect("read gpsd_325_excerpt.nmea");
    let parsed_nmea = parse_messages_str(&nmea_text);

    let mut gns = Gns::new();
    gns.mode_indicator = vec![GnsMode::NoFix; 6];
    gns.satellites_used = Some(0);
    let gns_line = write_gns(NmeaTalker::Combined, &gns).expect("write_gns");
    let hdt_line = write_hdt(
        NmeaTalker::System(GnssSystem::Gps),
        &Hdt::new(Some(274.07)).unwrap(),
    )
    .expect("write_hdt");
    let ths_line = write_ths(
        NmeaTalker::Combined,
        &Ths::new(Some(244.28), Some(ThsMode::Autonomous)).unwrap(),
    )
    .expect("write_ths");
    let rot_line = write_rot(
        NmeaTalker::Other(*b"AP"),
        &Rot::new(Some(0.013), Some(RmcStatus::Valid)).unwrap(),
    )
    .expect("write_rot");
    let vtg_line = write_vtg(
        NmeaTalker::System(GnssSystem::Gps),
        &Vtg {
            course_true_deg: Some(140.88),
            course_magnetic_deg: None,
            speed_kn: Some(8.04),
            speed_kmh: Some(14.89),
            faa_mode: Some('D'),
        },
    )
    .expect("write_vtg");
    let gst_line = write_gst(
        NmeaTalker::Combined,
        &Gst {
            time: Some(NmeaTime::parse("181141.00").unwrap()),
            rms_range_residual_m: Some(46.0),
            semi_major_error_m: None,
            semi_minor_error_m: None,
            orientation_deg: None,
            latitude_sigma_m: Some(4.7),
            longitude_sigma_m: Some(1.9),
            altitude_sigma_m: Some(5.3),
        },
    )
    .expect("write_gst");
    let prop_cs =
        write_proprietary(&ProprietarySentence::new("PUBX", vec!["00".to_string()]).unwrap())
            .expect("write_proprietary checksummed");
    let prop_nocs = write_proprietary(
        &ProprietarySentence::without_checksum("PSRFEPE", vec!["12.5".to_string()]).unwrap(),
    )
    .expect("write_proprietary checksumless");

    // 2. GNSS Almanac
    let sem_text = std::fs::read_to_string(ctx.fixtures.join("gnss_almanac/navcen_2026_w402.al3"))
        .expect("read navcen_2026_w402.al3");
    let yuma_text = std::fs::read_to_string(ctx.fixtures.join("gnss_almanac/navcen_2026_w402.alm"))
        .expect("read navcen_2026_w402.alm");
    let qzss_text = std::fs::read_to_string(ctx.fixtures.join("gnss_almanac/qzss_q2024155.alm"))
        .expect("read qzss_q2024155.alm");

    let sem =
        GnssAlmanac::parse_sem_with_reference_week(&sem_text, 2400, AlmanacParseOptions::default())
            .expect("parse sem");
    let yuma = GnssAlmanac::parse_yuma_with_reference_week(
        &yuma_text,
        2400,
        AlmanacParseOptions::default(),
    )
    .expect("parse yuma");
    let qzss = GnssAlmanac::parse_yuma_with_reference_week(
        &qzss_text,
        2317,
        AlmanacParseOptions::default().with_default_system(GnssSystem::Qzss),
    )
    .expect("parse qzss");

    let sem0 = &sem.records[0];
    let sem_toa = sem0.toa_instant().expect("sem toa");
    let (sem_query, sem_query_ns) = shift_instant_seconds(sem_toa, 3600);
    let sem_state = sem0.satellite_state_at(sem_query).expect("sem state");

    let yuma0 = &yuma.records[0];
    let yuma_toa = yuma0.toa_instant().expect("yuma toa");
    let (yuma_query, yuma_query_ns) = shift_instant_seconds(yuma_toa, 3600);
    let yuma_state = yuma0.satellite_state_at(yuma_query).expect("yuma state");

    let qzss0 = &qzss.records[0];
    let qzss_toa = qzss0.toa_instant().expect("qzss toa");
    let (qzss_query, qzss_query_ns) = shift_instant_seconds(qzss_toa, 3600);
    let qzss_state = qzss0.satellite_state_at(qzss_query).expect("qzss state");

    // Instant-based parsing, writing (modulo 1024 true/false), and programmatic construction.
    let ref_instant = Instant::from_utc_civil(2026, 12, 19, 0, 0, 0.0).unwrap();
    let sem_inst = GnssAlmanac::parse_sem(&sem_text, ref_instant).expect("parse_sem instant");
    let yuma_inst = GnssAlmanac::parse_yuma(&yuma_text, ref_instant).expect("parse_yuma instant");
    let sem_inst_rec = sem_inst
        .record(GnssSatelliteId::new(GnssSystem::Gps, 1).unwrap())
        .expect("G01 in sem_inst");
    let sem_inst_toa = sem_inst_rec.toa_instant().unwrap();
    let (sem_inst_query, sem_inst_query_ns) = shift_instant_seconds(sem_inst_toa, 3600);
    let sem_inst_pos = sem_inst_rec.position_ecef_at(sem_inst_query).unwrap();

    let mut write_full_week = AlmanacWriteOptions::default();
    write_full_week.week_modulo_1024 = false;
    let sem_text_mod = sem.to_sem("TEST.ALM").expect("to_sem mod");
    let sem_text_full = sem
        .to_sem_with_options("TEST.ALM", write_full_week)
        .expect("to_sem full");
    let yuma_text_mod = yuma.to_yuma().expect("to_yuma mod");
    let yuma_text_full = yuma
        .to_yuma_with_options(write_full_week)
        .expect("to_yuma full");

    let mut custom_rec = AlmanacRecord::new(
        GnssSatelliteId::new(GnssSystem::Gps, 7).unwrap(),
        2450,
        147_456.0,
    )
    .unwrap()
    .with_sem_metadata(63, 2, 11);
    custom_rec.eccentricity = 2.42519378662109e-3;
    custom_rec.inclination_rad = 0.955;
    custom_rec.omega_dot_rad_s = -8.0e-9;
    custom_rec.sqrt_a_m_sqrt = 5153.669921875;
    custom_rec.omega0_rad = -2.128;
    custom_rec.argument_of_perigee_rad = 0.156;
    custom_rec.mean_anomaly_rad = -1.413;
    custom_rec.af0_s = 1.0e-4;
    custom_rec.af1_s_s = -7.2e-12;
    let custom_alm =
        GnssAlmanac::new(AlmanacFormat::Sem, vec![custom_rec]).with_title("CUSTOM.ALM");
    let custom_found = custom_alm
        .record(GnssSatelliteId::new(GnssSystem::Gps, 7).unwrap())
        .expect("custom G07");
    let custom_toa = custom_found.toa_instant().unwrap();
    let (custom_query, custom_query_ns) = shift_instant_seconds(custom_toa, 3600);
    let custom_pos = custom_found.position_ecef_at(custom_query).unwrap();
    let custom_sem_mod = custom_alm.to_sem("CUSTOM.ALM").unwrap();
    let custom_sem_full = custom_alm
        .to_sem_with_options("CUSTOM.ALM", write_full_week)
        .unwrap();
    let custom_yuma_mod = custom_alm.to_yuma().unwrap();
    let custom_yuma_full = custom_alm.to_yuma_with_options(write_full_week).unwrap();

    // 3. IGS ERP
    let t_jc = 0.24_f64;
    let fa = lunisolar_fundamental_arguments(t_jc).expect("fa");
    let ut1r = zonal_tide_ut1r_correction(t_jc).expect("ut1r");
    let ut1s = zonal_tide_ut1s_correction(t_jc).expect("ut1s");

    let igs_bytes = std::fs::read(
        ctx.fixtures
            .join("igs_erp/IGS0OPSFIN_20240350000_07D_01D_ERP.ERP"),
    )
    .expect("read IGS ERP");
    let cod_bytes = std::fs::read(
        ctx.fixtures
            .join("igs_erp/COD0OPSFIN_20240350000_01D_01D_ERP.ERP"),
    )
    .expect("read COD ERP");
    let ut1r_bytes =
        std::fs::read(ctx.fixtures.join("igs_erp/made_up_ut1r_10007.erp")).expect("read UT1R ERP");
    let gfz_bytes = std::fs::read(
        ctx.fixtures
            .join("igs_erp/GFZ0OPSFIN_20240350000_07D_01D_ERP.ERP"),
    )
    .expect("read GFZ ERP");

    let igs_erp = IgsErpFile::parse_bytes(&igs_bytes).expect("parse IGS ERP");
    let cod_erp = IgsErpFile::parse_bytes(&cod_bytes).expect("parse COD ERP");
    let ut1r_erp = IgsErpFile::parse_bytes(&ut1r_bytes).expect("parse UT1R ERP");
    let gfz_erp = IgsErpFile::parse_bytes(&gfz_bytes).expect("parse GFZ ERP");

    assert!(ut1r_erp.has_zonal_tides_removed());
    let ut1r_eval_mjd = ut1r_erp.records[0].mjd_utc + 0.25;
    assert!(matches!(
        ut1r_erp.evaluate_at_utc_mjd(ut1r_eval_mjd, ErpEvalOptions::new()),
        Err(ErpError::ZonalTidesRemoved { .. })
    ));
    assert!(matches!(
        ut1r_erp.to_iers2010_eop_samples(ErpZonalTidePolicy::RefuseRegularized),
        Err(ErpError::ZonalTidesRemoved { .. })
    ));
    assert!(matches!(
        ut1r_erp.to_iers2010_provider(ErpZonalTidePolicy::RefuseRegularized),
        Err(ErpError::ZonalTidesRemoved { .. })
    ));
    let ut1r_restored = ut1r_erp
        .restore_zonal_tides()
        .expect("restore UT1R zonal tides");
    assert!(!ut1r_restored.has_zonal_tides_removed());
    assert_ne!(
        ut1r_erp.records[0].ut1_s.to_bits(),
        ut1r_restored.records[0].ut1_s.to_bits()
    );
    assert_ne!(
        ut1r_erp.records[0].lod_s_d.to_bits(),
        ut1r_restored.records[0].lod_s_d.to_bits()
    );
    let ut1r_val = ut1r_erp
        .evaluate_at_utc_mjd(
            ut1r_eval_mjd,
            ErpEvalOptions::new().with_zonal_tide_policy(ErpZonalTidePolicy::RestoreIers2010),
        )
        .expect("eval UT1R restored");
    assert!(ut1r_val.zonal_tides_restored);
    let ut1r_samples = ut1r_erp
        .to_iers2010_eop_samples(ErpZonalTidePolicy::RestoreIers2010)
        .expect("UT1R samples");
    let ut1r_provider = ut1r_erp
        .to_iers2010_provider_with_policy(
            ErpZonalTidePolicy::RestoreIers2010,
            MissingFieldPolicy::Zero,
        )
        .expect("UT1R provider");
    let ut1r_ori = ut1r_provider
        .orientation_at_utc_mjd(ut1r_samples[0].mjd_utc, 21_600.0)
        .expect("UT1R ori");

    assert!(!gfz_erp.has_zonal_tides_removed());
    let gfz_epoch = Instant::from_utc_civil(2024, 2, 6, 18, 0, 0.0).unwrap();
    let gfz_val = gfz_erp.evaluate(gfz_epoch).expect("gfz evaluate");
    let gfz_oob_epoch = Instant::from_utc_civil(2024, 2, 20, 0, 0, 0.0).unwrap();
    assert!(matches!(
        gfz_erp.evaluate(gfz_oob_epoch),
        Err(ErpError::OutOfCoverage { .. })
    ));
    let gfz_extrap = gfz_erp
        .evaluate_with_options(gfz_oob_epoch, ErpEvalOptions::rtklib_compatible())
        .expect("gfz extrapolate");
    assert!(gfz_extrap.extrapolated);

    let igs_eval_mjd = igs_erp.records[0].mjd_utc + 0.25;
    let igs_val = igs_erp
        .evaluate_at_utc_mjd(
            igs_eval_mjd,
            ErpEvalOptions::new()
                .with_zonal_tide_policy(ErpZonalTidePolicy::RestoreIers2010)
                .with_out_of_range_policy(ErpOutOfRangePolicy::Strict),
        )
        .expect("eval igs erp");
    let igs_restored = igs_erp.restore_zonal_tides().expect("restore zonal tides");
    let igs_samples = igs_erp
        .to_iers2010_eop_samples(ErpZonalTidePolicy::RestoreIers2010)
        .expect("igs samples");
    let igs_pm = igs_erp.to_polar_motion_samples().expect("igs pm");

    // 4. EOP & TimeTables
    let finals_bytes = std::fs::read(ctx.fixtures.join("eop/finals2000A_all_excerpt.txt"))
        .expect("read finals2000A");
    let finals_iau1980_bytes = std::fs::read(ctx.fixtures.join("eop/finals_iau1980_excerpt.txt"))
        .expect("read finals iau1980");
    let c04_20_bytes =
        std::fs::read(ctx.fixtures.join("eop/eopc04_20_excerpt.txt")).expect("read c04 20");
    let c04_14_bytes =
        std::fs::read(ctx.fixtures.join("eop/eopc04_14_iau2000_excerpt.txt")).expect("read c04 14");
    let leap_list_bytes =
        std::fs::read(ctx.fixtures.join("eop/iers_leap-seconds.list")).expect("read leap list");
    let leap_dat_bytes =
        std::fs::read(ctx.fixtures.join("eop/Leap_Second.dat")).expect("read Leap_Second.dat");
    let tai_utc_bytes =
        std::fs::read(ctx.fixtures.join("eop/tai-utc.dat")).expect("read tai-utc.dat");

    let finals = parse_finals2000a(&finals_bytes).expect("parse finals2000A");
    let finals_1980 = parse_finals_iau1980(&finals_iau1980_bytes).expect("parse finals1980");
    let c04_20 = parse_eop_20_c04(&c04_20_bytes).expect("parse c04 20");
    let c04_14 = parse_eop_14_c04(&c04_14_bytes).expect("parse c04 14");
    let leap_list = parse_leap_seconds_list(&leap_list_bytes).expect("parse leap list");
    let leap_dat = parse_iers_leap_second_dat(&leap_dat_bytes).expect("parse leap dat");
    let tai_utc = parse_tai_utc_dat(&tai_utc_bytes).expect("parse tai-utc.dat");

    let leap_entries = leap_list.to_leap_second_entries();
    let finals_opts = FinalsConversionOptions::new();
    let ut1_entries = finals.to_ut1_entries(&finals_opts);
    let tables = TimeTables::new(&leap_entries, &ut1_entries).expect("TimeTables::new");

    let mid_row = &finals.rows[finals.rows.len() / 2];
    let ts_val = TimeScales::from_utc_validated_with_tables(
        mid_row.year,
        i32::from(mid_row.month),
        i32::from(mid_row.day),
        6,
        30,
        15.0,
        ValidityMode::Strict,
        tables,
    )
    .expect("TimeScales with tables");
    let ts_gpst = TimeScales::from_scale_validated_with_tables(
        TimeScale::Gpst,
        mid_row.year,
        i32::from(mid_row.month),
        i32::from(mid_row.day),
        6,
        30,
        15.0,
        ValidityMode::Strict,
        tables,
    )
    .expect("TimeScales GPST with tables");
    let gmst = with_ut1_validity(&ts_val.value, ValidityMode::Strict, |a| {
        greenwich_mean_sidereal_time_radians(a)
    })
    .expect("gmst")
    .value;
    let g2i_mat = with_ut1_validity(&ts_val.value, ValidityMode::Strict, |a| {
        gcrs_to_itrs_matrix(a)
    })
    .expect("g2i_mat")
    .value;
    let gcrs_pos = (6778.137, 1234.5, -2345.6);
    let itrs_pos = with_ut1_validity(&ts_val.value, ValidityMode::Strict, |a| {
        gcrs_to_itrs_compute(gcrs_pos.0, gcrs_pos.1, gcrs_pos.2, a, false)
    })
    .expect("gcrs_to_itrs")
    .value;
    let gcrs_rt = with_ut1_validity(&ts_val.value, ValidityMode::Strict, |a| {
        itrs_to_gcrs_compute(itrs_pos.0, itrs_pos.1, itrs_pos.2, a)
    })
    .expect("itrs_to_gcrs")
    .value;
    let teme_state = TemeStateKm {
        position_km: [5094.1801621, 6127.6446595, 6380.3445327],
        velocity_km_s: [-4.746131487, 0.785818041, 5.531931288],
    };
    let teme_gcrs = with_ut1_validity(&ts_val.value, ValidityMode::Strict, |a| {
        teme_to_gcrs_compute(&teme_state, a, false)
    })
    .expect("teme_to_gcrs")
    .value;
    let topo_station = GeodeticStationKm {
        latitude_deg: 40.0,
        longitude_deg: -105.0,
        altitude_km: 1.655,
    };
    let topo_look = with_ut1_validity(&ts_val.value, ValidityMode::Strict, |a| {
        gcrs_to_topocentric_compute(
            [gcrs_pos.0, gcrs_pos.1, gcrs_pos.2],
            &topo_station,
            a,
            false,
        )
    })
    .expect("gcrs_to_topocentric")
    .value;

    // Out-of-coverage table-backed time & frame evaluation (strict refused vs permissive degraded)
    assert!(TimeScales::from_utc_validated_with_tables(
        2035,
        1,
        1,
        0,
        0,
        0.0,
        ValidityMode::Strict,
        tables,
    )
    .is_err());
    let ts_oob_perm = TimeScales::from_utc_validated_with_tables(
        2035,
        1,
        1,
        0,
        0,
        0.0,
        ValidityMode::Permissive,
        tables,
    )
    .expect("permissive oob");
    assert_eq!(ts_oob_perm.degraded, Some(DegradeReason::AfterCoverage));
    let itrs_oob_perm = with_ut1_validity(&ts_oob_perm.value, ValidityMode::Permissive, |a| {
        gcrs_to_itrs_compute(gcrs_pos.0, gcrs_pos.1, gcrs_pos.2, a, false)
    })
    .expect("permissive gcrs_to_itrs")
    .value;

    let iers_provider = finals
        .to_iers2010_provider_with_leap_seconds(leap_entries.clone(), &finals_opts)
        .expect("finals iers2010 provider");
    let iers_ori = iers_provider
        .orientation_at_utc_mjd(mid_row.mjd_utc, 21_600.0)
        .expect("iers ori");

    let pm_provider = finals
        .to_polar_motion_provider(leap_entries.clone(), &finals_opts)
        .expect("finals pm provider");
    let pm_samples = finals
        .to_polar_motion_samples(&leap_entries, &finals_opts)
        .expect("finals pm samples");
    let pm_epoch = 0.5 * (pm_samples[0].epoch_tdb_seconds + pm_samples[1].epoch_tdb_seconds);
    let pm_interp = pm_provider
        .polar_motion_at_tdb_seconds(pm_epoch)
        .expect("pm interp");
    let pm_ori = pm_provider
        .orientation_at_tdb_seconds(pm_epoch)
        .expect("pm ori");
    let pm_direct_provider = PolarMotionSeriesEarthOrientationProvider::new(pm_samples.clone())
        .expect("pm new")
        .with_validity(ValidityMode::Permissive)
        .with_time_tables(leap_entries.clone(), ut1_entries.clone())
        .expect("pm with_time_tables");
    let pm_direct_ori = pm_direct_provider
        .orientation_at_tdb_seconds(pm_epoch)
        .expect("pm direct ori");
    let handle_test_itrf = [6_378_137.0, 100_000.0, -200_000.0];
    let pm_handle_gcrf = pm_ori
        .itrf_to_gcrf_position_m(handle_test_itrf)
        .expect("pm handle gcrf");

    // Finals row_at & resolved_row (Bulletin B vs Bulletin A)
    let resolved_idx = finals
        .rows
        .iter()
        .position(|r| r.ut1_utc_b_s.is_some() && r.ut1_utc_a_s.is_some())
        .expect("finals row with both Bulletin A and B");
    let resolved_row = &finals.rows[resolved_idx];
    let resolved_b_ut1 = resolved_row.resolved_ut1_utc_s(true).unwrap();
    let resolved_a_ut1 = resolved_row.resolved_ut1_utc_s(false).unwrap();
    let resolved_b_pm = resolved_row.resolved_polar_motion_arcsec(true).unwrap();
    let resolved_a_pm = resolved_row.resolved_polar_motion_arcsec(false).unwrap();

    let (before_s, after_s) = finals
        .bracket_iers2010_samples(mid_row.mjd_utc, &finals_opts)
        .expect("bracket finals");
    let utc_jd = [2_400_000.5 + f64::from(mid_row.mjd_utc), 0.25];
    let (interp_dut1_builtin, interp_pm_builtin) =
        Iau2006Rotation::interpolate_eop_utc(utc_jd, before_s, after_s)
            .expect("iau2006 interp builtin");
    let (interp_dut1, interp_pm) = Iau2006Rotation::interpolate_eop_utc_with_leap_seconds(
        utc_jd,
        before_s,
        after_s,
        &leap_entries,
    )
    .expect("iau2006 interp");
    let iau_rot =
        Iau2006Rotation::from_utc_with_leap_seconds(utc_jd, before_s, after_s, &leap_entries)
            .expect("iau2006 from_utc");

    let c04_opts = C04ConversionOptions::new();
    let c04_samples = c04_20.to_iers2010_samples(&c04_opts).expect("c04 samples");
    let c04_ut1 = c04_20.to_ut1_entries().expect("c04 ut1");
    let c04_mid = &c04_20.rows[c04_20.rows.len() / 2];
    let c04_iers_builtin = c04_20
        .to_iers2010_provider(&c04_opts)
        .expect("c04 iers provider");
    let c04_iers_leaps = c04_20
        .to_iers2010_provider_with_leap_seconds(leap_entries.clone(), &c04_opts)
        .expect("c04 iers provider with leaps");
    let c04_iers_ori_builtin = c04_iers_builtin
        .orientation_at_utc_mjd(c04_mid.mjd_utc, 21_600.0)
        .expect("c04 ori builtin");
    let c04_iers_ori_leaps = c04_iers_leaps
        .orientation_at_utc_mjd(c04_mid.mjd_utc, 21_600.0)
        .expect("c04 ori leaps");
    let c04_pm_samples = c04_20
        .to_polar_motion_samples(&leap_entries)
        .expect("c04 pm samples");
    let c04_pm_provider = c04_20
        .to_polar_motion_provider(leap_entries.clone())
        .expect("c04 pm provider");
    let c04_pm_epoch =
        0.5 * (c04_pm_samples[0].epoch_tdb_seconds + c04_pm_samples[1].epoch_tdb_seconds);
    let c04_pm_ori = c04_pm_provider
        .orientation_at_tdb_seconds(c04_pm_epoch)
        .expect("c04 pm ori");
    let (c04_before, c04_after) = c04_20
        .bracket_iers2010_samples(c04_mid.mjd_utc, &c04_opts)
        .expect("c04 bracket");

    let expired_bytes = std::fs::read(ctx.fixtures.join("eop/nist_leap-seconds_expired.list"))
        .expect("read expired leap list");
    let expired_leap = parse_leap_seconds_list(&expired_bytes).expect("parse expired leap");
    let leap_table_meta = leap_list.leap_second_table();

    let eop_products = [
        EarthOrientationProduct::Finals2000AAll,
        EarthOrientationProduct::Finals2000ADaily,
        EarthOrientationProduct::FinalsAll,
        EarthOrientationProduct::Eop20C04,
        EarthOrientationProduct::Eop14C04,
        EarthOrientationProduct::IersLeapSecondsList,
        EarthOrientationProduct::IanaLeapSecondsList,
        EarthOrientationProduct::IersLeapSecondDat,
        EarthOrientationProduct::UsnoTaiUtcDat,
    ];
    let catalog_entries: Vec<_> = eop_products
        .iter()
        .map(|p| {
            json!({
                "code": p.code(),
                "filename": earth_orientation_filename(*p),
                "archive_url": earth_orientation_archive_url(*p),
                "cache_relpath": earth_orientation_cache_relpath(*p),
            })
        })
        .collect();

    let nmea_json = json!({
        "gpsd_message_count": parsed_nmea.value.messages.len(),
        "gpsd_skip_count": parsed_nmea.diagnostics.skips.len(),
        "gpsd_warning_count": parsed_nmea.diagnostics.warnings.len(),
        "write_gns": gns_line,
        "write_hdt": hdt_line,
        "write_ths": ths_line,
        "write_rot": rot_line,
        "write_vtg": vtg_line,
        "write_gst": gst_line,
        "write_proprietary_checksummed": prop_cs,
        "write_proprietary_checksumless": prop_nocs,
    });
    let gnss_almanac_json = json!({
        "rollover_example": resolve_week_rollover(402, 2400, 1024),
        "gps_health_0": {
            "all_ok": GpsAlmanacHealth::decode(0).all_ok,
            "satellite_absent": GpsAlmanacHealth::decode(0).satellite_absent
        },
        "qzss_health_0": {
            "l1ca_healthy": QzssAlmanacHealth::decode(0).l1ca_healthy,
            "any_signal_healthy": QzssAlmanacHealth::decode(0).any_signal_healthy()
        },
        "sem": {
            "record_count": sem.records.len(),
            "first_satellite": sem0.satellite.to_string(),
            "first_week": sem0.week,
            "first_toa_s": h(sem0.toa_s),
            "query_scale": sem_query.scale.abbrev(),
            "query_nanos": sem_query_ns.to_string(),
            "position_ecef_m": hv(&sem_state.position_ecef_m.as_array()),
            "clock_bias_s": h(sem_state.clock_bias_s),
            "tk_s": h(sem_state.tk_s),
        },
        "yuma": {
            "record_count": yuma.records.len(),
            "first_satellite": yuma0.satellite.to_string(),
            "first_week": yuma0.week,
            "query_scale": yuma_query.scale.abbrev(),
            "query_nanos": yuma_query_ns.to_string(),
            "position_ecef_m": hv(&yuma_state.position_ecef_m.as_array()),
            "clock_bias_s": h(yuma_state.clock_bias_s),
            "tk_s": h(yuma_state.tk_s),
        },
        "qzss": {
            "record_count": qzss.records.len(),
            "first_satellite": qzss0.satellite.to_string(),
            "first_week": qzss0.week,
            "query_scale": qzss_query.scale.abbrev(),
            "query_nanos": qzss_query_ns.to_string(),
            "position_ecef_m": hv(&qzss_state.position_ecef_m.as_array()),
            "clock_bias_s": h(qzss_state.clock_bias_s),
            "tk_s": h(qzss_state.tk_s),
        },
        "instant_parse": {
            "ref_utc": [2026, 12, 19, 0, 0, 0],
            "sem_record_count": sem_inst.records.len(),
            "sem_g01_week": sem_inst_rec.week,
            "yuma_record_count": yuma_inst.records.len(),
            "yuma_first_week": yuma_inst.records[0].week,
            "query_scale": sem_inst_query.scale.abbrev(),
            "query_nanos": sem_inst_query_ns.to_string(),
            "g01_position_ecef_m": hv(&sem_inst_pos.as_array()),
        },
        "writers": {
            "sem_mod": sem_text_mod,
            "sem_full": sem_text_full,
            "yuma_mod": yuma_text_mod,
            "yuma_full": yuma_text_full,
        },
        "programmatic": {
            "query_scale": custom_query.scale.abbrev(),
            "query_nanos": custom_query_ns.to_string(),
            "position_ecef_m": hv(&custom_pos.as_array()),
            "sem_mod": custom_sem_mod,
            "sem_full": custom_sem_full,
            "yuma_mod": custom_yuma_mod,
            "yuma_full": custom_yuma_full,
        }
    });
    let igs_erp_json = json!({
        "t_jc": h(t_jc),
        "fundamental_arguments": hv(&fa),
        "ut1r": {
            "dut1_s": h(ut1r.dut1_s),
            "dlod_s_d": h(ut1r.dlod_s_d),
            "domega_rad_s": h(ut1r.domega_rad_s),
        },
        "ut1s": {
            "dut1_s": h(ut1s.dut1_s),
            "dlod_s_d": h(ut1s.dlod_s_d),
            "domega_rad_s": h(ut1s.domega_rad_s),
        },
        "igs_record_count": igs_erp.records.len(),
        "cod_record_count": cod_erp.records.len(),
        "eval_mjd": h(igs_eval_mjd),
        "eval": {
            "xp_rad": h(igs_val.xp_rad),
            "yp_rad": h(igs_val.yp_rad),
            "ut1_minus_utc_s": h(igs_val.ut1_minus_utc_s),
            "ut1_minus_tai_s": h(igs_val.ut1_minus_tai_s),
            "lod_s_d": h(igs_val.lod_s_d),
        },
        "restored_rec0_ut1_s": h(igs_restored.records[0].ut1_s),
        "iers2010_sample_count": igs_samples.len(),
        "iers2010_sample0_xp_arcsec": h(igs_samples[0].xp_arcsec),
        "iers2010_sample0_ut1_minus_utc_s": h(igs_samples[0].ut1_minus_utc_s),
        "polar_motion_sample_count": igs_pm.len(),
        "polar_motion_sample0_xp_rad": h(igs_pm[0].polar_motion.xp_rad),
        "made_up_ut1r": {
            "record_count": ut1r_erp.records.len(),
            "raw_rec0_ut1_s": h(ut1r_erp.records[0].ut1_s),
            "raw_rec0_lod_s_d": h(ut1r_erp.records[0].lod_s_d),
            "restored_rec0_ut1_s": h(ut1r_restored.records[0].ut1_s),
            "restored_rec0_lod_s_d": h(ut1r_restored.records[0].lod_s_d),
            "eval_mjd": h(ut1r_eval_mjd),
            "eval": {
                "xp_rad": h(ut1r_val.xp_rad),
                "yp_rad": h(ut1r_val.yp_rad),
                "ut1_minus_utc_s": h(ut1r_val.ut1_minus_utc_s),
                "ut1_minus_tai_s": h(ut1r_val.ut1_minus_tai_s),
                "lod_s_d": h(ut1r_val.lod_s_d),
            },
            "sample0_mjd_utc": ut1r_samples[0].mjd_utc,
            "sample0_ut1_minus_utc_s": h(ut1r_samples[0].ut1_minus_utc_s),
            "sample0_lod_s": h(ut1r_samples[0].lod_s),
            "provider_gcrf_to_itrf": hex_mat3(ut1r_ori.gcrf_to_itrf_matrix()),
        },
        "gfz_tai": {
            "record_count": gfz_erp.records.len(),
            "eval_utc": [2024, 2, 6, 18, 0, 0],
            "eval": {
                "xp_rad": h(gfz_val.xp_rad),
                "yp_rad": h(gfz_val.yp_rad),
                "ut1_minus_utc_s": h(gfz_val.ut1_minus_utc_s),
                "ut1_minus_tai_s": h(gfz_val.ut1_minus_tai_s),
                "lod_s_d": h(gfz_val.lod_s_d),
            },
            "oob_utc": [2024, 2, 20, 0, 0, 0],
            "extrap": {
                "xp_rad": h(gfz_extrap.xp_rad),
                "yp_rad": h(gfz_extrap.yp_rad),
                "ut1_minus_utc_s": h(gfz_extrap.ut1_minus_utc_s),
                "ut1_minus_tai_s": h(gfz_extrap.ut1_minus_tai_s),
                "lod_s_d": h(gfz_extrap.lod_s_d),
            },
        },
    });
    let eop_c04_json = json!({
        "row0_mjd_utc": c04_20.rows[0].mjd_utc,
        "row0_ut1_utc_s": h(c04_20.rows[0].ut1_utc_s.expect("c04 row0 ut1_utc_s")),
        "mid_mjd_utc": c04_mid.mjd_utc,
        "ut1_entry_count": c04_ut1.len(),
        "ut1_entry0_ut1_utc": h(c04_ut1[0].ut1_utc),
        "iers_ori_builtin_gcrf_to_itrf": hex_mat3(c04_iers_ori_builtin.gcrf_to_itrf_matrix()),
        "iers_ori_leaps_gcrf_to_itrf": hex_mat3(c04_iers_ori_leaps.gcrf_to_itrf_matrix()),
        "pm_sample_count": c04_pm_samples.len(),
        "pm_sample0_xp_rad": h(c04_pm_samples[0].polar_motion.xp_rad),
        "pm_epoch_tdb_s": h(c04_pm_epoch),
        "pm_ori_gcrf_to_itrf": hex_mat3(c04_pm_ori.gcrf_to_itrf_matrix()),
        "bracket_before_mjd": c04_before.mjd_utc,
        "bracket_after_mjd": c04_after.mjd_utc,
        "bracket_before_ut1": h(c04_before.ut1_minus_utc_s),
        "bracket_after_ut1": h(c04_after.ut1_minus_utc_s),
    });
    let eop_json = json!({
        "finals_row_count": finals.rows.len(),
        "finals_1980_row_count": finals_1980.rows.len(),
        "c04_20_row_count": c04_20.rows.len(),
        "c04_14_row_count": c04_14.rows.len(),
        "leap_list_entry_count": leap_list.entries.len(),
        "leap_dat_entry_count": leap_dat.entries.len(),
        "tai_utc_entry_count": tai_utc.entries.len(),
        "tai_utc_1965": h(tai_utc.tai_minus_utc_at_mjd(38761.0).expect("1965 drift")),
        "mid_row": {
            "year": mid_row.year,
            "month": mid_row.month,
            "day": mid_row.day,
            "mjd_utc": mid_row.mjd_utc,
        },
        "time_scales": {
            "jd_whole": h(ts_val.value.jd_whole),
            "ut1_fraction": h(ts_val.value.ut1_fraction),
            "tt_fraction": h(ts_val.value.tt_fraction),
            "tdb_fraction": h(ts_val.value.tdb_fraction),
            "jd_ut1": h(ts_val.value.jd_ut1),
            "jd_tt": h(ts_val.value.jd_tt),
            "jd_tdb": h(ts_val.value.jd_tdb),
        },
        "time_scales_gpst": {
            "jd_whole": h(ts_gpst.value.jd_whole),
            "tt_fraction": h(ts_gpst.value.tt_fraction),
            "ut1_fraction": h(ts_gpst.value.ut1_fraction),
        },
        "oob_permissive": {
            "jd_whole": h(ts_oob_perm.value.jd_whole),
            "ut1_fraction": h(ts_oob_perm.value.ut1_fraction),
            "tt_fraction": h(ts_oob_perm.value.tt_fraction),
            "itrs_pos": hex_tuple3(itrs_oob_perm),
        },
        "gmst_rad": h(gmst),
        "gcrs_to_itrs_matrix": hex_mat3(g2i_mat),
        "itrs_pos": hex_tuple3(itrs_pos),
        "gcrs_roundtrip": hex_tuple3(gcrs_rt),
        "teme_gcrs_pos": hex_tuple3(teme_gcrs.0),
        "teme_gcrs_vel": hex_tuple3(teme_gcrs.1),
        "topocentric_look": hex_tuple3(topo_look),
        "iers_ori_gcrf_to_itrf": hex_mat3(iers_ori.gcrf_to_itrf_matrix()),
        "pm_epoch_tdb_s": h(pm_epoch),
        "pm_interp": [h(pm_interp.xp_rad), h(pm_interp.yp_rad)],
        "pm_ori_gcrf_to_itrf": hex_mat3(pm_ori.gcrf_to_itrf_matrix()),
        "pm_direct_ori_gcrf_to_itrf": hex_mat3(pm_direct_ori.gcrf_to_itrf_matrix()),
        "pm_handle_itrf_input": hv(&handle_test_itrf),
        "pm_handle_gcrf_output": hv(&pm_handle_gcrf),
        "finals_row0_mjd_utc": finals.rows[0].mjd_utc,
        "finals_row0_pm_x_a": finals.rows[0].pm_x_a_arcsec.map(h),
        "finals_resolved": {
            "index": resolved_idx,
            "b_ut1_s": h(resolved_b_ut1.0),
            "b_ut1_source": finals_source_str(resolved_b_ut1.1),
            "a_ut1_s": h(resolved_a_ut1.0),
            "a_ut1_source": finals_source_str(resolved_a_ut1.1),
            "b_pm": hv(&resolved_b_pm.0),
            "b_pm_source": finals_source_str(resolved_b_pm.1),
            "a_pm": hv(&resolved_a_pm.0),
            "a_pm_source": finals_source_str(resolved_a_pm.1),
        },
        "iau2006_interp_builtin_dut1_s": h(interp_dut1_builtin),
        "iau2006_interp_builtin_pm_rad": [h(interp_pm_builtin.xp_rad), h(interp_pm_builtin.yp_rad)],
        "iau2006_interp_dut1_s": h(interp_dut1),
        "iau2006_interp_pm_rad": [h(interp_pm.xp_rad), h(interp_pm.yp_rad)],
        "iau2006_cirs_to_itrs": hex_mat3(*iau_rot.cirs_to_itrs_matrix()),
        "c04_sample0_xp_arcsec": h(c04_samples[0].xp_arcsec),
        "c04": eop_c04_json,
        "leap_second_expired_at_jd_62000": expired_leap.is_expired_at_jd(2_462_000.5),
        "leap_second_table": {
            "source": leap_table_meta.source,
            "first_mjd": leap_table_meta.first_mjd,
            "last_mjd": leap_table_meta.last_mjd,
            "entries": leap_table_meta.entries,
        },
        "catalog": catalog_entries,
    });
    let payload = json!({
        "source": source(ctx, "nmea 4.7, gnss_almanac, igs_erp, eop, time_tables, and earth orientation data"),
        "nmea": nmea_json,
        "gnss_almanac": gnss_almanac_json,
        "igs_erp": igs_erp_json,
        "eop": eop_json,
    });

    let output = goldens_dir(ctx);
    write(&output, "gnss_eop_47.json", &payload);
}

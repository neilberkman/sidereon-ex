use super::{epoch_terms, goldens_dir, gps, h, hv, load_sp3, source, write, Context, F_L1_HZ, MET};
use serde_json::{json, Value};
use sidereon_core::astro::anomaly;
use sidereon_core::astro::passes::{
    find_passes_for_satellite, look_angle_arc, GroundStation, PassFinderOptions, UtcInstant,
};
use sidereon_core::astro::sgp4::{OpsMode, Satellite};
use sidereon_core::astro::time::model::{Instant, TimeScale};
use sidereon_core::astro::tle;
use sidereon_core::atmosphere::ionosphere::{
    ionex_slant_delay_with_policy, klobuchar_native, Ionex, IonexSlantPolicy, KlobucharParams,
};
use sidereon_core::atmosphere::troposphere::{MappingModel, Met};
use sidereon_core::ephemeris::{PreciseEphemerisSamples, StencilExtent};
use sidereon_core::error_metrics::error_ellipse_from_enu_m2;
use sidereon_core::observables::{
    emission_media_batch_at_j2000_s, predict_ranges, EmissionMediaBatchOptions,
    ObservableEphemerisSource, ObservableTroposphereCorrection, PredictOptions, RangePrediction,
    RangePredictionRequest,
};
use sidereon_core::rinex::clock::{ClockEpoch, RinexClock};
use sidereon_core::Wgs84Geodetic;
use trust_region_least_squares::data::{solve_data_problem, BuiltinResidual, DataProblem};

pub(super) fn write_goldens(ctx: &Context) {
    let (_, theta12, theta23, copa) = sidereon_core::astro::iod::hgibbs(
        &[3419.85564, 6019.82602, 2784.60022],
        &[2935.91195, 6326.18324, 2660.59584],
        &[2434.95202, 6597.38674, 2521.52311],
        0.0,
        (60.0 + 16.48) / 86400.0,
        (120.0 + 33.04) / 86400.0,
    )
    .unwrap();
    let kepler = anomaly::solve_kepler(1.0, 0.1).unwrap();
    let true_anomaly = anomaly::mean_to_true(1.0, 0.1).unwrap();
    let variance = 3.25 * 3.25;
    let ellipse = error_ellipse_from_enu_m2([
        [variance, 0.0, 0.0],
        [0.0, variance, 0.0],
        [0.0, 0.0, variance],
    ])
    .unwrap();
    let mut problem = DataProblem::new(
        BuiltinResidual::Linear {
            a: vec![1.0, 2.0, 3.0],
            b: vec![1.0],
            m: 1,
            n: 3,
        },
        vec![0.0; 3],
    );
    problem.ftol = 1e-8;
    problem.xtol = 1e-8;
    problem.gtol = 1e-10;
    let solution = solve_data_problem(&problem).unwrap();
    let w_test = sidereon_core::quality::wtest_noncentrality_components(0.001, 1.0 - 0.80).unwrap();
    let station = GroundStation {
        latitude_deg: 51.5074,
        longitude_deg: -0.1278,
        altitude_m: 11.0,
    };
    let current = satellite(
        "1 25544U 98067A   24354.52609954  .00020888  00000+0  37042-3 0  9992",
        "2 25544  51.6393 213.2584 0006955  37.7614  87.9783 15.49970085486016",
        OpsMode::Afspc,
    );
    let improved = satellite(
        "1 25544U 98067A   18184.80969102  .00001614  00000-0  31745-4 0  9993",
        "2 25544  51.6414 295.8524 0003435 262.6267 204.2868 15.54005638121106",
        OpsMode::Improved,
    );
    let utc = |y, m, d, hour| UtcInstant::from_utc(y, m, d, hour, 0, 0, 0).unwrap();
    let deep_space = |mode| {
        let object = satellite(
            "1 23599U 95029B   06171.76535463  .00085586  12891-6  12956-2 0  2905",
            "2 23599   6.9327   0.2849 5782022 274.4436  25.2425  4.47796565123555",
            mode,
        );
        let equator = GroundStation {
            latitude_deg: 0.0,
            longitude_deg: 0.0,
            altitude_m: 0.0,
        };
        passes(&object, equator, utc(2006, 6, 21, 0), utc(2006, 6, 22, 0))
    };
    let start = utc(2024, 12, 19, 0);
    let value = json!({
        "source": source(ctx, "propagation, estimation, clocks and observables"),
        "kepler": {"anomaly": h(kepler.anomaly), "iterations": kepler.iterations,
            "true": h(true_anomaly), "mean": h(anomaly::true_to_mean(true_anomaly, 0.1).unwrap())},
        "orientation_rad": h(ellipse.orientation_rad),
        "vertical_m": h(sidereon_core::error_metrics::vertical_radius_at(variance, 0.5).unwrap()),
        "w_test": hv(&[w_test.delta0, w_test.lambda0]),
        "parallactic_deg": h(sidereon_core::astro::observation::parallactic_angle_deg(45.0, 45.0, 0.0).unwrap()),
        "geodesy": geodesy(ctx),
        "protection": protection(),
        "ssr": ssr(ctx),
        "tle_fit": tle_fit(ctx),
        "hgibbs_rad": hv(&[theta12, theta23, copa]),
        "underdetermined": {"x": hv(&solution.x), "cost": h(solution.cost), "status": solution.status,
            "fun": hv(&solution.fun), "grad": hv(&solution.grad), "success": solution.success()},
        "passes": passes(&current, station, start, utc(2024,12,19,12)),
        "day": passes(&current, station, start, utc(2024,12,20,0)),
        "improved": passes(&improved, station, utc(2018,7,3,0), utc(2018,7,3,12)),
        "deep_space": {"afspc": deep_space(OpsMode::Afspc), "improved": deep_space(OpsMode::Improved)},
        "clock": clock(ctx),
        "ionosphere": ionosphere(ctx),
        "precise": precise(ctx),
    });
    write(&goldens_dir(ctx), "defaults.json", &value);
}

fn satellite(line1: &str, line2: &str, mode: OpsMode) -> Satellite {
    let elements = tle::parse(line1, line2)
        .unwrap()
        .elements
        .to_element_set()
        .unwrap();
    Satellite::from_elements_with_opsmode(&elements, mode).unwrap()
}

fn geodesy(ctx: &Context) -> Value {
    use sidereon_core::geoid::{
        egm96_undulations_deg, geoid_undulation, geoid_undulations_deg, Egm2008GridSpacing,
        Egm2008RasterWindow, GeoidGrid,
    };
    use sidereon_core::{
        containment_probability_with_options, distance_to_boundary, geodesic_direct,
        geodesic_inverse, Fence, PositionUncertainty, ProbabilityMethod, ProbabilityOptions,
    };

    let row = std::fs::read_to_string(ctx.fixtures.join("geodesic/geodtest_one.dat")).unwrap();
    let values: Vec<f64> = row.split_whitespace().map(|x| x.parse().unwrap()).collect();
    let [lat, lon, az, end_lat, end_lon, _, distance, ..] = values[..] else {
        panic!("incomplete GeodTest record")
    };
    let direct = geodesic_direct(lat, lon, az, distance).unwrap();
    let inverse = geodesic_inverse(lat, lon, end_lat, end_lon).unwrap();

    let points = [(0.0, 0.0), (48.1173, 11.5167), (-33.9, 151.2)];
    let window =
        Egm2008RasterWindow::new(Egm2008GridSpacing::TwoPointFiveMinute, 37.0, -123.0, 25, 25)
            .unwrap();
    let raster = std::fs::read(ctx.fixtures.join("geoid/egm2008_25_norcal_crop.bin")).unwrap();
    let grid = GeoidGrid::from_egm2008_raster_window(&raster, window).unwrap();
    let point =
        |lat: f64, lon: f64| Wgs84Geodetic::new(lat.to_radians(), lon.to_radians(), 0.0).unwrap();
    let fence = Fence::new(vec![
        point(37.0, -122.0),
        point(37.0, -121.99),
        point(37.01, -121.99),
        point(37.01, -122.0),
    ])
    .unwrap();
    let probability = |method| {
        let mut options = ProbabilityOptions::default();
        options.method = method;
        let uncertainty = PositionUncertainty::EnuCovarianceM2([
            [25.0, 0.0, 0.0],
            [0.0, 25.0, 0.0],
            [0.0, 0.0, 1.0],
        ]);
        containment_probability_with_options(
            point(37.00002, -121.995),
            uncertainty,
            &fence,
            options,
        )
        .unwrap()
    };
    json!({
        "direct": hv(&[direct.0, direct.1, direct.2]),
        "inverse": hv(&[inverse.0, inverse.1, inverse.2]),
        "equator_m": hv(&[geoid_undulation(0.0, 0.0), geoid_undulation(0.0, 90f64.to_radians())]),
        "coarse_m": hv(&geoid_undulations_deg(&points)),
        "egm96_m": hv(&egm96_undulations_deg(&points)),
        "egm2008_m": h(grid.undulation_deg(37.7749, -122.4194)),
        "boundary_m": hv(&[distance_to_boundary(point(37.005, -121.995), &fence).unwrap(),
            distance_to_boundary(point(37.02, -121.995), &fence).unwrap()]),
        "probability": hv(&[probability(ProbabilityMethod::BoundaryNormal),
            probability(ProbabilityMethod::PlanarQuadrature)]),
    })
}

fn protection() -> Value {
    use sidereon_core::geometry::LineOfSight;
    use sidereon_core::precise_positioning::{raim, RaimConfig, RaimGeometryRow};
    let geometry = |lines: &[[f64; 3]]| {
        lines
            .iter()
            .enumerate()
            .map(|(i, &[x, y, z])| RaimGeometryRow {
                satellite_id: format!("G{:02}", i + 1),
                line_of_sight: LineOfSight::new(x, y, z),
            })
            .collect::<Vec<_>>()
    };
    let unit = geometry(&[
        [1.0, 0.0, 0.0],
        [-1.0, 0.0, 0.0],
        [0.0, 1.0, 0.0],
        [0.0, 0.0, 1.0],
        [1.0 / 3f64.sqrt(); 3],
    ]);
    let mut options = RaimConfig::default();
    options.chi_square_threshold = Some(10.0);
    let bounds = raim::fault_free_accuracy_bounds(
        &unit,
        &[1.0; 5],
        Wgs84Geodetic::new(0.7, -1.2, 0.0).unwrap(),
        options,
    )
    .unwrap();
    let lines = geometry(&[
        [0.6344032590235116, 0.46455589189480495, 0.6178351950529927],
        [-0.768437944530727, 0.4248832010764284, 0.4785158208966958],
        [
            0.39884251403596477,
            -0.7774239880720021,
            0.48635027682493903,
        ],
        [
            -0.6862316055536619,
            -0.5303441482709921,
            0.49781650026285734,
        ],
        [0.6848692875740128, -0.4734637628313619, 0.5538827711920927],
        [-0.5179745434021694, 0.7419074039750468, 0.42576493081784084],
    ]);
    let weights = [0.1, 0.2, 0.15, 0.3, 0.12, 0.25];
    let receiver = Wgs84Geodetic::new(0.9729221285256829, 0.21862976222017672, 0.0).unwrap();
    let unweighted = raim::protection_levels(&lines, receiver, RaimConfig::default()).unwrap();
    let weighted =
        raim::protection_levels_with_weights(&lines, &weights, receiver, RaimConfig::default())
            .unwrap();
    let accuracy =
        raim::fault_free_accuracy_bounds(&lines, &weights, receiver, RaimConfig::default())
            .unwrap();
    json!({
        "unit": hv(&[bounds.hpl_m, bounds.vpl_m]),
        "unweighted": hv(&[unweighted.hpl_m, unweighted.vpl_m]),
        "weighted": hv(&[weighted.hpl_m, weighted.vpl_m]),
        "accuracy": hv(&[accuracy.hpl_m, accuracy.vpl_m]),
    })
}

fn ssr(ctx: &Context) -> Value {
    use sidereon_core::antex::Antex;
    use sidereon_core::astro::time::model::GnssWeekTow;
    use sidereon_core::ephemeris::BroadcastEphemeris;
    use sidereon_core::rtcm::SsrStreamAssembler;
    use sidereon_core::ssr::{
        SsrCorrectedEphemeris, SsrCorrectionStore, SsrReferencePoint, SsrSatelliteAttitude,
    };
    let read = |name| std::fs::read_to_string(ctx.fixtures.join(name)).unwrap();
    let hex = read("ssr/SSRA02IGS0_2026181234930_1060.hex");
    let bytes: Vec<u8> = hex
        .trim()
        .as_bytes()
        .chunks_exact(2)
        .map(|pair| u8::from_str_radix(std::str::from_utf8(pair).unwrap(), 16).unwrap())
        .collect();
    let nav =
        BroadcastEphemeris::from_nav(&read("ssr/BRDC00WRD_S_20261820000_G30_G31.rnx")).unwrap();
    let antex = Antex::parse(&read("antex/igs20_wettzell_trim.atx")).unwrap();
    let epoch = GnssWeekTow::new(TimeScale::Gpst, 2425, 344970.0).unwrap();
    let mut store = SsrCorrectionStore::new().with_reference_point(SsrReferencePoint::CenterOfMass);
    let mut assembler = SsrStreamAssembler::new();
    for message in assembler.push(&bytes).into_iter().chain(assembler.finish()) {
        store.ingest(&message.unwrap(), epoch).unwrap();
    }
    let source = SsrCorrectedEphemeris::new(&nav, &store)
        .with_satellite_attitude(SsrSatelliteAttitude::NominalSunFixed)
        .with_satellite_antennas(&antex);
    let (position, clock) = source
        .corrected_state(gps(30), 2425.0 * 604800.0 + 344970.0 - 630763200.0)
        .unwrap();
    json!({"position": hv(&position), "clock": h(clock)})
}

fn tle_fit(ctx: &Context) -> Value {
    use sidereon_core::astro::sgp4::{
        fit_tle, FitConfig, FitEpoch, FitSample, JulianDate, Loss, XScale,
    };
    use sidereon_core::astro::time::civil;
    let text = std::fs::read_to_string(ctx.fixtures.join("core/iss.tle")).unwrap();
    let mut lines = text.lines().skip(1);
    let object = satellite(lines.next().unwrap(), lines.next().unwrap(), OpsMode::Afspc);
    let samples = [14, 15, 16, 17, 18].map(|minute| {
        let (day, fraction) = civil::split_julian_date(2026, 4, 5, 13, minute, 46.8048);
        let state = object.propagate_jd(JulianDate(day, fraction)).unwrap();
        let jd = Instant::from_utc_civil(2026, 4, 5, 13, minute, 46.8048)
            .unwrap()
            .julian_date()
            .unwrap();
        FitSample {
            epoch: JulianDate(jd.jd_whole, jd.fraction),
            position_teme_km: state.position,
            velocity_teme_km_s: Some(state.velocity),
        }
    });
    let mut config = FitConfig::default();
    config.epoch = FitEpoch::Sample(2);
    config.fit_bstar = false;
    config.use_velocity = true;
    config.opsmode = OpsMode::Improved;
    config.max_nfev = Some(80);
    config.x_scale = Some(XScale::Jac);
    config.loss = Loss::SoftL1;
    config.f_scale = 0.5;
    config.metadata.catalog_number = 25544;
    config.metadata.international_designator = "98067A".into();
    config.metadata.object_name = "ISS".into();
    let fit = fit_tle(&samples, &config).unwrap();
    let el = fit.elements;
    json!({
        "elements": hv(&[el.mean_motion_rev_per_day, el.inclination_deg, el.eccentricity, el.right_ascension_deg]),
        "rms_position_km": h(fit.stats.rms_position_km)
    })
}

fn passes(
    satellite: &Satellite,
    station: GroundStation,
    start: UtcInstant,
    end: UtcInstant,
) -> Value {
    let rows =
        find_passes_for_satellite(satellite, station, start, end, PassFinderOptions::default())
            .unwrap();
    Value::Array(
        rows.into_iter()
            .map(|pass| {
                let at = |t| {
                    look_angle_arc(satellite, station, &[t])
                        .unwrap()
                        .remove(0)
                        .elevation_deg
                };
                json!({"rise": pass.aos.unix_microseconds(), "set": pass.los.unix_microseconds(),
              "peak": pass.culmination.unix_microseconds(), "maximum": h(pass.max_elevation_deg),
              "at_peak": h(at(pass.culmination)), "at_rise": h(at(pass.aos))})
            })
            .collect(),
    )
}

fn clock(ctx: &Context) -> Value {
    let text = std::fs::read_to_string(ctx.fixtures.join("clk/edge_bias.clk")).unwrap();
    let clock = RinexClock::parse(&text).unwrap();
    let bias = |sat, day, hour, minute, second| {
        clock
            .clock_s(
                sat,
                ClockEpoch {
                    year: 2026,
                    month: 5,
                    day,
                    hour,
                    minute,
                    second,
                },
            )
            .unwrap()
            .map(h)
    };
    json!({
        "first": bias("G24",13,0,0,0.0), "middle": bias("G24",13,0,0,15.0),
        "node": bias("G05",13,0,0,30.0), "before": bias("G05",12,23,59,0.0),
        "after": bias("G05",13,0,16,0.0), "outside": bias("G05",13,1,0,0.0),
    })
}

fn ionosphere(ctx: &Context) -> Value {
    let params = KlobucharParams {
        alpha: [
            1.024454832077e-8,
            2.235174179077e-8,
            -5.960464477539e-8,
            -1.192092895508e-7,
        ],
        beta: [96256.0, 131072.0, -65536.0, -589824.0],
    };
    let delay = klobuchar_native(&params, 40.0, -100.0, 30.0, 85.0, 50400.0, F_L1_HZ).unwrap();
    let grid =
        Ionex::parse(&std::fs::read(ctx.fixtures.join("synthetic_2map_7x7.20i")).unwrap()).unwrap();
    let receiver = Wgs84Geodetic::new(45f64.to_radians(), 10f64.to_radians(), 0.0).unwrap();
    let t = epoch_terms(2020, 6, 24, 1, 0, 0.0).0;
    let epoch = Instant::from_nanos(TimeScale::Utc, t as i128 * 1_000_000_000);
    let ionex = ionex_slant_delay_with_policy(
        &grid,
        receiver,
        60f64.to_radians(),
        60f64.to_radians(),
        epoch,
        F_L1_HZ,
        IonexSlantPolicy::default(),
    )
    .unwrap();
    json!({"klobuchar_m": h(delay), "ionex_m": h(ionex.delay_m)})
}

fn precise(ctx: &Context) -> Value {
    let daily = load_sp3(ctx, "GBM_BDS_C21_C08_trim.sp3");
    let extent = StencilExtent::for_sp3(&daily).unwrap();
    let product = load_sp3(ctx, "GRG0MGXFIN_20201760000_01D_15M_ORB.SP3");
    let samples =
        PreciseEphemerisSamples::from_samples(product.precise_ephemeris_samples()).unwrap();
    let sat = product.satellites()[0];
    let epochs = product.epochs_j2000_seconds();
    let midpoint = |i: usize| (epochs[i] + epochs[i + 1]) * 0.5;
    let receivers = [
        [4027894.0, 307046.0, 4919474.0],
        [1130000.0, -4830000.0, 3994000.0],
    ];
    let mut requests = Vec::new();
    for i in 4..12 {
        for rx in receivers {
            requests.push(RangePredictionRequest::new(sat, rx, midpoint(i)));
        }
    }
    let states = |source: &dyn ObservableEphemerisSource| {
        let mut rows = vec![
            RangePrediction {
                geometric_range_m: 0.0,
                sat_clock_s: None,
                transmit_time_j2000_s: 0.0,
                sat_pos_ecef_m: [0.0; 3],
            };
            requests.len()
        ];
        let mut options = PredictOptions::default();
        options.carrier_hz = 0.0;
        predict_ranges(source, &requests, options, &mut rows).unwrap();
        let state = |i| {
            let s = source
                .observable_state_at_j2000_s(sat, midpoint(i))
                .unwrap();
            json!([hv(&s.position_ecef_m), s.clock_s.map(h)])
        };
        json!({"first":state(0), "interior":state(4),
            "ranges": rows.iter().map(|r| json!([h(r.geometric_range_m), h(r.transmit_time_j2000_s),
                hv(&r.sat_pos_ecef_m), r.sat_clock_s.map(h)])).collect::<Vec<_>>()})
    };
    let mut options = EmissionMediaBatchOptions::default();
    options.min_elevation_rad = Some(0.0);
    options.media.troposphere = Some(ObservableTroposphereCorrection {
        met: Met::new(MET.pressure_hpa, MET.temperature_k, MET.relative_humidity).unwrap(),
        mapping: MappingModel::Niell,
    });
    let epoch = epoch_terms(2020, 6, 24, 12, 0, 0.0).0;
    let batch = emission_media_batch_at_j2000_s(
        &product,
        &[gps(21), gps(16), gps(26)],
        &[epoch; 3],
        [4484127.992325785, 550581.6865701446, 4487560.540900275],
        options,
    )
    .unwrap();
    json!({"extent": hv(&[extent.before_s(), extent.after_s()]), "product": states(&product),
        "samples": states(&samples),
        "positions": batch.positions_ecef_m.iter().map(|p| hv(&p.unwrap())).collect::<Vec<_>>(),
        "clocks": batch.clocks_s.into_iter().map(|v| v.map(h)).collect::<Vec<_>>(),
        "tropo": batch.troposphere_delays_m.into_iter().map(|v| v.map(h)).collect::<Vec<_>>()})
}

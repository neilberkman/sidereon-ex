//! Rustler boundary that mirrors the canonical `sidereon-core` physical
//! constants and solver defaults.
//!
//! Pure glue: every value below is read straight from a `sidereon_core` public
//! constant or `Default`, never redefined here. The Elixir side keeps literal
//! copies of the physical constants, which a drift test compares bit for bit
//! with these values, and reads the option defaults from `core_option_defaults`.

use crate::narrow::Int;
use rustler::{Encoder, Env, Term};
use sidereon_core::acquisition::{
    is_retryable_product_status, DEFAULT_EXACT_CACHE_LOCK_TIMEOUT,
    DEFAULT_PRODUCT_REQUEST_ATTEMPTS, DEFAULT_PRODUCT_RETRY_WAIT, DEFAULT_PRODUCT_STALL_TIMEOUT,
    DEFAULT_PRODUCT_TOTAL_TIMEOUT, MAX_PRODUCT_REDIRECTS, MAX_PRODUCT_REQUEST_ATTEMPTS,
};
use sidereon_core::astro::almanac;
use sidereon_core::astro::atmosphere::{DEFAULT_AP, DEFAULT_F107, DEFAULT_F107A};
use sidereon_core::astro::bodies::rise_set::{MoonElevationOptions, SunElevationOptions};
use sidereon_core::astro::bodies::ObserveOptions;
use sidereon_core::astro::body_frames::BodyObserveOptions;
use sidereon_core::astro::conjunction::PcMethod;
use sidereon_core::astro::constants::earth::{GM_EARTH_KM3_S2, J2_EARTH};
use sidereon_core::astro::forces::{DragParameters, SpaceWeather};
use sidereon_core::astro::math::least_squares::SolveOptions;
use sidereon_core::astro::math::robust::HUBER_K;
use sidereon_core::astro::observation::STANDARD_MAGNITUDE_RANGE_KM;
use sidereon_core::astro::oem::DEFAULT_OEM_VERSION;
use sidereon_core::astro::opm::DEFAULT_OPM_VERSION;
use sidereon_core::astro::passes::PassPredictionOptions;
use sidereon_core::astro::propagator::decay::DecayConfig;
use sidereon_core::astro::propagator::PropagationForceModel;
use sidereon_core::astro::sgp4::{FitConfig, TleMetadata};
use sidereon_core::astro::tca::TcaFinderOptions;
use sidereon_core::astro::tdm::DEFAULT_TDM_VERSION;
use sidereon_core::astro::time::eop::{C04ConversionOptions, FinalsConversionOptions};
use sidereon_core::astro::time::{
    CdsDayWidth, CdsSubmillisResolution, Iso8601FormatOptions, ValidityMode,
};
use sidereon_core::atmosphere::ionosphere::IonexSlantPolicy;
use sidereon_core::atmosphere::troposphere::ZwdProfile;
use sidereon_core::carrier_phase::{CycleSlipOptions, DEFAULT_HATCH_WINDOW_CAP};
use sidereon_core::clock_stability::PowerLawNoiseOptions;
use sidereon_core::constants::{AU_KM, C_M_S, OMEGA_E_DOT_RAD_S, WGS84_A_KM, WGS84_E2, WGS84_F};
use sidereon_core::ephemeris::{
    BroadcastSelectionPolicy, MergeOptions, OrbitResidualTolerance, DEFAULT_MAX_SAMPLE_ROWS,
};
use sidereon_core::exact_cache::{ExactCachePruneOptions, ExactCacheSingleFlightOptions};
use sidereon_core::fusion::timesync::TimeSyncHistoryConfig;
use sidereon_core::geodetic_time_series::{
    MidasOptions, StepDetectionOptions, TrajectoryFitOptions,
};
use sidereon_core::geofence::ProbabilityHysteresis;
use sidereon_core::geometry::{VisibilityOptions, DEFAULT_MAX_SERIES_SAMPLES};
use sidereon_core::gnss_almanac::AlmanacParseOptions;
use sidereon_core::ils::{LambdaSearchOptions, DEFAULT_CANDIDATE_LIMIT};
use sidereon_core::ntrip::NtripConfig;
use sidereon_core::observables::{ObservableTroposphereCorrection, PredictOptions};
use sidereon_core::observation_qc::ObservationQcOptions;
use sidereon_core::orbit_determination::OrbitFitOptions;
use sidereon_core::positioning::{
    Corrections, DopplerEarthRotation, KlobucharCoeffs, RobustConfig, SurfaceMet, TroposphereModel,
    DEFAULT_ROBUST_MAX_OUTER, DEFAULT_ROBUST_OUTER_TOL_M, DEFAULT_ROBUST_SCALE_FLOOR_M,
    DEFAULT_WITH_GEODETIC,
};
use sidereon_core::precise_positioning::defaults as ppp_defaults;
use sidereon_core::quality::{
    FdeOptions, PseudorangeVarianceOptions, DEFAULT_FDE_MAX_EXCLUSION_RMS_M,
};
use sidereon_core::rtk_filter::defaults as rtk_defaults;
use sidereon_core::rtk_filter::defaults::{CODE_SIGMA_M, MAX_ITERATIONS, PHASE_SIGMA_M};
use sidereon_core::rtk_filter::{
    CycleSlipPolicy, FixedSolveOpts, FloatSolveOpts, RtkArcPreprocessing, RtkDualCycleSlipConfig,
    RtkRinexArcOptions, UpdateOpts, WideLaneOptions,
};
use sidereon_core::satellite_events::{
    BroadcastEventOptions, ClockJumpOptions, GapFitOptions, Sp3OrbitEventOptions,
};
use sidereon_core::sbas::SbasIonoVarianceModel;
use sidereon_core::scenario::{
    ScenarioSignal, DEFAULT_MAX_SCENARIO_EPOCHS, DEFAULT_SCENARIO_SEED, SCENARIO_SCHEMA_VERSION,
};
use sidereon_core::sidereal::SiderealFilterOptions;
use sidereon_core::signal::{AcquisitionOptions, CorrelateOptions};
use sidereon_core::source_localization::{SourceLocateConfig, SourceLocateOptions};
use sidereon_core::staleness::DEFAULT_MAX_STALENESS_DAYS;
use sidereon_core::terrain::DtedLookupOptions;
use sidereon_core::terrain_horizon::{HorizonEarthModel, HorizonMaskOptions};
use sidereon_core::DEFAULT_PARALLEL;
use trust_region_least_squares::trf::TrustRegionSubproblem;

fn put<'a>(env: Env<'a>, map: Term<'a>, key: &str, value: impl Encoder) -> Term<'a> {
    let atom = rustler::types::atom::Atom::from_str(env, key).expect("atom key");
    map.map_put(atom.to_term(env), value).expect("map_put")
}

/// The physical constants the Elixir `Sidereon.Constants` module mirrors, read
/// from their canonical `sidereon_core` homes.
#[rustler::nif]
fn core_constants(env: Env<'_>) -> Term<'_> {
    let m = Term::map_new(env);
    let m = put(env, m, "speed_of_light_m_s", C_M_S);
    let m = put(env, m, "gm_earth_km3_s2", GM_EARTH_KM3_S2);
    let m = put(env, m, "wgs84_a_km", WGS84_A_KM);
    let m = put(env, m, "wgs84_f", WGS84_F);
    let m = put(env, m, "wgs84_e2", WGS84_E2);
    let m = put(env, m, "j2_earth", J2_EARTH);
    let m = put(env, m, "omega_e_dot_rad_s", OMEGA_E_DOT_RAD_S);
    put(env, m, "au_km", AU_KM)
}

/// The solver defaults the Elixir binding mirrors, read from their canonical
/// `sidereon_core` homes. Covers the RTK measurement/iteration/convergence
/// defaults (`rtk_filter::defaults`), the static-PPP convergence defaults
/// (`precise_positioning::defaults`), the robust SPP IRLS defaults
/// (`positioning::DEFAULT_ROBUST_*`), the standard-atmosphere surface
/// weather at sea level (`observables::ObservableTroposphereCorrection`), and the publicly
/// exported Huber constant (`astro::math::robust::HUBER_K`).
#[rustler::nif]
fn core_defaults(env: Env<'_>) -> Term<'_> {
    let m = Term::map_new(env);

    // RTK measurement / iteration / convergence defaults.
    let m = put(env, m, "rtk_code_sigma_m", CODE_SIGMA_M);
    let m = put(env, m, "rtk_phase_sigma_m", PHASE_SIGMA_M);
    let m = put(env, m, "rtk_max_iterations", MAX_ITERATIONS as i64);
    let m = put(env, m, "rtk_position_tol_m", rtk_defaults::POSITION_TOL_M);
    let m = put(env, m, "rtk_ambiguity_tol_m", rtk_defaults::AMBIGUITY_TOL_M);
    let m = put(env, m, "rtk_ratio_threshold", rtk_defaults::RATIO_THRESHOLD);
    let m = put(
        env,
        m,
        "rtk_partial_min_ambiguities",
        rtk_defaults::PARTIAL_MIN_AMBIGUITIES as i64,
    );

    // Static-PPP convergence / iteration / integer defaults.
    let m = put(
        env,
        m,
        "ppp_position_tol_m",
        ppp_defaults::POSITION_TOLERANCE_M,
    );
    let m = put(env, m, "ppp_clock_tol_m", ppp_defaults::CLOCK_TOLERANCE_M);
    let m = put(
        env,
        m,
        "ppp_ambiguity_tol_m",
        ppp_defaults::AMBIGUITY_TOLERANCE_M,
    );
    let m = put(env, m, "ppp_ztd_tol_m", ppp_defaults::ZTD_TOLERANCE_M);
    let m = put(
        env,
        m,
        "ppp_max_iterations",
        ppp_defaults::MAX_ITERATIONS as i64,
    );
    let m = put(env, m, "ppp_ratio_threshold", ppp_defaults::RATIO_THRESHOLD);

    // Robust SPP IRLS defaults.
    let m = put(env, m, "robust_scale_floor_m", DEFAULT_ROBUST_SCALE_FLOOR_M);
    let m = put(env, m, "robust_max_outer", DEFAULT_ROBUST_MAX_OUTER as i64);
    let m = put(env, m, "robust_outer_tol_m", DEFAULT_ROBUST_OUTER_TOL_M);

    // The weather of the standard atmosphere at sea level.
    let met = ObservableTroposphereCorrection::default().met;
    let m = put(env, m, "surface_met_pressure_hpa", met.pressure_hpa);
    let m = put(env, m, "surface_met_temperature_k", met.temperature_k);
    let m = put(
        env,
        m,
        "surface_met_relative_humidity",
        met.relative_humidity,
    );

    put(env, m, "huber_k", HUBER_K)
}

/// Whether an answer with this status is worth another request.
#[rustler::nif]
fn product_status_retryable(Int(status): Int<u16>) -> bool {
    is_retryable_product_status(status)
}

macro_rules! group {
    ($env:expr, { $($key:ident : $value:expr),+ $(,)? }) => {{
        let map = Term::map_new($env);
        $(let map = put($env, map, stringify!($key), $value);)+
        map
    }};
}

fn atom<'a>(env: Env<'a>, label: &str) -> Term<'a> {
    rustler::types::atom::Atom::from_str(env, label)
        .expect("atom label")
        .to_term(env)
}

fn millis(duration: std::time::Duration) -> u64 {
    u64::try_from(duration.as_millis()).unwrap_or(u64::MAX)
}

fn pc_method(method: PcMethod) -> &'static str {
    match method {
        PcMethod::FosterEqualArea => "equal_area",
        PcMethod::FosterNumerical => "numerical",
        PcMethod::Alfano2005 => "alfano_2005",
    }
}

fn broadcast_selection(policy: BroadcastSelectionPolicy) -> &'static str {
    match policy {
        BroadcastSelectionPolicy::LatestUsable => "latest_usable",
        _ => "rtklib_nearest_reference",
    }
}

fn cycle_slip_policy(policy: CycleSlipPolicy) -> &'static str {
    match policy {
        CycleSlipPolicy::Error => "error",
        CycleSlipPolicy::DropSatellite => "drop_satellite",
        CycleSlipPolicy::SplitArc => "split_arc",
    }
}

fn iono_variance(model: SbasIonoVarianceModel) -> &'static str {
    match model {
        SbasIonoVarianceModel::Do229 => "do229",
        _ => "rtklib_age_scaled",
    }
}

fn trust_region_subproblem(subproblem: TrustRegionSubproblem) -> &'static str {
    match subproblem {
        TrustRegionSubproblem::MinpackLmpar => "minpack_lmpar",
        _ => "scipy",
    }
}

fn troposphere_model(model: TroposphereModel) -> &'static str {
    match model {
        TroposphereModel::SaastamoinenNiell => "saastamoinen_niell",
        _ => "rtklib",
    }
}

fn decay_force_model(model: PropagationForceModel) -> &'static str {
    match model {
        PropagationForceModel::TwoBodyJ2 => "j2",
        _ => "twobody",
    }
}

/// The option defaults of the core, one map per option set. Each value is read
/// from the core's `Default` or constant at the call, so an option the caller
/// leaves out has the core's value.
#[rustler::nif]
fn core_option_defaults(env: Env<'_>) -> Term<'_> {
    let sun = SunElevationOptions::default();
    let moon = MoonElevationOptions::default();
    let passes = PassPredictionOptions::default();
    let finder = TcaFinderOptions::default();
    let cycle_slip = CycleSlipOptions::default();
    let robust = RobustConfig::default();
    let variance = PseudorangeVarianceOptions::default();
    let fde = FdeOptions::default();
    let float = FloatSolveOpts::default();
    let fixed = FixedSolveOpts::default();
    let update = UpdateOpts::default();
    let merge = MergeOptions::default();
    let correlate = CorrelateOptions::default();
    let acquisition = AcquisitionOptions::default();
    let zwd = ZwdProfile::default();
    let flight = ExactCacheSingleFlightOptions::default();
    let source = SourceLocateOptions::default();
    let tle = TleMetadata::default();
    let fit = FitConfig::default();
    let midas = MidasOptions::default();
    let trajectory = TrajectoryFitOptions::default();
    let step = StepDetectionOptions::default();
    let horizon = HorizonMaskOptions::default();
    let slant = IonexSlantPolicy::default();
    let dted = DtedLookupOptions::default();
    let gap_fit = GapFitOptions::default();
    let finals = FinalsConversionOptions::default();
    let c04 = C04ConversionOptions::default();
    let iso8601 = Iso8601FormatOptions::default();
    let orbit_events = Sp3OrbitEventOptions::default();
    let clock_jumps = ClockJumpOptions::default();
    let broadcast_events = BroadcastEventOptions::default();
    let history = TimeSyncHistoryConfig::default();
    let hysteresis = ProbabilityHysteresis::default();
    let solver = SolveOptions::default();
    let orbit_fit = OrbitFitOptions::default();
    let sidereal = SiderealFilterOptions::default();
    let almanac = AlmanacParseOptions::default();
    let predict = PredictOptions::default();
    let orbit_residual = OrbitResidualTolerance::default();
    let met = SurfaceMet::default();
    let corrections = Corrections::default();
    let tuple4 = |[a, b, c, d]: [f64; 4]| (a, b, c, d);
    let sea_level_met = ObservableTroposphereCorrection::default().met;
    let power_law = PowerLawNoiseOptions::new(1.0, 0.5);
    let decay_force = DragParameters::from_bc_factor_m2_kg(1.0, SpaceWeather::default(), 1.0)
        .map_or(PropagationForceModel::default(), |drag| {
            DecayConfig::new(drag).force_model
        });
    let rinex_arc = RtkRinexArcOptions::gps_l1_c();
    let preprocessing = RtkArcPreprocessing::default();
    let dual_slip = RtkDualCycleSlipConfig::default();
    let wide_lane = WideLaneOptions::default();
    let prune = ExactCachePruneOptions::default();
    let l1_ca = ScenarioSignal::l1_ca(sidereon_core::GnssSystem::Gps);
    let observe = ObserveOptions::default();
    let body_observe = BodyObserveOptions::default();

    group!(env, {
        orbit_residual_tolerance: group!(env, {
            base_m: orbit_residual.base_m,
            bound_factor: orbit_residual.bound_factor,
            maximum_m: orbit_residual.maximum_m,
            built_in_limits: orbit_residual.built_in_limits,
        }),
        sun_events: group!(env, {
            elevation_threshold_deg: sun.elevation_threshold_deg,
            step_seconds: sun.step_seconds,
            time_tolerance_seconds: sun.time_tolerance_seconds,
        }),
        moon_events: group!(env, {
            elevation_threshold_deg: moon.elevation_threshold_deg,
            step_seconds: moon.step_seconds,
            time_tolerance_seconds: moon.time_tolerance_seconds,
        }),
        passes: group!(env, { min_elevation: passes.min_elevation_deg }),
        decay: group!(env, {
            force_model: atom(env, decay_force_model(decay_force)),
            reentry_altitude_km: DecayConfig::DEFAULT_REENTRY_ALTITUDE_KM,
            scan_step_s: DecayConfig::DEFAULT_SCAN_STEP_S,
            crossing_tolerance_s: DecayConfig::DEFAULT_CROSSING_TOLERANCE_S,
            max_duration_s: DecayConfig::DEFAULT_MAX_DURATION_S,
            max_scan_samples: DecayConfig::DEFAULT_MAX_SCAN_SAMPLES,
        }),
        event_search: group!(env, {
            step_seconds: almanac::DEFAULT_STEP_SECONDS,
            time_tolerance_seconds: almanac::DEFAULT_TIME_TOLERANCE_SECONDS,
            transit_step_seconds: almanac::DEFAULT_TRANSIT_STEP_SECONDS,
        }),
        ccsds: group!(env, {
            oem_version: DEFAULT_OEM_VERSION,
            opm_version: DEFAULT_OPM_VERSION,
            tdm_version: DEFAULT_TDM_VERSION,
        }),
        observation: group!(env, {
            standard_magnitude_range_km: STANDARD_MAGNITUDE_RANGE_KM,
        }),
        space_weather: group!(env, {
            f107: DEFAULT_F107,
            f107a: DEFAULT_F107A,
            ap: DEFAULT_AP,
        }),
        tca: group!(env, {
            coarse_step_seconds: finder.coarse_step_seconds,
            time_tolerance_seconds: finder.time_tolerance_seconds,
        }),
        collision: group!(env, {
            method: atom(env, pc_method(PcMethod::default())),
        }),
        cycle_slip: group!(env, {
            gf_threshold_m: cycle_slip.gf_threshold_m,
            mw_threshold_cycles: cycle_slip.mw_threshold_cycles,
            min_arc_gap_s: cycle_slip.min_arc_gap_s,
            hatch_window_cap: DEFAULT_HATCH_WINDOW_CAP,
        }),
        robust: group!(env, {
            huber_k: robust.huber_k,
            huber_sigma: robust.scale_floor_m,
            huber_max_iter: robust.max_outer,
            huber_outer_tol_m: robust.outer_tol_m,
        }),
        variance: group!(env, {
            a_m: variance.a_m,
            b_m: variance.b_m,
            cn0_scale_m2: variance.cn0_scale_m2,
        }),
        fde: group!(env, {
            p_fa: fde.raim.p_fa,
            max_exclusions: fde.max_exclusions,
            max_exclusion_rms_m: DEFAULT_FDE_MAX_EXCLUSION_RMS_M,
        }),
        corrections: group!(env, {
            ionosphere: corrections.ionosphere,
            troposphere: corrections.troposphere,
        }),
        klobuchar_gps_2004_01_01: group!(env, {
            klobuchar_alpha: tuple4(KlobucharCoeffs::GPS_2004_01_01.alpha),
            klobuchar_beta: tuple4(KlobucharCoeffs::GPS_2004_01_01.beta),
        }),
        surface_met: group!(env, {
            pressure_hpa: met.pressure_hpa,
            temperature_k: met.temperature_k,
            relative_humidity: met.relative_humidity,
        }),
        sea_level_met: group!(env, {
            pressure_hpa: sea_level_met.pressure_hpa,
            temperature_k: sea_level_met.temperature_k,
            relative_humidity: sea_level_met.relative_humidity,
        }),
        observation_qc: group!(env, { gap_factor: ObservationQcOptions::default().gap_factor }),
        rtk: group!(env, {
            code_sigma_m: CODE_SIGMA_M,
            phase_sigma_m: PHASE_SIGMA_M,
            sagnac: rtk_defaults::SAGNAC,
            apply_troposphere: rtk_defaults::APPLY_TROPOSPHERE,
            min_ambiguity_epochs: rtk_defaults::MIN_AMBIGUITY_EPOCHS,
        }),
        rtk_preprocessing: group!(env, {
            cycle_slip: atom(env, preprocessing.cycle_slip.map_or("none", cycle_slip_policy)),
        }),
        rtk_rinex_arc: group!(env, {
            min_common_satellites: rinex_arc.min_common_satellites,
            include_prediction_time: rinex_arc.include_prediction_time,
        }),
        wide_lane: group!(env, {
            min_epochs: wide_lane.min_epochs,
            tolerance_cycles: wide_lane.tolerance_cycles,
            skip_short_fragments: wide_lane.skip_short_fragments,
        }),
        dual_cycle_slip: group!(env, {
            policy: atom(env, cycle_slip_policy(dual_slip.policy)),
            gf_threshold_m: dual_slip.options.gf_threshold_m,
            mw_threshold_cycles: dual_slip.options.mw_threshold_cycles,
            min_arc_gap_s: dual_slip.options.min_arc_gap_s,
        }),
        rtk_float: group!(env, {
            position_tolerance_m: float.position_tol_m,
            ambiguity_tolerance_m: float.ambiguity_tol_m,
            max_iterations: float.max_iterations,
        }),
        rtk_fixed: group!(env, {
            position_tolerance_m: fixed.position_tol_m,
            ambiguity_tolerance_m: fixed.ambiguity_tol_m,
            max_iterations: fixed.max_iterations,
            ratio_threshold: fixed.ratio_threshold,
            partial_ambiguity_resolution: fixed.partial_ambiguity_resolution,
            partial_min_ambiguities: fixed.partial_min_ambiguities,
        }),
        rtk_update: group!(env, {
            hold_sigma_m: update.hold_sigma_m,
            position_tol_m: update.position_tol_m,
            ambiguity_tol_m: update.ambiguity_tol_m,
            max_iterations: update.max_iterations,
            process_noise_baseline_sigma_m: update.process_noise_baseline_sigma_m,
            ratio_threshold: update.search.ratio_threshold,
        }),
        ppp: group!(env, {
            max_iterations: ppp_defaults::MAX_ITERATIONS,
            position_tolerance_m: ppp_defaults::POSITION_TOLERANCE_M,
            clock_tolerance_m: ppp_defaults::CLOCK_TOLERANCE_M,
            ztd_tolerance_m: ppp_defaults::ZTD_TOLERANCE_M,
            integer_ratio_threshold: ppp_defaults::RATIO_THRESHOLD,
        }),
        sp3_merge: group!(env, {
            position_tolerance_m: merge.position_tolerance_m,
            clock_tolerance_s: merge.clock_tolerance_s,
            min_agree: merge.min_agree,
            clock_min_common: merge.clock_min_common,
        }),
        signal: group!(env, {
            sample_rate_hz: correlate.sample_rate_hz,
            code_phase_chips: correlate.code_phase_chips,
            doppler_hz: correlate.doppler_hz,
            code_doppler_hz: correlate.code_doppler_hz,
            doppler_min_hz: acquisition.doppler_min_hz,
            doppler_max_hz: acquisition.doppler_max_hz,
            doppler_step_hz: acquisition.doppler_step_hz,
            max_replica_samples: sidereon_core::signal::DEFAULT_MAX_REPLICA_SAMPLES,
        }),
        broadcast_comparison: group!(env, {
            max_epochs: sidereon_core::broadcast_comparison::DEFAULT_MAX_WINDOW_EPOCHS,
        }),
        zwd: group!(env, {
            min_m: zwd.altitude_clamp.min_m,
            max_m: zwd.altitude_clamp.max_m,
            sea_level_m: zwd.sea_level_zenith_wet_delay_m,
            scale_height_m: zwd.wet_scale_height_m,
        }),
        visibility: group!(env, {
            elevation_mask_deg: VisibilityOptions::default().elevation_mask_deg,
            max_samples: DEFAULT_MAX_SERIES_SAMPLES,
        }),
        ephemeris_sample: group!(env, { max_rows: DEFAULT_MAX_SAMPLE_ROWS }),
        staleness: group!(env, { max_days: f64::from(DEFAULT_MAX_STALENESS_DAYS) }),
        single_flight: group!(env, {
            poll_interval_ms: millis(flight.poll_interval),
            heartbeat_interval_ms: millis(flight.heartbeat_interval),
            liveness_timeout_ms: millis(flight.liveness_timeout),
            wait_timeout_ms: millis(flight.wait_timeout),
        }),
        source_location: group!(env, {
            timing_sigma_s: source.timing_sigma_s,
            f_scale_s: source.f_scale_s,
            include_influence: SourceLocateConfig::default().include_influence,
        }),
        tle_fit: group!(env, {
            fit_bstar: fit.fit_bstar,
            bstar_seed: fit.bstar_seed,
            use_velocity: fit.use_velocity,
            f_scale: fit.f_scale,
        }),
        tle_metadata: group!(env, {
            catalog_number: tle.catalog_number,
            classification: tle.classification,
            international_designator: tle.international_designator,
            element_set_number: tle.element_set_number,
            rev_at_epoch: tle.rev_at_epoch,
            object_name: tle.object_name,
        }),
        midas: group!(env, {
            dominant_period_years: midas.dominant_period_years,
            period_tolerance_years: midas.period_tolerance_years,
            min_pairs: midas.min_pairs,
        }),
        trajectory_fit: group!(env, { f_scale_m: trajectory.f_scale_m }),
        step_detection: group!(env, {
            window_years: step.window_years,
            score_threshold: step.score_threshold,
            min_offset_m: step.min_offset_m,
            min_samples_each_side: step.min_samples_each_side,
            min_separation_years: step.min_separation_years,
        }),
        terrain_horizon: group!(env, {
            azimuth_step_deg: horizon.azimuth_step_deg,
            min_range_m: horizon.min_range_m,
            max_range_m: horizon.max_range_m,
            range_step_m: horizon.range_step_m,
            antenna_height_m: horizon.antenna_height_m,
            earth_model: atom(env, match horizon.earth_model {
                HorizonEarthModel::Wgs84Egm96OneDegree => "wgs84_egm96_one_degree",
                _ => "wgs84_geoid_grid",
            }),
            interpolation: atom(env, horizon.interpolation.label()),
            coverage: atom(env, horizon.coverage.label()),
        }),
        dted: group!(env, { interpolation: atom(env, dted.interpolation.label()) }),
        ionex_slant: group!(env, {
            coverage: atom(env, slant.coverage.label()),
            missing_nodes: atom(env, slant.missing_nodes.label()),
            mapping: atom(env, slant.mapping.label()),
        }),
        time_tables: group!(env, { validity: atom(env, ValidityMode::default().label()) }),
        finals_conversion: group!(env, {
            prefer_bulletin_b: finals.prefer_bulletin_b,
            include_predictions: finals.include_predictions,
            missing_lod: atom(env, finals.missing_lod.label()),
            missing_celestial_pole: atom(env, finals.missing_celestial_pole.label()),
        }),
        c04_conversion: group!(env, {
            use_pole_rates: c04.use_pole_rates,
            missing_lod: atom(env, c04.missing_lod.label()),
            missing_celestial_pole: atom(env, c04.missing_celestial_pole.label()),
        }),
        cds: group!(env, {
            day_width: atom(env, CdsDayWidth::default().label()),
            resolution: atom(env, CdsSubmillisResolution::default().label()),
        }),
        iso8601_format: group!(env, {
            date_format: atom(env, iso8601.date_format.label()),
            separator: atom(env, iso8601.separator.label()),
            utc_suffix: atom(env, iso8601.utc_suffix.label()),
        }),
        gap_fit: group!(env, {
            side_s: gap_fit.side_s,
            min_side_samples: gap_fit.min_side_samples,
            max_gap_s: gap_fit.max_gap_s,
            bound_m: gap_fit.bound_m,
        }),
        orbit_events: group!(env, {
            product_disagreement_bound_m: orbit_events.product_disagreement_bound_m,
            hold_out_tolerance_m: orbit_events.hold_out_tolerance_m,
        }),
        clock_jumps: group!(env, {
            threshold_sigmas: clock_jumps.threshold_sigmas,
            min_step_s: clock_jumps.min_step_s,
            min_differences: clock_jumps.min_differences,
            gap_factor: clock_jumps.gap_factor,
        }),
        broadcast_events: group!(env, {
            orbit_step_bound_m: broadcast_events.orbit_step_bound_m,
            clock_step_bound_s: broadcast_events.clock_step_bound_s,
            max_extrapolation_s: broadcast_events.max_extrapolation_s,
        }),
        time_sync: group!(env, {
            imu_capacity: history.imu_capacity,
            checkpoint_capacity: history.checkpoint_capacity,
        }),
        geofence: group!(env, {
            enter_confidence: hysteresis.enter_confidence,
            leave_confidence: hysteresis.leave_confidence,
        }),
        lambda_search: group!(env, {
            iteration_limit: LambdaSearchOptions::default().iteration_limit,
        }),
        bounded_search: group!(env, { candidate_limit: DEFAULT_CANDIDATE_LIMIT }),
        batch: group!(env, { parallel: DEFAULT_PARALLEL }),
        least_squares: group!(env, {
            subproblem: atom(env, trust_region_subproblem(TrustRegionSubproblem::default())),
        }),
        solver: group!(env, {
            ftol: solver.ftol,
            xtol: solver.xtol,
            gtol: solver.gtol,
        }),
        power_law: group!(env, {
            min_points_per_octave: power_law.min_points_per_octave,
            slope_tolerance: power_law.slope_tolerance,
            scatter_tolerance: power_law.scatter_tolerance,
        }),
        orbit_fit: group!(env, {
            max_nfev: orbit_fit.solver_options.max_nfev,
            min_ledger_samples: orbit_fit.min_ledger_samples,
        }),
        sidereal: group!(env, {
            prior_periods: sidereal.prior_periods,
            min_coverage: sidereal.min_coverage,
            sample_interval_s: sidereal.sample_interval.as_seconds(),
        }),
        almanac: group!(env, {
            auto_detect_qzss_prns: almanac.auto_detect_qzss_prns,
            rollover_modulus: almanac.rollover_modulus,
        }),
        predict: group!(env, {
            carrier_hz: predict.carrier_hz,
            light_time: predict.light_time,
            sagnac: predict.sagnac,
            extrapolate: predict.extrapolate,
        }),
        positioning: group!(env, {
            earth_rotation: atom(env, DopplerEarthRotation::default().label()),
            with_geodetic: DEFAULT_WITH_GEODETIC,
            troposphere_model: atom(env, troposphere_model(TroposphereModel::default())),
        }),
        broadcast: group!(env, {
            selection_policy: atom(env, broadcast_selection(BroadcastSelectionPolicy::default())),
        }),
        sbas: group!(env, {
            variance_model: atom(env, iono_variance(SbasIonoVarianceModel::default())),
        }),
        downloads: group!(env, {
            max_redirects: MAX_PRODUCT_REDIRECTS,
            attempts: DEFAULT_PRODUCT_REQUEST_ATTEMPTS,
            max_attempts: MAX_PRODUCT_REQUEST_ATTEMPTS,
            retry_wait_s: DEFAULT_PRODUCT_RETRY_WAIT.as_secs_f64(),
            stall_timeout_s: DEFAULT_PRODUCT_STALL_TIMEOUT.as_secs_f64(),
            total_timeout_s: DEFAULT_PRODUCT_TOTAL_TIMEOUT.as_secs_f64(),
            cache_lock_timeout_ms: millis(DEFAULT_EXACT_CACHE_LOCK_TIMEOUT),
        }),
        cache_prune: group!(env, {
            path_grace_s: prune.path_grace.as_secs(),
            dry_run: prune.dry_run,
        }),
        observe: group!(env, {
            deflection: observe.deflection,
            aberration: observe.aberration,
        }),
        body_observe: group!(env, {
            light_time: body_observe.light_time,
            deflection: body_observe.deflection,
            aberration: body_observe.aberration,
        }),
        ntrip: group!(env, { port: NtripConfig::default().port }),
        scenario: group!(env, {
            schema_version: SCENARIO_SCHEMA_VERSION,
            seed: DEFAULT_SCENARIO_SEED,
            max_epochs: DEFAULT_MAX_SCENARIO_EPOCHS,
            code_observable: l1_ca.code_observable.as_str(),
            phase_observable: l1_ca.phase_observable.as_str(),
            doppler_observable: l1_ca.doppler_observable.as_str(),
            carrier_hz: l1_ca.carrier_hz,
            carrier_phase_bias_cycles: l1_ca.carrier_phase_bias_cycles,
        }),
    })
}

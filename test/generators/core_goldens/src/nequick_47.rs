//! Core-reference goldens for the choice of the NeQuick-G arithmetic: the direct
//! calls and every kind of solve that evaluates NeQuick-G, exact and fast.
//!
//! The arithmetics differ in the last digits of a delay, which most solves round
//! away. Each solve here has the first of a list of `ai0` values whose exact and
//! fast solutions differ.

use std::collections::BTreeMap;

use serde_json::{json, Value};
use sidereon_core::astro::time::ExactEpoch;
use sidereon_core::atmosphere::{
    nequick_g_delay_m_with_arithmetic, nequick_g_stec_tecu_with_arithmetic, GalileoNequickCoeffs,
    NequickGArithmetic, NequickGRayEval,
};
use sidereon_core::ephemeris::{BroadcastEphemeris, EphemerisSource};
use sidereon_core::observables::ObservableEphemerisSource;
use sidereon_core::positioning::{
    solve_spp_from_rinex_obs, solve_static, solve_with_doppler_velocity,
    solve_with_exact_epoch_and_policy, solve_with_placement_pseudoranges, solve_with_policy,
    spp_inputs_from_rinex_obs, ExactSolveInputs, GalileoIonosphereModel, NequickGArithmeticSource,
    ReceiverSolution, RinexSppOptions, RobustConfig, SolveInputs, SolvePolicy, SppPlacementOptions,
    StaticEpoch, StaticSolveOptions,
};
use sidereon_core::quality::{fde_spp, spp_robust_fde_driver, FdeSppOptions};
use sidereon_core::rinex::observations::ObservationFile;
use sidereon_core::sbas::{
    sbas_prn_to_sat, SbasCorrectedEphemeris, SbasCorrectionStore, SbasSolveMode,
};
use sidereon_core::ssr::{
    MissingCorrectionAction, RegionalPolicy, SsrCorrectedEphemeris, SsrCorrectionStore,
    SsrFallbackPolicy,
};
use sidereon_core::{GnssSatelliteId, GnssSystem};

use crate::{goldens_dir, h, hv, load_sp3, source, write, Context};

const NAV_AI0: &str = "GAL    2.8250e+01";
const ARITHMETICS: [NequickGArithmetic; 2] = [NequickGArithmetic::Exact, NequickGArithmetic::Fast];

type Solve = fn(&dyn EphemerisSource, &[SolveInputs]) -> Vec<f64>;

fn solution_bits(solution: &ReceiverSolution) -> Vec<f64> {
    let mut bits = solution.position.as_array().to_vec();
    bits.push(solution.rx_clock_s);
    bits.extend(&solution.residuals_m);
    bits
}

fn single(source: &dyn EphemerisSource, epochs: &[SolveInputs]) -> Vec<f64> {
    let solution = solve_with_policy(source, &epochs[0], true, SolvePolicy::default());
    solution_bits(&solution.expect("single solve"))
}

fn exact_epoch(source: &dyn EphemerisSource, epochs: &[SolveInputs]) -> Vec<f64> {
    let inputs = ExactSolveInputs {
        inputs: epochs[0].clone(),
        receive_epoch: ExactEpoch::new(epochs[0].t_rx_j2000_s as i64, 0).expect("whole seconds"),
    };
    let solution = solve_with_exact_epoch_and_policy(source, &inputs, true, SolvePolicy::default());
    solution_bits(&solution.expect("exact-epoch solve"))
}

fn placement(source: &dyn EphemerisSource, epochs: &[SolveInputs]) -> Vec<f64> {
    let codes: BTreeMap<GnssSatelliteId, f64> = epochs[0]
        .observations
        .iter()
        .map(|row| (row.satellite_id, row.pseudorange_m))
        .collect();
    let options = SppPlacementOptions::new(&codes);
    let solution = solve_with_placement_pseudoranges(source, &epochs[0], options, true);
    solution_bits(&solution.expect("placement solve"))
}

fn doppler<S: EphemerisSource + ObservableEphemerisSource>(
    source: &S,
    epochs: &[SolveInputs],
) -> Vec<f64> {
    let solution = solve_with_doppler_velocity(source, &epochs[0], &[], true);
    solution_bits(&solution.expect("Doppler solve").receiver)
}

fn fde(source: &dyn EphemerisSource, epochs: &[SolveInputs]) -> Vec<f64> {
    let result = fde_spp(source, &epochs[0], true, &FdeSppOptions::default());
    solution_bits(&result.expect("fault exclusion").solution)
}

fn robust_fde(source: &dyn EphemerisSource, epochs: &[SolveInputs]) -> Vec<f64> {
    let mut robust = RobustConfig::default();
    robust.huber_k = 1.345;
    robust.scale_floor_m = 1.0;
    robust.max_outer = 100;
    robust.outer_tol_m = 1.0e-4;
    let options = FdeSppOptions::default();
    let result = spp_robust_fde_driver(source, &epochs[0], true, robust, &options);
    solution_bits(&result.expect("robust fault exclusion").solution)
}

fn static_solve(source: &dyn EphemerisSource, epochs: &[SolveInputs]) -> Vec<f64> {
    let options = StaticSolveOptions::from_solve_inputs(&epochs[0], true);
    let epochs: Vec<_> = epochs
        .iter()
        .cloned()
        .map(StaticEpoch::from_solve_inputs)
        .collect();
    let solution = solve_static(source, &epochs, options).expect("static solve");
    let mut bits = solution.position.as_array().to_vec();
    bits.extend(solution.per_epoch_clock.iter().map(|clock| clock.clock_s));
    bits
}

/// `ai0` of the attempt, a number with five digits so the navigation header holds it.
fn ai0(attempt: u32) -> (String, f64) {
    let text = format!("{}.{:04}e+02", 1 + attempt / 200, 50 * (attempt % 200));
    let value = text.parse().expect("ai0");
    (text, value)
}

fn differing(name: &str, mut run: impl FnMut(&str, f64, NequickGArithmetic) -> Vec<f64>) -> Value {
    for attempt in 0..600 {
        let (text, value) = ai0(attempt);
        let [exact, fast] = ARITHMETICS.map(|arithmetic| hv(&run(&text, value, arithmetic)));
        if exact != fast {
            return json!({"ai0": h(value), "ai0_text": text, "exact": exact, "fast": fast});
        }
    }
    panic!("{name}: exact and fast agree for every ai0");
}

fn direct() -> Value {
    let coeffs = GalileoNequickCoeffs {
        ai0: 236.831641,
        ai1: -0.39362878,
        ai2: 0.00402826613,
    };
    let ray = NequickGRayEval {
        month: 4,
        utc_hours: 0.0,
        station_lon_deg: 297.66,
        station_lat_deg: 82.49,
        station_height_m: 78.11,
        satellite_lon_deg: 8.23,
        satellite_lat_deg: 54.29,
        satellite_height_m: 20_281_546.18,
    };
    let frequency_hz = 1_575_420_000.0;
    let values = ARITHMETICS.map(|arithmetic| {
        let stec = nequick_g_stec_tecu_with_arithmetic(&coeffs, &ray, arithmetic).expect("stec");
        let delay = nequick_g_delay_m_with_arithmetic(&coeffs, &ray, frequency_hz, arithmetic)
            .expect("delay");
        hv(&[stec, delay])
    });
    assert_ne!(values[0], values[1], "the direct ray");
    json!({"exact": values[0], "fast": values[1]})
}

pub(crate) fn write_goldens(ctx: &Context) {
    let read = |name| std::fs::read_to_string(ctx.fixtures.join(name)).expect(name);
    let obs = ObservationFile::parse(&read("obs/ESBC00DNK_R_20201770000_01D_30S_MO_trim.rnx"))
        .expect("observations");
    let nav_text = read("nav/ESBC00DNK_R_20201770000_01D_MN.rnx");
    assert!(nav_text.contains(NAV_AI0));
    let nav_with = |text: &str| {
        let line = format!("GAL    {text}");
        BroadcastEphemeris::from_nav(&nav_text.replacen(NAV_AI0, &line, 1)).expect("navigation")
    };
    let sp3 = load_sp3(ctx, "COD0MGXFIN_20201770000_01D_05M_ORB.SP3");

    let options = RinexSppOptions::default_for(&obs)
        .expect("signals")
        .with_galileo_ionosphere(GalileoIonosphereModel::NequickG);
    let nav = nav_with("2.8250e+01");
    // Five GPS and four Galileo satellites that both epochs observe.
    let mut epochs: Vec<SolveInputs> = spp_inputs_from_rinex_obs(&obs, &nav, &options)
        .expect("assembled inputs")
        .into_iter()
        .take(2)
        .map(|epoch| epoch.inputs)
        .collect();
    let mut kept = Vec::new();
    for (system, count) in [(GnssSystem::Gps, 5), (GnssSystem::Galileo, 4)] {
        kept.extend(
            epochs[0]
                .observations
                .iter()
                .map(|row| row.satellite_id)
                .filter(|sat| sat.system == system)
                .filter(|sat| {
                    let second = &epochs[1].observations;
                    second.iter().any(|row| row.satellite_id == *sat)
                })
                .take(count),
        );
    }
    for inputs in &mut epochs {
        inputs
            .observations
            .retain(|row| kept.contains(&row.satellite_id));
        assert_eq!(inputs.observations.len(), 9);
    }
    let with_ai0 = |value: f64| {
        let mut epochs = epochs.clone();
        for inputs in &mut epochs {
            inputs.galileo_nequick.as_mut().expect("coefficients").ai0 = value;
        }
        epochs
    };

    let kinds: [(&str, Solve); 5] = [
        ("single", single),
        ("placement", placement),
        ("fde", fde),
        ("robust_fde", robust_fde),
        ("static", static_solve),
    ];
    let mut broadcast = serde_json::Map::new();
    let mut precise = serde_json::Map::new();
    for (name, solve) in kinds {
        broadcast.insert(
            name.to_string(),
            differing(name, |_, value, arithmetic| {
                let source = NequickGArithmeticSource::new(&nav, arithmetic);
                solve(&source, &with_ai0(value))
            }),
        );
        precise.insert(
            name.to_string(),
            differing(name, |_, value, arithmetic| {
                let source = NequickGArithmeticSource::new(&sp3, arithmetic);
                solve(&source, &with_ai0(value))
            }),
        );
    }

    broadcast.insert(
        "doppler".to_string(),
        differing("doppler", |_, value, arithmetic| {
            let source = NequickGArithmeticSource::new(&nav, arithmetic);
            doppler(&source, &with_ai0(value))
        }),
    );
    precise.insert(
        "doppler".to_string(),
        differing("doppler", |_, value, arithmetic| {
            let source = NequickGArithmeticSource::new(&sp3, arithmetic);
            doppler(&source, &with_ai0(value))
        }),
    );

    let ssr_store = SsrCorrectionStore::new();
    let ssr = SsrCorrectedEphemeris::new(&nav, &ssr_store).with_fallback(SsrFallbackPolicy {
        on_missing_correction: MissingCorrectionAction::FallBackToBroadcast,
        regional: RegionalPolicy::DeclineRegional,
    });
    broadcast.insert(
        "ssr".to_string(),
        differing("ssr", |_, value, arithmetic| {
            let source = NequickGArithmeticSource::new(&ssr, arithmetic);
            exact_epoch(&source, &with_ai0(value))
        }),
    );
    let sbas_store = SbasCorrectionStore::new();
    let sbas = SbasCorrectedEphemeris::new(&nav, &sbas_store, sbas_prn_to_sat(120).expect("GEO"))
        .with_mode(SbasSolveMode::MixedAugmentation);
    broadcast.insert(
        "sbas".to_string(),
        differing("sbas", |_, value, arithmetic| {
            let source = NequickGArithmeticSource::new(&sbas, arithmetic);
            single(&source, &with_ai0(value))
        }),
    );
    let rinex_options = options.with_satellites(kept.iter().copied());
    broadcast.insert(
        "rinex".to_string(),
        differing("rinex", |text, _, arithmetic| {
            let model = match arithmetic {
                NequickGArithmetic::Fast => GalileoIonosphereModel::NequickGFast,
                _ => GalileoIonosphereModel::NequickG,
            };
            let options = rinex_options.clone().with_galileo_ionosphere(model);
            let policy = SolvePolicy::default();
            let epochs = solve_spp_from_rinex_obs(&nav_with(text), &obs, &options, true, policy)
                .expect("RINEX solve");
            solution_bits(epochs[0].solution.as_ref().expect("a solution"))
        }),
    );

    let satellites: Vec<String> = kept.iter().map(ToString::to_string).collect();
    let doc = json!({
        "source": source(ctx, "NeQuick-G slant TEC, delay and solves, exact and fast"),
        "satellites": satellites,
        "direct": direct(),
        "broadcast": broadcast,
        "sp3": precise,
    });
    write(&goldens_dir(ctx), "nequick_47.json", &doc);
}

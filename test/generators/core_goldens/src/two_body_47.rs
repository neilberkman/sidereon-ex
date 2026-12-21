//! Core-reference goldens for the two-body element and anomaly conversions,
//! the Gibbs and Lambert velocities, and NRLMSISE-00 at 200 km and at a strong
//! `Ap` near the surface.

use serde_json::{json, Value};
use sidereon_core::astro::anomaly;
use sidereon_core::astro::atmosphere::{local_solar_time, nrlmsise00, NrlmsiseInput};
use sidereon_core::astro::elements::{rv2coe, ClassicalElements, OrbitType};
use sidereon_core::astro::equinoctial::{
    coe2eq, coe2mee, eq2coe, eq2mee, eq2rv, mee2coe, mee2eq, mee2rv, rv2eq, rv2mee,
    EquinoctialElements, ModifiedEquinoctialElements, RetrogradeFactor,
};
use sidereon_core::astro::iod::{gibbs, hgibbs};
use sidereon_core::astro::lambert::{battin, DirectionOfEnergy, DirectionOfMotion};

use crate::{goldens_dir, h, hv, source, write, Context};

const MU: f64 = 398_600.4418;

fn coe_json(coe: &ClassicalElements) -> Value {
    let angle = |value: f64| value.is_finite().then(|| h(value));
    json!({
        "p": h(coe.p), "a": h(coe.a), "ecc": h(coe.ecc), "incl": h(coe.incl),
        "raan": angle(coe.raan), "argp": angle(coe.argp), "nu": angle(coe.nu),
        "arglat": angle(coe.arglat), "truelon": angle(coe.truelon),
        "lonper": angle(coe.lonper),
        "orbit_type": match coe.orbit_type {
            OrbitType::EllipticalInclined => "elliptical_inclined",
            OrbitType::EllipticalEquatorial => "elliptical_equatorial",
            OrbitType::CircularInclined => "circular_inclined",
            OrbitType::CircularEquatorial => "circular_equatorial",
        },
    })
}

fn eq_json(eq: &EquinoctialElements) -> Value {
    json!(hv(&[eq.a, eq.h, eq.k, eq.p, eq.q, eq.lambda]))
}

fn mee_json(mee: &ModifiedEquinoctialElements) -> Value {
    json!(hv(&[mee.p, mee.f, mee.g, mee.h, mee.k, mee.l]))
}

fn state_json((r, v): ([f64; 3], [f64; 3])) -> Value {
    json!([hv(&r), hv(&v)])
}

fn anomalies() -> Value {
    type Convert = fn(f64, f64) -> Result<f64, anomaly::AnomalyError>;
    let conversions: [(&str, Convert); 6] = [
        ("mean_to_eccentric", anomaly::mean_to_eccentric),
        ("eccentric_to_mean", anomaly::eccentric_to_mean),
        ("eccentric_to_true", anomaly::eccentric_to_true),
        ("true_to_eccentric", anomaly::true_to_eccentric),
        ("mean_to_true", anomaly::mean_to_true),
        ("true_to_mean", anomaly::true_to_mean),
    ];
    let mut rows = Vec::new();
    for (value, ecc) in [
        (0.75, 0.0),
        (0.75, 0.1),
        (-2.5, 0.7),
        (1.0e6, 0.3),
        (0.02, 0.9999),
        (0.75, 1.0),
        (1.1, 1.5),
    ] {
        for (name, convert) in conversions {
            rows.push(json!([
                name,
                h(value),
                h(ecc),
                h(convert(value, ecc).expect(name))
            ]));
        }
    }
    json!(rows)
}

fn kepler_solutions() -> Value {
    [
        (0.75, 0.0),
        (1.0, 0.1),
        (3.0, 0.95),
        (0.75, 1.0),
        (4.0, 1.5),
    ]
    .map(|(mean, ecc)| {
        let solution = anomaly::solve_kepler(mean, ecc).expect("Kepler solution");
        json!([h(mean), h(ecc), h(solution.anomaly), solution.iterations])
    })
    .into()
}

fn states() -> Value {
    let cases = [
        (
            [6524.834, 6862.875, 6448.296],
            [4.901327, 5.533756, -1.976341],
            RetrogradeFactor::Prograde,
        ),
        (
            [7000.0, 100.0, 1300.0],
            [-0.5, 7.35, 1.0],
            RetrogradeFactor::Retrograde,
        ),
        // Hyperbolic.
        (
            [7000.0, 100.0, 200.0],
            [0.1, 12.0, 1.0],
            RetrogradeFactor::Prograde,
        ),
    ];
    cases
        .map(|(r, v, factor)| {
            let coe = rv2coe(r, v, MU).expect("rv2coe");
            let eq = rv2eq(r, v, MU, factor).expect("rv2eq");
            let mee = rv2mee(r, v, MU, factor).expect("rv2mee");
            let later = anomaly::propagate_kepler(&coe, MU, 1234.5).expect("propagate_kepler");
            json!({
                "r": hv(&r),
                "v": hv(&v),
                "factor": match factor {
                    RetrogradeFactor::Prograde => "prograde",
                    RetrogradeFactor::Retrograde => "retrograde",
                },
                "rv2coe": coe_json(&coe),
                "propagate_kepler": coe_json(&later),
                "rv2eq": eq_json(&eq),
                "rv2mee": mee_json(&mee),
                "coe2eq": eq_json(&coe2eq(&coe, factor).expect("coe2eq")),
                "coe2mee": mee_json(&coe2mee(&coe, factor).expect("coe2mee")),
                "eq2coe": coe_json(&eq2coe(&eq).expect("eq2coe")),
                "mee2coe": coe_json(&mee2coe(&mee).expect("mee2coe")),
                "eq2rv": state_json(eq2rv(&eq, MU).expect("eq2rv")),
                "mee2rv": state_json(mee2rv(&mee, MU).expect("mee2rv")),
                "eq2mee": mee_json(&eq2mee(&eq).expect("eq2mee")),
                "mee2eq": eq_json(&mee2eq(&mee).expect("mee2eq")),
            })
        })
        .into()
}

fn atmosphere() -> Value {
    let mut rows = Vec::new();
    for alt in [0.0, 30.0, 50.0, 62.0, 80.0, 200.0, 400.0] {
        for ap in [4.0, 600.0, 1000.0, 5000.0] {
            let output = nrlmsise00(&NrlmsiseInput {
                year: 2024,
                doy: 172,
                sec: 29_000.0,
                alt,
                g_lat: 60.0,
                g_long: -70.0,
                lst: local_solar_time(29_000.0, -70.0),
                f107a: 150.0,
                f107: 150.0,
                ap,
                ap_array: None,
            });
            let result = output
                .ok()
                .map(|output| hv(&[output.density(), output.temperature_alt()]));
            rows.push(json!([h(alt), h(ap), result]));
        }
    }
    json!(rows)
}

pub(crate) fn write_goldens(ctx: &Context) {
    let (gibbs_v2, ..) = gibbs(
        &[0.0, 0.0, 6378.1363],
        &[0.0, -4464.696, -5102.509],
        &[0.0, 5740.323, 3189.068],
    )
    .expect("gibbs");
    let (hgibbs_v2, ..) = hgibbs(
        &[3419.85564, 6019.82602, 2784.60022],
        &[2935.91195, 6326.18324, 2660.59584],
        &[2434.95202, 6597.38674, 2521.52311],
        0.0,
        (60.0 + 16.48) / 86400.0,
        (120.0 + 33.04) / 86400.0,
    )
    .expect("hgibbs");
    let lambert = [
        ("short", 0, DirectionOfMotion::Short),
        ("long", 1, DirectionOfMotion::Long),
    ]
    .map(|(name, dm, motion)| {
        let velocities = battin(
            &[7000.0, 100.0, 200.0],
            &[0.0, 8000.0, 500.0],
            &[0.1, 7.4, 1.0],
            motion,
            DirectionOfEnergy::Low,
            0,
            3000.0,
        )
        .expect(name);
        json!([dm, state_json(velocities)])
    });

    let doc = json!({
        "source": source(ctx, "two-body conversions, initial orbits, Lambert, and NRLMSISE-00 at strong Ap"),
        "anomalies": anomalies(),
        "kepler": kepler_solutions(),
        "states": states(),
        "gibbs_v2": hv(&gibbs_v2),
        "hgibbs_v2": hv(&hgibbs_v2),
        "lambert": lambert,
        "atmosphere": atmosphere(),
    });
    write(&goldens_dir(ctx), "two_body_47.json", &doc);
}

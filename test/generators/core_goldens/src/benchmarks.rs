use super::{goldens_dir, h, hv, source, write, Context, F_L1_HZ};
use serde_json::json;
use sidereon_core::astro::elements::{coe2rv, rv2coe};
use sidereon_core::astro::iod::{gauss_angles, gibbs};
use sidereon_core::astro::lambert::{battin, DirectionOfEnergy, DirectionOfMotion};
use sidereon_core::atmosphere::ionosphere::{
    nequick_g_delay_m, nequick_g_stec_tecu, GalileoNequickCoeffs, NequickGRayEval,
};

pub(super) fn write_goldens(ctx: &Context) {
    let mu = 398_600.4418;
    let elements = rv2coe(
        [6524.834, 6862.875, 6448.296],
        [4.901327, 5.533756, -1.976341],
        mu,
    )
    .unwrap();
    let (r, v) = coe2rv(&elements, mu).unwrap();
    let (_, theta12, theta23, copa) = gibbs(
        &[0.0, 0.0, 6378.1363],
        &[0.0, -4464.696, -5102.509],
        &[0.0, 5740.323, 3189.068],
    )
    .unwrap();
    let radians = |degrees: f64| degrees * std::f64::consts::PI / 180.0;
    let (position, velocity) = gauss_angles(
        &[18.667717, 35.664741, 36.996583].map(radians),
        &[0.939913, 45.025748, 67.886655].map(radians),
        &[2456159.5; 3],
        &[0.4864351851851852, 0.49199074074074073, 0.4947685185185185],
        &[
            [4054.881, 2748.195, 4074.237],
            [3956.224, 2888.232, 4074.364],
            [3905.073, 2956.935, 4074.430],
        ],
    )
    .unwrap();
    let radius = 6378.1363;
    let (departure, arrival) = battin(
        &[2.5 * radius, 0.0, 0.0],
        &[1.9151111 * radius, 1.6069690 * radius, 0.0],
        &[0.0, 4.999792554221911, 0.0],
        DirectionOfMotion::Short,
        DirectionOfEnergy::High,
        1,
        92854.234,
    )
    .unwrap();
    let coefficients = GalileoNequickCoeffs {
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
    let cases = json!({
        "source": source(ctx, "Two-body element, IOD, Lambert, and NeQuick-G high-activity ray benchmarks"),
        "elements": hv(&[elements.p, elements.a, elements.ecc, elements.incl,
            elements.raan, elements.argp, elements.nu]),
        "cartesian": [hv(&r), hv(&v)],
        "gibbs_rad": hv(&[theta12, theta23, copa]),
        "gauss": [hv(&position), hv(&velocity)],
        "battin": [hv(&departure), hv(&arrival)],
        "nequick_tecu": h(nequick_g_stec_tecu(&coefficients, &ray).unwrap()),
        "nequick_e1_m": h(nequick_g_delay_m(&coefficients, &ray, F_L1_HZ).unwrap()),
    });
    write(&goldens_dir(ctx), "benchmarks.json", &cases);
}

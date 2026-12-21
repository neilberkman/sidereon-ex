//! Core-reference goldens for NRLMSISE-00 3-hour geomagnetic Ap history
//! evaluations (`gtd7d` with `Flags::metric()` and `switches[9] = -1`).

use serde_json::{json, Value};
use sidereon_core::astro::atmosphere::{
    gtd7, gtd7d, local_solar_time, nrlmsise00, ApArray, Flags, NrlmsiseInput,
};
use sidereon_core::astro::space_weather::parse_csv;
use sidereon_core::astro::time::civil;

use crate::{goldens_dir, h, hv, source, write, Context};

fn ap_history_flags() -> Flags {
    let mut switches = Flags::metric().switches;
    switches[9] = -1;
    Flags::new(switches)
}

#[allow(clippy::too_many_arguments)]
fn eval_daily(
    lat: f64,
    lon: f64,
    alt: f64,
    year: i32,
    doy: i32,
    sec: f64,
    f107: f64,
    f107a: f64,
    ap: f64,
) -> (f64, f64) {
    let input = NrlmsiseInput {
        year,
        doy,
        sec,
        alt,
        g_lat: lat,
        g_long: lon,
        lst: local_solar_time(sec, lon),
        f107a,
        f107,
        ap,
        ap_array: None,
    };
    let out = nrlmsise00(&input).expect("nrlmsise00 daily");
    (out.density(), out.temperature_alt())
}

#[allow(clippy::too_many_arguments)]
fn eval_history(
    lat: f64,
    lon: f64,
    alt: f64,
    year: i32,
    doy: i32,
    sec: f64,
    f107: f64,
    f107a: f64,
    ap: f64,
    ap_array: ApArray,
) -> (f64, f64) {
    let input = NrlmsiseInput {
        year,
        doy,
        sec,
        alt,
        g_lat: lat,
        g_long: lon,
        lst: local_solar_time(sec, lon),
        f107a,
        f107,
        ap,
        ap_array: Some(ap_array),
    };
    let out = gtd7d(&input, &ap_history_flags()).expect("gtd7d ap_array");
    (out.density(), out.temperature_alt())
}

fn pair_json((density, temperature): (f64, f64)) -> Value {
    json!({
        "density": h(density),
        "temperature": h(temperature),
    })
}

pub(crate) fn write_goldens(ctx: &Context) {
    let lat = 28.5;
    let lon = -80.6;
    let alt = 400.0;
    let year = 2024;
    let doy = 172;
    let sec = 43_200.0;
    let f107 = 150.0;
    let f107a = 150.0;

    let daily_default = eval_daily(lat, lon, alt, year, doy, sec, f107, f107a, 4.0);

    let quiet_ap: ApArray = [4.0, 4.0, 3.0, 4.0, 5.0, 4.0, 4.0];
    let quiet_history = eval_history(lat, lon, alt, year, doy, sec, f107, f107a, 4.0, quiet_ap);

    let storm_ap: ApArray = [80.0, 154.0, 132.0, 94.0, 67.0, 48.0, 32.0];
    let storm_history = eval_history(lat, lon, alt, year, doy, sec, f107, f107a, 80.0, storm_ap);
    assert!(storm_history.0 > quiet_history.0);

    let differs_ap: ApArray = [4.0, 111.0, 80.0, 56.0, 32.0, 18.0, 9.0];
    let differs_from_daily =
        eval_history(lat, lon, alt, year, doy, sec, f107, f107a, 4.0, differs_ap);
    assert_ne!(differs_from_daily.0.to_bits(), daily_default.0.to_bits());
    assert_ne!(differs_from_daily.1.to_bits(), daily_default.1.to_bits());

    // High-altitude case (> 500 km) with non-zero longitude and fractional UT
    // seconds to pin gtd7d anomalous oxygen and local solar time handling.
    let hi_lat = -33.8688;
    let hi_lon = 151.2093;
    let hi_alt = 600.0;
    let hi_sec = 7.0 * 3600.0 + 15.0 * 60.0 + 30.5;
    let hi_f107 = 180.0;
    let hi_f107a = 165.0;
    let hi_ap: ApArray = [12.0, 48.0, 39.0, 27.0, 15.0, 11.25, 8.5];
    let hi_input = NrlmsiseInput {
        year,
        doy,
        sec: hi_sec,
        alt: hi_alt,
        g_lat: hi_lat,
        g_long: hi_lon,
        lst: local_solar_time(hi_sec, hi_lon),
        f107a: hi_f107a,
        f107: hi_f107,
        ap: 12.0,
        ap_array: Some(hi_ap),
    };
    let flags = ap_history_flags();
    let hi_gtd7d = gtd7d(&hi_input, &flags).expect("gtd7d high altitude");
    let hi_gtd7 = gtd7(&hi_input, &flags).expect("gtd7 high altitude");
    assert_ne!(hi_gtd7d.density().to_bits(), hi_gtd7.density().to_bits());

    let zero_ap: ApArray = [0.0; 7];
    let zero_history = eval_history(0.0, 0.0, 400.0, year, doy, sec, f107, f107a, 0.0, zero_ap);

    // Space-weather table case from fixtures/space_weather/drag_arc.csv.
    let csv = std::fs::read_to_string(ctx.fixtures.join("space_weather/drag_arc.csv"))
        .expect("read drag_arc.csv");
    let (table, _) = parse_csv(&csv).expect("parse drag_arc.csv").into_parts();
    let epoch_j2000_s = civil::j2000_seconds(2000, 1, 3, 12, 0, 0.0);
    let sw = table.space_weather_at(epoch_j2000_s).expect("sw at epoch");
    let table_ap = table.ap_array_at(epoch_j2000_s).expect("ap_array at epoch");
    let tbl_lat = 51.5;
    let tbl_lon = -0.1;
    let tbl_alt = 450.0;
    let tbl_daily = eval_daily(
        tbl_lat, tbl_lon, tbl_alt, 2000, 3, 43_200.0, sw.f107, sw.f107a, sw.ap,
    );
    let tbl_history = eval_history(
        tbl_lat, tbl_lon, tbl_alt, 2000, 3, 43_200.0, sw.f107, sw.f107a, sw.ap, table_ap,
    );
    assert_ne!(tbl_history.0.to_bits(), tbl_daily.0.to_bits());

    let doc = json!({
        "source": source(ctx, "NRLMSISE-00 gtd7d 3-hour Ap history goldens"),
        "daily_default": pair_json(daily_default),
        "quiet_history": {
            "ap_array": hv(&quiet_ap),
            "result": pair_json(quiet_history),
        },
        "storm_history": {
            "ap_array": hv(&storm_ap),
            "result": pair_json(storm_history),
        },
        "differs_from_daily": {
            "ap_array": hv(&differs_ap),
            "result": pair_json(differs_from_daily),
        },
        "high_altitude_anomalous_oxygen": {
            "ap_array": hv(&hi_ap),
            "result": pair_json((hi_gtd7d.density(), hi_gtd7d.temperature_alt())),
        },
        "zero_history": {
            "ap_array": hv(&zero_ap),
            "result": pair_json(zero_history),
        },
        "space_weather_table": {
            "epoch_j2000_s": h(epoch_j2000_s),
            "f107": h(sw.f107),
            "f107a": h(sw.f107a),
            "ap": h(sw.ap),
            "ap_array": hv(&table_ap),
            "daily": pair_json(tbl_daily),
            "history": pair_json(tbl_history),
        },
    });

    write(&goldens_dir(ctx), "atmosphere_ap_history_47.json", &doc);
}

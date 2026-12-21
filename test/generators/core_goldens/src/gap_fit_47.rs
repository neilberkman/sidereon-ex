//! Core-reference goldens for gap-fit options that no samples can be fitted
//! with: the messages of the refusals of `sp3_orbit_events`.

use std::sync::Arc;

use serde_json::{json, Map, Value};
use sidereon_core::astro::forces::{
    DragParameters, SolidEarthTideGravity, SpaceWeather, SpaceWeatherSource,
};
use sidereon_core::astro::frames::TdbEarthOrientationProvider;
use sidereon_core::astro::propagator::{ForceModelComponents, ForceModelKind, PropagationContext};
use sidereon_core::astro::time::ValidityMode;
use sidereon_core::ephemeris::Sp3;
use sidereon_core::orbit_determination::{OrbitFitEstimator, OrbitFitOptions};
use sidereon_core::satellite_events::{
    sp3_orbit_events, GapFitOptions, SatelliteEventError, Sp3OrbitEventOptions,
};

use crate::{goldens_dir, load_sp3, source, write, Context};

fn refusal(products: &[&Sp3], edit: &dyn Fn(&mut OrbitFitOptions)) -> Value {
    let mut fit = OrbitFitOptions::default();
    edit(&mut fit);
    let mut gap_fit = GapFitOptions::default();
    gap_fit.fit = fit;
    let mut options = Sp3OrbitEventOptions::default();
    options.gap_fit = Some(gap_fit);
    let error = sp3_orbit_events(products, &options).expect_err("refused gap fit");
    let SatelliteEventError::GapFitOptions(cause) = &error else {
        panic!("unexpected refusal: {error}");
    };
    json!({"message": error.to_string(), "source": cause.to_string()})
}

fn tide(options: &mut OrbitFitOptions) {
    options.force_model = ForceModelKind::composite(
        ForceModelComponents::earth_two_body()
            .with_solid_earth_tide(SolidEarthTideGravity::default()),
    );
}

pub(crate) fn write_goldens(ctx: &Context) {
    let day = load_sp3(ctx, "IGS0OPSFIN_20240040000_01D_15M_ORB_G03_G04_G05.SP3");
    let one_day = [&day];

    let cases: [(&str, &dyn Fn(&mut OrbitFitOptions)); 6] = [
        ("space_weather_without_drag", &|options| {
            options.space_weather = Some(SpaceWeatherSource::Fixed(SpaceWeather {
                f107: 150.0,
                f107a: 150.0,
                ap: 4.0,
            }));
        }),
        ("min_ledger_samples", &|options| {
            options.min_ledger_samples = 0;
        }),
        ("max_steps", &|options| {
            options.integrator_options.max_steps = 0;
        }),
        ("tide_without_provider", &tide),
        ("strict_provider", &|options| {
            tide(options);
            options.propagation_context = PropagationContext::new().with_body_fixed_frame_provider(
                Arc::new(TdbEarthOrientationProvider::new().with_validity(ValidityMode::Strict)),
            );
        }),
        ("solver_tolerance", &|options| {
            options.estimator = OrbitFitEstimator::TrustRegion;
            options.solver_options.gtol = -1.0;
        }),
    ];
    let mut refusals = Map::new();
    for (name, edit) in cases {
        refusals.insert(name.to_string(), refusal(&one_day, edit));
    }

    // Fixed space weather is read by a fit only below 1000 km, so the options
    // of a series without such a gap are accepted.
    let mut fit = OrbitFitOptions::default();
    let weather = SpaceWeather {
        f107: -1.0,
        f107a: 150.0,
        ap: 4.0,
    };
    fit.drag = Some(
        DragParameters::from_bc_factor_m2_kg(
            0.02,
            SpaceWeather {
                f107: 150.0,
                ..weather
            },
            1000.0,
        )
        .expect("drag parameters"),
    );
    fit.space_weather = Some(SpaceWeatherSource::Fixed(weather));
    let mut gap_fit = GapFitOptions::default();
    gap_fit.fit = fit;
    let mut options = Sp3OrbitEventOptions::default();
    options.gap_fit = Some(gap_fit);
    sp3_orbit_events(&one_day, &options).expect("fixed space weather no gap reads");

    let doc = json!({
        "source": source(ctx, "satellite_events::sp3_orbit_events refusals of gap-fit options"),
        "refusals": refusals,
    });
    write(&goldens_dir(ctx), "gap_fit_options_47.json", &doc);
}

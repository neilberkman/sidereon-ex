//! SGP4 orbit propagation via the in-house `sidereon_core::astro::sgp4` module
//! (pure-Rust port of Vallado SGP4, bit-exact to non-FMA Vallado at 0 ULP).

use crate::errors;
use rustler::Error;
use rustler::{Encoder, Env, NifResult, Term};
use sidereon_core::astro::forces::{
    DragParameters, EarthRadiationPressure, SchwarzschildRelativity, SolarRadiationPressure,
    SolidEarthPoleTideGravity, SolidEarthTideGravity, SphericalHarmonicGravityConfig,
    ThirdBodyGravity, ZonalCoefficients, ZonalDegrees, ZonalGravity,
};
use sidereon_core::astro::frames::TdbEarthOrientationProvider;
use sidereon_core::astro::propagator::{
    ForceModelComponents, ForceModelKind, IntegratorKind, IntegratorOptions, PropagationContext,
    StatePropagator,
};
use sidereon_core::astro::sgp4::{ElementSet, JulianDate, OpsMode, Satellite};
use sidereon_core::astro::state::CartesianState;
use sidereon_core::astro::time::{civil, ValidityMode};
use sidereon_core::astro::tle::TleElements;
use std::sync::Arc;

type DateTuple = (i32, i32, i32);
type TimeTuple = (i32, i32, i32, i32);
struct DatetimeComponents {
    year: i32,
    month: i32,
    day: i32,
    hour: i32,
    minute: i32,
    second: i32,
    microsecond: i32,
}

fn parse_datetime_tuple(term: Term) -> NifResult<DatetimeComponents> {
    let ((y, m, d), (h, min, s, us)): (DateTuple, TimeTuple) = term.decode()?;
    Ok(DatetimeComponents {
        year: y,
        month: m,
        day: d,
        hour: h,
        minute: min,
        second: s,
        microsecond: us,
    })
}

pub(crate) fn get_map_val<'a, T: rustler::Decoder<'a>>(
    env: Env<'a>,
    map: Term<'a>,
    key: &str,
) -> NifResult<T> {
    let atom = rustler::types::atom::Atom::from_str(env, key)?;
    let val = map.map_get(atom.to_term(env))?;
    val.decode()
}

pub(crate) fn get_opt_map_val<'a, T: rustler::Decoder<'a>>(
    env: Env<'a>,
    map: Term<'a>,
    key: &str,
) -> NifResult<Option<T>> {
    let atom = rustler::types::atom::Atom::from_str(env, key)?;
    match map.map_get(atom.to_term(env)) {
        Ok(val) => val.decode::<Option<T>>(),
        Err(_) => Ok(None),
    }
}

/// Decode the SGP4 [`OpsMode`] selector the Elixir side threads through the
/// pass/visibility/look-angle NIFs as the atom `:afspc` or `:improved`.
///
/// The whole point is that a satellite's passes, visibility, and look angle are
/// built with the *same* opsmode, so the propagation underneath them is
/// consistent rather than silently forced to AFSPC by an element-set helper.
pub(crate) fn opsmode_from_term<'a>(env: Env<'a>, term: Term<'a>) -> NifResult<OpsMode> {
    let atom: rustler::Atom = term.decode()?;
    if atom == rustler::types::atom::Atom::from_str(env, "improved")? {
        Ok(OpsMode::Improved)
    } else if atom == rustler::types::atom::Atom::from_str(env, "afspc")? {
        Ok(OpsMode::Afspc)
    } else {
        Err(rustler::Error::BadArg)
    }
}

fn normalized_force_tokens(forces: &[String], legacy: bool) -> Vec<String> {
    forces
        .iter()
        .map(|force| force.trim().to_ascii_lowercase())
        .filter(|force| !legacy || !force.is_empty())
        .collect()
}

fn has_force(tokens: &[String], aliases: &[&str]) -> bool {
    tokens
        .iter()
        .any(|force| aliases.iter().any(|alias| force == alias))
}

fn no_composite_perturbations(tokens: &[String], legacy: bool) -> bool {
    tokens.iter().all(|force| {
        matches!(
            force.as_str(),
            "twobody" | "two_body" | "two-body" | "j2" | "composite"
        ) || (!legacy && force == "twobody_j2")
    })
}

#[derive(Clone, Copy)]
enum ForceSelectorMode {
    Legacy,
    Display,
    Structured,
}

impl ForceSelectorMode {
    fn legacy(self) -> bool {
        matches!(self, Self::Legacy)
    }

    fn core_error(self, error: sidereon_core::astro::error::PropagationError) -> Error {
        match self {
            Self::Legacy => errors::invalid_input(error),
            Self::Display => Error::Term(Box::new(error.to_string())),
            Self::Structured => crate::force_models::propagation_refusal(error),
        }
    }
}

fn srp_from_tokens(
    tokens: &[String],
    mode: ForceSelectorMode,
) -> NifResult<Option<SolarRadiationPressure>> {
    use sidereon_core::astro::events::eclipse::ShadowFunction;

    for token in tokens {
        if let Some(rest) = token.strip_prefix("srp:") {
            let fields: Vec<&str> = rest.split(':').collect();
            if fields.len() != 2 && (mode.legacy() || fields.len() != 5) {
                return Err(Error::Term(Box::new(
                    "srp token must be srp:cr:area_to_mass",
                )));
            }
            let cr = fields[0]
                .parse::<f64>()
                .map_err(|_| Error::Term(Box::new("invalid srp cr")))?;
            let area_to_mass = fields[1]
                .parse::<f64>()
                .map_err(|_| Error::Term(Box::new("invalid srp area_to_mass")))?;
            let mut model = SolarRadiationPressure::new(cr, area_to_mass)
                .map_err(|error| mode.core_error(error))?;
            if let [_, _, shadow, earth, lunar] = fields.as_slice() {
                if !lunar.is_empty() {
                    let lunar = lunar.parse().map_err(|_| {
                        Error::Term(Box::new("invalid SRP lunar occultation setting"))
                    })?;
                    model = model.with_moon_eclipse(lunar);
                }
                match *shadow {
                    "" => (),
                    "apparent_disc" => {
                        model = model.with_shadow_function(ShadowFunction::ApparentDisc)
                    }
                    "conical" => model = model.with_shadow_function(ShadowFunction::Conical),
                    _ => return Err(Error::Term(Box::new("invalid SRP shadow function"))),
                }
                if !earth.is_empty() {
                    let earth = crate::eclipse::model_from_string((*earth).to_owned())
                        .map_err(|_| Error::Term(Box::new("invalid SRP Earth shadow model")))?;
                    model = model.with_earth_shadow_model(earth);
                }
            }
            return Ok(Some(model));
        }
    }
    Ok(None)
}

fn earth_radiation_from_tokens(
    tokens: &[String],
    mode: ForceSelectorMode,
) -> NifResult<Option<EarthRadiationPressure>> {
    let Some(token) = tokens
        .iter()
        .find_map(|token| token.strip_prefix("earth_radiation_pressure:"))
    else {
        return Ok(None);
    };
    let fields: Vec<_> = token.split(':').collect();
    let [cr, area, lunar] = fields.as_slice() else {
        return Err(Error::Term(Box::new(
            "invalid Earth radiation pressure selector",
        )));
    };
    let cr = cr
        .parse()
        .map_err(|_| Error::Term(Box::new("invalid Earth radiation pressure reflectivity")))?;
    let area = area.parse().map_err(|_| {
        Error::Term(Box::new(
            "invalid Earth radiation pressure area to mass ratio",
        ))
    })?;
    let model = EarthRadiationPressure::new(cr, area).map_err(|error| mode.core_error(error))?;
    if lunar.is_empty() {
        return Ok(Some(model));
    }
    let lunar = lunar.parse().map_err(|_| {
        Error::Term(Box::new(
            "invalid Earth radiation pressure lunar occultation setting",
        ))
    })?;
    Ok(Some(model.with_moon_eclipse(lunar)))
}

fn with_earth_radiation_pressure(
    force: ForceModelKind,
    radiation: Option<EarthRadiationPressure>,
) -> ForceModelKind {
    match (force, radiation) {
        (ForceModelKind::Composite { components }, Some(radiation)) => {
            ForceModelKind::composite(components.with_earth_radiation_pressure(radiation))
        }
        (force, _) => force,
    }
}

fn spherical_harmonic_from_tokens(
    tokens: &[String],
    mode: ForceSelectorMode,
) -> NifResult<Option<SphericalHarmonicGravityConfig>> {
    for token in tokens {
        let (kind, rest) = if let Some(rest) = token.strip_prefix("geopotential:") {
            ("earth", rest)
        } else if let Some(rest) = token.strip_prefix("spherical_harmonic:") {
            ("earth", rest)
        } else if let Some(rest) = token.strip_prefix("spherical-harmonic:") {
            ("earth", rest)
        } else if let Some(rest) = token.strip_prefix("egm96:") {
            ("egm96", rest)
        } else if let Some(rest) = token.strip_prefix("earth_phase_b:") {
            ("earth", rest)
        } else if let Some(rest) = token.strip_prefix("phase_b:") {
            ("earth", rest)
        } else {
            continue;
        };

        let fields: Vec<&str> = rest.split(':').collect();
        if fields.len() != 2 {
            return Err(Error::Term(Box::new(
                "geopotential token must be geopotential:degree:order",
            )));
        }
        let degree = fields[0]
            .parse::<u16>()
            .map_err(|_| Error::Term(Box::new("invalid geopotential degree")))?;
        let order = fields[1]
            .parse::<u16>()
            .map_err(|_| Error::Term(Box::new("invalid geopotential order")))?;
        let config = if kind == "egm96" {
            SphericalHarmonicGravityConfig::egm96(degree, order)
        } else {
            SphericalHarmonicGravityConfig::earth(degree, order)
        }
        .map_err(|error| mode.core_error(error))?;
        return Ok(Some(config));
    }
    Ok(None)
}

fn j2_only_zonal() -> ZonalGravity {
    ZonalGravity::new(
        sidereon_core::astro::constants::MU_EARTH,
        sidereon_core::astro::constants::RE_EARTH,
        ZonalDegrees::J2_ONLY,
        ZonalCoefficients::default(),
    )
}

/// Decode the built-in force selectors for the context-based API.
pub(crate) fn force_model_kind(forces: &[String]) -> NifResult<ForceModelKind> {
    decode_force_model(forces, ForceSelectorMode::Structured)
}

/// Keep the released force-list interpretation for propagation and state fits.
pub(crate) fn legacy_force_model_kind(forces: &[String]) -> NifResult<ForceModelKind> {
    decode_force_model(forces, ForceSelectorMode::Legacy)
}

pub(crate) fn covariance_force_model_kind(forces: &[String]) -> NifResult<ForceModelKind> {
    decode_force_model(forces, ForceSelectorMode::Display)
}

fn validate_force_tokens(tokens: &[String]) -> NifResult<()> {
    for token in tokens {
        let known = if let Some((name, _)) = token.split_once(':') {
            matches!(
                name,
                "srp"
                    | "earth_radiation_pressure"
                    | "geopotential"
                    | "spherical_harmonic"
                    | "spherical-harmonic"
                    | "egm96"
                    | "earth_phase_b"
                    | "phase_b"
                    | "solid_earth_tide"
            )
        } else {
            matches!(
                token.as_str(),
                "twobody"
                    | "two_body"
                    | "two-body"
                    | "j2"
                    | "twobody_j2"
                    | "composite"
                    | "earth_phase_a"
                    | "phase_a"
                    | "earth_phase_b"
                    | "phase_b"
                    | "j2_j6"
                    | "j2-j6"
                    | "zonal"
                    | "zonal_j2_j6"
                    | "zonals"
                    | "sun"
                    | "third_body_sun"
                    | "moon"
                    | "third_body_moon"
                    | "third_body"
                    | "third-body"
                    | "sun_moon"
                    | "relativity"
                    | "schwarzschild"
                    | "solid_earth_tide"
                    | "solid-earth-tide"
                    | "solid_earth_pole_tide"
                    | "solid-earth-pole-tide"
            )
        };
        if !known {
            return Err(Error::Term(Box::new(format!(
                "unknown force token: {token}"
            ))));
        }
    }
    Ok(())
}

fn decode_force_model(forces: &[String], mode: ForceSelectorMode) -> NifResult<ForceModelKind> {
    let legacy = mode.legacy();
    let tokens = normalized_force_tokens(forces, legacy);
    let srp = srp_from_tokens(&tokens, mode)?;
    let earth_radiation = if legacy {
        None
    } else {
        earth_radiation_from_tokens(&tokens, mode)?
    };
    let spherical_harmonic = spherical_harmonic_from_tokens(&tokens, mode)?;
    let tide_system = tide_system_from_tokens(&tokens)?;
    if !legacy {
        validate_force_tokens(&tokens)?;
    }
    let requests_solid_earth_tide =
        has_force(&tokens, &["solid_earth_tide", "solid-earth-tide"]) || tide_system.is_some();

    if has_force(&tokens, &["earth_phase_a", "phase_a"]) {
        if requests_solid_earth_tide {
            return Err(Error::Term(Box::new(
                "earth_phase_a does not accept a solid-earth-tide selector",
            )));
        }
        return Ok(with_earth_radiation_pressure(
            ForceModelKind::earth_phase_a(srp),
            earth_radiation,
        ));
    }
    if has_force(&tokens, &["earth_phase_b", "phase_b"]) && spherical_harmonic.is_none() {
        if requests_solid_earth_tide {
            return Err(Error::Term(Box::new(
                "earth_phase_b does not accept a solid-earth-tide selector",
            )));
        }
        return ForceModelKind::earth_phase_b(
            sidereon_core::astro::forces::EGM96_EMBEDDED_MAX_DEGREE,
            sidereon_core::astro::forces::EGM96_EMBEDDED_MAX_ORDER,
            srp,
        )
        .map(|force| with_earth_radiation_pressure(force, earth_radiation))
        .map_err(|error| mode.core_error(error));
    }

    let wants_j2 = has_force(&tokens, &["j2"]) || (!legacy && has_force(&tokens, &["twobody_j2"]));
    let wants_full_zonal = has_force(
        &tokens,
        &["j2_j6", "j2-j6", "zonal", "zonal_j2_j6", "zonals"],
    );
    let wants_sun = has_force(&tokens, &["sun", "third_body_sun"]);
    let wants_moon = has_force(&tokens, &["moon", "third_body_moon"]);
    let wants_third_body = has_force(&tokens, &["third_body", "third-body", "sun_moon"]);
    let wants_relativity = has_force(&tokens, &["relativity", "schwarzschild"]);
    let wants_solid_earth_tide = requests_solid_earth_tide;
    let wants_solid_earth_pole_tide =
        has_force(&tokens, &["solid_earth_pole_tide", "solid-earth-pole-tide"]);
    let wants_composite = has_force(&tokens, &["composite"])
        || wants_full_zonal
        || wants_sun
        || wants_moon
        || wants_third_body
        || wants_relativity
        || wants_solid_earth_tide
        || wants_solid_earth_pole_tide
        || spherical_harmonic.is_some()
        || srp.is_some()
        || earth_radiation.is_some();

    if wants_j2 && no_composite_perturbations(&tokens, legacy) {
        return Ok(ForceModelKind::two_body_j2());
    }
    if !wants_composite && !wants_j2 {
        return Ok(ForceModelKind::two_body());
    }

    let mut components = ForceModelComponents::earth_two_body();
    if wants_full_zonal {
        let mut zonal = ZonalGravity::earth_j2_through_j6();
        if let Some(tide_system) = tide_system {
            zonal.coefficients.tide_system = tide_system;
        }
        components = components.with_zonal(zonal);
    } else if wants_j2 {
        let mut zonal = j2_only_zonal();
        if let Some(tide_system) = tide_system {
            zonal.coefficients.tide_system = tide_system;
        }
        components = components.with_zonal(zonal);
    }
    if let Some(spherical_harmonic) = spherical_harmonic {
        components = components.with_spherical_harmonic(spherical_harmonic);
    }
    if wants_third_body || (wants_sun && wants_moon) {
        components = components.with_third_body(ThirdBodyGravity::default());
    } else if wants_sun {
        components = components.with_third_body(ThirdBodyGravity::sun());
    } else if wants_moon {
        components = components.with_third_body(ThirdBodyGravity::moon());
    }
    if let Some(srp) = srp {
        components = components.with_solar_radiation_pressure(srp);
    }
    if wants_relativity {
        components = components.with_relativity(SchwarzschildRelativity::default());
    }
    if wants_solid_earth_tide {
        let mut tide = SolidEarthTideGravity::default();
        if let Some(tide_system) = tide_system {
            tide.tide_system = tide_system;
        }
        components = components.with_solid_earth_tide(tide);
    }
    if wants_solid_earth_pole_tide {
        components = components.with_solid_earth_pole_tide(SolidEarthPoleTideGravity::default());
    }

    Ok(with_earth_radiation_pressure(
        ForceModelKind::composite(components),
        earth_radiation,
    ))
}

fn tide_system_from_tokens(
    tokens: &[String],
) -> NifResult<Option<sidereon_core::astro::forces::TideSystem>> {
    let Some(token) = tokens
        .iter()
        .find_map(|token| token.strip_prefix("solid_earth_tide:"))
    else {
        return Ok(None);
    };
    match token {
        "tide_free" => Ok(Some(sidereon_core::astro::forces::TideSystem::TideFree)),
        "zero_tide" => Ok(Some(sidereon_core::astro::forces::TideSystem::ZeroTide)),
        "mean_tide" => Ok(Some(sidereon_core::astro::forces::TideSystem::MeanTide)),
        _ => Err(Error::Term(Box::new("invalid solid-earth-tide system"))),
    }
}

pub(crate) fn propagation_context_for_force_model(
    force_model: ForceModelKind,
) -> PropagationContext {
    propagation_context_for_force_model_with_validity(force_model, ValidityMode::Strict)
}

pub(crate) fn propagation_context_for_force_model_with_validity(
    force_model: ForceModelKind,
    mode: ValidityMode,
) -> PropagationContext {
    if force_model_requires_body_fixed_frame(force_model) {
        PropagationContext::new().with_body_fixed_frame_provider(Arc::new(
            TdbEarthOrientationProvider::new().with_validity(mode),
        ))
    } else {
        PropagationContext::default()
    }
}

fn force_model_requires_body_fixed_frame(force_model: ForceModelKind) -> bool {
    match force_model {
        ForceModelKind::Composite { components } => {
            components.spherical_harmonic.is_some()
                || components.solid_earth_tide.is_some()
                || components.solid_earth_pole_tide.is_some()
        }
        ForceModelKind::TwoBody { .. } | ForceModelKind::TwoBodyJ2 { .. } => false,
    }
}

/// The catalog number a catalog field states: up to nine digits, as an OMM
/// `NORAD_CAT_ID` may state it, or a five-character Alpha-5 TLE field.
fn catalog_number_from_field(field: &str) -> NifResult<u32> {
    let trimmed = field.trim();
    if !trimmed.is_empty() && trimmed.len() <= 9 && trimmed.bytes().all(|b| b.is_ascii_digit()) {
        return trimmed.parse::<u32>().map_err(errors::invalid_input);
    }
    sidereon_core::astro::tle::decode_catalog_number(trimmed).map_err(errors::invalid_input)
}

pub(crate) fn elements_from_map<'a>(env: Env<'a>, tle_map: Term<'a>) -> NifResult<ElementSet> {
    // The Elixir side carries the SGP4 mean elements plus the full four-digit
    // epoch year and fractional day (it derives the year from its own datetime,
    // so no two-digit-year pivot is reconstructed here). The core moved the
    // TLE-to-IR mapping (and the exact Vallado days2mdhms/jday epoch math) behind
    // `TleElements::to_element_set`, so build that public IR and convert through
    // the single canonical path.
    // The mean-motion derivatives are `nil` when the source states none. SGP4
    // stores them with the element set but does not propagate with them, so
    // the TLE bridge runs with 0 in their place and the element set then
    // carries them as stated.
    let mean_motion_dot: Option<f64> = get_map_val(env, tle_map, "mean_motion_dot")?;
    let mean_motion_double_dot: Option<f64> = get_map_val(env, tle_map, "mean_motion_double_dot")?;
    // The catalog number as the element set carries it: `None` when the
    // elements state none, as an OMM without `NORAD_CAT_ID` may; otherwise the
    // number a TLE field (five digits or Alpha-5) or an OMM (up to nine digits)
    // states.
    let catalog_field: Option<String> = get_map_val(env, tle_map, "catalog_number")?;
    let catalog_number = catalog_field
        .as_deref()
        .map(catalog_number_from_field)
        .transpose()?;
    let ephemeris_type: Option<i32> = get_opt_map_val::<i64>(env, tle_map, "ephemeris_type")?
        .map(|v| i32::try_from(v).map_err(errors::invalid_input))
        .transpose()?;
    let elements = TleElements {
        // The TLE bridge forms the epoch from the year and day and decodes a
        // TLE catalog field. A catalog number no five-column field states (none,
        // or more than five digits) is not a TLE field; the bridge then gets
        // the TLE spelling of zero, and the element set is given the elements'
        // own catalog number below, so the bridge's value is never used.
        catalog_number: match (catalog_field.as_deref(), catalog_number) {
            (Some(field), Some(_)) if field.trim().len() <= 5 => field.trim().to_string(),
            _ => "00000".to_string(),
        },
        classification: String::new(),
        international_designator: String::new(),
        epoch_year: get_map_val(env, tle_map, "epoch_year")?,
        epoch_day_of_year: get_map_val(env, tle_map, "epochdays")?,
        mean_motion_dot: mean_motion_dot.unwrap_or(0.0),
        mean_motion_double_dot: mean_motion_double_dot.unwrap_or(0.0),
        mean_motion_double_dot_text: None,
        bstar: get_map_val(env, tle_map, "bstar")?,
        bstar_text: None,
        // Forward the ephemeris type so `to_element_set()` refuses non-SGP4
        // records such as SGP4-XP (`ephemeris_type: 4`).
        ephemeris_type,
        elset_number: None,
        inclination_deg: get_map_val(env, tle_map, "inclination_deg")?,
        raan_deg: get_map_val(env, tle_map, "raan_deg")?,
        eccentricity: get_map_val(env, tle_map, "eccentricity")?,
        arg_perigee_deg: get_map_val(env, tle_map, "arg_perigee_deg")?,
        mean_anomaly_deg: get_map_val(env, tle_map, "mean_anomaly_deg")?,
        mean_motion: get_map_val(env, tle_map, "mean_motion")?,
        rev_number: None,
    };

    let mut element_set = elements.to_element_set().map_err(errors::invalid_input)?;
    // Elements the core formed from an OMM carry its exact split Julian date,
    // which keeps femtoseconds and a UTC leap second the year and day cannot.
    let epoch_jd: Option<(f64, f64)> = get_map_val(env, tle_map, "epoch_jd")?;
    if let Some((whole, fraction)) = epoch_jd {
        element_set.epoch = sidereon_core::astro::sgp4::JulianDate(whole, fraction);
    }
    // Elements the core formed from an OMM whose epoch python-sgp4 reads carry
    // that epoch's day count since 1949-12-31, with which SGP4 is initialised as
    // python-sgp4 initialises an OMM.
    element_set.omm_epoch_days = get_map_val(env, tle_map, "omm_epoch_days")?;
    element_set.catalog_number = catalog_number;
    element_set.mean_motion_dot = mean_motion_dot;
    element_set.mean_motion_double_dot = mean_motion_double_dot;
    Ok(element_set)
}

pub(crate) fn propagate_with_elements_impl<'a>(
    env: Env<'a>,
    tle_map: Term<'a>,
    datetime_tuple: Term<'a>,
) -> NifResult<Term<'a>> {
    let ok = rustler::types::atom::Atom::from_str(env, "ok")?;
    let error = rustler::types::atom::Atom::from_str(env, "error")?;

    let elements = elements_from_map(env, tle_map)?;

    let dt = parse_datetime_tuple(datetime_tuple)?;

    // AFSPC opsmode: matches the historical sidereon behavior (which used the
    // third-party sgp4 crate's `_afspc_compatibility_mode` functions). The
    // Skyfield reference values stored in oracle tests were calibrated to
    // AFSPC, so we preserve that mode for compatibility.
    let satellite = match Satellite::from_elements_with_opsmode(&elements, OpsMode::Afspc) {
        Ok(s) => s,
        Err(e) => return Ok((error, format!("SGP4 init: {e}")).encode(env)),
    };

    // Compute the target Julian Date from the supplied UTC components and let
    // Satellite::propagate_jd subtract the satrec's *cached* exact epoch
    // internally. This avoids any precision drift that would otherwise come
    // from computing the epoch JD a second time on this side.
    let target_jd = match utc_components_to_jd_split(&dt) {
        Some(jd) => jd,
        None => return Ok((error, "invalid datetime").encode(env)),
    };

    match satellite.propagate_jd(target_jd) {
        Ok(pred) => {
            let pos = (pred.position[0], pred.position[1], pred.position[2]);
            let vel = (pred.velocity[0], pred.velocity[1], pred.velocity[2]);
            Ok((ok, (pos, vel)).encode(env))
        }
        Err(e) => Ok((error, format!("SGP4 propagate: {e}")).encode(env)),
    }
}

/// Adaptive Dormand-Prince 5(4) numerical propagation of a raw ECI Cartesian
/// state over a relative span `dt_seconds`. Marshals the public options into
/// the core driver and returns `{:ok, {{rx, ry, rz}, {vx, vy, vz}}}` or
/// `{:error, atom}`.
pub(crate) fn propagate_dp54_impl(
    env: Env<'_>,
    position_km: (f64, f64, f64),
    velocity_km_s: (f64, f64, f64),
    dt_seconds: f64,
    forces: Vec<String>,
    abs_tol: f64,
    rel_tol: f64,
) -> NifResult<Term<'_>> {
    propagate_dp54_impl_with_drag(
        env,
        position_km,
        velocity_km_s,
        dt_seconds,
        forces,
        abs_tol,
        rel_tol,
        None,
    )
}

#[allow(clippy::too_many_arguments)]
pub(crate) fn propagate_dp54_impl_with_drag(
    env: Env<'_>,
    position_km: (f64, f64, f64),
    velocity_km_s: (f64, f64, f64),
    dt_seconds: f64,
    forces: Vec<String>,
    abs_tol: f64,
    rel_tol: f64,
    drag: Option<DragParameters>,
) -> NifResult<Term<'_>> {
    let ok = rustler::types::atom::Atom::from_str(env, "ok")?;
    let error = rustler::types::atom::Atom::from_str(env, "error")?;

    let mut options = IntegratorOptions::default();
    options.abs_tol = abs_tol;
    options.rel_tol = rel_tol;
    let force_model = legacy_force_model_kind(&forces)?;
    let context = propagation_context_for_force_model(force_model);
    let propagator = StatePropagator {
        initial: CartesianState::new(
            0.0,
            [position_km.0, position_km.1, position_km.2],
            [velocity_km_s.0, velocity_km_s.1, velocity_km_s.2],
        ),
        force_model,
        integrator: IntegratorKind::Dp54,
        options,
        drag,
        space_weather: None,
    };

    match propagator.ephemeris_with_context(&[dt_seconds], &context) {
        Ok(states) => {
            let state = states[0];
            let pos = state.position_array();
            let vel = state.velocity_array();
            let r = (pos[0], pos[1], pos[2]);
            let v = (vel[0], vel[1], vel[2]);
            Ok((ok, (r, v)).encode(env))
        }
        Err(_) => {
            let reason = rustler::types::atom::Atom::from_str(env, "propagation_failed")?;
            Ok((error, reason).encode(env))
        }
    }
}

#[allow(clippy::too_many_arguments)]
pub(crate) fn propagate_dp54_impl_with_drag_and_space_weather(
    env: Env<'_>,
    position_km: (f64, f64, f64),
    velocity_km_s: (f64, f64, f64),
    epoch_tdb_seconds: f64,
    dt_seconds: f64,
    forces: Vec<String>,
    abs_tol: f64,
    rel_tol: f64,
    drag: DragParameters,
    table: rustler::ResourceArc<crate::space_weather::SpaceWeatherTableResource>,
    policy: Option<crate::space_weather::SpaceWeatherPolicyTerm>,
) -> NifResult<Term<'_>> {
    let ok = rustler::types::atom::Atom::from_str(env, "ok")?;
    let error = rustler::types::atom::Atom::from_str(env, "error")?;

    let mut options = IntegratorOptions::default();
    options.abs_tol = abs_tol;
    options.rel_tol = rel_tol;
    let force_model = legacy_force_model_kind(&forces)?;
    let context = propagation_context_for_force_model(force_model);
    let propagator = StatePropagator {
        initial: CartesianState::new(
            epoch_tdb_seconds,
            [position_km.0, position_km.1, position_km.2],
            [velocity_km_s.0, velocity_km_s.1, velocity_km_s.2],
        ),
        force_model,
        integrator: IntegratorKind::Dp54,
        options,
        drag: Some(drag),
        space_weather: Some(crate::space_weather::table_source(&table, policy)),
    };

    match propagator.ephemeris_with_context(&[epoch_tdb_seconds + dt_seconds], &context) {
        Ok(states) => {
            let state = states[0];
            let pos = state.position_array();
            let vel = state.velocity_array();
            let r = (pos[0], pos[1], pos[2]);
            let v = (vel[0], vel[1], vel[2]);
            Ok((ok, (r, v)).encode(env))
        }
        Err(_) => {
            let reason = rustler::types::atom::Atom::from_str(env, "propagation_failed")?;
            Ok((error, reason).encode(env))
        }
    }
}

/// Build a split-form Julian date `(jd_whole, jd_fraction)` from a UTC calendar
/// tuple. Returns `None` for an out-of-range month/day.
///
/// The calendar arithmetic delegates to [`civil::split_julian_date`] (the single
/// core civil-time conversion); only the input range guard and the microsecond
/// fold into fractional seconds remain on this side.
fn utc_components_to_jd_split(dt: &DatetimeComponents) -> Option<JulianDate> {
    if dt.month < 1 || dt.month > 12 || dt.day < 1 || dt.day > 31 {
        return None;
    }
    let second = dt.second as f64 + dt.microsecond as f64 / 1_000_000.0;
    let (jd_whole, jd_fraction) =
        civil::split_julian_date(dt.year, dt.month, dt.day, dt.hour, dt.minute, second);
    Some(JulianDate(jd_whole, jd_fraction))
}

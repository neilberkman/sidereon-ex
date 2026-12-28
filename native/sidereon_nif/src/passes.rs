//! Rustler boundary for TLE pass prediction.
//!
//! The pass search itself lives in `sidereon_core::astro::passes`; this module only
//! decodes Sidereon terms and encodes unix-microsecond pass rows.

use crate::propagation::{
    checked_elements_from_map, elements_from_map, get_map_val, opsmode_from_term, ElementsError,
};
use crate::time::{decode_instant_term, encode_instant_term, encode_rtklib_epoch};
use rustler::{Atom, Encoder, Env, Error, NifResult, Term};
use sidereon_core::astro::passes::{
    find_exact_passes, find_exact_passes_batch_parallel,
    find_exact_passes_batch_parallel_with_opsmode, find_exact_passes_batch_parallel_with_validity,
    find_exact_passes_batch_serial, find_exact_passes_batch_serial_with_opsmode,
    find_exact_passes_batch_serial_with_validity, find_exact_passes_for_satellite,
    find_exact_passes_for_satellite_with_validity, find_exact_passes_with_opsmode,
    find_exact_passes_with_validity, find_passes_for_satellite, ground_track,
    ground_track_batch_serial, look_angle_arc_at_instants,
    look_angle_arc_at_instants_with_validity, look_angle_at_instant,
    look_angle_at_instant_with_validity, look_angle_batch_at_instants_parallel,
    look_angle_batch_at_instants_parallel_with_validity, look_angle_batch_at_instants_serial,
    look_angle_batch_at_instants_serial_with_validity, look_angle_batch_serial,
    pass_instant_to_utc_epoch as core_pass_instant_to_utc_epoch, visible_from_satellites_outcomes,
    ExactSatellitePass, GroundStation, LookAngleError, PassError as CorePassError,
    PassFinderOptions, UtcInstant,
};
use sidereon_core::astro::sgp4::{ElementSet, OpsMode, Satellite};
use sidereon_core::astro::time::{Instant, ValidityMode};

mod atoms {
    rustler::atoms! {
        ok,
        error,
        strict,
        permissive,
        unconvertible_pass_instant,
        invalid_input
    }
}

type DateTuple = (i32, i32, i32);
type TimeTuple = (i32, i32, i32, i32);
type PassTerm = (i64, i64, f64, i64);
type Vec3 = (f64, f64, f64);
/// One satellite's arc as `[{azimuth_deg, elevation_deg, range_km}, ...]` (look
/// angles) or `[{lat_deg, lon_deg, alt_km}, ...]` (ground track), one per epoch.
type Arc = Vec<Vec3>;
/// One constellation pass: fleet-order satellite index, catalog number, and the
/// `(aos_us, los_us, max_elevation_deg, culmination_us)` pass geometry.
pub(crate) type FleetPassTerm = (u32, Option<String>, i64, i64, f64, i64);

#[allow(clippy::too_many_arguments)]
pub(crate) fn predict_passes_impl<'a>(
    env: Env<'a>,
    tle_map: Term<'a>,
    station_latitude_deg: f64,
    station_longitude_deg: f64,
    station_altitude_m: f64,
    start_datetime: Term<'a>,
    end_datetime: Term<'a>,
    min_elevation_deg: f64,
    elevation_mask_deg: f64,
    step_seconds: i64,
    time_tolerance_seconds: f64,
    opsmode: Term<'a>,
) -> NifResult<Term<'a>> {
    let elements = match checked_elements_from_map(env, tle_map) {
        Ok(elements) => elements,
        Err(error) => {
            return Ok((atoms::error(), elements_error_term(env, error)?).encode(env));
        }
    };
    let opsmode = opsmode_from_term(env, opsmode)?;
    let start_time = instant_from_datetime_tuple(start_datetime)?;
    let end_time = instant_from_datetime_tuple(end_datetime)?;
    let station = GroundStation {
        latitude_deg: station_latitude_deg,
        longitude_deg: station_longitude_deg,
        altitude_m: station_altitude_m,
    };
    // `:min_elevation` is a *peak-elevation* filter (see `Sidereon.Passes`): it
    // drops passes whose maximum elevation is below the threshold, while rise/
    // set/duration reference `:elevation_mask_deg` (0 degrees by default).
    if !(min_elevation_deg.is_finite() && (-90.0..=90.0).contains(&min_elevation_deg)) {
        return Err(crate::errors::invalid_input(()));
    }
    let options = PassFinderOptions::default()
        .with_elevation_mask_deg(elevation_mask_deg)
        .with_coarse_step_seconds(step_seconds as f64)
        .with_time_tolerance_seconds(time_tolerance_seconds);
    validate_station_basic(station)
        .and_then(|()| validate_options_basic(options))
        .map_err(|_| crate::errors::invalid_input(()))?;
    // Build the SGP4 satellite with the *requested* opsmode and run the
    // satellite-based pass finder, so the pass times come from the same
    // initialized handle (and same opsmode) the look-angle path uses, instead
    // of the element-set helper that silently forces AFSPC.
    let satellite = match Satellite::from_elements_with_opsmode(&elements, opsmode) {
        Ok(satellite) => satellite,
        Err(error) => {
            let reason = crate::ndm_errors::sgp4_error_term(env, &error);
            return Ok((atoms::error(), reason).encode(env));
        }
    };

    let passes = match find_passes_for_satellite(&satellite, station, start_time, end_time, options)
    {
        Ok(passes) => passes,
        Err(error) => return Ok((atoms::error(), pass_error_term(env, &error)).encode(env)),
    };
    Ok(passes
        .into_iter()
        .filter(|pass| pass.max_elevation_deg >= min_elevation_deg)
        .map(|pass| {
            (
                pass.aos.unix_microseconds(),
                pass.los.unix_microseconds(),
                pass.max_elevation_deg,
                pass.culmination.unix_microseconds(),
            )
        })
        .collect::<Vec<PassTerm>>()
        .encode(env))
}

pub(crate) fn instant_from_datetime_tuple(datetime: Term) -> NifResult<UtcInstant> {
    let ((year, month, day), (hour, minute, second, microsecond)): (DateTuple, TimeTuple) =
        datetime.decode()?;
    UtcInstant::from_utc(year, month, day, hour, minute, second, microsecond).ok_or(Error::BadArg)
}

/// `{:ok, {outcomes, degraded}}` with one outcome for each satellite in fleet order:
/// `{:ok, nil}` for one below the elevation, `{:ok, row}` or `{:error, reason}`.
#[allow(clippy::too_many_arguments)]
#[rustler::nif(schedule = "DirtyCpu")]
fn constellation_visible<'a>(
    env: Env<'a>,
    tle_maps: Vec<Term<'a>>,
    station_latitude_deg: f64,
    station_longitude_deg: f64,
    station_altitude_m: f64,
    datetime: Term<'a>,
    min_elevation_deg: f64,
    opsmode: Term<'a>,
    validity: Atom,
) -> NifResult<Term<'a>> {
    let opsmode = opsmode_from_term(env, opsmode)?;
    let instant = instant_from_datetime_tuple(datetime)?;
    let validity = match decode_validity_atom(validity) {
        Ok(validity) => validity,
        Err((field, reason)) => {
            return Ok((atoms::error(), (atoms::invalid_input(), field, reason)).encode(env));
        }
    };
    let station = GroundStation {
        latitude_deg: station_latitude_deg,
        longitude_deg: station_longitude_deg,
        altitude_m: station_altitude_m,
    };
    let mut satellites = Vec::with_capacity(tle_maps.len());
    let mut fleet = Vec::with_capacity(tle_maps.len());
    for tle_map in tle_maps {
        let catalog_number: Option<String> = get_map_val(env, tle_map, "catalog_number")?;
        fleet.push(match fleet_satellite(env, tle_map, opsmode)? {
            Ok((_elements, satellite)) => {
                satellites.push(satellite);
                Ok(catalog_number)
            }
            Err(reason) => Err(reason),
        });
    }
    // The core labels its rows with a string; the rows here are told apart by their order.
    let ids = vec![String::new(); satellites.len()];
    let found = match visible_from_satellites_outcomes(
        &satellites,
        &ids,
        station,
        instant,
        min_elevation_deg,
        validity,
    ) {
        Ok(found) => found,
        Err(error) => return Ok((atoms::error(), pass_error_term(env, &error)).encode(env)),
    };
    let mut rows = found.value.into_iter();
    let mut outcomes = Vec::with_capacity(fleet.len());
    for slot in fleet {
        let outcome = match slot {
            Err(reason) => (atoms::error(), reason).encode(env),
            Ok(catalog_number) => match rows.next().ok_or(Error::BadArg)? {
                Err(error) => (atoms::error(), pass_error_term(env, &error)).encode(env),
                Ok(row) => {
                    let row = row.map(|v| {
                        let [x, y, z] = v.position_km;
                        let place = (x, y, z);
                        (
                            catalog_number,
                            v.elevation_deg,
                            v.azimuth_deg,
                            v.range_km,
                            place,
                        )
                    });
                    (atoms::ok(), row).encode(env)
                }
            },
        };
        outcomes.push(outcome);
    }
    let degraded = found.degraded.map(crate::errors::degrade_reason_atom);
    Ok((atoms::ok(), (outcomes, degraded)).encode(env))
}

/// Per-epoch sub-satellite (ground-track) geodetic points for one satellite.
///
/// Wraps core `passes::ground_track`, which composes the existing
/// propagate -> TEME->GCRS -> GCRS->ECEF -> geodetic transforms. The NIF only
/// builds the satellite with the requested opsmode and bridges the core's
/// radians + meters back to the degrees + kilometres convention used by
/// `Sidereon.Geodetic`.
pub(crate) fn ground_track_impl<'a>(
    env: Env<'a>,
    tle_map: Term<'a>,
    datetimes: Vec<Term<'a>>,
    opsmode: Term<'a>,
) -> NifResult<Term<'a>> {
    let ok = rustler::types::atom::Atom::from_str(env, "ok")?;
    let error = rustler::types::atom::Atom::from_str(env, "error")?;

    let elements = elements_from_map(env, tle_map)?;
    let opsmode = opsmode_from_term(env, opsmode)?;
    let instants = datetimes
        .into_iter()
        .map(instant_from_datetime_tuple)
        .collect::<NifResult<Vec<_>>>()?;
    // An empty input list has no sub-points to compute and never needs a
    // satellite, so `{:ok, []}` is the answer regardless of element validity.
    // Reserve that empty result for empty input ONLY.
    if instants.is_empty() {
        return Ok((ok, Vec::<Vec3>::new()).encode(env));
    }
    // For a non-empty list a failed SGP4 init is a real failure: surface it as
    // `{:error, "SGP4 init: ..."}` (matching `tle_look_angle`) instead of
    // masking it as `{:ok, []}`, honoring the "one geodetic point per datetime,
    // or an error" contract shared by `geodetic/2` and `look_angle/4`.
    let satellite = match Satellite::from_elements_with_opsmode(&elements, opsmode) {
        Ok(satellite) => satellite,
        Err(err) => return Ok((error, format!("SGP4 init: {err}")).encode(env)),
    };
    let points: Vec<Vec3> = ground_track(&satellite, &instants)
        .map_err(crate::errors::invalid_input)?
        .into_iter()
        .map(|p| {
            (
                p.lat_rad.to_degrees(),
                p.lon_rad.to_degrees(),
                p.height_m / 1000.0,
            )
        })
        .collect();
    Ok((ok, points).encode(env))
}

/// Topocentric az/el/range arcs for a whole constellation over a shared epoch
/// grid, in fleet order (element `i` is satellite `i`'s arc).
///
/// Builds each satellite once with the requested opsmode and hands the valid
/// fleet to the shared core `look_angle_batch_serial`. A satellite whose
/// well-formed element set fails SGP4 init (or whose arc errors on propagation)
/// yields an empty arc, so the result stays index-aligned with the constellation
/// (mirroring the WASM `Constellation.lookAngleArcs`).
#[allow(clippy::too_many_arguments)]
pub(crate) fn constellation_look_angle_arcs_impl<'a>(
    env: Env<'a>,
    tle_maps: Vec<Term<'a>>,
    station_latitude_deg: f64,
    station_longitude_deg: f64,
    station_altitude_m: f64,
    datetimes: Vec<Term<'a>>,
    opsmode: Term<'a>,
) -> NifResult<Vec<Arc>> {
    let opsmode = opsmode_from_term(env, opsmode)?;
    let station = GroundStation {
        latitude_deg: station_latitude_deg,
        longitude_deg: station_longitude_deg,
        altitude_m: station_altitude_m,
    };
    let instants = datetimes
        .into_iter()
        .map(instant_from_datetime_tuple)
        .collect::<NifResult<Vec<_>>>()?;

    let satellite_count = tle_maps.len();
    let mut satellites = Vec::with_capacity(satellite_count);
    let mut fleet_indices = Vec::with_capacity(satellite_count);
    for (index, tle_map) in tle_maps.into_iter().enumerate() {
        let elements = elements_from_map(env, tle_map)?;
        if let Ok(satellite) = Satellite::from_elements_with_opsmode(&elements, opsmode) {
            satellites.push(satellite);
            fleet_indices.push(index);
        }
    }

    // Empty arc placeholder for every fleet slot; filled in for the satellites
    // that built, by mapping the compact batch result back to its fleet index.
    let mut arcs: Vec<Arc> = vec![Vec::new(); satellite_count];
    for (compact_index, arc) in look_angle_batch_serial(&satellites, station, &instants)
        .into_iter()
        .enumerate()
    {
        if let Ok(looks) = arc {
            arcs[fleet_indices[compact_index]] = looks
                .into_iter()
                .map(|l| (l.azimuth_deg, l.elevation_deg, l.range_km))
                .collect();
        }
    }
    Ok(arcs)
}

/// Detailed fleet look-angle outcomes, with exactly one indexed result per
/// element set. Legacy `constellation_look_angle_arcs_impl` keeps its existing
/// empty-arc representation.
#[allow(clippy::too_many_arguments)]
pub(crate) fn constellation_look_angle_arcs_detailed_impl<'a>(
    env: Env<'a>,
    tle_maps: Vec<Term<'a>>,
    station_latitude_deg: f64,
    station_longitude_deg: f64,
    station_altitude_m: f64,
    datetimes: Vec<Term<'a>>,
    opsmode: Term<'a>,
) -> NifResult<Vec<(usize, Term<'a>)>> {
    let opsmode = opsmode_from_term(env, opsmode)?;
    let station = GroundStation {
        latitude_deg: station_latitude_deg,
        longitude_deg: station_longitude_deg,
        altitude_m: station_altitude_m,
    };
    let instants = datetimes
        .into_iter()
        .map(instant_from_datetime_tuple)
        .collect::<NifResult<Vec<_>>>()?;
    let mut slots = Vec::with_capacity(tle_maps.len());
    let mut satellites = Vec::with_capacity(tle_maps.len());
    for tle_map in tle_maps {
        let elements = elements_from_map(env, tle_map)?;
        match Satellite::from_elements_with_opsmode(&elements, opsmode) {
            Ok(satellite) => {
                satellites.push(satellite);
                slots.push(Ok(()));
            }
            Err(error) => slots.push(Err(error)),
        }
    }
    let mut arcs = look_angle_batch_serial(&satellites, station, &instants).into_iter();
    slots
        .into_iter()
        .enumerate()
        .map(|(index, slot)| {
            let outcome = match slot {
                Err(error) => (
                    atoms::error(),
                    crate::coverage::look_angle_error_term(
                        env,
                        &sidereon_core::astro::passes::LookAngleError::Init(error),
                    ),
                )
                    .encode(env),
                Ok(()) => match arcs.next().expect("core keeps initialized fleet order") {
                    Ok(looks) => (
                        atoms::ok(),
                        looks
                            .into_iter()
                            .map(|look| (look.azimuth_deg, look.elevation_deg, look.range_km))
                            .collect::<Vec<_>>(),
                    )
                        .encode(env),
                    Err(error) => (
                        atoms::error(),
                        crate::coverage::look_angle_error_term(env, &error),
                    )
                        .encode(env),
                },
            };
            Ok((index, outcome))
        })
        .collect()
}

/// Sub-satellite WGS84 ground tracks for a whole constellation over a shared
/// epoch grid, in fleet order (element `i` is satellite `i`'s track).
///
/// Builds each satellite once with the requested opsmode and hands the valid
/// fleet to the shared core `ground_track_batch_serial`. A satellite that fails
/// SGP4 init or whose track errors yields an empty track, keeping the result
/// index-aligned. Radians/metres are bridged back to the degrees/kilometres
/// convention used by `Sidereon.Geodetic`.
pub(crate) fn constellation_ground_tracks_impl<'a>(
    env: Env<'a>,
    tle_maps: Vec<Term<'a>>,
    datetimes: Vec<Term<'a>>,
    opsmode: Term<'a>,
) -> NifResult<Vec<Arc>> {
    let opsmode = opsmode_from_term(env, opsmode)?;
    let instants = datetimes
        .into_iter()
        .map(instant_from_datetime_tuple)
        .collect::<NifResult<Vec<_>>>()?;

    let satellite_count = tle_maps.len();
    let mut satellites = Vec::with_capacity(satellite_count);
    let mut fleet_indices = Vec::with_capacity(satellite_count);
    for (index, tle_map) in tle_maps.into_iter().enumerate() {
        let elements = elements_from_map(env, tle_map)?;
        if let Ok(satellite) = Satellite::from_elements_with_opsmode(&elements, opsmode) {
            satellites.push(satellite);
            fleet_indices.push(index);
        }
    }

    let mut tracks: Vec<Arc> = vec![Vec::new(); satellite_count];
    for (compact_index, track) in ground_track_batch_serial(&satellites, &instants)
        .into_iter()
        .enumerate()
    {
        if let Ok(points) = track {
            tracks[fleet_indices[compact_index]] = points
                .into_iter()
                .map(|p| {
                    (
                        p.lat_rad.to_degrees(),
                        p.lon_rad.to_degrees(),
                        p.height_m / 1000.0,
                    )
                })
                .collect();
        }
    }
    Ok(tracks)
}

/// Detailed fleet ground-track outcomes, retaining initialization, propagation,
/// and strict-UT1 failures in their original input slots.
pub(crate) fn constellation_ground_tracks_detailed_impl<'a>(
    env: Env<'a>,
    tle_maps: Vec<Term<'a>>,
    datetimes: Vec<Term<'a>>,
    opsmode: Term<'a>,
) -> NifResult<Vec<(usize, Term<'a>)>> {
    let opsmode = opsmode_from_term(env, opsmode)?;
    let instants = datetimes
        .into_iter()
        .map(instant_from_datetime_tuple)
        .collect::<NifResult<Vec<_>>>()?;
    let mut slots = Vec::with_capacity(tle_maps.len());
    let mut satellites = Vec::with_capacity(tle_maps.len());
    for tle_map in tle_maps {
        let elements = elements_from_map(env, tle_map)?;
        match Satellite::from_elements_with_opsmode(&elements, opsmode) {
            Ok(satellite) => {
                satellites.push(satellite);
                slots.push(Ok(()));
            }
            Err(error) => slots.push(Err(error)),
        }
    }
    let mut tracks = ground_track_batch_serial(&satellites, &instants).into_iter();
    slots
        .into_iter()
        .enumerate()
        .map(|(index, slot)| {
            let outcome = match slot {
                Err(error) => (
                    atoms::error(),
                    crate::coverage::look_angle_error_term(
                        env,
                        &sidereon_core::astro::passes::LookAngleError::Init(error),
                    ),
                )
                    .encode(env),
                Ok(()) => match tracks.next().expect("core keeps initialized fleet order") {
                    Ok(points) => (
                        atoms::ok(),
                        points
                            .into_iter()
                            .map(|p| {
                                (
                                    p.lat_rad.to_degrees(),
                                    p.lon_rad.to_degrees(),
                                    p.height_m / 1000.0,
                                )
                            })
                            .collect::<Vec<_>>(),
                    )
                        .encode(env),
                    Err(error) => (
                        atoms::error(),
                        crate::coverage::look_angle_error_term(env, &error),
                    )
                        .encode(env),
                },
            };
            Ok((index, outcome))
        })
        .collect()
}

/// Passes for a whole constellation over a window, flattened across the fleet:
/// each row carries the fleet-order satellite index and its catalog number.
///
/// Per-satellite loop over the core `find_passes_for_satellite`, building each
/// satellite with the requested opsmode. `min_elevation_deg` is the same
/// peak-elevation filter as `predict_passes` (AOS/LOS stay on the 0-degree
/// horizon; a pass is dropped when its culmination is below the threshold), so
/// constellation passes are consistent with `Sidereon.Passes.predict`. A
/// satellite that SGP4 refuses or whose search fails is the error of the call.
#[allow(clippy::too_many_arguments)]
pub(crate) fn constellation_passes_impl<'a>(
    env: Env<'a>,
    tle_maps: Vec<Term<'a>>,
    station_latitude_deg: f64,
    station_longitude_deg: f64,
    station_altitude_m: f64,
    start_datetime: Term<'a>,
    end_datetime: Term<'a>,
    min_elevation_deg: f64,
    elevation_mask_deg: f64,
    step_seconds: i64,
    time_tolerance_seconds: f64,
    opsmode: Term<'a>,
) -> NifResult<Term<'a>> {
    let opsmode = opsmode_from_term(env, opsmode)?;
    let start_time = instant_from_datetime_tuple(start_datetime)?;
    let end_time = instant_from_datetime_tuple(end_datetime)?;
    let station = GroundStation {
        latitude_deg: station_latitude_deg,
        longitude_deg: station_longitude_deg,
        altitude_m: station_altitude_m,
    };
    // `min_elevation` is a peak-elevation filter; `elevation_mask_deg` moves
    // AOS/LOS to the mask crossing (0 deg by default).
    if !(min_elevation_deg.is_finite() && (-90.0..=90.0).contains(&min_elevation_deg)) {
        return Err(crate::errors::invalid_input(()));
    }
    let options = PassFinderOptions::default()
        .with_elevation_mask_deg(elevation_mask_deg)
        .with_coarse_step_seconds(step_seconds as f64)
        .with_time_tolerance_seconds(time_tolerance_seconds);
    validate_options_basic(options).map_err(|_| crate::errors::invalid_input(()))?;
    if let Err((field, reason)) = validate_station_basic(station) {
        return Ok((atoms::error(), (atoms::invalid_input(), field, reason)).encode(env));
    }
    check_fleet_window(start_time, end_time)?;

    let mut satellites = Vec::with_capacity(tle_maps.len());
    for (index, tle_map) in tle_maps.into_iter().enumerate() {
        let catalog_number: Option<String> = get_map_val(env, tle_map, "catalog_number")?;
        match fleet_satellite(env, tle_map, opsmode)? {
            Ok((_elements, satellite)) => satellites.push((catalog_number, satellite)),
            Err(reason) => return Ok(satellite_error(env, index, reason)),
        }
    }

    let mut out: Vec<FleetPassTerm> = Vec::new();
    for (index, (catalog_number, satellite)) in satellites.iter().enumerate() {
        let passes =
            match find_passes_for_satellite(satellite, station, start_time, end_time, options) {
                Ok(passes) => passes,
                Err(error) => return Ok(satellite_error(env, index, pass_error_term(env, &error))),
            };
        for pass in passes {
            if pass.max_elevation_deg >= min_elevation_deg {
                out.push((
                    index as u32,
                    catalog_number.clone(),
                    pass.aos.unix_microseconds(),
                    pass.los.unix_microseconds(),
                    pass.max_elevation_deg,
                    pass.culmination.unix_microseconds(),
                ));
            }
        }
    }
    Ok(out.encode(env))
}

/// The elements of one satellite of a fleet and its SGP4 state, or the reason why
/// there is none.
type FleetSatellite<'a> = Result<(ElementSet, Satellite), Term<'a>>;

/// `{:invalid_input, field, reason}` for elements that the core refuses.
fn elements_error_term<'a>(env: Env<'a>, error: ElementsError) -> NifResult<Term<'a>> {
    match error {
        ElementsError::Refused { field, reason } => Ok((
            atoms::invalid_input(),
            crate::ndm_errors::name_atom(env, field),
            reason,
        )
            .encode(env)),
        ElementsError::Nif(error) => Err(error),
    }
}

fn fleet_satellite<'a>(
    env: Env<'a>,
    tle_map: Term<'a>,
    opsmode: OpsMode,
) -> NifResult<FleetSatellite<'a>> {
    let elements = match checked_elements_from_map(env, tle_map) {
        Ok(elements) => elements,
        Err(error) => return Ok(Err(elements_error_term(env, error)?)),
    };
    match Satellite::from_elements_with_opsmode(&elements, opsmode) {
        Ok(satellite) => Ok(Ok((elements, satellite))),
        Err(error) => Ok(Err((
            crate::spp::atom_from(env, "satellite_initialization"),
            crate::ndm_errors::sgp4_error_term(env, &error),
        )
            .encode(env))),
    }
}

/// `{:error, {:satellite, index, reason}}`, the error of a search that returns the
/// passes of all satellites in one list.
fn satellite_error<'a>(env: Env<'a>, index: usize, reason: Term<'a>) -> Term<'a> {
    let satellite = crate::spp::atom_from(env, "satellite");
    (atoms::error(), (satellite, index, reason)).encode(env)
}

/// Refuse a window that ends before it starts for a whole search.
fn check_window(start: UtcInstant, end: UtcInstant) -> Result<(), CorePassError> {
    if end < start {
        return Err(CorePassError::InvalidInput {
            field: "end_time",
            reason: "before start_time",
        });
    }
    Ok(())
}

/// [`check_window`] as the error of a search that returns a bare list.
fn check_fleet_window(start: UtcInstant, end: UtcInstant) -> NifResult<()> {
    check_window(start, end).map_err(|error| match error {
        CorePassError::InvalidInput { field, reason } => {
            rustler::Error::Term(Box::new((atoms::invalid_input(), field, reason)))
        }
        _ => crate::errors::invalid_input(()),
    })
}

/// Detailed pass outcomes, including typed per-satellite SGP4 initialization
/// and scan errors while preserving empty successful pass lists.
#[allow(clippy::too_many_arguments)]
pub(crate) fn constellation_passes_detailed_impl<'a>(
    env: Env<'a>,
    tle_maps: Vec<Term<'a>>,
    station_latitude_deg: f64,
    station_longitude_deg: f64,
    station_altitude_m: f64,
    start_datetime: Term<'a>,
    end_datetime: Term<'a>,
    min_elevation_deg: f64,
    elevation_mask_deg: f64,
    step_seconds: i64,
    time_tolerance_seconds: f64,
    opsmode: Term<'a>,
) -> NifResult<Vec<(usize, Term<'a>)>> {
    let opsmode = opsmode_from_term(env, opsmode)?;
    let start = instant_from_datetime_tuple(start_datetime)?;
    let end = instant_from_datetime_tuple(end_datetime)?;
    let station = GroundStation {
        latitude_deg: station_latitude_deg,
        longitude_deg: station_longitude_deg,
        altitude_m: station_altitude_m,
    };
    if !(min_elevation_deg.is_finite() && (-90.0..=90.0).contains(&min_elevation_deg)) {
        return Err(crate::errors::invalid_input(()));
    }
    let options = PassFinderOptions::default()
        .with_elevation_mask_deg(elevation_mask_deg)
        .with_coarse_step_seconds(step_seconds as f64)
        .with_time_tolerance_seconds(time_tolerance_seconds);
    validate_options_basic(options).map_err(|_| crate::errors::invalid_input(()))?;
    check_fleet_window(start, end)?;
    tle_maps
        .into_iter()
        .enumerate()
        .map(|(index, tle_map)| {
            let catalog_number: Option<String> = get_map_val(env, tle_map, "catalog_number")?;
            let outcome = match fleet_satellite(env, tle_map, opsmode)? {
                Err(reason) => (atoms::error(), reason).encode(env),
                Ok((_elements, satellite)) => {
                    match find_passes_for_satellite(&satellite, station, start, end, options) {
                        Err(error) => (atoms::error(), pass_error_term(env, &error)).encode(env),
                        Ok(passes) => {
                            let rows = passes
                                .into_iter()
                                .filter(|pass| pass.max_elevation_deg >= min_elevation_deg)
                                .map(|pass| {
                                    (
                                        pass.aos.unix_microseconds(),
                                        pass.los.unix_microseconds(),
                                        pass.max_elevation_deg,
                                        pass.culmination.unix_microseconds(),
                                    )
                                })
                                .collect::<Vec<_>>();
                            (atoms::ok(), (catalog_number, rows)).encode(env)
                        }
                    }
                }
            };
            Ok((index, outcome))
        })
        .collect()
}

fn pass_error_term<'a>(env: Env<'a>, error: &CorePassError) -> Term<'a> {
    if let Some(code) = error.sgp4_code() {
        return (crate::spp::atom_from(env, "sgp4"), code).encode(env);
    }
    match error {
        CorePassError::InvalidInput { field, reason } => {
            (crate::spp::atom_from(env, "invalid_input"), field, reason).encode(env)
        }
        CorePassError::Ut1OutsideCoverage(reason) => (
            crate::spp::atom_from(env, "ut1_outside_coverage"),
            crate::spp::atom_from(
                env,
                match reason {
                    sidereon_core::astro::time::DegradeReason::BeforeCoverage => "before_coverage",
                    sidereon_core::astro::time::DegradeReason::AfterCoverage => "after_coverage",
                },
            ),
        )
            .encode(env),
    }
}

fn decode_validity_atom(atom: Atom) -> Result<ValidityMode, (&'static str, &'static str)> {
    if atom == atoms::strict() {
        Ok(ValidityMode::Strict)
    } else if atom == atoms::permissive() {
        Ok(ValidityMode::Permissive)
    } else {
        Err(("validity", "must be :strict or :permissive"))
    }
}

fn encode_exact_pass<'a>(env: Env<'a>, pass: ExactSatellitePass) -> Term<'a> {
    let utc_proj = pass.to_utc_pass().map(|p| {
        (
            p.aos.unix_microseconds(),
            p.los.unix_microseconds(),
            p.culmination.unix_microseconds(),
        )
    });
    (
        encode_instant_term(env, pass.aos),
        encode_instant_term(env, pass.los),
        encode_instant_term(env, pass.culmination),
        pass.max_elevation_deg,
        utc_proj,
    )
        .encode(env)
}

fn decode_exact_pass_datetime(
    term: Term<'_>,
    field: &'static str,
) -> Result<UtcInstant, CorePassError> {
    let ((year, month, day), (hour, minute, second, microsecond)): (DateTuple, TimeTuple) =
        term.decode().map_err(|_| CorePassError::InvalidInput {
            field,
            reason: "invalid UTC datetime tuple",
        })?;
    UtcInstant::from_utc(year, month, day, hour, minute, second, microsecond).ok_or(
        CorePassError::InvalidInput {
            field,
            reason: "invalid UTC datetime",
        },
    )
}

fn build_exact_options(
    elevation_mask_deg: f64,
    coarse_step_seconds: f64,
    time_tolerance_seconds: f64,
) -> PassFinderOptions {
    PassFinderOptions::default()
        .with_elevation_mask_deg(elevation_mask_deg)
        .with_coarse_step_seconds(coarse_step_seconds)
        .with_time_tolerance_seconds(time_tolerance_seconds)
}

#[rustler::nif(schedule = "DirtyCpu")]
#[allow(clippy::too_many_arguments)]
fn predict_exact_passes<'a>(
    env: Env<'a>,
    tle_map: Term<'a>,
    station_latitude_deg: f64,
    station_longitude_deg: f64,
    station_altitude_m: f64,
    start_datetime: Term<'a>,
    end_datetime: Term<'a>,
    elevation_mask_deg: f64,
    min_elevation_deg: Option<f64>,
    coarse_step_seconds: f64,
    time_tolerance_seconds: f64,
    opsmode_term: Term<'a>,
    validity_atom: Atom,
) -> NifResult<Term<'a>> {
    let elements = match checked_elements_from_map(env, tle_map) {
        Ok(elements) => elements,
        Err(error) => {
            return Ok((atoms::error(), elements_error_term(env, error)?).encode(env));
        }
    };
    let opsmode = opsmode_from_term(env, opsmode_term)?;
    let validity = match decode_validity_atom(validity_atom) {
        Ok(v) => v,
        Err((field, reason)) => {
            return Ok((atoms::error(), (atoms::invalid_input(), field, reason)).encode(env))
        }
    };
    let start_time = match decode_exact_pass_datetime(start_datetime, "start_time") {
        Ok(t) => t,
        Err(err) => return Ok((atoms::error(), pass_error_term(env, &err)).encode(env)),
    };
    let end_time = match decode_exact_pass_datetime(end_datetime, "end_time") {
        Ok(t) => t,
        Err(err) => return Ok((atoms::error(), pass_error_term(env, &err)).encode(env)),
    };
    if let Some(min_el) = min_elevation_deg {
        if !(min_el.is_finite() && (-90.0..=90.0).contains(&min_el)) {
            return Ok((
                atoms::error(),
                (
                    atoms::invalid_input(),
                    "min_elevation",
                    "must be finite and in [-90, 90] degrees",
                ),
            )
                .encode(env));
        }
    }
    let station = GroundStation {
        latitude_deg: station_latitude_deg,
        longitude_deg: station_longitude_deg,
        altitude_m: station_altitude_m,
    };
    let options = build_exact_options(
        elevation_mask_deg,
        coarse_step_seconds,
        time_tolerance_seconds,
    );

    if let Err(err) = check_window(start_time, end_time) {
        return Ok((atoms::error(), pass_error_term(env, &err)).encode(env));
    }
    // As in `predict_passes_impl`, elements that SGP4 refuses give its reason.
    if let Err(error) = Satellite::from_elements_with_opsmode(&elements, opsmode) {
        let reason = crate::ndm_errors::sgp4_error_term(env, &error);
        return Ok((atoms::error(), reason).encode(env));
    }

    let outcome = match (validity, opsmode) {
        (ValidityMode::Strict, OpsMode::Improved) => {
            find_exact_passes(&elements, station, start_time, end_time, options)
                .map(|passes| (passes, None))
        }
        (ValidityMode::Strict, OpsMode::Afspc) => find_exact_passes_with_opsmode(
            &elements, station, start_time, end_time, options, opsmode,
        )
        .map(|passes| (passes, None)),
        (ValidityMode::Permissive, _) => find_exact_passes_with_validity(
            &elements, station, start_time, end_time, options, opsmode, validity,
        )
        .map(|validated| {
            (
                validated.value,
                validated.degraded.map(crate::errors::degrade_reason_atom),
            )
        }),
    };

    match outcome {
        Ok((passes, degraded)) => {
            let rows: Vec<Term<'a>> = passes
                .into_iter()
                .filter(|pass| {
                    min_elevation_deg
                        .map(|min_el| pass.max_elevation_deg >= min_el)
                        .unwrap_or(true)
                })
                .map(|pass| encode_exact_pass(env, pass))
                .collect();
            Ok((atoms::ok(), (rows, degraded)).encode(env))
        }
        Err(err) => Ok((atoms::error(), pass_error_term(env, &err)).encode(env)),
    }
}

#[rustler::nif]
fn pass_instant_to_utc_epoch<'a>(env: Env<'a>, instant_term: Term<'a>) -> Term<'a> {
    let instant = match decode_instant_term(instant_term) {
        Ok(i) => i,
        Err((field, reason)) => {
            return (atoms::error(), (atoms::invalid_input(), field, reason)).encode(env)
        }
    };
    match core_pass_instant_to_utc_epoch(instant) {
        Some(epoch) => encode_rtklib_epoch(env, epoch),
        None => (atoms::error(), atoms::unconvertible_pass_instant()).encode(env),
    }
}

#[rustler::nif]
#[allow(clippy::too_many_arguments)]
fn look_angle_at_instant_nif<'a>(
    env: Env<'a>,
    tle_map: Term<'a>,
    station_latitude_deg: f64,
    station_longitude_deg: f64,
    station_altitude_m: f64,
    instant_term: Term<'a>,
    opsmode_term: Term<'a>,
    validity_atom: Atom,
) -> NifResult<Term<'a>> {
    let elements = elements_from_map(env, tle_map)?;
    let opsmode = opsmode_from_term(env, opsmode_term)?;
    let validity = match decode_validity_atom(validity_atom) {
        Ok(v) => v,
        Err((field, reason)) => {
            return Ok((atoms::error(), (atoms::invalid_input(), field, reason)).encode(env))
        }
    };
    let instant = match decode_instant_term(instant_term) {
        Ok(i) => i,
        Err((field, reason)) => {
            return Ok((atoms::error(), (atoms::invalid_input(), field, reason)).encode(env))
        }
    };
    let station = GroundStation {
        latitude_deg: station_latitude_deg,
        longitude_deg: station_longitude_deg,
        altitude_m: station_altitude_m,
    };

    let outcome = match (opsmode, validity) {
        (OpsMode::Improved, ValidityMode::Strict) => {
            look_angle_at_instant(&elements, station, instant).map(|look| (look, None))
        }
        (OpsMode::Improved, ValidityMode::Permissive) => look_angle_at_instant_with_validity(
            &elements, station, instant, validity,
        )
        .map(|validated| {
            (
                validated.value,
                validated.degraded.map(crate::errors::degrade_reason_atom),
            )
        }),
        (OpsMode::Afspc, ValidityMode::Strict) => {
            Satellite::from_elements_with_opsmode(&elements, opsmode)
                .map_err(LookAngleError::Init)
                .and_then(|sat| look_angle_arc_at_instants(&sat, station, &[instant]))
                .map(|mut looks| (looks.remove(0), None))
        }
        (OpsMode::Afspc, ValidityMode::Permissive) => {
            Satellite::from_elements_with_opsmode(&elements, opsmode)
                .map_err(LookAngleError::Init)
                .and_then(|sat| {
                    look_angle_arc_at_instants_with_validity(&sat, station, &[instant], validity)
                })
                .map(|mut validated| {
                    (
                        validated.value.remove(0),
                        validated.degraded.map(crate::errors::degrade_reason_atom),
                    )
                })
        }
    };

    match outcome {
        Ok((look, degraded)) => Ok((
            atoms::ok(),
            (
                (look.azimuth_deg, look.elevation_deg, look.range_km),
                degraded,
            ),
        )
            .encode(env)),
        Err(err) => Ok((
            atoms::error(),
            crate::coverage::look_angle_error_term(env, &err),
        )
            .encode(env)),
    }
}

#[rustler::nif(schedule = "DirtyCpu")]
#[allow(clippy::too_many_arguments)]
fn look_angle_arc_at_instants_nif<'a>(
    env: Env<'a>,
    tle_map: Term<'a>,
    station_latitude_deg: f64,
    station_longitude_deg: f64,
    station_altitude_m: f64,
    instant_terms: Vec<Term<'a>>,
    opsmode_term: Term<'a>,
    validity_atom: Atom,
) -> NifResult<Term<'a>> {
    let elements = elements_from_map(env, tle_map)?;
    let opsmode = opsmode_from_term(env, opsmode_term)?;
    let validity = match decode_validity_atom(validity_atom) {
        Ok(v) => v,
        Err((field, reason)) => {
            return Ok((atoms::error(), (atoms::invalid_input(), field, reason)).encode(env))
        }
    };
    let mut instants = Vec::with_capacity(instant_terms.len());
    for term in instant_terms {
        match decode_instant_term(term) {
            Ok(i) => instants.push(i),
            Err((field, reason)) => {
                return Ok((atoms::error(), (atoms::invalid_input(), field, reason)).encode(env))
            }
        }
    }
    let station = GroundStation {
        latitude_deg: station_latitude_deg,
        longitude_deg: station_longitude_deg,
        altitude_m: station_altitude_m,
    };

    let satellite = match Satellite::from_elements_with_opsmode(&elements, opsmode) {
        Ok(sat) => sat,
        Err(err) => {
            return Ok((
                atoms::error(),
                crate::coverage::look_angle_error_term(env, &LookAngleError::Init(err)),
            )
                .encode(env))
        }
    };

    let outcome = match validity {
        ValidityMode::Strict => {
            look_angle_arc_at_instants(&satellite, station, &instants).map(|looks| (looks, None))
        }
        ValidityMode::Permissive => look_angle_arc_at_instants_with_validity(
            &satellite, station, &instants, validity,
        )
        .map(|validated| {
            (
                validated.value,
                validated.degraded.map(crate::errors::degrade_reason_atom),
            )
        }),
    };

    match outcome {
        Ok((looks, degraded)) => {
            let encoded: Vec<Vec3> = looks
                .into_iter()
                .map(|l| (l.azimuth_deg, l.elevation_deg, l.range_km))
                .collect();
            Ok((atoms::ok(), (encoded, degraded)).encode(env))
        }
        Err(err) => Ok((
            atoms::error(),
            crate::coverage::look_angle_error_term(env, &err),
        )
            .encode(env)),
    }
}

fn validate_station_basic(station: GroundStation) -> Result<(), (&'static str, &'static str)> {
    if !(station.latitude_deg.is_finite() && (-90.0..=90.0).contains(&station.latitude_deg)) {
        return Err((
            "ground_station.latitude_deg",
            "must be finite and in [-90, 90]",
        ));
    }
    if !(station.longitude_deg.is_finite() && (-180.0..=180.0).contains(&station.longitude_deg)) {
        return Err((
            "ground_station.longitude_deg",
            "must be finite and in [-180, 180]",
        ));
    }
    if !station.altitude_m.is_finite() {
        return Err(("ground_station.altitude_m", "must be finite"));
    }
    Ok(())
}

fn validate_options_basic(options: PassFinderOptions) -> Result<(), (&'static str, &'static str)> {
    const MAX_STEP_SECONDS: f64 = (i64::MAX / 1_000_000) as f64;
    if !(options.elevation_mask_deg.is_finite()
        && (-90.0..=90.0).contains(&options.elevation_mask_deg))
    {
        return Err(("elevation_mask_deg", "must be finite and in [-90, 90]"));
    }
    if !(options.coarse_step_seconds.is_finite() && options.coarse_step_seconds > 0.0) {
        return Err(("coarse_step_seconds", "must be finite and positive"));
    }
    if options.coarse_step_seconds > MAX_STEP_SECONDS {
        return Err(("coarse_step_seconds", "out of range"));
    }
    let step_us = (options.coarse_step_seconds * 1_000_000.0).round();
    if !(step_us.is_finite() && step_us > 0.0) {
        return Err(("coarse_step_seconds", "must be finite and positive"));
    }
    if !(options.time_tolerance_seconds.is_finite() && options.time_tolerance_seconds >= 0.0) {
        return Err(("time_tolerance_seconds", "must be finite and non-negative"));
    }
    if options.time_tolerance_seconds > MAX_STEP_SECONDS {
        return Err(("time_tolerance_seconds", "out of range"));
    }
    Ok(())
}

#[rustler::nif(schedule = "DirtyCpu")]
#[allow(clippy::too_many_arguments)]
fn constellation_exact_passes<'a>(
    env: Env<'a>,
    tle_maps: Vec<Term<'a>>,
    station_latitude_deg: f64,
    station_longitude_deg: f64,
    station_altitude_m: f64,
    start_datetime: Term<'a>,
    end_datetime: Term<'a>,
    elevation_mask_deg: f64,
    min_elevation_deg: Option<f64>,
    coarse_step_seconds: f64,
    time_tolerance_seconds: f64,
    opsmode_term: Term<'a>,
    validity_atom: Atom,
    parallel: bool,
) -> NifResult<Term<'a>> {
    let opsmode = opsmode_from_term(env, opsmode_term)?;
    let validity = match decode_validity_atom(validity_atom) {
        Ok(v) => v,
        Err((field, reason)) => {
            return Ok((atoms::error(), (atoms::invalid_input(), field, reason)).encode(env))
        }
    };
    let start_time = match decode_exact_pass_datetime(start_datetime, "start_time") {
        Ok(t) => t,
        Err(err) => return Ok((atoms::error(), pass_error_term(env, &err)).encode(env)),
    };
    let end_time = match decode_exact_pass_datetime(end_datetime, "end_time") {
        Ok(t) => t,
        Err(err) => return Ok((atoms::error(), pass_error_term(env, &err)).encode(env)),
    };
    if let Some(min_el) = min_elevation_deg {
        if !(min_el.is_finite() && (-90.0..=90.0).contains(&min_el)) {
            return Ok((
                atoms::error(),
                (
                    atoms::invalid_input(),
                    "min_elevation",
                    "must be finite and in [-90, 90] degrees",
                ),
            )
                .encode(env));
        }
    }
    let station = GroundStation {
        latitude_deg: station_latitude_deg,
        longitude_deg: station_longitude_deg,
        altitude_m: station_altitude_m,
    };
    let options = build_exact_options(
        elevation_mask_deg,
        coarse_step_seconds,
        time_tolerance_seconds,
    );

    if let Err((field, reason)) =
        validate_station_basic(station).and_then(|()| validate_options_basic(options))
    {
        return Ok((atoms::error(), (atoms::invalid_input(), field, reason)).encode(env));
    }
    if let Err(err) = check_window(start_time, end_time) {
        return Ok((atoms::error(), pass_error_term(env, &err)).encode(env));
    }

    if tle_maps.is_empty() {
        return Ok((atoms::ok(), Vec::<Term<'a>>::new()).encode(env));
    }

    let mut elements_vec = Vec::with_capacity(tle_maps.len());
    let mut catalog_numbers = Vec::with_capacity(tle_maps.len());
    for (index, tle_map) in tle_maps.into_iter().enumerate() {
        catalog_numbers.push(get_map_val::<Option<String>>(
            env,
            tle_map,
            "catalog_number",
        )?);
        match fleet_satellite(env, tle_map, opsmode)? {
            Ok((elements, _satellite)) => elements_vec.push(elements),
            Err(reason) => return Ok(satellite_error(env, index, reason)),
        }
    }

    type ExactPassOutcome = Result<(Vec<ExactSatellitePass>, Option<Atom>), CorePassError>;

    let results: Vec<ExactPassOutcome> = match (parallel, validity, opsmode) {
        (false, ValidityMode::Strict, OpsMode::Improved) => {
            find_exact_passes_batch_serial(&elements_vec, station, start_time, end_time, options)
                .into_iter()
                .map(|r| r.map(|passes| (passes, None)))
                .collect()
        }
        (false, ValidityMode::Strict, OpsMode::Afspc) => {
            find_exact_passes_batch_serial_with_opsmode(
                &elements_vec,
                station,
                start_time,
                end_time,
                options,
                opsmode,
            )
            .into_iter()
            .map(|r| r.map(|passes| (passes, None)))
            .collect()
        }
        (false, ValidityMode::Permissive, _) => find_exact_passes_batch_serial_with_validity(
            &elements_vec,
            station,
            start_time,
            end_time,
            options,
            opsmode,
            validity,
        )
        .into_iter()
        .map(|r| r.map(|v| (v.value, v.degraded.map(crate::errors::degrade_reason_atom))))
        .collect(),
        (true, ValidityMode::Strict, OpsMode::Improved) => {
            find_exact_passes_batch_parallel(&elements_vec, station, start_time, end_time, options)
                .into_iter()
                .map(|r| r.map(|passes| (passes, None)))
                .collect()
        }
        (true, ValidityMode::Strict, OpsMode::Afspc) => {
            find_exact_passes_batch_parallel_with_opsmode(
                &elements_vec,
                station,
                start_time,
                end_time,
                options,
                opsmode,
            )
            .into_iter()
            .map(|r| r.map(|passes| (passes, None)))
            .collect()
        }
        (true, ValidityMode::Permissive, _) => find_exact_passes_batch_parallel_with_validity(
            &elements_vec,
            station,
            start_time,
            end_time,
            options,
            opsmode,
            validity,
        )
        .into_iter()
        .map(|r| r.map(|v| (v.value, v.degraded.map(crate::errors::degrade_reason_atom))))
        .collect(),
    };

    let mut out = Vec::new();
    for (index, (catalog_number, res)) in catalog_numbers.into_iter().zip(results).enumerate() {
        match res {
            Ok((passes, _degraded)) => {
                for pass in passes {
                    if min_elevation_deg
                        .map(|min_el| pass.max_elevation_deg >= min_el)
                        .unwrap_or(true)
                    {
                        out.push(
                            (
                                index as u32,
                                catalog_number.clone(),
                                encode_exact_pass(env, pass),
                            )
                                .encode(env),
                        );
                    }
                }
            }
            Err(err) => return Ok(satellite_error(env, index, pass_error_term(env, &err))),
        }
    }
    Ok((atoms::ok(), out).encode(env))
}

#[rustler::nif(schedule = "DirtyCpu")]
#[allow(clippy::too_many_arguments)]
fn constellation_exact_passes_detailed<'a>(
    env: Env<'a>,
    tle_maps: Vec<Term<'a>>,
    station_latitude_deg: f64,
    station_longitude_deg: f64,
    station_altitude_m: f64,
    start_datetime: Term<'a>,
    end_datetime: Term<'a>,
    elevation_mask_deg: f64,
    min_elevation_deg: Option<f64>,
    coarse_step_seconds: f64,
    time_tolerance_seconds: f64,
    opsmode_term: Term<'a>,
    validity_atom: Atom,
    parallel: bool,
) -> NifResult<Term<'a>> {
    let opsmode = opsmode_from_term(env, opsmode_term)?;
    let validity = match decode_validity_atom(validity_atom) {
        Ok(v) => v,
        Err((field, reason)) => {
            return Ok((atoms::error(), (atoms::invalid_input(), field, reason)).encode(env))
        }
    };
    let start = match decode_exact_pass_datetime(start_datetime, "start_time") {
        Ok(t) => t,
        Err(err) => return Ok((atoms::error(), pass_error_term(env, &err)).encode(env)),
    };
    let end = match decode_exact_pass_datetime(end_datetime, "end_time") {
        Ok(t) => t,
        Err(err) => return Ok((atoms::error(), pass_error_term(env, &err)).encode(env)),
    };
    if let Some(min_el) = min_elevation_deg {
        if !(min_el.is_finite() && (-90.0..=90.0).contains(&min_el)) {
            return Ok((
                atoms::error(),
                (
                    atoms::invalid_input(),
                    "min_elevation",
                    "must be finite and in [-90, 90] degrees",
                ),
            )
                .encode(env));
        }
    }
    let station = GroundStation {
        latitude_deg: station_latitude_deg,
        longitude_deg: station_longitude_deg,
        altitude_m: station_altitude_m,
    };
    let options = build_exact_options(
        elevation_mask_deg,
        coarse_step_seconds,
        time_tolerance_seconds,
    );

    if let Err((field, reason)) =
        validate_station_basic(station).and_then(|()| validate_options_basic(options))
    {
        return Ok((atoms::error(), (atoms::invalid_input(), field, reason)).encode(env));
    }
    if let Err(err) = check_window(start, end) {
        return Ok((atoms::error(), pass_error_term(env, &err)).encode(env));
    }

    if tle_maps.is_empty() {
        return Ok((atoms::ok(), Vec::<(usize, Term<'a>)>::new()).encode(env));
    }

    if parallel {
        let mut catalog_numbers = Vec::with_capacity(tle_maps.len());
        let mut slots = Vec::with_capacity(tle_maps.len());
        let mut valid_elements = Vec::with_capacity(tle_maps.len());
        for tle_map in tle_maps {
            catalog_numbers.push(get_map_val::<Option<String>>(
                env,
                tle_map,
                "catalog_number",
            )?);
            match fleet_satellite(env, tle_map, opsmode)? {
                Ok((elements, _satellite)) => {
                    valid_elements.push(elements);
                    slots.push(Ok(()));
                }
                Err(reason) => slots.push(Err(reason)),
            }
        }
        let mut batch_results = if valid_elements.is_empty() {
            Vec::new().into_iter()
        } else {
            find_exact_passes_batch_parallel_with_validity(
                &valid_elements,
                station,
                start,
                end,
                options,
                opsmode,
                validity,
            )
            .into_iter()
        };

        let mut outcomes = Vec::with_capacity(slots.len());
        for ((index, catalog_number), slot) in catalog_numbers
            .into_iter()
            .enumerate()
            .zip(slots.into_iter())
        {
            let outcome = match slot {
                Err(reason) => (atoms::error(), reason).encode(env),
                Ok(()) => match batch_results
                    .next()
                    .expect("core keeps initialized fleet order")
                {
                    Err(error) => (atoms::error(), pass_error_term(env, &error)).encode(env),
                    Ok(validated) => {
                        let degraded = validated.degraded.map(crate::errors::degrade_reason_atom);
                        let rows: Vec<Term<'a>> = validated
                            .value
                            .into_iter()
                            .filter(|pass| {
                                min_elevation_deg
                                    .map(|min_el| pass.max_elevation_deg >= min_el)
                                    .unwrap_or(true)
                            })
                            .map(|pass| encode_exact_pass(env, pass))
                            .collect();
                        (atoms::ok(), (catalog_number, rows, degraded)).encode(env)
                    }
                },
            };
            outcomes.push((index, outcome));
        }
        return Ok((atoms::ok(), outcomes).encode(env));
    }

    let mut outcomes = Vec::with_capacity(tle_maps.len());
    for (index, tle_map) in tle_maps.into_iter().enumerate() {
        let catalog_number: Option<String> = get_map_val(env, tle_map, "catalog_number")?;
        let outcome = match fleet_satellite(env, tle_map, opsmode)? {
            Err(reason) => (atoms::error(), reason).encode(env),
            Ok((_elements, satellite)) => {
                let res = match validity {
                    ValidityMode::Strict => {
                        find_exact_passes_for_satellite(&satellite, station, start, end, options)
                            .map(|passes| (passes, None))
                    }
                    ValidityMode::Permissive => find_exact_passes_for_satellite_with_validity(
                        &satellite, station, start, end, options, validity,
                    )
                    .map(|validated| {
                        (
                            validated.value,
                            validated.degraded.map(crate::errors::degrade_reason_atom),
                        )
                    }),
                };
                match res {
                    Err(error) => (atoms::error(), pass_error_term(env, &error)).encode(env),
                    Ok((passes, degraded)) => {
                        let rows: Vec<Term<'a>> = passes
                            .into_iter()
                            .filter(|pass| {
                                min_elevation_deg
                                    .map(|min_el| pass.max_elevation_deg >= min_el)
                                    .unwrap_or(true)
                            })
                            .map(|pass| encode_exact_pass(env, pass))
                            .collect();
                        (atoms::ok(), (catalog_number, rows, degraded)).encode(env)
                    }
                }
            }
        };
        outcomes.push((index, outcome));
    }
    Ok((atoms::ok(), outcomes).encode(env))
}

#[rustler::nif(schedule = "DirtyCpu")]
#[allow(clippy::too_many_arguments)]
fn constellation_look_angle_arcs_at_instants<'a>(
    env: Env<'a>,
    tle_maps: Vec<Term<'a>>,
    station_latitude_deg: f64,
    station_longitude_deg: f64,
    station_altitude_m: f64,
    instant_terms: Vec<Term<'a>>,
    opsmode_term: Term<'a>,
    validity_atom: Atom,
    parallel: bool,
) -> NifResult<Term<'a>> {
    let opsmode = opsmode_from_term(env, opsmode_term)?;
    let validity = match decode_validity_atom(validity_atom) {
        Ok(v) => v,
        Err((field, reason)) => {
            return Ok((atoms::error(), (atoms::invalid_input(), field, reason)).encode(env))
        }
    };
    let mut instants: Vec<Instant> = Vec::with_capacity(instant_terms.len());
    for term in instant_terms {
        match decode_instant_term(term) {
            Ok(i) => instants.push(i),
            Err((field, reason)) => {
                return Ok((atoms::error(), (atoms::invalid_input(), field, reason)).encode(env))
            }
        }
    }
    let station = GroundStation {
        latitude_deg: station_latitude_deg,
        longitude_deg: station_longitude_deg,
        altitude_m: station_altitude_m,
    };
    if let Err((field, reason)) = validate_station_basic(station) {
        return Ok((atoms::error(), (atoms::invalid_input(), field, reason)).encode(env));
    }

    let satellite_count = tle_maps.len();
    let mut satellites = Vec::with_capacity(satellite_count);
    let mut fleet_indices = Vec::with_capacity(satellite_count);
    for (index, tle_map) in tle_maps.into_iter().enumerate() {
        let elements = elements_from_map(env, tle_map)?;
        if let Ok(satellite) = Satellite::from_elements_with_opsmode(&elements, opsmode) {
            satellites.push(satellite);
            fleet_indices.push(index);
        }
    }

    let results: Vec<Result<Vec<sidereon_core::astro::passes::LookAngle>, LookAngleError>> =
        match (parallel, validity) {
            (false, ValidityMode::Strict) => {
                look_angle_batch_at_instants_serial(&satellites, station, &instants)
            }
            (false, ValidityMode::Permissive) => look_angle_batch_at_instants_serial_with_validity(
                &satellites,
                station,
                &instants,
                validity,
            )
            .into_iter()
            .map(|r| r.map(|v| v.value))
            .collect(),
            (true, ValidityMode::Strict) => {
                look_angle_batch_at_instants_parallel(&satellites, station, &instants)
            }
            (true, ValidityMode::Permissive) => {
                look_angle_batch_at_instants_parallel_with_validity(
                    &satellites,
                    station,
                    &instants,
                    validity,
                )
                .into_iter()
                .map(|r| r.map(|v| v.value))
                .collect()
            }
        };

    let mut arcs: Vec<Arc> = vec![Vec::new(); satellite_count];
    for (compact_index, arc) in results.into_iter().enumerate() {
        match arc {
            Ok(looks) => {
                arcs[fleet_indices[compact_index]] = looks
                    .into_iter()
                    .map(|l| (l.azimuth_deg, l.elevation_deg, l.range_km))
                    .collect();
            }
            Err(LookAngleError::Init(_)) | Err(LookAngleError::Propagate(_)) => {}
            Err(err) => {
                return Ok((
                    atoms::error(),
                    crate::coverage::look_angle_error_term(env, &err),
                )
                    .encode(env))
            }
        }
    }
    Ok((atoms::ok(), arcs).encode(env))
}

#[rustler::nif(schedule = "DirtyCpu")]
#[allow(clippy::too_many_arguments)]
fn constellation_look_angle_arcs_at_instants_detailed<'a>(
    env: Env<'a>,
    tle_maps: Vec<Term<'a>>,
    station_latitude_deg: f64,
    station_longitude_deg: f64,
    station_altitude_m: f64,
    instant_terms: Vec<Term<'a>>,
    opsmode_term: Term<'a>,
    validity_atom: Atom,
    parallel: bool,
) -> NifResult<Term<'a>> {
    let opsmode = opsmode_from_term(env, opsmode_term)?;
    let validity = match decode_validity_atom(validity_atom) {
        Ok(v) => v,
        Err((field, reason)) => {
            return Ok((atoms::error(), (atoms::invalid_input(), field, reason)).encode(env))
        }
    };
    let mut instants: Vec<Instant> = Vec::with_capacity(instant_terms.len());
    for term in instant_terms {
        match decode_instant_term(term) {
            Ok(i) => instants.push(i),
            Err((field, reason)) => {
                return Ok((atoms::error(), (atoms::invalid_input(), field, reason)).encode(env))
            }
        }
    }
    let station = GroundStation {
        latitude_deg: station_latitude_deg,
        longitude_deg: station_longitude_deg,
        altitude_m: station_altitude_m,
    };
    if tle_maps.is_empty() {
        if let Err((field, reason)) = validate_station_basic(station) {
            return Ok((atoms::error(), (atoms::invalid_input(), field, reason)).encode(env));
        }
        return Ok((atoms::ok(), Vec::<(usize, Term<'a>)>::new()).encode(env));
    }

    let mut slots = Vec::with_capacity(tle_maps.len());
    let mut satellites = Vec::with_capacity(tle_maps.len());
    for tle_map in tle_maps {
        let elements = elements_from_map(env, tle_map)?;
        match Satellite::from_elements_with_opsmode(&elements, opsmode) {
            Ok(satellite) => {
                satellites.push(satellite);
                slots.push(Ok(()));
            }
            Err(error) => slots.push(Err(error)),
        }
    }

    let mut arcs = match (parallel, validity) {
        (false, ValidityMode::Strict) => {
            look_angle_batch_at_instants_serial(&satellites, station, &instants)
                .into_iter()
                .map(|r| r.map(|v| (v, None)))
                .collect::<Vec<_>>()
                .into_iter()
        }
        (false, ValidityMode::Permissive) => look_angle_batch_at_instants_serial_with_validity(
            &satellites,
            station,
            &instants,
            validity,
        )
        .into_iter()
        .map(|r| r.map(|v| (v.value, v.degraded.map(crate::errors::degrade_reason_atom))))
        .collect::<Vec<_>>()
        .into_iter(),
        (true, ValidityMode::Strict) => {
            look_angle_batch_at_instants_parallel(&satellites, station, &instants)
                .into_iter()
                .map(|r| r.map(|v| (v, None)))
                .collect::<Vec<_>>()
                .into_iter()
        }
        (true, ValidityMode::Permissive) => look_angle_batch_at_instants_parallel_with_validity(
            &satellites,
            station,
            &instants,
            validity,
        )
        .into_iter()
        .map(|r| r.map(|v| (v.value, v.degraded.map(crate::errors::degrade_reason_atom))))
        .collect::<Vec<_>>()
        .into_iter(),
    };

    let outcomes: Vec<(usize, Term<'a>)> = slots
        .into_iter()
        .enumerate()
        .map(|(index, slot)| {
            let outcome = match slot {
                Err(error) => (
                    atoms::error(),
                    crate::coverage::look_angle_error_term(env, &LookAngleError::Init(error)),
                )
                    .encode(env),
                Ok(()) => match arcs.next().expect("core keeps initialized fleet order") {
                    Ok((looks, degraded)) => (
                        atoms::ok(),
                        (
                            looks
                                .into_iter()
                                .map(|look| (look.azimuth_deg, look.elevation_deg, look.range_km))
                                .collect::<Vec<_>>(),
                            degraded,
                        ),
                    )
                        .encode(env),
                    Err(error) => (
                        atoms::error(),
                        crate::coverage::look_angle_error_term(env, &error),
                    )
                        .encode(env),
                },
            };
            (index, outcome)
        })
        .collect();
    Ok((atoms::ok(), outcomes).encode(env))
}

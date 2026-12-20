//! Rustler boundary for TLE pass prediction.
//!
//! The pass search itself lives in `sidereon_core::astro::passes`; this module only
//! decodes Sidereon terms and encodes unix-microsecond pass rows.

use crate::propagation::{elements_from_map, get_map_val, opsmode_from_term};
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
    pass_instant_to_utc_epoch as core_pass_instant_to_utc_epoch, visible_from_satellites,
    ExactSatellitePass, GroundStation, LookAngleError, PassError as CorePassError,
    PassFinderOptions, UtcInstant,
};
use sidereon_core::astro::sgp4::{OpsMode, Satellite};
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
pub(crate) type VisibleTerm = (Option<String>, f64, f64, f64, Vec3);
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
    step_seconds: i64,
    opsmode: Term<'a>,
) -> NifResult<Vec<PassTerm>> {
    let elements = elements_from_map(env, tle_map)?;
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
    // set/duration always reference the 0-degree horizon. The finder's
    // `elevation_mask_deg` instead moves AOS/LOS to the threshold crossing, so
    // we must NOT route `min_elevation` there. Validate it separately (matching
    // the range the finder's mask validation used to enforce when this value was
    // incorrectly passed as the mask) before falling back to the peak filter.
    if !(min_elevation_deg.is_finite() && (-90.0..=90.0).contains(&min_elevation_deg)) {
        return Err(crate::errors::invalid_input(()));
    }
    // Build the SGP4 satellite with the *requested* opsmode and run the
    // satellite-based pass finder, so the pass times come from the same
    // initialized handle (and same opsmode) the look-angle path uses, instead
    // of the element-set helper that silently forces AFSPC. An init failure on
    // a degenerate element set yields no passes, matching the core element-set
    // finders' `Ok(empty)` contract.
    let satellite = match Satellite::from_elements_with_opsmode(&elements, opsmode) {
        Ok(satellite) => satellite,
        Err(_) => return Ok(Vec::new()),
    };
    // Find ALL horizon passes (mask = 0 deg) so AOS/LOS stay on the horizon,
    // then apply `:min_elevation` as a peak filter below.
    let mut options = PassFinderOptions::default();
    options.elevation_mask_deg = 0.0;
    options.coarse_step_seconds = step_seconds as f64;

    Ok(
        find_passes_for_satellite(&satellite, station, start_time, end_time, options)
            .map_err(crate::errors::invalid_input)?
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
            .collect(),
    )
}

pub(crate) fn instant_from_datetime_tuple(datetime: Term) -> NifResult<UtcInstant> {
    let ((year, month, day), (hour, minute, second, microsecond)): (DateTuple, TimeTuple) =
        datetime.decode()?;
    UtcInstant::from_utc(year, month, day, hour, minute, second, microsecond).ok_or(Error::BadArg)
}

#[allow(clippy::too_many_arguments)]
pub(crate) fn constellation_visible_impl<'a>(
    env: Env<'a>,
    tle_maps: Vec<Term<'a>>,
    station_latitude_deg: f64,
    station_longitude_deg: f64,
    station_altitude_m: f64,
    datetime: Term<'a>,
    min_elevation_deg: f64,
    opsmode: Term<'a>,
) -> NifResult<Vec<VisibleTerm>> {
    let opsmode = opsmode_from_term(env, opsmode)?;
    let instant = instant_from_datetime_tuple(datetime)?;
    let station = GroundStation {
        latitude_deg: station_latitude_deg,
        longitude_deg: station_longitude_deg,
        altitude_m: station_altitude_m,
    };

    // Build each satellite with the requested opsmode and hand the parallel
    // (satellites, ids) slices to the shared core finder. A degenerate element
    // set that fails SGP4 init is skipped (along with its id), matching the core
    // `visible_from_satellites` per-satellite skip contract. Building with the
    // requested opsmode keeps visibility bit-consistent with the look-angle and
    // pass paths run under the same opsmode.
    // The core finder keys rows by a string id. A satellite whose elements state
    // no catalog number has none to give, so each is keyed by its position here
    // and the rows are given back their catalog numbers, `nil` included.
    let mut satellites = Vec::with_capacity(tle_maps.len());
    let mut ids = Vec::with_capacity(tle_maps.len());
    let mut catalog_numbers: Vec<Option<String>> = Vec::with_capacity(tle_maps.len());
    for tle_map in tle_maps {
        let catalog_number: Option<String> = get_map_val(env, tle_map, "catalog_number")?;
        let elements = elements_from_map(env, tle_map)?;
        if let Ok(satellite) = Satellite::from_elements_with_opsmode(&elements, opsmode) {
            satellites.push(satellite);
            ids.push(catalog_numbers.len().to_string());
            catalog_numbers.push(catalog_number);
        }
    }

    // One shared core call does the propagate/topocentric/threshold-filter/sort;
    // the NIF only re-encodes the typed rows as Elixir terms (preserving the
    // existing `{catalog_number, elevation, azimuth, range_km, position}` order).
    // The station/threshold validation now lives in the core finder, surfacing a
    // bad input as a raised `:invalid_input` term.
    visible_from_satellites(&satellites, &ids, station, instant, min_elevation_deg)
        .map_err(crate::errors::invalid_input)?
        .into_iter()
        .map(|v| {
            let catalog_number = v
                .catalog_number
                .parse::<usize>()
                .ok()
                .and_then(|position| catalog_numbers.get(position))
                .cloned()
                .ok_or_else(|| crate::errors::invalid_input(()))?;
            Ok((
                catalog_number,
                v.elevation_deg,
                v.azimuth_deg,
                v.range_km,
                (v.position_km[0], v.position_km[1], v.position_km[2]),
            ))
        })
        .collect::<NifResult<Vec<_>>>()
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
/// satellite that fails SGP4 init or whose scan errors contributes no passes;
/// its fleet index is still consumed so the indices match the constellation
/// order.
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
    step_seconds: i64,
    opsmode: Term<'a>,
) -> NifResult<Vec<FleetPassTerm>> {
    let opsmode = opsmode_from_term(env, opsmode)?;
    let start_time = instant_from_datetime_tuple(start_datetime)?;
    let end_time = instant_from_datetime_tuple(end_datetime)?;
    let station = GroundStation {
        latitude_deg: station_latitude_deg,
        longitude_deg: station_longitude_deg,
        altitude_m: station_altitude_m,
    };
    // `min_elevation` is a peak-elevation filter, not the finder's AOS/LOS mask
    // (see `predict_passes_impl`); validate it over the same range before falling
    // back to the peak filter below.
    if !(min_elevation_deg.is_finite() && (-90.0..=90.0).contains(&min_elevation_deg)) {
        return Err(crate::errors::invalid_input(()));
    }
    // Find ALL horizon passes (mask = 0 deg) so AOS/LOS stay on the horizon,
    // then keep only those whose peak clears `min_elevation`.
    let mut options = PassFinderOptions::default();
    options.elevation_mask_deg = 0.0;
    options.coarse_step_seconds = step_seconds as f64;

    let mut out = Vec::new();
    for (index, tle_map) in tle_maps.into_iter().enumerate() {
        let catalog_number: Option<String> = get_map_val(env, tle_map, "catalog_number")?;
        let elements = elements_from_map(env, tle_map)?;
        let satellite = match Satellite::from_elements_with_opsmode(&elements, opsmode) {
            Ok(satellite) => satellite,
            Err(_) => continue,
        };
        let passes =
            match find_passes_for_satellite(&satellite, station, start_time, end_time, options) {
                Ok(passes) => passes,
                Err(_) => continue,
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
    Ok(out)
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
    step_seconds: i64,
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
    let mut options = PassFinderOptions::default();
    options.elevation_mask_deg = 0.0;
    options.coarse_step_seconds = step_seconds as f64;
    tle_maps
        .into_iter()
        .enumerate()
        .map(|(index, tle_map)| {
            let catalog_number: Option<String> = get_map_val(env, tle_map, "catalog_number")?;
            let elements = elements_from_map(env, tle_map)?;
            let outcome = match Satellite::from_elements_with_opsmode(&elements, opsmode) {
                Err(error) => (
                    atoms::error(),
                    (
                        crate::spp::atom_from(env, "satellite_initialization"),
                        crate::ndm_errors::sgp4_error_term(env, &error),
                    ),
                )
                    .encode(env),
                Ok(satellite) => {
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
    let ((year, month, day), (hour, minute, second, microsecond)): (DateTuple, TimeTuple) = term
        .decode()
        .map_err(|_| CorePassError::InvalidInput {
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
    let mut options = PassFinderOptions::default();
    options.elevation_mask_deg = elevation_mask_deg;
    options.coarse_step_seconds = coarse_step_seconds;
    options.time_tolerance_seconds = time_tolerance_seconds;
    options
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
    let elements = elements_from_map(env, tle_map)?;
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

    let outcome = match (validity, opsmode) {
        (ValidityMode::Strict, OpsMode::Improved) => {
            find_exact_passes(&elements, station, start_time, end_time, options)
                .map(|passes| (passes, None))
        }
        (ValidityMode::Strict, OpsMode::Afspc) => {
            find_exact_passes_with_opsmode(&elements, station, start_time, end_time, options, opsmode)
                .map(|passes| (passes, None))
        }
        (ValidityMode::Permissive, _) => find_exact_passes_with_validity(
            &elements,
            station,
            start_time,
            end_time,
            options,
            opsmode,
            validity,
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
        (OpsMode::Improved, ValidityMode::Permissive) => {
            look_angle_at_instant_with_validity(&elements, station, instant, validity).map(
                |validated| {
                    (
                        validated.value,
                        validated.degraded.map(crate::errors::degrade_reason_atom),
                    )
                },
            )
        }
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
        Ok((look, degraded)) => {
            Ok((atoms::ok(), ((look.azimuth_deg, look.elevation_deg, look.range_km), degraded)).encode(env))
        }
        Err(err) => Ok((atoms::error(), crate::coverage::look_angle_error_term(env, &err)).encode(env)),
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
        ValidityMode::Strict => look_angle_arc_at_instants(&satellite, station, &instants)
            .map(|looks| (looks, None)),
        ValidityMode::Permissive => {
            look_angle_arc_at_instants_with_validity(&satellite, station, &instants, validity).map(
                |validated| {
                    (
                        validated.value,
                        validated.degraded.map(crate::errors::degrade_reason_atom),
                    )
                },
            )
        }
    };

    match outcome {
        Ok((looks, degraded)) => {
            let encoded: Vec<Vec3> = looks
                .into_iter()
                .map(|l| (l.azimuth_deg, l.elevation_deg, l.range_km))
                .collect();
            Ok((atoms::ok(), (encoded, degraded)).encode(env))
        }
        Err(err) => Ok((atoms::error(), crate::coverage::look_angle_error_term(env, &err)).encode(env)),
    }
}

fn validate_station_basic(station: GroundStation) -> Result<(), (&'static str, &'static str)> {
    if !(station.latitude_deg.is_finite() && (-90.0..=90.0).contains(&station.latitude_deg)) {
        return Err(("ground_station.latitude_deg", "must be finite and in [-90, 90]"));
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
    if !(options.elevation_mask_deg.is_finite()
        && (-90.0..=90.0).contains(&options.elevation_mask_deg))
    {
        return Err(("elevation_mask_deg", "must be finite and in [-90, 90]"));
    }
    if !(options.coarse_step_seconds.is_finite() && options.coarse_step_seconds > 0.0) {
        return Err(("coarse_step_seconds", "must be finite and positive"));
    }
    if !(options.time_tolerance_seconds.is_finite() && options.time_tolerance_seconds >= 0.0) {
        return Err(("time_tolerance_seconds", "must be finite and non-negative"));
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

    if tle_maps.is_empty() {
        if let Err((field, reason)) = validate_station_basic(station)
            .and_then(|()| validate_options_basic(options))
        {
            return Ok((atoms::error(), (atoms::invalid_input(), field, reason)).encode(env));
        }
        return Ok((atoms::ok(), Vec::<Term<'a>>::new()).encode(env));
    }

    let mut elements_vec = Vec::with_capacity(tle_maps.len());
    let mut catalog_numbers = Vec::with_capacity(tle_maps.len());
    for tle_map in tle_maps {
        catalog_numbers.push(get_map_val::<Option<String>>(env, tle_map, "catalog_number")?);
        elements_vec.push(elements_from_map(env, tle_map)?);
    }

    let results: Vec<Result<(Vec<ExactSatellitePass>, Option<Atom>), CorePassError>> =
        match (parallel, validity, opsmode) {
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
            .map(|r| {
                r.map(|v| {
                    (
                        v.value,
                        v.degraded.map(crate::errors::degrade_reason_atom),
                    )
                })
            })
            .collect(),
            (true, ValidityMode::Strict, OpsMode::Improved) => find_exact_passes_batch_parallel(
                &elements_vec,
                station,
                start_time,
                end_time,
                options,
            )
            .into_iter()
            .map(|r| r.map(|passes| (passes, None)))
            .collect(),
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
            .map(|r| {
                r.map(|v| {
                    (
                        v.value,
                        v.degraded.map(crate::errors::degrade_reason_atom),
                    )
                })
            })
            .collect(),
        };

    let mut out = Vec::new();
    for ((index, catalog_number), res) in catalog_numbers
        .into_iter()
        .enumerate()
        .zip(results.into_iter())
    {
        match res {
            Ok((passes, _degraded)) => {
                for pass in passes {
                    if min_elevation_deg
                        .map(|min_el| pass.max_elevation_deg >= min_el)
                        .unwrap_or(true)
                    {
                        out.push(
                            (index as u32, catalog_number.clone(), encode_exact_pass(env, pass))
                                .encode(env),
                        );
                    }
                }
            }
            Err(err) => return Ok((atoms::error(), pass_error_term(env, &err)).encode(env)),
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

    if tle_maps.is_empty() {
        if let Err((field, reason)) = validate_station_basic(station)
            .and_then(|()| validate_options_basic(options))
        {
            return Ok((atoms::error(), (atoms::invalid_input(), field, reason)).encode(env));
        }
        return Ok((atoms::ok(), Vec::<(usize, Term<'a>)>::new()).encode(env));
    }

    if parallel {
        let mut catalog_numbers = Vec::with_capacity(tle_maps.len());
        let mut slots = Vec::with_capacity(tle_maps.len());
        let mut valid_elements = Vec::with_capacity(tle_maps.len());
        for tle_map in tle_maps {
            catalog_numbers.push(get_map_val::<Option<String>>(env, tle_map, "catalog_number")?);
            let elements = elements_from_map(env, tle_map)?;
            match Satellite::from_elements_with_opsmode(&elements, opsmode) {
                Ok(_) => {
                    valid_elements.push(elements);
                    slots.push(Ok(()));
                }
                Err(error) => slots.push(Err(error)),
            }
        }
        let mut batch_results = if valid_elements.is_empty() {
            if let Err((field, reason)) = validate_station_basic(station)
                .and_then(|()| validate_options_basic(options))
            {
                return Ok((atoms::error(), (atoms::invalid_input(), field, reason)).encode(env));
            }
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
                Err(error) => (
                    atoms::error(),
                    (
                        crate::spp::atom_from(env, "satellite_initialization"),
                        crate::ndm_errors::sgp4_error_term(env, &error),
                    ),
                )
                    .encode(env),
                Ok(()) => match batch_results
                    .next()
                    .expect("core keeps initialized fleet order")
                {
                    Err(error) => (atoms::error(), pass_error_term(env, &error)).encode(env),
                    Ok(validated) => {
                        let degraded = validated
                            .degraded
                            .map(crate::errors::degrade_reason_atom);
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
        let elements = elements_from_map(env, tle_map)?;
        let outcome = match Satellite::from_elements_with_opsmode(&elements, opsmode) {
            Err(error) => (
                atoms::error(),
                (
                    crate::spp::atom_from(env, "satellite_initialization"),
                    crate::ndm_errors::sgp4_error_term(env, &error),
                ),
            )
                .encode(env),
            Ok(satellite) => {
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
            (false, ValidityMode::Permissive) => {
                look_angle_batch_at_instants_serial_with_validity(
                    &satellites,
                    station,
                    &instants,
                    validity,
                )
                .into_iter()
                .map(|r| r.map(|v| v.value))
                .collect()
            }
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
        .map(|r| {
            r.map(|v| {
                (
                    v.value,
                    v.degraded.map(crate::errors::degrade_reason_atom),
                )
            })
        })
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
        .map(|r| {
            r.map(|v| {
                (
                    v.value,
                    v.degraded.map(crate::errors::degrade_reason_atom),
                )
            })
        })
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

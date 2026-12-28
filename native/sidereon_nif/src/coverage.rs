use crate::passes::instant_from_datetime_tuple;
use crate::propagation::elements_from_map;
use rustler::{Atom, Encoder, Env, NifResult, Term};
use sidereon_core::astro::coverage as core_coverage;
use sidereon_core::astro::passes::{GroundStation, LookAngle, LookAngleError};
use sidereon_core::astro::sgp4::{Error as Sgp4Error, OpsMode, Satellite, Sgp4InputErrorKind};

mod atoms {
    rustler::atoms! {
        ok,
        error
    }
}

type StationTerm = (f64, f64, f64);

fn satellites_from_maps<'a>(env: Env<'a>, tle_maps: Vec<Term<'a>>) -> NifResult<Vec<Satellite>> {
    let mut satellites = Vec::with_capacity(tle_maps.len());
    for tle_map in tle_maps {
        let elements = elements_from_map(env, tle_map)?;
        let satellite = Satellite::from_elements_with_opsmode(&elements, OpsMode::default())
            .map_err(|error| sgp4_rustler_error(env, &error, None))?;
        satellites.push(satellite);
    }
    Ok(satellites)
}

fn atom(env: Env<'_>, name: &str) -> Atom {
    Atom::from_str(env, name).expect("coverage error atom names are fixed core identifiers")
}

fn sgp4_kind_name(kind: Sgp4InputErrorKind) -> &'static str {
    match kind {
        Sgp4InputErrorKind::NonFinite => "non_finite",
        Sgp4InputErrorKind::NotPositive => "not_positive",
        Sgp4InputErrorKind::Negative => "negative",
        Sgp4InputErrorKind::OutOfRange => "out_of_range",
        Sgp4InputErrorKind::Missing => "missing",
        Sgp4InputErrorKind::FloatParse => "float_parse",
        Sgp4InputErrorKind::IntParse => "int_parse",
        Sgp4InputErrorKind::InvalidCivilDate => "invalid_civil_date",
        Sgp4InputErrorKind::InvalidCivilTime => "invalid_civil_time",
    }
}

/// Raise the same complete SGP4 variant tuple as the typed detail mapper.
/// When `satellite_index` is present, prefix the tuple so a whole-call failure
/// cannot erase which input row failed (including grids with zero stations).
fn sgp4_rustler_error(
    env: Env<'_>,
    error: &Sgp4Error,
    satellite_index: Option<usize>,
) -> rustler::Error {
    let tag = |name| atom(env, name);
    match (satellite_index, error) {
        (None, Sgp4Error::InvalidInput { field, kind }) => rustler::Error::RaiseTerm(Box::new((
            tag("invalid_input"),
            tag(&field.to_ascii_lowercase()),
            tag(sgp4_kind_name(*kind)),
        ))),
        (Some(index), Sgp4Error::InvalidInput { field, kind }) => {
            rustler::Error::RaiseTerm(Box::new((
                tag("satellite_initialization"),
                index,
                (
                    tag("invalid_input"),
                    tag(&field.to_ascii_lowercase()),
                    tag(sgp4_kind_name(*kind)),
                ),
            )))
        }
        (None, Sgp4Error::NonFiniteOutput { field }) => rustler::Error::RaiseTerm(Box::new((
            tag("non_finite_output"),
            tag(&field.to_ascii_lowercase()),
        ))),
        (Some(index), Sgp4Error::NonFiniteOutput { field }) => {
            rustler::Error::RaiseTerm(Box::new((
                tag("satellite_initialization"),
                index,
                (tag("non_finite_output"), tag(&field.to_ascii_lowercase())),
            )))
        }
        (None, Sgp4Error::InvalidTle(message)) => {
            rustler::Error::RaiseTerm(Box::new((tag("invalid_tle"), message.clone())))
        }
        (Some(index), Sgp4Error::InvalidTle(message)) => rustler::Error::RaiseTerm(Box::new((
            tag("satellite_initialization"),
            index,
            (tag("invalid_tle"), message.clone()),
        ))),
        (None, Sgp4Error::Sgp4 { code }) => {
            rustler::Error::RaiseTerm(Box::new((tag("sgp4"), *code)))
        }
        (Some(index), Sgp4Error::Sgp4 { code }) => rustler::Error::RaiseTerm(Box::new((
            tag("satellite_initialization"),
            index,
            (tag("sgp4"), *code),
        ))),
        (None, Sgp4Error::ResonanceStepBudget { budget }) => {
            rustler::Error::RaiseTerm(Box::new((tag("resonance_step_budget"), *budget)))
        }
        (Some(index), Sgp4Error::ResonanceStepBudget { budget }) => {
            rustler::Error::RaiseTerm(Box::new((
                tag("satellite_initialization"),
                index,
                (tag("resonance_step_budget"), *budget),
            )))
        }
    }
}

pub(crate) fn look_angle_error_term<'a>(env: Env<'a>, error: &LookAngleError) -> Term<'a> {
    use sidereon_core::astro::frames::transforms::FrameTransformError as F;
    match error {
        LookAngleError::InvalidInput { field, reason } => {
            (crate::spp::atom_from(env, "invalid_input"), field, reason).encode(env)
        }
        LookAngleError::Init(source) => (
            crate::spp::atom_from(env, "init"),
            crate::ndm_errors::sgp4_error_term(env, source),
        )
            .encode(env),
        LookAngleError::Propagate(source) => (
            crate::spp::atom_from(env, "propagate"),
            crate::ndm_errors::sgp4_error_term(env, source),
        )
            .encode(env),
        LookAngleError::FrameTransform(source) => {
            let cause = match source {
                F::InvalidInput { field, reason } => {
                    (crate::spp::atom_from(env, "invalid_input"), field, reason).encode(env)
                }
                F::Ut1OutsideCoverage { reason } => (
                    crate::spp::atom_from(env, "ut1_outside_coverage"),
                    crate::spp::atom_from(
                        env,
                        match reason {
                            sidereon_core::astro::time::DegradeReason::BeforeCoverage => {
                                "before_coverage"
                            }
                            sidereon_core::astro::time::DegradeReason::AfterCoverage => {
                                "after_coverage"
                            }
                        },
                    ),
                )
                    .encode(env),
            };
            (crate::spp::atom_from(env, "frame_transform"), cause).encode(env)
        }
    }
}

fn ground_stations(stations: Vec<StationTerm>) -> Vec<GroundStation> {
    stations
        .into_iter()
        .map(|(latitude_deg, longitude_deg, altitude_m)| GroundStation {
            latitude_deg,
            longitude_deg,
            altitude_m,
        })
        .collect()
}

fn decode_grid(grid: &[Vec<Term<'_>>]) -> NifResult<core_coverage::LookAngleGrid> {
    grid.iter()
        .map(|row| {
            row.iter()
                .map(|cell| {
                    if let Ok((tag, (azimuth_deg, elevation_deg, range_km))) =
                        cell.decode::<(Atom, (f64, f64, f64))>()
                    {
                        if tag == atoms::ok() {
                            return Ok(Ok(LookAngle {
                                azimuth_deg,
                                elevation_deg,
                                range_km,
                            }));
                        }
                    }
                    if cell.decode::<Atom>().ok() == Some(atoms::error())
                        || cell
                            .decode::<(Atom, Term)>()
                            .ok()
                            .is_some_and(|(tag, _)| tag == atoms::error())
                    {
                        return Ok(Err(LookAngleError::InvalidInput {
                            field: "cell",
                            reason: "input cell is an error",
                        }));
                    }
                    Err(rustler::Error::BadArg)
                })
                .collect()
        })
        .collect()
}

/// The error of a checked grid function. An error cell gives the reason that it
/// states, the first one in row order; a plain `:error` states none.
fn grid_error_term<'a>(env: Env<'a>, grid: &[Vec<Term<'a>>], error: &LookAngleError) -> Term<'a> {
    let stated = matches!(error, LookAngleError::InvalidInput { field: "cell", .. })
        .then(|| {
            grid.iter().flatten().find_map(|cell| {
                if cell.decode::<Atom>().ok() == Some(atoms::error()) {
                    return Some(None);
                }
                let (tag, reason) = cell.decode::<(Atom, Term)>().ok()?;
                (tag == atoms::error()).then_some(Some(reason))
            })
        })
        .flatten()
        .flatten();
    let reason = stated.unwrap_or_else(|| look_angle_error_term(env, error));
    (atoms::error(), reason).encode(env)
}

#[rustler::nif(schedule = "DirtyCpu")]
fn coverage_try_visible_mask<'a>(
    env: Env<'a>,
    grid: Vec<Vec<Term<'a>>>,
    threshold: f64,
) -> NifResult<Term<'a>> {
    let cells = decode_grid(&grid)?;
    Ok(match core_coverage::try_visible_mask(&cells, threshold) {
        Ok(value) => (atoms::ok(), value).encode(env),
        Err(error) => grid_error_term(env, &grid, &error),
    })
}

#[rustler::nif(schedule = "DirtyCpu")]
fn coverage_try_access_counts<'a>(
    env: Env<'a>,
    grid: Vec<Vec<Term<'a>>>,
    threshold: f64,
) -> NifResult<Term<'a>> {
    let cells = decode_grid(&grid)?;
    Ok(match core_coverage::try_access_counts(&cells, threshold) {
        Ok(value) => (atoms::ok(), value).encode(env),
        Err(error) => grid_error_term(env, &grid, &error),
    })
}

/// One `{visible, max_elevation_deg, failed_rows}` for each station.
#[rustler::nif(schedule = "DirtyCpu")]
fn coverage_station_coverage<'a>(
    env: Env<'a>,
    grid: Vec<Vec<Term<'a>>>,
    threshold: f64,
) -> NifResult<Term<'a>> {
    let cells = decode_grid(&grid)?;
    Ok(match core_coverage::station_coverage(&cells, threshold) {
        Ok(stations) => {
            let stations: Vec<_> = stations
                .into_iter()
                .map(|station| {
                    let failed: Vec<usize> =
                        station.failed.iter().map(|(row, _error)| *row).collect();
                    (station.visible, station.max_elevation_deg, failed)
                })
                .collect();
            (atoms::ok(), stations).encode(env)
        }
        Err(error) => (atoms::error(), look_angle_error_term(env, &error)).encode(env),
    })
}

#[rustler::nif(schedule = "DirtyCpu")]
fn coverage_look_angles<'a>(
    env: Env<'a>,
    tle_maps: Vec<Term<'a>>,
    stations: Vec<StationTerm>,
    datetime: Term<'a>,
) -> NifResult<Vec<Vec<Term<'a>>>> {
    let satellites = satellites_from_maps(env, tle_maps)?;
    let stations = ground_stations(stations);
    let datetime = instant_from_datetime_tuple(datetime)?;

    Ok(
        core_coverage::look_angles_batch(&satellites, &stations, datetime)
            .into_iter()
            .map(|row| {
                row.into_iter()
                    .map(|cell| match cell {
                        Ok(look) => (
                            atoms::ok(),
                            (look.azimuth_deg, look.elevation_deg, look.range_km),
                        )
                            .encode(env),
                        Err(_err) => atoms::error().encode(env),
                    })
                    .collect()
            })
            .collect(),
    )
}

/// One row per input satellite with complete typed errors for failed SGP4
/// initialization or cells, and the departure of the epoch from the UT1 table:
/// `{rows, degraded}`.
#[rustler::nif(schedule = "DirtyCpu")]
fn coverage_look_angles_detailed<'a>(
    env: Env<'a>,
    tle_maps: Vec<Term<'a>>,
    stations: Vec<StationTerm>,
    datetime: Term<'a>,
    opsmode: Term<'a>,
    validity: String,
) -> NifResult<(Vec<Vec<Term<'a>>>, Option<Atom>)> {
    let opsmode = crate::propagation::opsmode_from_term(env, opsmode)?;
    let validity = crate::ppp_corrections::validity_mode(&validity)?;
    let mut satellite_results = Vec::with_capacity(tle_maps.len());
    let mut satellites = Vec::with_capacity(tle_maps.len());
    for tle_map in tle_maps {
        let elements = elements_from_map(env, tle_map)?;
        match Satellite::from_elements_with_opsmode(&elements, opsmode) {
            Ok(satellite) => {
                satellites.push(satellite);
                satellite_results.push(Ok(()));
            }
            Err(error) => satellite_results.push(Err(error)),
        }
    }
    let stations = ground_stations(stations);
    if stations.is_empty() {
        if let Some((index, Err(error))) = satellite_results
            .iter()
            .enumerate()
            .find(|(_, result)| result.is_err())
        {
            return Err(sgp4_rustler_error(env, error, Some(index)));
        }
    }
    let datetime = instant_from_datetime_tuple(datetime)?;
    let grid =
        core_coverage::look_angles_batch_with_validity(&satellites, &stations, datetime, validity);
    let mut successful_rows = grid.value.into_iter();
    let mut rows = Vec::with_capacity(satellite_results.len());
    for satellite_result in satellite_results {
        let row = match satellite_result {
            Ok(()) => successful_rows
                .next()
                .ok_or_else(|| rustler::Error::Term(Box::new("coverage row count mismatch")))?
                .into_iter()
                .map(|cell| match cell {
                    Ok(look) => (
                        atoms::ok(),
                        (look.azimuth_deg, look.elevation_deg, look.range_km),
                    )
                        .encode(env),
                    Err(error) => (atoms::error(), look_angle_error_term(env, &error)).encode(env),
                })
                .collect(),
            Err(error) => (0..stations.len())
                .map(|_| {
                    (
                        atoms::error(),
                        look_angle_error_term(env, &LookAngleError::Init(error.clone())),
                    )
                        .encode(env)
                })
                .collect(),
        };
        rows.push(row);
    }
    Ok((rows, grid.degraded.map(crate::errors::degrade_reason_atom)))
}

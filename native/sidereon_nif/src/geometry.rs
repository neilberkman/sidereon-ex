//! Rustler boundary for GNSS geometry diagnostics.
//!
//! This module is Rustler glue over `sidereon-core::geometry`: it decodes the
//! ephemeris source, receiver coordinates, epoch/window options, and API-level
//! filters; the visibility, DOP selection, sampled series, and pass
//! construction live in the crate.

use std::collections::BTreeSet;

use rustler::{Encoder, Env, NifMap, NifResult, NifUnitEnum, Term};
use sidereon_core::astro::math::linear::invert_4x4_cofactor;
use sidereon_core::dop::{
    dop_from_design_rows, ecef_to_enu_rotation,
    geometry_cofactor_from_design_rows as cofactor_from_design_rows,
};
use sidereon_core::ephemeris::ObservableEphemerisSource;
use sidereon_core::geometry::{
    dop_at_epoch, dop_rtklib, dop_series_with_limit, dop_with_convention,
    error_ellipse_from_geometry, geometry_cofactor_with_convention, passes_with_limit,
    position_covariance_from_geometry_m2, rotate_covariance_ecef_to_enu_m2,
    sagnac_range_first_order_m_with_rate, sagnac_rotate_ecef_m_with_rate,
    try_azimuth_elevation_rtklib, visibility_series_with_limit, visible, DopError, DopOptions,
    DopSeriesPoint, DopWeighting, EnuConvention, LineOfSight, VisibilityOptions, VisibilityPass,
    VisibilitySeriesPoint, VisibleSatellite, Wgs84Geodetic,
};
use sidereon_core::{GnssSatelliteId, GnssSystem};

use crate::callback::nif_with_functions;
use crate::ephemeris_source::with_source;

type LosTerm = (f64, f64, f64);
type DopRowTerm = (LosTerm, f64);
type Vec4 = (f64, f64, f64, f64);
type Matrix4 = (Vec4, Vec4, Vec4, Vec4);
type Vec3 = (f64, f64, f64);
type Matrix3 = (Vec3, Vec3, Vec3);
type DopScalars = (f64, f64, f64, f64, f64);
type VisibleTerm = (String, f64, f64);
type DopSeriesTerm = (u64, DopScalars, Vec<String>);
type VisibilitySeriesTerm = (u64, u64);
type PassTerm = (String, u64, u64, f64, u64);

mod atoms {
    rustler::atoms! {
        ok,
        error,
        singular,
        too_few_satellites,
        singular_geometry,
        invalid_geometry_input,
        invalid_receiver,
        invalid_input,
        invalid_option,
        missing_field,
        outside_coverage,
        satellites,
        systems,
        too_many_samples
    }
}

fn dop_error(env: Env<'_>, error: DopError) -> Term<'_> {
    let reason = match error {
        DopError::TooFewSatellites => atoms::too_few_satellites(),
        DopError::Singular => atoms::singular_geometry(),
        DopError::InvalidInput { .. } => atoms::invalid_geometry_input(),
    };
    (atoms::error(), reason).encode(env)
}

/// Lines of sight with their weights, and the place of the receiver.
struct Rows {
    los: Vec<LineOfSight>,
    weights: Vec<f64>,
    receiver: Wgs84Geodetic,
}

/// The rows, or the error term of a receiver that is no place.
fn rows_at(
    env: Env<'_>,
    rows: Vec<DopRowTerm>,
    lat_rad: f64,
    lon_rad: f64,
) -> Result<Rows, Term<'_>> {
    let receiver = Wgs84Geodetic::new(lat_rad, lon_rad, 0.0)
        .map_err(|_| (atoms::error(), atoms::invalid_receiver()).encode(env))?;
    let (los, weights) = rows
        .into_iter()
        .map(|((x, y, z), weight)| (LineOfSight::new(x, y, z), weight))
        .unzip();
    Ok(Rows {
        los,
        weights,
        receiver,
    })
}

/// The axes of the local frame for the horizontal and vertical parts.
#[derive(Clone, Copy, NifUnitEnum)]
enum ConventionTerm {
    GeodeticNormal,
    GeocentricRadial,
}

impl From<ConventionTerm> for EnuConvention {
    fn from(convention: ConventionTerm) -> Self {
        match convention {
            ConventionTerm::GeodeticNormal => Self::GeodeticNormal,
            ConventionTerm::GeocentricRadial => Self::GeocentricRadial,
        }
    }
}

fn result_term<T: Encoder>(env: Env<'_>, result: Result<T, DopError>) -> Term<'_> {
    match result {
        Ok(value) => (atoms::ok(), value).encode(env),
        Err(error) => dop_error_term(env, error),
    }
}

#[rustler::nif(schedule = "DirtyCpu")]
fn geometry_dop_with_convention<'a>(
    env: Env<'a>,
    rows: Vec<DopRowTerm>,
    lat_rad: f64,
    lon_rad: f64,
    convention: ConventionTerm,
) -> Term<'a> {
    let rows = match rows_at(env, rows, lat_rad, lon_rad) {
        Ok(rows) => rows,
        Err(refused) => return refused,
    };
    match dop_with_convention(&rows.los, &rows.weights, rows.receiver, convention.into()) {
        Ok(dop) => (atoms::ok(), dop_scalars(dop)).encode(env),
        Err(error) => dop_error(env, error),
    }
}

/// The cofactor of four states and its position block in both frames.
#[rustler::nif(schedule = "DirtyCpu")]
fn geometry_cofactor<'a>(
    env: Env<'a>,
    rows: Vec<DopRowTerm>,
    lat_rad: f64,
    lon_rad: f64,
    convention: ConventionTerm,
) -> Term<'a> {
    let rows = match rows_at(env, rows, lat_rad, lon_rad) {
        Ok(rows) => rows,
        Err(refused) => return refused,
    };
    let cofactor = geometry_cofactor_with_convention(
        &rows.los,
        &rows.weights,
        rows.receiver,
        convention.into(),
    );
    result_term(
        env,
        cofactor.map(|cofactor| {
            (
                matrix_term(&cofactor.state),
                matrix_term(&cofactor.position_ecef),
                matrix_term(&cofactor.position_enu),
            )
        }),
    )
}

/// The covariance of a position in both frames.
#[rustler::nif(schedule = "DirtyCpu")]
fn geometry_position_covariance_m2<'a>(
    env: Env<'a>,
    rows: Vec<DopRowTerm>,
    lat_rad: f64,
    lon_rad: f64,
    range_variance_scale_m2: f64,
) -> Term<'a> {
    let rows = match rows_at(env, rows, lat_rad, lon_rad) {
        Ok(rows) => rows,
        Err(refused) => return refused,
    };
    let covariance = position_covariance_from_geometry_m2(
        &rows.los,
        &rows.weights,
        rows.receiver,
        range_variance_scale_m2,
    );
    result_term(
        env,
        covariance.map(|covariance| {
            (
                matrix_term(&covariance.ecef_m2),
                matrix_term(&covariance.enu_m2),
            )
        }),
    )
}

/// The horizontal confidence ellipse of a position:
/// `{confidence, chi_square_scale, semi_major_m, semi_minor_m, azimuth_rad}`.
#[rustler::nif(schedule = "DirtyCpu")]
fn geometry_error_ellipse<'a>(
    env: Env<'a>,
    rows: Vec<DopRowTerm>,
    lat_rad: f64,
    lon_rad: f64,
    range_variance_scale_m2: f64,
    confidence: f64,
) -> Term<'a> {
    let rows = match rows_at(env, rows, lat_rad, lon_rad) {
        Ok(rows) => rows,
        Err(refused) => return refused,
    };
    let ellipse = error_ellipse_from_geometry(
        &rows.los,
        &rows.weights,
        rows.receiver,
        range_variance_scale_m2,
        confidence,
    );
    result_term(
        env,
        ellipse.map(|ellipse| {
            (
                ellipse.confidence,
                ellipse.chi_square_scale,
                ellipse.semi_major_m,
                ellipse.semi_minor_m,
                ellipse.azimuth_rad,
            )
        }),
    )
}

/// The dilution of precision of design rows of the caller.
#[rustler::nif(schedule = "DirtyCpu")]
fn geometry_dop_from_design_rows<'a>(
    env: Env<'a>,
    rows: Vec<Vec<f64>>,
    weights: Vec<f64>,
    position_dimension: usize,
    rotation: Matrix3,
) -> Term<'a> {
    let dop = dop_from_design_rows(
        &rows,
        &weights,
        position_dimension,
        matrix3_to_array(rotation),
    );
    result_term(env, dop.map(dop_scalars))
}

/// The cofactor of design rows of the caller, its position block and that block rotated.
#[rustler::nif(schedule = "DirtyCpu")]
fn geometry_cofactor_from_design_rows<'a>(
    env: Env<'a>,
    rows: Vec<Vec<f64>>,
    weights: Vec<f64>,
    position_dimension: usize,
    rotation: Matrix3,
) -> Term<'a> {
    let cofactor = cofactor_from_design_rows(
        &rows,
        &weights,
        position_dimension,
        matrix3_to_array(rotation),
    );
    result_term(
        env,
        cofactor.map(|cofactor| {
            (
                cofactor.state,
                matrix_term(&cofactor.position),
                matrix_term(&cofactor.position_rotated),
            )
        }),
    )
}

/// The rows east, north and up of the local frame at a place.
#[rustler::nif]
fn geometry_ecef_to_enu_rotation(env: Env<'_>, lat_rad: f64, lon_rad: f64) -> Term<'_> {
    if Wgs84Geodetic::new(lat_rad, lon_rad, 0.0).is_err() {
        return (atoms::error(), atoms::invalid_receiver()).encode(env);
    }
    let rotation = ecef_to_enu_rotation(lat_rad, lon_rad);
    (atoms::ok(), matrix_term(&rotation)).encode(env)
}

#[rustler::nif]
fn geometry_rotate_covariance_ecef_to_enu_m2(
    env: Env<'_>,
    covariance_ecef_m2: Matrix3,
    lat_rad: f64,
    lon_rad: f64,
) -> Term<'_> {
    let Ok(receiver) = Wgs84Geodetic::new(lat_rad, lon_rad, 0.0) else {
        return (atoms::error(), atoms::invalid_receiver()).encode(env);
    };
    let rotated = rotate_covariance_ecef_to_enu_m2(matrix3_to_array(covariance_ecef_m2), receiver);
    result_term(env, rotated.map(|rotated| matrix_term(&rotated)))
}

#[rustler::nif]
fn geometry_sagnac_rotate_ecef_m(position_ecef_m: Vec3, flight_time_s: f64, rate: f64) -> Vec3 {
    sagnac_rotate_ecef_m_with_rate(position_ecef_m.into(), flight_time_s, rate).into()
}

#[rustler::nif]
fn geometry_sagnac_range_m(
    satellite_ecef_m: Vec3,
    receiver_ecef_m: Vec3,
    rate: f64,
    speed_of_light_m_s: f64,
) -> f64 {
    sagnac_range_first_order_m_with_rate(
        satellite_ecef_m.into(),
        receiver_ecef_m.into(),
        rate,
        speed_of_light_m_s,
    )
}

/// Which satellites a query looks at.
#[derive(NifMap)]
#[rustler(decode)]
struct SelectionTerm {
    elevation_mask_deg: f64,
    /// Letters of constellations, `None` for all.
    systems: Option<Vec<String>>,
    /// `None` for all of the source.
    satellites: Option<Vec<String>>,
    /// Whether an instant outside the records of every satellite is allowed.
    extrapolate: bool,
}

/// The instants of a series, in seconds since J2000 of the time scale of the source.
#[derive(Clone, Copy, NifMap)]
#[rustler(decode)]
struct SeriesTerm {
    start_j2000_s: f64,
    end_j2000_s: f64,
    step_seconds: u64,
    max_samples: u64,
}

impl SeriesTerm {
    const fn window(self) -> (f64, f64) {
        (self.start_j2000_s, self.end_j2000_s)
    }
}

/// The weights and the light time of a dilution of precision.
#[derive(Clone, Copy, NifMap)]
#[rustler(decode)]
struct DopSettingsTerm {
    weighting: WeightingTerm,
    light_time: bool,
}

#[derive(Clone, Copy, NifUnitEnum)]
enum WeightingTerm {
    Unit,
    Elevation,
}

/// What a query cannot answer, with the reason of the caller's error.
enum Refused {
    Option(rustler::Atom),
    Missing(rustler::Atom),
    OutsideCoverage,
    Geometry(DopError),
}

impl From<DopError> for Refused {
    fn from(error: DopError) -> Self {
        Self::Geometry(error)
    }
}

fn refused_term(env: Env<'_>, refused: Refused) -> Term<'_> {
    match refused {
        Refused::Option(key) => (atoms::error(), (atoms::invalid_option(), key)).encode(env),
        Refused::Missing(key) => (atoms::error(), (atoms::missing_field(), key)).encode(env),
        Refused::OutsideCoverage => (atoms::error(), atoms::outside_coverage()).encode(env),
        Refused::Geometry(DopError::InvalidInput {
            field: "step_seconds",
            reason: "too many samples",
        }) => (atoms::error(), atoms::too_many_samples()).encode(env),
        Refused::Geometry(
            error @ DopError::InvalidInput {
                field: "satellites",
                ..
            },
        ) => dop_error_term(env, error),
        Refused::Geometry(error) => dop_error(env, error),
    }
}

/// A source with the satellites that a query looks at.
struct Query<'a> {
    source: &'a dyn ObservableEphemerisSource,
    satellites: Vec<GnssSatelliteId>,
    /// Whether the caller states the satellites.
    stated: bool,
    options: VisibilityOptions,
}

impl Query<'_> {
    /// Refuse an instant outside the records of every satellite, where a precise product
    /// would extrapolate.
    fn within_records(&self, extrapolate: bool, instants: &[f64]) -> Result<(), Refused> {
        // No state is read where no satellite is outside its records.
        let outside = |instant: f64| {
            let (left, within): (Vec<_>, Vec<_>) = self
                .looked_at()
                .partition(|&&sat| self.source.extrapolates_at_j2000_s(sat, instant));
            !left.is_empty()
                && !within.iter().any(|&&sat| {
                    self.source
                        .observable_state_at_j2000_s(sat, instant)
                        .is_ok()
                })
        };
        let ordered = instants.windows(2).all(|pair| pair[0] <= pair[1]);
        if !extrapolate && ordered && instants.iter().any(|&instant| outside(instant)) {
            return Err(Refused::OutsideCoverage);
        }
        Ok(())
    }

    fn looked_at(&self) -> impl Iterator<Item = &GnssSatelliteId> {
        self.satellites.iter().filter(|sat| {
            self.options
                .systems
                .as_ref()
                .is_none_or(|systems| systems.contains(&sat.system))
        })
    }

    fn explicit(&self) -> Option<&[GnssSatelliteId]> {
        self.stated.then_some(self.satellites.as_slice())
    }
}

/// Answer a query over any ephemeris source at `instants`, the ends of a window or one.
fn answer<'a, T: Encoder>(
    env: Env<'a>,
    source: Term<'a>,
    selection: SelectionTerm,
    instants: &[f64],
    f: impl FnOnce(&Query<'_>) -> Result<T, DopError>,
) -> NifResult<Term<'a>> {
    let answered = with_source(source, |source| {
        let query = || {
            let mut options = VisibilityOptions::default();
            options.elevation_mask_deg = selection.elevation_mask_deg;
            options.systems = system_filter(selection.systems)?;
            let query = Query {
                source: source.states,
                stated: selection.satellites.is_some(),
                satellites: match selection.satellites {
                    Some(stated) => satellites(&stated)?,
                    None => source
                        .satellites()
                        .ok_or_else(|| Refused::Missing(atoms::satellites()))?,
                },
                options,
            };
            query.within_records(selection.extrapolate, instants)?;
            Ok(f(&query)?)
        };
        Ok(query())
    })?;
    Ok(match answered {
        Ok(rows) => (atoms::ok(), rows).encode(env),
        Err(refused) => refused_term(env, refused),
    })
}

fn geometry_visible<'a>(
    env: Env<'a>,
    source: Term<'a>,
    receiver_ecef_m: Vec3,
    t_rx_j2000_s: f64,
    selection: SelectionTerm,
) -> NifResult<Term<'a>> {
    answer(env, source, selection, &[t_rx_j2000_s], |query| {
        let rows = visible(
            query.source,
            &query.satellites,
            receiver_ecef_m.into(),
            t_rx_j2000_s,
            &query.options,
        )?;
        let row = |row: &VisibleSatellite| -> VisibleTerm {
            (
                row.satellite.to_string(),
                row.elevation_deg,
                row.azimuth_deg,
            )
        };
        Ok(rows.iter().map(row).collect::<Vec<_>>())
    })
}

nif_with_functions!(geometry_visible(
    source,
    receiver_ecef_m,
    t_rx_j2000_s,
    selection
));

impl DopSettingsTerm {
    fn options(self, visibility: &VisibilityOptions) -> DopOptions {
        let mut options = DopOptions::default();
        options.visibility = visibility.clone();
        options.weighting = match self.weighting {
            WeightingTerm::Unit => DopWeighting::Unit,
            WeightingTerm::Elevation => DopWeighting::Elevation,
        };
        options.light_time = self.light_time;
        options
    }
}

fn geometry_dop<'a>(
    env: Env<'a>,
    source: Term<'a>,
    receiver_ecef_m: Vec3,
    t_rx_j2000_s: f64,
    selection: SelectionTerm,
    settings: DopSettingsTerm,
) -> NifResult<Term<'a>> {
    answer(env, source, selection, &[t_rx_j2000_s], |query| {
        let geometry = dop_at_epoch(
            query.source,
            &query.satellites,
            query.explicit(),
            receiver_ecef_m.into(),
            t_rx_j2000_s,
            &settings.options(&query.options),
        )?;
        Ok((dop_scalars(geometry.dop), sat_strings(&geometry.satellites)))
    })
}

nif_with_functions!(geometry_dop(
    source,
    receiver_ecef_m,
    t_rx_j2000_s,
    selection,
    settings
));

fn geometry_dop_series<'a>(
    env: Env<'a>,
    source: Term<'a>,
    receiver_ecef_m: Vec3,
    series: SeriesTerm,
    selection: SelectionTerm,
    settings: DopSettingsTerm,
) -> NifResult<Term<'a>> {
    let window = series.window();
    answer(env, source, selection, &[window.0, window.1], |query| {
        let points = dop_series_with_limit(
            query.source,
            &query.satellites,
            query.explicit(),
            receiver_ecef_m.into(),
            window,
            series.step_seconds,
            &settings.options(&query.options),
            series.max_samples,
        )?;
        let point = |point: DopSeriesPoint| -> DopSeriesTerm {
            (
                point.step_index as u64,
                dop_scalars(point.geometry.dop),
                sat_strings(&point.geometry.satellites),
            )
        };
        Ok(points.into_iter().map(point).collect::<Vec<_>>())
    })
}

nif_with_functions!(geometry_dop_series(
    source,
    receiver_ecef_m,
    series,
    selection,
    settings
));

fn geometry_visibility_series<'a>(
    env: Env<'a>,
    source: Term<'a>,
    receiver_ecef_m: Vec3,
    series: SeriesTerm,
    selection: SelectionTerm,
) -> NifResult<Term<'a>> {
    let window = series.window();
    answer(env, source, selection, &[window.0, window.1], |query| {
        let points = visibility_series_with_limit(
            query.source,
            &query.satellites,
            receiver_ecef_m.into(),
            window,
            series.step_seconds,
            &query.options,
            series.max_samples,
        )?;
        let point = |point: VisibilitySeriesPoint| -> VisibilitySeriesTerm {
            (point.step_index as u64, point.n_visible as u64)
        };
        Ok(points.into_iter().map(point).collect::<Vec<_>>())
    })
}

nif_with_functions!(geometry_visibility_series(
    source,
    receiver_ecef_m,
    series,
    selection
));

fn geometry_passes<'a>(
    env: Env<'a>,
    source: Term<'a>,
    receiver_ecef_m: Vec3,
    series: SeriesTerm,
    selection: SelectionTerm,
) -> NifResult<Term<'a>> {
    let window = series.window();
    answer(env, source, selection, &[window.0, window.1], |query| {
        let found = passes_with_limit(
            query.source,
            &query.satellites,
            receiver_ecef_m.into(),
            window,
            series.step_seconds,
            &query.options,
            series.max_samples,
        )?;
        let pass = |pass: VisibilityPass| -> PassTerm {
            (
                pass.satellite.to_string(),
                pass.rise_step_index as u64,
                pass.set_step_index as u64,
                pass.peak_elevation_deg,
                pass.peak_step_index as u64,
            )
        };
        Ok(found.into_iter().map(pass).collect::<Vec<_>>())
    })
}

nif_with_functions!(geometry_passes(source, receiver_ecef_m, series, selection));

#[rustler::nif]
pub fn geometry_inv4<'a>(env: Env<'a>, matrix: Matrix4) -> Term<'a> {
    let matrix = matrix4_to_array(matrix);
    match invert_4x4_cofactor(&matrix) {
        Some(inv) => (atoms::ok(), array_to_matrix4(inv)).encode(env),
        None => atoms::singular().encode(env),
    }
}

fn matrix4_to_array(matrix: Matrix4) -> [[f64; 4]; 4] {
    [
        vec4_to_array(matrix.0),
        vec4_to_array(matrix.1),
        vec4_to_array(matrix.2),
        vec4_to_array(matrix.3),
    ]
}

fn vec4_to_array(vec: Vec4) -> [f64; 4] {
    [vec.0, vec.1, vec.2, vec.3]
}

fn array_to_matrix4(matrix: [[f64; 4]; 4]) -> Matrix4 {
    (
        array_to_vec4(matrix[0]),
        array_to_vec4(matrix[1]),
        array_to_vec4(matrix[2]),
        array_to_vec4(matrix[3]),
    )
}

fn array_to_vec4(vec: [f64; 4]) -> Vec4 {
    (vec[0], vec[1], vec[2], vec[3])
}

fn matrix3_to_array(matrix: Matrix3) -> [[f64; 3]; 3] {
    [matrix.0.into(), matrix.1.into(), matrix.2.into()]
}

fn matrix_term<const N: usize>(matrix: &[[f64; N]; N]) -> Vec<Vec<f64>> {
    matrix.iter().map(|row| row.to_vec()).collect()
}

/// `None` keeps every system.
fn system_filter(systems: Option<Vec<String>>) -> Result<Option<BTreeSet<GnssSystem>>, Refused> {
    let refused = || Refused::Option(atoms::systems());
    let Some(systems) = systems else {
        return Ok(None);
    };
    let letters: Option<BTreeSet<_>> = systems.iter().map(|s| system_of_letter(s)).collect();
    letters
        .filter(|systems| !systems.is_empty())
        .map(Some)
        .ok_or_else(refused)
}

fn system_of_letter(system: &str) -> Option<GnssSystem> {
    let mut chars = system.chars();
    let letter = chars.next()?;
    if chars.next().is_some() {
        return None;
    }
    GnssSystem::from_letter(letter)
}

fn satellites(tokens: &[String]) -> Result<Vec<GnssSatelliteId>, Refused> {
    let satellites: Option<Vec<_>> = tokens.iter().map(|token| satellite(token)).collect();
    satellites
        .filter(|satellites| !satellites.is_empty())
        .ok_or_else(|| Refused::Option(atoms::satellites()))
}

fn satellite(token: &str) -> Option<GnssSatelliteId> {
    let mut chars = token.chars();
    let system = GnssSystem::from_letter(chars.next()?)?;
    GnssSatelliteId::new(system, chars.as_str().parse().ok()?).ok()
}

fn dop_scalars(dop: sidereon_core::geometry::Dop) -> DopScalars {
    (dop.gdop, dop.pdop, dop.hdop, dop.vdop, dop.tdop)
}

fn sat_strings(satellites: &[GnssSatelliteId]) -> Vec<String> {
    satellites.iter().map(ToString::to_string).collect()
}

#[rustler::nif]
fn geometry_azimuth_elevation_rtklib(env: Env<'_>, receiver: Vec3, satellite: Vec3) -> Term<'_> {
    match try_azimuth_elevation_rtklib(receiver.into(), satellite.into()) {
        Ok([azimuth_rad, elevation_rad]) => (azimuth_rad, elevation_rad).encode(env),
        Err(error) => dop_error_term(env, error),
    }
}

#[rustler::nif]
fn geometry_try_azimuth_elevation_rtklib(
    env: Env<'_>,
    receiver: Vec3,
    satellite: Vec3,
) -> Term<'_> {
    match try_azimuth_elevation_rtklib(receiver.into(), satellite.into()) {
        Ok([azimuth_rad, elevation_rad]) => (atoms::ok(), (azimuth_rad, elevation_rad)).encode(env),
        Err(error) => dop_error_term(env, error),
    }
}

fn dop_error_term(env: Env<'_>, error: DopError) -> Term<'_> {
    match error {
        DopError::InvalidInput { field, reason } => {
            (atoms::error(), (atoms::invalid_input(), field, reason)).encode(env)
        }
        DopError::TooFewSatellites => (atoms::error(), atoms::too_few_satellites()).encode(env),
        DopError::Singular => (atoms::error(), atoms::singular_geometry()).encode(env),
    }
}

#[rustler::nif]
fn geometry_dop_rtklib(
    azimuth_elevation_rad: Vec<(f64, f64)>,
    elevation_mask_rad: f64,
) -> DopScalars {
    let pairs: Vec<[f64; 2]> = azimuth_elevation_rad
        .into_iter()
        .map(|(az, el)| [az, el])
        .collect();
    dop_scalars(dop_rtklib(&pairs, elevation_mask_rad))
}

#[rustler::nif(schedule = "DirtyCpu")]
fn geometry_try_dop_rtklib(env: Env<'_>, pairs: Vec<(f64, f64)>, mask: f64) -> Term<'_> {
    let pairs: Vec<[f64; 2]> = pairs.into_iter().map(Into::into).collect();
    match sidereon_core::geometry::try_dop_rtklib(&pairs, mask) {
        Ok(dop) => (atoms::ok(), dop_scalars(dop)).encode(env),
        Err(DopError::InvalidInput { field, reason }) => {
            (atoms::error(), (atoms::invalid_input(), field, reason)).encode(env)
        }
        Err(DopError::TooFewSatellites) => {
            (atoms::error(), atoms::too_few_satellites()).encode(env)
        }
        Err(DopError::Singular) => (atoms::error(), atoms::singular_geometry()).encode(env),
    }
}

//! Rustler boundary for the `sidereon-core` geoid undulation model.
//!
//! Pure glue over `sidereon_core::geoid`: the free functions forward the
//! built-in-grid lookups, and a loaded [`GeoidGrid`] is held as a Rustler
//! resource handle so a vendor model is parsed once and queried per call. No
//! interpolation, grid parsing, datum matching, or height arithmetic lives here.

use rustler::{Atom, Binary, Encoder, Env, NifMap, ResourceArc, Term};
use sidereon_core::geoid::{
    coarse_ellipsoidal_height_m, coarse_geoid_undulation,
    coarse_geoid_undulations_deg as core_coarse_geoid_undulations_deg,
    coarse_geoid_undulations_rad as core_coarse_geoid_undulations_rad, coarse_orthometric_height_m,
    egm96_ellipsoidal_height_m, egm96_grid, egm96_orthometric_height_m, egm96_undulation,
    egm96_undulations_deg as core_egm96_undulations_deg,
    egm96_undulations_rad as core_egm96_undulations_rad, ellipsoidal_height_m, geoid_undulation,
    geoid_undulations_deg as core_geoid_undulations_deg,
    geoid_undulations_rad as core_geoid_undulations_rad, orthometric_height_m, Egm2008GridSpacing,
    Egm2008RasterWindow, GeoidError, GeoidGrid, GeoidGridSpec, GeoidInterpolation, GeoidLengthUnit,
    GeoidLookupError, GeoidReference, GeoidReferenceFrame, GridRegistration, GridRowOrder,
    ProjVgridshiftArithmetic, ProjVgridshiftError, VerticalDatum, NGS_BIN_NODATA,
    NGS_BIN_NODATA_NEG, PROJ_GTX_NODATA,
};

mod atoms {
    rustler::atoms! {
        ok,
        error,
        infinity,
        neg_infinity,
        nan,

        // Existing PROJ / GeoidError atoms
        non_finite_coordinate,
        coordinate_outside_grid,
        latitude,
        longitude,
        height,
        geoid_invalid_dimensions,
        geoid_invalid_spacing,
        geoid_non_finite_value,
        geoid_parse,

        // GeoidLookupError kinds
        no_data,
        insufficient_grid_size,
        reference_frame_mismatch,
        unspecified_grid_frame,
        other,

        // GeoidReferenceFrame variants
        unspecified,
        wgs84,
        itrf2008,
        itrf2014,
        itrf2020,
        nad83_2011,
        nad83_pa11,
        nad83_ma11,
        nad83_csrs,
        etrs89,
        etrf2020,
        gda2020,
        named,

        // VerticalDatum variants
        egm96,
        egm2008,
        navd88,
        prvd02,
        vivd09,
        asvd02,
        guvd04,
        nmvd03,
        cgvd2013,
        cgvd28,

        // GeoidReference presets
        geoid18_conus,
        geoid18_prvi,
        geoid12b_conus,
        geoid12b_alaska,
        geoid12b_hawaii,
        geoid12b_samoa,
        geoid12b_guam,

        // GeoidInterpolation variants
        bilinear,
        bilinear_proj_fused,
        ngs_biquadratic,
        ngs_intg_spline,

        // GridRegistration variants
        node_centered,
        cell_centered,

        // GridRowOrder variants
        south_to_north,
        north_to_south,

        // GeoidLengthUnit variants
        meters,
        millimeters,
        centimeters,
        feet,
        us_survey_feet,

        // Lookup error map keys
        kind,
        field,
        min_rows,
        min_cols,
        rows,
        cols,
        grid_frame,
        coordinate_frame,
        message,
    }
}

/// Resource handle holding a parsed geoid grid across NIF calls.
///
/// The parsed [`GeoidGrid`] is read-only after construction, so the handle is
/// shared (`ResourceArc`) and queried immutably. The BEAM GC drops it when the
/// last Elixir reference is collected.
pub struct GeoidGridResource {
    pub grid: GeoidGrid,
}

#[rustler::resource_impl]
impl rustler::Resource for GeoidGridResource {}

// --- Decoding / encoding helpers ------------------------------------------

fn decode_maybe_non_finite_f64(term: Term<'_>) -> Result<f64, String> {
    if let Ok(value) = term.decode::<f64>() {
        return Ok(value);
    }
    if let Ok(value) = term.decode::<i64>() {
        return Ok(value as f64);
    }
    if let Ok(atom) = term.decode::<Atom>() {
        if atom == atoms::infinity() {
            return Ok(f64::INFINITY);
        }
        if atom == atoms::neg_infinity() {
            return Ok(f64::NEG_INFINITY);
        }
        if atom == atoms::nan() {
            return Ok(f64::NAN);
        }
    }
    Err("expected finite number or :nan/:infinity/:neg_infinity".to_string())
}

fn encode_reference_frame<'a>(env: Env<'a>, frame: &GeoidReferenceFrame) -> Term<'a> {
    match frame {
        GeoidReferenceFrame::Unspecified => atoms::unspecified().encode(env),
        GeoidReferenceFrame::Wgs84 => atoms::wgs84().encode(env),
        GeoidReferenceFrame::Itrf2008 => atoms::itrf2008().encode(env),
        GeoidReferenceFrame::Itrf2014 => atoms::itrf2014().encode(env),
        GeoidReferenceFrame::Itrf2020 => atoms::itrf2020().encode(env),
        GeoidReferenceFrame::Nad83_2011 => atoms::nad83_2011().encode(env),
        GeoidReferenceFrame::Nad83Pa11 => atoms::nad83_pa11().encode(env),
        GeoidReferenceFrame::Nad83Ma11 => atoms::nad83_ma11().encode(env),
        GeoidReferenceFrame::Nad83Csrs => atoms::nad83_csrs().encode(env),
        GeoidReferenceFrame::Etrs89 => atoms::etrs89().encode(env),
        GeoidReferenceFrame::Etrf2020 => atoms::etrf2020().encode(env),
        GeoidReferenceFrame::Gda2020 => atoms::gda2020().encode(env),
        GeoidReferenceFrame::Named(name) => (atoms::named(), name.as_str()).encode(env),
        other => (atoms::named(), other.to_string()).encode(env),
    }
}

fn decode_reference_frame(term: Term<'_>) -> Result<GeoidReferenceFrame, String> {
    if let Ok(atom) = term.decode::<Atom>() {
        if atom == atoms::unspecified() {
            return Ok(GeoidReferenceFrame::Unspecified);
        }
        if atom == atoms::wgs84() {
            return Ok(GeoidReferenceFrame::Wgs84);
        }
        if atom == atoms::itrf2008() {
            return Ok(GeoidReferenceFrame::Itrf2008);
        }
        if atom == atoms::itrf2014() {
            return Ok(GeoidReferenceFrame::Itrf2014);
        }
        if atom == atoms::itrf2020() {
            return Ok(GeoidReferenceFrame::Itrf2020);
        }
        if atom == atoms::nad83_2011() {
            return Ok(GeoidReferenceFrame::Nad83_2011);
        }
        if atom == atoms::nad83_pa11() {
            return Ok(GeoidReferenceFrame::Nad83Pa11);
        }
        if atom == atoms::nad83_ma11() {
            return Ok(GeoidReferenceFrame::Nad83Ma11);
        }
        if atom == atoms::nad83_csrs() {
            return Ok(GeoidReferenceFrame::Nad83Csrs);
        }
        if atom == atoms::etrs89() {
            return Ok(GeoidReferenceFrame::Etrs89);
        }
        if atom == atoms::etrf2020() {
            return Ok(GeoidReferenceFrame::Etrf2020);
        }
        if atom == atoms::gda2020() {
            return Ok(GeoidReferenceFrame::Gda2020);
        }
        return Err("unsupported geoid reference frame atom".to_string());
    }
    if let Ok((tag, name)) = term.decode::<(Atom, String)>() {
        if tag == atoms::named() {
            return Ok(GeoidReferenceFrame::Named(name));
        }
    }
    Err("expected GeoidReferenceFrame atom or {:named, String.t()}".to_string())
}

fn encode_vertical_datum<'a>(env: Env<'a>, datum: &VerticalDatum) -> Term<'a> {
    match datum {
        VerticalDatum::Unspecified => atoms::unspecified().encode(env),
        VerticalDatum::Egm96 => atoms::egm96().encode(env),
        VerticalDatum::Egm2008 => atoms::egm2008().encode(env),
        VerticalDatum::Navd88 => atoms::navd88().encode(env),
        VerticalDatum::Prvd02 => atoms::prvd02().encode(env),
        VerticalDatum::Vivd09 => atoms::vivd09().encode(env),
        VerticalDatum::Asvd02 => atoms::asvd02().encode(env),
        VerticalDatum::Guvd04 => atoms::guvd04().encode(env),
        VerticalDatum::Nmvd03 => atoms::nmvd03().encode(env),
        VerticalDatum::Cgvd2013 => atoms::cgvd2013().encode(env),
        VerticalDatum::Cgvd28 => atoms::cgvd28().encode(env),
        VerticalDatum::Named(name) => (atoms::named(), name.as_str()).encode(env),
        other => (atoms::named(), other.to_string()).encode(env),
    }
}

fn decode_vertical_datum(term: Term<'_>) -> Result<VerticalDatum, String> {
    if let Ok(atom) = term.decode::<Atom>() {
        if atom == atoms::unspecified() {
            return Ok(VerticalDatum::Unspecified);
        }
        if atom == atoms::egm96() {
            return Ok(VerticalDatum::Egm96);
        }
        if atom == atoms::egm2008() {
            return Ok(VerticalDatum::Egm2008);
        }
        if atom == atoms::navd88() {
            return Ok(VerticalDatum::Navd88);
        }
        if atom == atoms::prvd02() {
            return Ok(VerticalDatum::Prvd02);
        }
        if atom == atoms::vivd09() {
            return Ok(VerticalDatum::Vivd09);
        }
        if atom == atoms::asvd02() {
            return Ok(VerticalDatum::Asvd02);
        }
        if atom == atoms::guvd04() {
            return Ok(VerticalDatum::Guvd04);
        }
        if atom == atoms::nmvd03() {
            return Ok(VerticalDatum::Nmvd03);
        }
        if atom == atoms::cgvd2013() {
            return Ok(VerticalDatum::Cgvd2013);
        }
        if atom == atoms::cgvd28() {
            return Ok(VerticalDatum::Cgvd28);
        }
        return Err("unsupported vertical datum atom".to_string());
    }
    if let Ok((tag, name)) = term.decode::<(Atom, String)>() {
        if tag == atoms::named() {
            return Ok(VerticalDatum::Named(name));
        }
    }
    Err("expected VerticalDatum atom or {:named, String.t()}".to_string())
}

fn encode_interpolation(method: GeoidInterpolation) -> Atom {
    match method {
        GeoidInterpolation::Bilinear => atoms::bilinear(),
        GeoidInterpolation::BilinearProjFused => atoms::bilinear_proj_fused(),
        GeoidInterpolation::NgsBiquadratic => atoms::ngs_biquadratic(),
        GeoidInterpolation::NgsIntgSpline => atoms::ngs_intg_spline(),
        _ => atoms::other(),
    }
}

fn decode_interpolation(atom: Atom) -> Result<GeoidInterpolation, String> {
    if atom == atoms::bilinear() {
        Ok(GeoidInterpolation::Bilinear)
    } else if atom == atoms::bilinear_proj_fused() {
        Ok(GeoidInterpolation::BilinearProjFused)
    } else if atom == atoms::ngs_biquadratic() {
        Ok(GeoidInterpolation::NgsBiquadratic)
    } else if atom == atoms::ngs_intg_spline() {
        Ok(GeoidInterpolation::NgsIntgSpline)
    } else {
        Err("unsupported GeoidInterpolation method".to_string())
    }
}

fn encode_registration(reg: GridRegistration) -> Atom {
    match reg {
        GridRegistration::NodeCentered => atoms::node_centered(),
        GridRegistration::CellCentered => atoms::cell_centered(),
        _ => atoms::other(),
    }
}

fn decode_registration(atom: Atom) -> Result<GridRegistration, String> {
    if atom == atoms::node_centered() {
        Ok(GridRegistration::NodeCentered)
    } else if atom == atoms::cell_centered() {
        Ok(GridRegistration::CellCentered)
    } else {
        Err("unsupported GridRegistration".to_string())
    }
}

fn decode_row_order(atom: Atom) -> Result<GridRowOrder, String> {
    if atom == atoms::south_to_north() {
        Ok(GridRowOrder::SouthToNorth)
    } else if atom == atoms::north_to_south() {
        Ok(GridRowOrder::NorthToSouth)
    } else {
        Err("unsupported GridRowOrder".to_string())
    }
}

fn decode_length_unit(atom: Atom) -> Result<GeoidLengthUnit, String> {
    if atom == atoms::meters() {
        Ok(GeoidLengthUnit::Meters)
    } else if atom == atoms::millimeters() {
        Ok(GeoidLengthUnit::Millimeters)
    } else if atom == atoms::centimeters() {
        Ok(GeoidLengthUnit::Centimeters)
    } else if atom == atoms::feet() {
        Ok(GeoidLengthUnit::Feet)
    } else if atom == atoms::us_survey_feet() {
        Ok(GeoidLengthUnit::UsSurveyFeet)
    } else {
        Err("unsupported GeoidLengthUnit".to_string())
    }
}

#[derive(NifMap)]
struct ReferenceTerm<'a> {
    reference_frame: Term<'a>,
    vertical_datum: Term<'a>,
    model_name: Option<String>,
    model_year: Option<String>,
    reference_ellipsoid: Option<String>,
    tide_system: Option<String>,
    epsg_code: Option<String>,
    prescribed_interpolation: Term<'a>,
}

fn encode_reference<'a>(env: Env<'a>, reference: &GeoidReference) -> ReferenceTerm<'a> {
    ReferenceTerm {
        reference_frame: encode_reference_frame(env, &reference.reference_frame),
        vertical_datum: encode_vertical_datum(env, &reference.vertical_datum),
        model_name: reference.model_name.clone(),
        model_year: reference.model_year.clone(),
        reference_ellipsoid: reference.reference_ellipsoid.clone(),
        tide_system: reference.tide_system.clone(),
        epsg_code: reference.epsg_code.clone(),
        prescribed_interpolation: match reference.prescribed_interpolation {
            Some(method) => encode_interpolation(method).encode(env),
            None => rustler::types::atom::nil().encode(env),
        },
    }
}

fn decode_reference(term: Term<'_>) -> Result<GeoidReference, String> {
    let input: ReferenceTerm<'_> = term
        .decode()
        .map_err(|_| "expected GeoidReference map".to_string())?;
    let frame = decode_reference_frame(input.reference_frame)?;
    let datum = decode_vertical_datum(input.vertical_datum)?;
    let prescribed = match input.prescribed_interpolation.decode::<Atom>() {
        Ok(atom) if atom == rustler::types::atom::nil() => None,
        Ok(atom) => Some(decode_interpolation(atom)?),
        Err(_) => return Err("unsupported GeoidInterpolation method".to_string()),
    };
    let mut reference = GeoidReference::new(frame, datum);
    reference.model_name = input.model_name;
    reference.model_year = input.model_year;
    reference.reference_ellipsoid = input.reference_ellipsoid;
    reference.tide_system = input.tide_system;
    reference.epsg_code = input.epsg_code;
    reference.prescribed_interpolation = prescribed;
    Ok(reference)
}

#[derive(NifMap)]
#[rustler(decode)]
struct GridSpecInput<'a> {
    lat_min_deg: Term<'a>,
    lon_min_deg: Term<'a>,
    dlat_deg: Term<'a>,
    dlon_deg: Term<'a>,
    n_lat: usize,
    n_lon: usize,
    registration: Atom,
    row_order: Atom,
    unit: Atom,
    reference: Term<'a>,
}

fn decode_grid_spec(input: GridSpecInput<'_>) -> Result<GeoidGridSpec, String> {
    Ok(GeoidGridSpec::new(
        decode_maybe_non_finite_f64(input.lat_min_deg)?,
        decode_maybe_non_finite_f64(input.lon_min_deg)?,
        decode_maybe_non_finite_f64(input.dlat_deg)?,
        decode_maybe_non_finite_f64(input.dlon_deg)?,
        input.n_lat,
        input.n_lon,
    )
    .with_registration(decode_registration(input.registration)?)
    .with_row_order(decode_row_order(input.row_order)?)
    .with_unit(decode_length_unit(input.unit)?)
    .with_reference(decode_reference(input.reference)?))
}

#[derive(NifMap)]
#[rustler(encode)]
struct GridMetadataTerm<'a> {
    n_lat: usize,
    n_lon: usize,
    dlat_deg: f64,
    dlon_deg: f64,
    lat_min_deg: f64,
    lon_min_deg: f64,
    node_lat_min_deg: f64,
    node_lon_min_deg: f64,
    node_lat_max_deg: f64,
    node_lon_max_deg: f64,
    registration: Atom,
    has_nodata: bool,
    nodata_count: usize,
    reference: ReferenceTerm<'a>,
}

fn field_atom<'a>(env: Env<'a>, field: &str) -> Term<'a> {
    match field {
        "latitude" => atoms::latitude().encode(env),
        "longitude" => atoms::longitude().encode(env),
        "height" => atoms::height().encode(env),
        other => other.encode(env),
    }
}

fn lookup_error_term<'a>(env: Env<'a>, error: GeoidLookupError) -> Term<'a> {
    let msg = error.to_string();
    let mut map = rustler::types::map::map_new(env);
    map = map.map_put(atoms::message(), msg).expect("map");
    match error {
        GeoidLookupError::NonFiniteCoordinate { field } => {
            map = map
                .map_put(atoms::kind(), atoms::non_finite_coordinate())
                .expect("map");
            map = map
                .map_put(atoms::field(), field_atom(env, field))
                .expect("map");
        }
        GeoidLookupError::CoordinateOutsideGrid { field } => {
            map = map
                .map_put(atoms::kind(), atoms::coordinate_outside_grid())
                .expect("map");
            map = map
                .map_put(atoms::field(), field_atom(env, field))
                .expect("map");
        }
        GeoidLookupError::NoData => {
            map = map.map_put(atoms::kind(), atoms::no_data()).expect("map");
        }
        GeoidLookupError::InsufficientGridSize {
            min_rows,
            min_cols,
            rows,
            cols,
        } => {
            map = map
                .map_put(atoms::kind(), atoms::insufficient_grid_size())
                .expect("map");
            map = map.map_put(atoms::min_rows(), min_rows).expect("map");
            map = map.map_put(atoms::min_cols(), min_cols).expect("map");
            map = map.map_put(atoms::rows(), rows).expect("map");
            map = map.map_put(atoms::cols(), cols).expect("map");
        }
        GeoidLookupError::ReferenceFrameMismatch {
            grid_frame,
            coordinate_frame,
        } => {
            map = map
                .map_put(atoms::kind(), atoms::reference_frame_mismatch())
                .expect("map");
            map = map
                .map_put(
                    atoms::grid_frame(),
                    encode_reference_frame(env, &grid_frame),
                )
                .expect("map");
            map = map
                .map_put(
                    atoms::coordinate_frame(),
                    encode_reference_frame(env, &coordinate_frame),
                )
                .expect("map");
        }
        GeoidLookupError::UnspecifiedGridFrame { coordinate_frame } => {
            map = map
                .map_put(atoms::kind(), atoms::unspecified_grid_frame())
                .expect("map");
            map = map
                .map_put(
                    atoms::coordinate_frame(),
                    encode_reference_frame(env, &coordinate_frame),
                )
                .expect("map");
        }
        _ => {
            map = map.map_put(atoms::kind(), atoms::other()).expect("map");
        }
    }
    map
}

fn encode_lookup_result<'a, T: Encoder>(
    env: Env<'a>,
    result: Result<T, GeoidLookupError>,
) -> Term<'a> {
    match result {
        Ok(value) => (atoms::ok(), value).encode(env),
        Err(error) => (atoms::error(), lookup_error_term(env, error)).encode(env),
    }
}

fn check_finite_lookup(
    result: Result<f64, GeoidLookupError>,
    field: &'static str,
) -> Result<f64, GeoidLookupError> {
    let val = result?;
    if val.is_finite() {
        Ok(val)
    } else {
        Err(GeoidLookupError::NonFiniteCoordinate { field })
    }
}

fn check_finite_opt_lookup(
    result: Result<Option<f64>, GeoidLookupError>,
    field: &'static str,
) -> Result<Option<f64>, GeoidLookupError> {
    match result? {
        Some(val) if !val.is_finite() => Err(GeoidLookupError::NonFiniteCoordinate { field }),
        other => Ok(other),
    }
}

fn check_grid_extents_finite(grid: &GeoidGrid) -> Result<(), GeoidError> {
    if !grid.lat_min_deg().is_finite() {
        return Err(GeoidError::InvalidSpacing { field: "lat_min" });
    }
    if !grid.lon_min_deg().is_finite() {
        return Err(GeoidError::InvalidSpacing { field: "lon_min" });
    }
    if !grid.dlat_deg().is_finite()
        || !grid.node_lat_min_deg().is_finite()
        || !grid.node_lat_max_deg().is_finite()
    {
        return Err(GeoidError::InvalidSpacing { field: "dlat" });
    }
    if !grid.dlon_deg().is_finite()
        || !grid.node_lon_min_deg().is_finite()
        || !grid.node_lon_max_deg().is_finite()
    {
        return Err(GeoidError::InvalidSpacing { field: "dlon" });
    }
    Ok(())
}

fn decode_grid_handle(term: Term<'_>) -> Result<ResourceArc<GeoidGridResource>, String> {
    term.decode::<ResourceArc<GeoidGridResource>>()
        .map_err(|_| "invalid GeoidGrid handle".to_string())
}

// --- Existing NIFs (unchanged contract) -----------------------------------

/// Built-in coarse-grid geoid undulation `N` (metres) at a geodetic position in
/// radians.
#[rustler::nif]
fn geoid_undulation_rad(lat_rad: f64, lon_rad: f64) -> f64 {
    geoid_undulation(lat_rad, lon_rad)
}

/// Orthometric height `H = h - N` (metres) from an ellipsoidal height, using the
/// built-in grid.
#[rustler::nif]
fn geoid_orthometric_height_m(ellipsoidal_height: f64, lat_rad: f64, lon_rad: f64) -> f64 {
    orthometric_height_m(ellipsoidal_height, lat_rad, lon_rad)
}

/// Ellipsoidal height `h = H + N` (metres) from an orthometric height, using the
/// built-in grid.
#[rustler::nif]
fn geoid_ellipsoidal_height_m(orthometric_height: f64, lat_rad: f64, lon_rad: f64) -> f64 {
    ellipsoidal_height_m(orthometric_height, lat_rad, lon_rad)
}

/// Batch built-in 1-degree geoid undulation lookup, with positions in radians.
#[rustler::nif(schedule = "DirtyCpu")]
fn geoid_undulations_rad(points_rad: Vec<(f64, f64)>) -> Vec<f64> {
    core_geoid_undulations_rad(&points_rad)
}

/// Batch built-in 1-degree geoid undulation lookup, with positions in degrees.
#[rustler::nif(schedule = "DirtyCpu")]
fn geoid_undulations_deg(points_deg: Vec<(f64, f64)>) -> Vec<f64> {
    core_geoid_undulations_deg(&points_deg)
}

/// Geoid undulation `N` (metres) at a geodetic position in radians, from the
/// coarse 30-degree grid.
#[rustler::nif]
fn geoid_coarse_undulation_rad(lat_rad: f64, lon_rad: f64) -> f64 {
    coarse_geoid_undulation(lat_rad, lon_rad)
}

/// Batch coarse-grid geoid undulation lookup, with positions in radians.
#[rustler::nif(schedule = "DirtyCpu")]
fn geoid_coarse_undulations_rad(points_rad: Vec<(f64, f64)>) -> Vec<f64> {
    core_coarse_geoid_undulations_rad(&points_rad)
}

/// Batch coarse-grid geoid undulation lookup, with positions in degrees.
#[rustler::nif(schedule = "DirtyCpu")]
fn geoid_coarse_undulations_deg(points_deg: Vec<(f64, f64)>) -> Vec<f64> {
    core_coarse_geoid_undulations_deg(&points_deg)
}

/// Orthometric height from an ellipsoidal height, using the coarse grid.
#[rustler::nif]
fn geoid_coarse_orthometric_height_m(ellipsoidal_height: f64, lat_rad: f64, lon_rad: f64) -> f64 {
    coarse_orthometric_height_m(ellipsoidal_height, lat_rad, lon_rad)
}

/// Ellipsoidal height from an orthometric height, using the coarse grid.
#[rustler::nif]
fn geoid_coarse_ellipsoidal_height_m(orthometric_height: f64, lat_rad: f64, lon_rad: f64) -> f64 {
    coarse_ellipsoidal_height_m(orthometric_height, lat_rad, lon_rad)
}

/// Geoid undulation `N` (metres) at a geodetic position in radians, from the
/// embedded genuine EGM96 1-degree global grid (metre-class, ~0.4 m RMS).
#[rustler::nif]
fn egm96_undulation_rad(lat_rad: f64, lon_rad: f64) -> f64 {
    egm96_undulation(lat_rad, lon_rad)
}

/// Batch EGM96 1-degree undulation lookup, with positions in radians.
#[rustler::nif(schedule = "DirtyCpu")]
fn egm96_undulations_rad(points_rad: Vec<(f64, f64)>) -> Vec<f64> {
    core_egm96_undulations_rad(&points_rad)
}

/// Batch EGM96 1-degree undulation lookup, with positions in degrees.
#[rustler::nif(schedule = "DirtyCpu")]
fn egm96_undulations_deg(points_deg: Vec<(f64, f64)>) -> Vec<f64> {
    core_egm96_undulations_deg(&points_deg)
}

/// Orthometric height `H = h - N` (metres) from an ellipsoidal height, using the
/// embedded genuine EGM96 1-degree model. Position in radians.
#[rustler::nif]
fn egm96_orthometric_height(ellipsoidal_height: f64, lat_rad: f64, lon_rad: f64) -> f64 {
    egm96_orthometric_height_m(ellipsoidal_height, lat_rad, lon_rad)
}

/// Ellipsoidal height `h = H + N` (metres) from an orthometric height, using the
/// embedded genuine EGM96 1-degree model. Position in radians.
#[rustler::nif]
fn egm96_ellipsoidal_height(orthometric_height: f64, lat_rad: f64, lon_rad: f64) -> f64 {
    egm96_ellipsoidal_height_m(orthometric_height, lat_rad, lon_rad)
}

/// Parse a geoid grid in the crate's documented text format into a handle.
#[rustler::nif(schedule = "DirtyCpu")]
fn geoid_grid_from_text<'a>(env: Env<'a>, text: String) -> Term<'a> {
    match GeoidGrid::from_text(&text) {
        Ok(grid) => (atoms::ok(), ResourceArc::new(GeoidGridResource { grid })).encode(env),
        Err(error) => (atoms::error(), geoid_error_term(env, error)).encode(env),
    }
}

/// Parse a full EGM96 WW15MGH.DAC byte buffer into a loaded-grid handle.
#[rustler::nif(schedule = "DirtyCpu")]
fn geoid_grid_from_egm96_dac<'a>(env: Env<'a>, bytes: Binary<'a>) -> Term<'a> {
    match GeoidGrid::from_egm96_dac(bytes.as_slice()) {
        Ok(grid) => (atoms::ok(), ResourceArc::new(GeoidGridResource { grid })).encode(env),
        Err(error) => (atoms::error(), geoid_error_term(env, error)).encode(env),
    }
}

/// Parse PROJ's public EGM96 15-arcminute GTX grid into a loaded-grid handle.
#[rustler::nif(schedule = "DirtyCpu")]
fn geoid_grid_from_proj_egm96_gtx<'a>(env: Env<'a>, bytes: Binary<'a>) -> Term<'a> {
    match GeoidGrid::from_proj_egm96_gtx(bytes.as_slice()) {
        Ok(grid) => (atoms::ok(), ResourceArc::new(GeoidGridResource { grid })).encode(env),
        Err(error) => (atoms::error(), geoid_error_term(env, error)).encode(env),
    }
}

fn proj_vgridshift_arithmetic(value: &str) -> Result<ProjVgridshiftArithmetic, String> {
    match value {
        "separate-multiply-add" => Ok(ProjVgridshiftArithmetic::SeparateMultiplyAdd),
        "fused-multiply-add" => Ok(ProjVgridshiftArithmetic::FusedMultiplyAdd),
        other => Err(format!("unsupported PROJ vertical-grid arithmetic {other}")),
    }
}

fn proj_vgridshift_error<'a>(env: Env<'a>, error: ProjVgridshiftError) -> Term<'a> {
    let (kind, field) = match error {
        ProjVgridshiftError::NonFiniteCoordinate { field } => {
            (atoms::non_finite_coordinate(), field)
        }
        ProjVgridshiftError::CoordinateOutsideGrid { field } => {
            (atoms::coordinate_outside_grid(), field)
        }
    };
    let field = match field {
        "latitude" => atoms::latitude(),
        "longitude" => atoms::longitude(),
        _ => unreachable!("core PROJ vertical-grid coordinate field is closed"),
    };
    (kind, field).encode(env)
}

fn geoid_error_term<'a>(env: Env<'a>, error: GeoidError) -> Term<'a> {
    match error {
        GeoidError::InvalidDimensions { expected, found } => {
            (atoms::geoid_invalid_dimensions(), expected, found).encode(env)
        }
        GeoidError::InvalidSpacing { field } => (atoms::geoid_invalid_spacing(), field).encode(env),
        GeoidError::NonFiniteValue { index } => {
            (atoms::geoid_non_finite_value(), index).encode(env)
        }
        GeoidError::Parse { reason } => (atoms::geoid_parse(), reason).encode(env),
    }
}

fn egm2008_spacing(value: String) -> Result<Egm2008GridSpacing, String> {
    match value.trim().to_ascii_lowercase().replace('_', "-").as_str() {
        "1" | "1m" | "1-min" | "1-minute" | "one-minute" => Ok(Egm2008GridSpacing::OneMinute),
        "2.5" | "2.5m" | "2.5-min" | "2.5-minute" | "two-point-five-minute" => {
            Ok(Egm2008GridSpacing::TwoPointFiveMinute)
        }
        other => Err(format!("unsupported EGM2008 spacing {other}")),
    }
}

/// Parse a full NGA EGM2008 raster into a loaded-grid handle.
#[rustler::nif(schedule = "DirtyCpu")]
fn geoid_grid_from_egm2008_raster<'a>(
    env: Env<'a>,
    bytes: Binary<'a>,
    spacing: String,
) -> Term<'a> {
    match egm2008_spacing(spacing) {
        Ok(spacing) => match GeoidGrid::from_egm2008_raster(bytes.as_slice(), spacing) {
            Ok(grid) => (atoms::ok(), ResourceArc::new(GeoidGridResource { grid })).encode(env),
            Err(error) => (atoms::error(), geoid_error_term(env, error)).encode(env),
        },
        Err(error) => (atoms::error(), error).encode(env),
    }
}

/// Parse a full or cropped NGA EGM2008 raster window into a loaded-grid handle.
#[rustler::nif(schedule = "DirtyCpu")]
#[allow(clippy::too_many_arguments)]
fn geoid_grid_from_egm2008_raster_window<'a>(
    env: Env<'a>,
    bytes: Binary<'a>,
    spacing: String,
    lat_min_deg: f64,
    lon_min_deg: f64,
    n_lat: usize,
    n_lon: usize,
) -> Term<'a> {
    match egm2008_spacing(spacing) {
        Ok(spacing) => {
            match Egm2008RasterWindow::new(spacing, lat_min_deg, lon_min_deg, n_lat, n_lon) {
                Ok(window) => match GeoidGrid::from_egm2008_raster_window(bytes.as_slice(), window)
                {
                    Ok(grid) => {
                        (atoms::ok(), ResourceArc::new(GeoidGridResource { grid })).encode(env)
                    }
                    Err(error) => (atoms::error(), geoid_error_term(env, error)).encode(env),
                },
                Err(error) => (atoms::error(), geoid_error_term(env, error)).encode(env),
            }
        }
        Err(error) => (atoms::error(), error).encode(env),
    }
}

/// Build a geoid grid from its origin, spacing, dimensions, and row-major samples
/// (metres). The samples cross as a flat list of `n_lat * n_lon` floats.
#[rustler::nif(schedule = "DirtyCpu")]
#[allow(clippy::too_many_arguments)]
fn geoid_grid_new<'a>(
    env: Env<'a>,
    lat_min_deg: f64,
    lon_min_deg: f64,
    dlat_deg: f64,
    dlon_deg: f64,
    n_lat: usize,
    n_lon: usize,
    values_m: Vec<f64>,
) -> Term<'a> {
    match GeoidGrid::new(
        lat_min_deg,
        lon_min_deg,
        dlat_deg,
        dlon_deg,
        n_lat,
        n_lon,
        values_m,
    ) {
        Ok(grid) => (atoms::ok(), ResourceArc::new(GeoidGridResource { grid })).encode(env),
        Err(error) => (atoms::error(), geoid_error_term(env, error)).encode(env),
    }
}

#[rustler::nif]
fn geoid_grid_undulation_deg(
    handle: ResourceArc<GeoidGridResource>,
    lat_deg: f64,
    lon_deg: f64,
) -> f64 {
    handle.grid.undulation_deg(lat_deg, lon_deg)
}

#[rustler::nif]
fn geoid_grid_undulation_rad(
    handle: ResourceArc<GeoidGridResource>,
    lat_rad: f64,
    lon_rad: f64,
) -> f64 {
    handle.grid.undulation_rad(lat_rad, lon_rad)
}

#[rustler::nif]
fn geoid_grid_undulation_proj_rad<'a>(
    env: Env<'a>,
    handle: ResourceArc<GeoidGridResource>,
    lat_rad: f64,
    lon_rad: f64,
    arithmetic: String,
) -> Term<'a> {
    match proj_vgridshift_arithmetic(&arithmetic) {
        Ok(arithmetic) => match handle
            .grid
            .undulation_proj_rad(lat_rad, lon_rad, arithmetic)
        {
            Ok(value) => (atoms::ok(), value).encode(env),
            Err(error) => (atoms::error(), proj_vgridshift_error(env, error)).encode(env),
        },
        Err(error) => (atoms::error(), error).encode(env),
    }
}

#[rustler::nif(schedule = "DirtyCpu")]
fn geoid_grid_undulations_deg(
    handle: ResourceArc<GeoidGridResource>,
    points_deg: Vec<(f64, f64)>,
) -> Vec<f64> {
    handle.grid.undulations_deg(&points_deg)
}

#[rustler::nif(schedule = "DirtyCpu")]
fn geoid_grid_undulations_rad(
    handle: ResourceArc<GeoidGridResource>,
    points_rad: Vec<(f64, f64)>,
) -> Vec<f64> {
    handle.grid.undulations_rad(&points_rad)
}

#[rustler::nif]
fn geoid_grid_orthometric_height_deg(
    handle: ResourceArc<GeoidGridResource>,
    ellipsoidal_height_m: f64,
    lat_deg: f64,
    lon_deg: f64,
) -> f64 {
    handle
        .grid
        .orthometric_height_deg(ellipsoidal_height_m, lat_deg, lon_deg)
}

#[rustler::nif]
fn geoid_grid_ellipsoidal_height_deg(
    handle: ResourceArc<GeoidGridResource>,
    orthometric_height_m: f64,
    lat_deg: f64,
    lon_deg: f64,
) -> f64 {
    handle
        .grid
        .ellipsoidal_height_deg(orthometric_height_m, lat_deg, lon_deg)
}

#[rustler::nif]
fn geoid_grid_orthometric_height_rad(
    handle: ResourceArc<GeoidGridResource>,
    ellipsoidal_height_m: f64,
    lat_rad: f64,
    lon_rad: f64,
) -> f64 {
    handle
        .grid
        .orthometric_height_rad(ellipsoidal_height_m, lat_rad, lon_rad)
}

#[rustler::nif]
fn geoid_grid_ellipsoidal_height_rad(
    handle: ResourceArc<GeoidGridResource>,
    orthometric_height_m: f64,
    lat_rad: f64,
    lon_rad: f64,
) -> f64 {
    handle
        .grid
        .ellipsoidal_height_rad(orthometric_height_m, lat_rad, lon_rad)
}

// --- New 4.7 Geoid NIFs ---------------------------------------------------

#[rustler::nif]
fn geoid_nodata_constants() -> (f64, f64, f64) {
    (
        f64::from(PROJ_GTX_NODATA),
        f64::from(NGS_BIN_NODATA),
        f64::from(NGS_BIN_NODATA_NEG),
    )
}

#[rustler::nif]
fn geoid_egm96_grid() -> ResourceArc<GeoidGridResource> {
    ResourceArc::new(GeoidGridResource {
        grid: egm96_grid().clone(),
    })
}

#[rustler::nif]
fn geoid_reference_frame_parse_label<'a>(env: Env<'a>, label: String) -> Term<'a> {
    encode_reference_frame(env, &GeoidReferenceFrame::parse_label(&label))
}

#[rustler::nif]
fn geoid_reference_frame_matches<'a>(env: Env<'a>, left: Term<'a>, right: Term<'a>) -> Term<'a> {
    match (decode_reference_frame(left), decode_reference_frame(right)) {
        (Ok(a), Ok(b)) => (atoms::ok(), a.matches(&b)).encode(env),
        (Err(e), _) | (_, Err(e)) => (atoms::error(), e).encode(env),
    }
}

#[rustler::nif]
fn geoid_reference_frame_display<'a>(env: Env<'a>, frame: Term<'a>) -> Term<'a> {
    match decode_reference_frame(frame) {
        Ok(f) => (atoms::ok(), f.to_string()).encode(env),
        Err(e) => (atoms::error(), e).encode(env),
    }
}

#[rustler::nif]
fn geoid_vertical_datum_parse_label<'a>(env: Env<'a>, label: String) -> Term<'a> {
    encode_vertical_datum(env, &VerticalDatum::parse_label(&label))
}

#[rustler::nif]
fn geoid_vertical_datum_display<'a>(env: Env<'a>, datum: Term<'a>) -> Term<'a> {
    match decode_vertical_datum(datum) {
        Ok(d) => (atoms::ok(), d.to_string()).encode(env),
        Err(e) => (atoms::error(), e).encode(env),
    }
}

#[rustler::nif]
fn geoid_interpolation_display<'a>(env: Env<'a>, method: Atom) -> Term<'a> {
    match decode_interpolation(method) {
        Ok(m) => (atoms::ok(), m.to_string()).encode(env),
        Err(e) => (atoms::error(), e).encode(env),
    }
}

#[rustler::nif]
fn geoid_length_unit_to_meters_factor<'a>(env: Env<'a>, unit: Atom) -> Term<'a> {
    match decode_length_unit(unit) {
        Ok(u) => (atoms::ok(), u.to_meters_factor()).encode(env),
        Err(e) => (atoms::error(), e).encode(env),
    }
}

#[rustler::nif]
fn geoid_reference_preset<'a>(env: Env<'a>, preset: Atom) -> Term<'a> {
    let reference = if preset == atoms::unspecified() {
        GeoidReference::unspecified()
    } else if preset == atoms::egm96() {
        GeoidReference::egm96()
    } else if preset == atoms::egm2008() {
        GeoidReference::egm2008()
    } else if preset == atoms::geoid18_conus() {
        GeoidReference::geoid18_conus()
    } else if preset == atoms::geoid18_prvi() {
        GeoidReference::geoid18_prvi()
    } else if preset == atoms::geoid12b_conus() {
        GeoidReference::geoid12b_conus()
    } else if preset == atoms::geoid12b_alaska() {
        GeoidReference::geoid12b_alaska()
    } else if preset == atoms::geoid12b_hawaii() {
        GeoidReference::geoid12b_hawaii()
    } else if preset == atoms::geoid12b_samoa() {
        GeoidReference::geoid12b_samoa()
    } else if preset == atoms::geoid12b_guam() {
        GeoidReference::geoid12b_guam()
    } else {
        return (atoms::error(), "unsupported GeoidReference preset").encode(env);
    };
    (atoms::ok(), encode_reference(env, &reference)).encode(env)
}

#[rustler::nif(schedule = "DirtyCpu")]
fn geoid_grid_from_proj_gtx<'a>(env: Env<'a>, bytes: Binary<'a>) -> Term<'a> {
    match GeoidGrid::from_proj_gtx(bytes.as_slice()) {
        Ok(grid) => (atoms::ok(), ResourceArc::new(GeoidGridResource { grid })).encode(env),
        Err(error) => (atoms::error(), geoid_error_term(env, error)).encode(env),
    }
}

#[rustler::nif(schedule = "DirtyCpu")]
fn geoid_grid_from_proj_gtx_with_unit<'a>(env: Env<'a>, bytes: Binary<'a>, unit: Atom) -> Term<'a> {
    match decode_length_unit(unit) {
        Ok(unit) => match GeoidGrid::from_proj_gtx_with_unit(bytes.as_slice(), unit) {
            Ok(grid) => (atoms::ok(), ResourceArc::new(GeoidGridResource { grid })).encode(env),
            Err(error) => (atoms::error(), geoid_error_term(env, error)).encode(env),
        },
        Err(reason) => (atoms::error(), reason).encode(env),
    }
}

#[rustler::nif(schedule = "DirtyCpu")]
fn geoid_grid_from_ngs_bin<'a>(env: Env<'a>, bytes: Binary<'a>) -> Term<'a> {
    match GeoidGrid::from_ngs_bin(bytes.as_slice()) {
        Ok(grid) => (atoms::ok(), ResourceArc::new(GeoidGridResource { grid })).encode(env),
        Err(error) => (atoms::error(), geoid_error_term(env, error)).encode(env),
    }
}

#[rustler::nif(schedule = "DirtyCpu")]
fn geoid_grid_from_ngs_bin_with_reference<'a>(
    env: Env<'a>,
    bytes: Binary<'a>,
    reference: Term<'a>,
) -> Term<'a> {
    match decode_reference(reference) {
        Ok(reference) => {
            match GeoidGrid::from_ngs_bin_with_reference(bytes.as_slice(), reference) {
                Ok(grid) => (atoms::ok(), ResourceArc::new(GeoidGridResource { grid })).encode(env),
                Err(error) => (atoms::error(), geoid_error_term(env, error)).encode(env),
            }
        }
        Err(reason) => (atoms::error(), reason).encode(env),
    }
}

#[rustler::nif(schedule = "DirtyCpu")]
fn geoid_grid_from_isg<'a>(env: Env<'a>, bytes: Binary<'a>) -> Term<'a> {
    match GeoidGrid::from_isg(bytes.as_slice()) {
        Ok(grid) => (atoms::ok(), ResourceArc::new(GeoidGridResource { grid })).encode(env),
        Err(error) => (atoms::error(), geoid_error_term(env, error)).encode(env),
    }
}

#[rustler::nif(schedule = "DirtyCpu")]
fn geoid_grid_from_samples<'a>(
    env: Env<'a>,
    spec: GridSpecInput<'a>,
    values: Vec<Term<'a>>,
    nodata_sentinel: Term<'a>,
) -> Term<'a> {
    let spec = match decode_grid_spec(spec) {
        Ok(s) => s,
        Err(reason) => return (atoms::error(), reason).encode(env),
    };
    let mut decoded_values = Vec::with_capacity(values.len());
    for term in values {
        match decode_maybe_non_finite_f64(term) {
            Ok(v) => decoded_values.push(v),
            Err(reason) => return (atoms::error(), reason).encode(env),
        }
    }
    let sentinel = if nodata_sentinel
        .decode::<Atom>()
        .is_ok_and(|atom| atom == rustler::types::atom::nil())
    {
        None
    } else {
        match decode_maybe_non_finite_f64(nodata_sentinel) {
            Ok(v) => Some(v),
            Err(reason) => return (atoms::error(), reason).encode(env),
        }
    };
    match GeoidGrid::from_samples(&spec, &decoded_values, sentinel).and_then(|grid| {
        check_grid_extents_finite(&grid)?;
        Ok(grid)
    }) {
        Ok(grid) => (atoms::ok(), ResourceArc::new(GeoidGridResource { grid })).encode(env),
        Err(error) => (atoms::error(), geoid_error_term(env, error)).encode(env),
    }
}

#[rustler::nif(schedule = "DirtyCpu")]
#[allow(clippy::too_many_arguments)]
fn geoid_grid_new_cell_centered<'a>(
    env: Env<'a>,
    south_edge_deg: Term<'a>,
    west_edge_deg: Term<'a>,
    dlat_deg: Term<'a>,
    dlon_deg: Term<'a>,
    n_lat: usize,
    n_lon: usize,
    values_m: Vec<Term<'a>>,
) -> Term<'a> {
    let parsed = (|| -> Result<(f64, f64, f64, f64, Vec<f64>), String> {
        let south = decode_maybe_non_finite_f64(south_edge_deg)?;
        let west = decode_maybe_non_finite_f64(west_edge_deg)?;
        let dlat = decode_maybe_non_finite_f64(dlat_deg)?;
        let dlon = decode_maybe_non_finite_f64(dlon_deg)?;
        let mut vals = Vec::with_capacity(values_m.len());
        for t in values_m {
            vals.push(decode_maybe_non_finite_f64(t)?);
        }
        Ok((south, west, dlat, dlon, vals))
    })();
    match parsed {
        Ok((south, west, dlat, dlon, vals)) => {
            match GeoidGrid::new_cell_centered(south, west, dlat, dlon, n_lat, n_lon, vals)
                .and_then(|grid| {
                    check_grid_extents_finite(&grid)?;
                    Ok(grid)
                }) {
                Ok(grid) => (atoms::ok(), ResourceArc::new(GeoidGridResource { grid })).encode(env),
                Err(error) => (atoms::error(), geoid_error_term(env, error)).encode(env),
            }
        }
        Err(reason) => (atoms::error(), reason).encode(env),
    }
}

#[rustler::nif]
fn geoid_grid_metadata<'a>(env: Env<'a>, handle: Term<'a>) -> Term<'a> {
    match decode_grid_handle(handle) {
        Ok(res) => {
            let g = &res.grid;
            if let Err(error) = check_grid_extents_finite(g) {
                return (atoms::error(), error.to_string()).encode(env);
            }
            let meta = GridMetadataTerm {
                n_lat: g.n_lat(),
                n_lon: g.n_lon(),
                dlat_deg: g.dlat_deg(),
                dlon_deg: g.dlon_deg(),
                lat_min_deg: g.lat_min_deg(),
                lon_min_deg: g.lon_min_deg(),
                node_lat_min_deg: g.node_lat_min_deg(),
                node_lon_min_deg: g.node_lon_min_deg(),
                node_lat_max_deg: g.node_lat_max_deg(),
                node_lon_max_deg: g.node_lon_max_deg(),
                registration: encode_registration(g.registration()),
                has_nodata: g.has_nodata(),
                nodata_count: g.nodata_count(),
                reference: encode_reference(env, g.reference()),
            };
            (atoms::ok(), meta).encode(env)
        }
        Err(reason) => (atoms::error(), reason).encode(env),
    }
}

#[rustler::nif(schedule = "DirtyCpu")]
fn geoid_grid_with_reference<'a>(env: Env<'a>, handle: Term<'a>, reference: Term<'a>) -> Term<'a> {
    match (decode_grid_handle(handle), decode_reference(reference)) {
        (Ok(res), Ok(reference)) => {
            let grid = res.grid.clone().with_reference(reference);
            (atoms::ok(), ResourceArc::new(GeoidGridResource { grid })).encode(env)
        }
        (Err(e), _) | (_, Err(e)) => (atoms::error(), e).encode(env),
    }
}

#[rustler::nif]
fn geoid_grid_is_nodata(handle: ResourceArc<GeoidGridResource>, row: usize, col: usize) -> bool {
    handle.grid.is_nodata(row, col)
}

#[rustler::nif]
fn geoid_grid_sample_m(
    handle: ResourceArc<GeoidGridResource>,
    row: usize,
    col: usize,
) -> Option<f64> {
    handle.grid.sample_m(row, col)
}

#[rustler::nif]
fn geoid_grid_check_frame_compatibility<'a>(
    env: Env<'a>,
    handle: Term<'a>,
    coordinate_frame: Term<'a>,
) -> Term<'a> {
    match (
        decode_grid_handle(handle),
        decode_reference_frame(coordinate_frame),
    ) {
        (Ok(res), Ok(frame)) => match res.grid.check_frame_compatibility(&frame) {
            Ok(()) => atoms::ok().encode(env),
            Err(error) => (atoms::error(), lookup_error_term(env, error)).encode(env),
        },
        (Err(e), _) | (_, Err(e)) => (atoms::error(), e).encode(env),
    }
}

#[rustler::nif]
fn geoid_grid_undulation_biquadratic_deg<'a>(
    env: Env<'a>,
    handle: Term<'a>,
    lat_deg: Term<'a>,
    lon_deg: Term<'a>,
) -> Term<'a> {
    match (
        decode_grid_handle(handle),
        decode_maybe_non_finite_f64(lat_deg),
        decode_maybe_non_finite_f64(lon_deg),
    ) {
        (Ok(res), Ok(lat), Ok(lon)) => encode_lookup_result(
            env,
            check_finite_lookup(res.grid.undulation_biquadratic_deg(lat, lon), "height"),
        ),
        (Err(e), _, _) | (_, Err(e), _) | (_, _, Err(e)) => (atoms::error(), e).encode(env),
    }
}

#[rustler::nif]
fn geoid_grid_undulation_biquadratic_rad<'a>(
    env: Env<'a>,
    handle: Term<'a>,
    lat_rad: Term<'a>,
    lon_rad: Term<'a>,
) -> Term<'a> {
    match (
        decode_grid_handle(handle),
        decode_maybe_non_finite_f64(lat_rad),
        decode_maybe_non_finite_f64(lon_rad),
    ) {
        (Ok(res), Ok(lat), Ok(lon)) => encode_lookup_result(
            env,
            check_finite_lookup(res.grid.undulation_biquadratic_rad(lat, lon), "height"),
        ),
        (Err(e), _, _) | (_, Err(e), _) | (_, _, Err(e)) => (atoms::error(), e).encode(env),
    }
}

#[rustler::nif]
fn geoid_grid_undulation_ngs_intg_deg<'a>(
    env: Env<'a>,
    handle: Term<'a>,
    lat_deg: Term<'a>,
    lon_deg: Term<'a>,
) -> Term<'a> {
    match (
        decode_grid_handle(handle),
        decode_maybe_non_finite_f64(lat_deg),
        decode_maybe_non_finite_f64(lon_deg),
    ) {
        (Ok(res), Ok(lat), Ok(lon)) => encode_lookup_result(
            env,
            check_finite_lookup(res.grid.undulation_ngs_intg_deg(lat, lon), "height"),
        ),
        (Err(e), _, _) | (_, Err(e), _) | (_, _, Err(e)) => (atoms::error(), e).encode(env),
    }
}

#[rustler::nif]
fn geoid_grid_undulation_ngs_intg_rad<'a>(
    env: Env<'a>,
    handle: Term<'a>,
    lat_rad: Term<'a>,
    lon_rad: Term<'a>,
) -> Term<'a> {
    match (
        decode_grid_handle(handle),
        decode_maybe_non_finite_f64(lat_rad),
        decode_maybe_non_finite_f64(lon_rad),
    ) {
        (Ok(res), Ok(lat), Ok(lon)) => encode_lookup_result(
            env,
            check_finite_lookup(res.grid.undulation_ngs_intg_rad(lat, lon), "height"),
        ),
        (Err(e), _, _) | (_, Err(e), _) | (_, _, Err(e)) => (atoms::error(), e).encode(env),
    }
}

#[rustler::nif]
fn geoid_grid_undulation_checked_rad<'a>(
    env: Env<'a>,
    handle: Term<'a>,
    lat_rad: Term<'a>,
    lon_rad: Term<'a>,
    method: Atom,
) -> Term<'a> {
    match (
        decode_grid_handle(handle),
        decode_maybe_non_finite_f64(lat_rad),
        decode_maybe_non_finite_f64(lon_rad),
        decode_interpolation(method),
    ) {
        (Ok(res), Ok(lat), Ok(lon), Ok(m)) => encode_lookup_result(
            env,
            check_finite_lookup(res.grid.undulation_checked_rad(lat, lon, m), "height"),
        ),
        (Err(e), _, _, _) | (_, Err(e), _, _) | (_, _, Err(e), _) | (_, _, _, Err(e)) => {
            (atoms::error(), e).encode(env)
        }
    }
}

#[rustler::nif]
fn geoid_grid_undulation_checked_deg<'a>(
    env: Env<'a>,
    handle: Term<'a>,
    lat_deg: Term<'a>,
    lon_deg: Term<'a>,
    method: Atom,
) -> Term<'a> {
    match (
        decode_grid_handle(handle),
        decode_maybe_non_finite_f64(lat_deg),
        decode_maybe_non_finite_f64(lon_deg),
        decode_interpolation(method),
    ) {
        (Ok(res), Ok(lat), Ok(lon), Ok(m)) => encode_lookup_result(
            env,
            check_finite_lookup(res.grid.undulation_checked_deg(lat, lon, m), "height"),
        ),
        (Err(e), _, _, _) | (_, Err(e), _, _) | (_, _, Err(e), _) | (_, _, _, Err(e)) => {
            (atoms::error(), e).encode(env)
        }
    }
}

#[rustler::nif]
fn geoid_grid_undulation_or_gap_rad<'a>(
    env: Env<'a>,
    handle: Term<'a>,
    lat_rad: Term<'a>,
    lon_rad: Term<'a>,
    method: Atom,
) -> Term<'a> {
    match (
        decode_grid_handle(handle),
        decode_maybe_non_finite_f64(lat_rad),
        decode_maybe_non_finite_f64(lon_rad),
        decode_interpolation(method),
    ) {
        (Ok(res), Ok(lat), Ok(lon), Ok(m)) => encode_lookup_result(
            env,
            check_finite_opt_lookup(res.grid.undulation_or_gap_rad(lat, lon, m), "height"),
        ),
        (Err(e), _, _, _) | (_, Err(e), _, _) | (_, _, Err(e), _) | (_, _, _, Err(e)) => {
            (atoms::error(), e).encode(env)
        }
    }
}

#[rustler::nif]
fn geoid_grid_undulation_or_gap_deg<'a>(
    env: Env<'a>,
    handle: Term<'a>,
    lat_deg: Term<'a>,
    lon_deg: Term<'a>,
    method: Atom,
) -> Term<'a> {
    match (
        decode_grid_handle(handle),
        decode_maybe_non_finite_f64(lat_deg),
        decode_maybe_non_finite_f64(lon_deg),
        decode_interpolation(method),
    ) {
        (Ok(res), Ok(lat), Ok(lon), Ok(m)) => encode_lookup_result(
            env,
            check_finite_opt_lookup(res.grid.undulation_or_gap_deg(lat, lon, m), "height"),
        ),
        (Err(e), _, _, _) | (_, Err(e), _, _) | (_, _, Err(e), _) | (_, _, _, Err(e)) => {
            (atoms::error(), e).encode(env)
        }
    }
}

#[rustler::nif]
#[allow(clippy::too_many_arguments)]
fn geoid_grid_orthometric_height_checked_rad<'a>(
    env: Env<'a>,
    handle: Term<'a>,
    ellipsoidal_height_m: Term<'a>,
    lat_rad: Term<'a>,
    lon_rad: Term<'a>,
    coordinate_frame: Term<'a>,
    method: Atom,
) -> Term<'a> {
    match (
        decode_grid_handle(handle),
        decode_maybe_non_finite_f64(ellipsoidal_height_m),
        decode_maybe_non_finite_f64(lat_rad),
        decode_maybe_non_finite_f64(lon_rad),
        decode_reference_frame(coordinate_frame),
        decode_interpolation(method),
    ) {
        (Ok(res), Ok(h), Ok(lat), Ok(lon), Ok(frame), Ok(m)) => encode_lookup_result(
            env,
            check_finite_lookup(
                res.grid
                    .orthometric_height_checked_rad(h, lat, lon, &frame, m),
                "height",
            ),
        ),
        (Err(e), _, _, _, _, _)
        | (_, Err(e), _, _, _, _)
        | (_, _, Err(e), _, _, _)
        | (_, _, _, Err(e), _, _)
        | (_, _, _, _, Err(e), _)
        | (_, _, _, _, _, Err(e)) => (atoms::error(), e).encode(env),
    }
}

#[rustler::nif]
#[allow(clippy::too_many_arguments)]
fn geoid_grid_orthometric_height_checked_deg<'a>(
    env: Env<'a>,
    handle: Term<'a>,
    ellipsoidal_height_m: Term<'a>,
    lat_deg: Term<'a>,
    lon_deg: Term<'a>,
    coordinate_frame: Term<'a>,
    method: Atom,
) -> Term<'a> {
    match (
        decode_grid_handle(handle),
        decode_maybe_non_finite_f64(ellipsoidal_height_m),
        decode_maybe_non_finite_f64(lat_deg),
        decode_maybe_non_finite_f64(lon_deg),
        decode_reference_frame(coordinate_frame),
        decode_interpolation(method),
    ) {
        (Ok(res), Ok(h), Ok(lat), Ok(lon), Ok(frame), Ok(m)) => encode_lookup_result(
            env,
            check_finite_lookup(
                res.grid
                    .orthometric_height_checked_deg(h, lat, lon, &frame, m),
                "height",
            ),
        ),
        (Err(e), _, _, _, _, _)
        | (_, Err(e), _, _, _, _)
        | (_, _, Err(e), _, _, _)
        | (_, _, _, Err(e), _, _)
        | (_, _, _, _, Err(e), _)
        | (_, _, _, _, _, Err(e)) => (atoms::error(), e).encode(env),
    }
}

#[rustler::nif]
#[allow(clippy::too_many_arguments)]
fn geoid_grid_ellipsoidal_height_checked_rad<'a>(
    env: Env<'a>,
    handle: Term<'a>,
    orthometric_height_m: Term<'a>,
    lat_rad: Term<'a>,
    lon_rad: Term<'a>,
    coordinate_frame: Term<'a>,
    method: Atom,
) -> Term<'a> {
    match (
        decode_grid_handle(handle),
        decode_maybe_non_finite_f64(orthometric_height_m),
        decode_maybe_non_finite_f64(lat_rad),
        decode_maybe_non_finite_f64(lon_rad),
        decode_reference_frame(coordinate_frame),
        decode_interpolation(method),
    ) {
        (Ok(res), Ok(h), Ok(lat), Ok(lon), Ok(frame), Ok(m)) => encode_lookup_result(
            env,
            check_finite_lookup(
                res.grid
                    .ellipsoidal_height_checked_rad(h, lat, lon, &frame, m),
                "height",
            ),
        ),
        (Err(e), _, _, _, _, _)
        | (_, Err(e), _, _, _, _)
        | (_, _, Err(e), _, _, _)
        | (_, _, _, Err(e), _, _)
        | (_, _, _, _, Err(e), _)
        | (_, _, _, _, _, Err(e)) => (atoms::error(), e).encode(env),
    }
}

#[rustler::nif]
#[allow(clippy::too_many_arguments)]
fn geoid_grid_ellipsoidal_height_checked_deg<'a>(
    env: Env<'a>,
    handle: Term<'a>,
    orthometric_height_m: Term<'a>,
    lat_deg: Term<'a>,
    lon_deg: Term<'a>,
    coordinate_frame: Term<'a>,
    method: Atom,
) -> Term<'a> {
    match (
        decode_grid_handle(handle),
        decode_maybe_non_finite_f64(orthometric_height_m),
        decode_maybe_non_finite_f64(lat_deg),
        decode_maybe_non_finite_f64(lon_deg),
        decode_reference_frame(coordinate_frame),
        decode_interpolation(method),
    ) {
        (Ok(res), Ok(h), Ok(lat), Ok(lon), Ok(frame), Ok(m)) => encode_lookup_result(
            env,
            check_finite_lookup(
                res.grid
                    .ellipsoidal_height_checked_deg(h, lat, lon, &frame, m),
                "height",
            ),
        ),
        (Err(e), _, _, _, _, _)
        | (_, Err(e), _, _, _, _)
        | (_, _, Err(e), _, _, _)
        | (_, _, _, Err(e), _, _)
        | (_, _, _, _, Err(e), _)
        | (_, _, _, _, _, Err(e)) => (atoms::error(), e).encode(env),
    }
}

#[rustler::nif]
#[allow(clippy::too_many_arguments)]
fn geoid_grid_orthometric_height_or_gap_rad<'a>(
    env: Env<'a>,
    handle: Term<'a>,
    ellipsoidal_height_m: Term<'a>,
    lat_rad: Term<'a>,
    lon_rad: Term<'a>,
    coordinate_frame: Term<'a>,
    method: Atom,
) -> Term<'a> {
    match (
        decode_grid_handle(handle),
        decode_maybe_non_finite_f64(ellipsoidal_height_m),
        decode_maybe_non_finite_f64(lat_rad),
        decode_maybe_non_finite_f64(lon_rad),
        decode_reference_frame(coordinate_frame),
        decode_interpolation(method),
    ) {
        (Ok(res), Ok(h), Ok(lat), Ok(lon), Ok(frame), Ok(m)) => encode_lookup_result(
            env,
            check_finite_opt_lookup(
                res.grid
                    .orthometric_height_or_gap_rad(h, lat, lon, &frame, m),
                "height",
            ),
        ),
        (Err(e), _, _, _, _, _)
        | (_, Err(e), _, _, _, _)
        | (_, _, Err(e), _, _, _)
        | (_, _, _, Err(e), _, _)
        | (_, _, _, _, Err(e), _)
        | (_, _, _, _, _, Err(e)) => (atoms::error(), e).encode(env),
    }
}

#[rustler::nif]
#[allow(clippy::too_many_arguments)]
fn geoid_grid_orthometric_height_or_gap_deg<'a>(
    env: Env<'a>,
    handle: Term<'a>,
    ellipsoidal_height_m: Term<'a>,
    lat_deg: Term<'a>,
    lon_deg: Term<'a>,
    coordinate_frame: Term<'a>,
    method: Atom,
) -> Term<'a> {
    match (
        decode_grid_handle(handle),
        decode_maybe_non_finite_f64(ellipsoidal_height_m),
        decode_maybe_non_finite_f64(lat_deg),
        decode_maybe_non_finite_f64(lon_deg),
        decode_reference_frame(coordinate_frame),
        decode_interpolation(method),
    ) {
        (Ok(res), Ok(h), Ok(lat), Ok(lon), Ok(frame), Ok(m)) => encode_lookup_result(
            env,
            check_finite_opt_lookup(
                res.grid
                    .orthometric_height_or_gap_deg(h, lat, lon, &frame, m),
                "height",
            ),
        ),
        (Err(e), _, _, _, _, _)
        | (_, Err(e), _, _, _, _)
        | (_, _, Err(e), _, _, _)
        | (_, _, _, Err(e), _, _)
        | (_, _, _, _, Err(e), _)
        | (_, _, _, _, _, Err(e)) => (atoms::error(), e).encode(env),
    }
}

#[rustler::nif]
#[allow(clippy::too_many_arguments)]
fn geoid_grid_ellipsoidal_height_or_gap_rad<'a>(
    env: Env<'a>,
    handle: Term<'a>,
    orthometric_height_m: Term<'a>,
    lat_rad: Term<'a>,
    lon_rad: Term<'a>,
    coordinate_frame: Term<'a>,
    method: Atom,
) -> Term<'a> {
    match (
        decode_grid_handle(handle),
        decode_maybe_non_finite_f64(orthometric_height_m),
        decode_maybe_non_finite_f64(lat_rad),
        decode_maybe_non_finite_f64(lon_rad),
        decode_reference_frame(coordinate_frame),
        decode_interpolation(method),
    ) {
        (Ok(res), Ok(h), Ok(lat), Ok(lon), Ok(frame), Ok(m)) => encode_lookup_result(
            env,
            check_finite_opt_lookup(
                res.grid
                    .ellipsoidal_height_or_gap_rad(h, lat, lon, &frame, m),
                "height",
            ),
        ),
        (Err(e), _, _, _, _, _)
        | (_, Err(e), _, _, _, _)
        | (_, _, Err(e), _, _, _)
        | (_, _, _, Err(e), _, _)
        | (_, _, _, _, Err(e), _)
        | (_, _, _, _, _, Err(e)) => (atoms::error(), e).encode(env),
    }
}

#[rustler::nif]
#[allow(clippy::too_many_arguments)]
fn geoid_grid_ellipsoidal_height_or_gap_deg<'a>(
    env: Env<'a>,
    handle: Term<'a>,
    orthometric_height_m: Term<'a>,
    lat_deg: Term<'a>,
    lon_deg: Term<'a>,
    coordinate_frame: Term<'a>,
    method: Atom,
) -> Term<'a> {
    match (
        decode_grid_handle(handle),
        decode_maybe_non_finite_f64(orthometric_height_m),
        decode_maybe_non_finite_f64(lat_deg),
        decode_maybe_non_finite_f64(lon_deg),
        decode_reference_frame(coordinate_frame),
        decode_interpolation(method),
    ) {
        (Ok(res), Ok(h), Ok(lat), Ok(lon), Ok(frame), Ok(m)) => encode_lookup_result(
            env,
            check_finite_opt_lookup(
                res.grid
                    .ellipsoidal_height_or_gap_deg(h, lat, lon, &frame, m),
                "height",
            ),
        ),
        (Err(e), _, _, _, _, _)
        | (_, Err(e), _, _, _, _)
        | (_, _, Err(e), _, _, _)
        | (_, _, _, Err(e), _, _)
        | (_, _, _, _, Err(e), _)
        | (_, _, _, _, _, Err(e)) => (atoms::error(), e).encode(env),
    }
}

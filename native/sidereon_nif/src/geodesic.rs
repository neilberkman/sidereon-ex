//! Rustler boundary for Karney geodesic direct, inverse, ellipsoid, and
//! polygon/polyline solves.
//!
//! Pure glue over `sidereon_core::geodesic`: decodes scalar/list degree and
//! metre inputs, forwards to `sidereon_core::geodesic`, and preserves the core
//! invalid-input detail as a small map for the Elixir error struct.

use rustler::{Atom, Encoder, Env, NifMap, ResourceArc, Term};
use sidereon_core::geodesic::{
    geodesic_polygon_area_perimeter_with, geodesic_polygon_with_holes_area_perimeter_with,
    geodesic_polyline_length, GeodesicEllipsoid, GeodesicPolygon, GeodesicPolygonOptions,
    GeodesicPolygonResult, GeodesicPolygonWithHolesResult,
};
use sidereon_core::{
    geodesic_direct as core_geodesic_direct, geodesic_inverse as core_geodesic_inverse,
    GeodesicError,
};

mod atoms {
    rustler::atoms! {
        ok,
        error,
        infinity,
        neg_infinity,
        nan
    }
}

pub struct GeodesicEllipsoidResource {
    pub ellipsoid: GeodesicEllipsoid,
}

pub struct GeodesicPolygonResource {
    pub polygon: GeodesicPolygon,
}

#[rustler::resource_impl]
impl rustler::Resource for GeodesicEllipsoidResource {}

#[rustler::resource_impl]
impl rustler::Resource for GeodesicPolygonResource {}

#[derive(Debug, Clone, NifMap)]
struct GeodesicErrorTerm {
    field: String,
    reason: String,
}

fn error_term(error: GeodesicError) -> GeodesicErrorTerm {
    match error {
        GeodesicError::InvalidInput { field, reason } => GeodesicErrorTerm {
            field: field.to_string(),
            reason: reason.to_string(),
        },
    }
}

fn invalid_term(field: &str, reason: &str) -> GeodesicErrorTerm {
    GeodesicErrorTerm {
        field: field.to_string(),
        reason: reason.to_string(),
    }
}

fn encode_result<'a, T: Encoder>(env: Env<'a>, result: Result<T, GeodesicError>) -> Term<'a> {
    match result {
        Ok(values) => (atoms::ok(), values).encode(env),
        Err(error) => (atoms::error(), error_term(error)).encode(env),
    }
}

fn check_ellipsoid_finite(
    ellipsoid: GeodesicEllipsoid,
) -> Result<GeodesicEllipsoid, GeodesicError> {
    if ellipsoid.equatorial_radius_m().is_finite()
        && ellipsoid.flattening().is_finite()
        && ellipsoid.polar_radius_m().is_finite()
        && ellipsoid.total_area_m2().is_finite()
    {
        Ok(ellipsoid)
    } else {
        Err(GeodesicError::InvalidInput {
            field: "equatorial_radius_m",
            reason: "ellipsoid geometry overflows finite f64",
        })
    }
}

fn check_direct_finite(res: DirectResult) -> Result<DirectResult, GeodesicError> {
    if res.lat2_deg.is_finite()
        && res.lon2_deg.is_finite()
        && res.azi2_deg.is_finite()
        && res.s12_m.is_finite()
        && res.a12_deg.is_finite()
        && res.m12_m.is_finite()
        && res.scale12.is_finite()
        && res.scale21.is_finite()
    {
        Ok(res)
    } else {
        Err(GeodesicError::InvalidInput {
            field: "s12_m",
            reason: "geodesic direct result overflowed to non-finite value",
        })
    }
}

fn check_inverse_finite(res: InverseResult) -> Result<InverseResult, GeodesicError> {
    if res.azi1_deg.is_finite()
        && res.azi2_deg.is_finite()
        && res.s12_m.is_finite()
        && res.a12_deg.is_finite()
        && res.m12_m.is_finite()
        && res.scale12.is_finite()
        && res.scale21.is_finite()
    {
        Ok(res)
    } else {
        Err(GeodesicError::InvalidInput {
            field: "lat1_deg",
            reason: "geodesic inverse result overflowed to non-finite value",
        })
    }
}

fn check_polygon_result_finite(res: PolygonResultTerm) -> Result<PolygonResultTerm, GeodesicError> {
    if res.perimeter_m.is_finite() && res.area_m2.is_none_or(f64::is_finite) {
        Ok(res)
    } else {
        Err(GeodesicError::InvalidInput {
            field: "vertices",
            reason: "geodesic polygon result overflowed to non-finite value",
        })
    }
}

fn check_polygon_holes_result_finite(
    res: PolygonWithHolesResultTerm,
) -> Result<PolygonWithHolesResultTerm, GeodesicError> {
    if res.exterior_area_m2.is_finite()
        && res.holes_area_m2.is_finite()
        && res.area_m2.is_finite()
        && res.perimeter_m.is_finite()
    {
        Ok(res)
    } else {
        Err(GeodesicError::InvalidInput {
            field: "exterior",
            reason: "geodesic polygon result overflowed to non-finite value",
        })
    }
}

fn decode_f64(term: Term<'_>, field: &'static str) -> Result<f64, GeodesicErrorTerm> {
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
    Err(invalid_term(field, "not_a_number"))
}

fn decode_vertices(terms: Vec<(Term<'_>, Term<'_>)>) -> Result<Vec<(f64, f64)>, GeodesicErrorTerm> {
    let mut out = Vec::with_capacity(terms.len());
    for (lat, lon) in terms {
        out.push((decode_f64(lat, "lat_deg")?, decode_f64(lon, "lon_deg")?));
    }
    Ok(out)
}

fn decode_ellipsoid(
    term: Term<'_>,
) -> Result<ResourceArc<GeodesicEllipsoidResource>, GeodesicErrorTerm> {
    term.decode::<ResourceArc<GeodesicEllipsoidResource>>()
        .map_err(|_| invalid_term("ellipsoid", "invalid GeodesicEllipsoid handle"))
}

fn decode_polygon(
    term: Term<'_>,
) -> Result<ResourceArc<GeodesicPolygonResource>, GeodesicErrorTerm> {
    term.decode::<ResourceArc<GeodesicPolygonResource>>()
        .map_err(|_| invalid_term("polygon", "invalid GeodesicPolygon handle"))
}

/// Solve the WGS84 inverse geodesic problem.
#[rustler::nif]
fn geodesic_inverse<'a>(
    env: Env<'a>,
    lat1_deg: f64,
    lon1_deg: f64,
    lat2_deg: f64,
    lon2_deg: f64,
) -> Term<'a> {
    encode_result(
        env,
        core_geodesic_inverse(lat1_deg, lon1_deg, lat2_deg, lon2_deg),
    )
}

/// Solve the WGS84 direct geodesic problem.
#[rustler::nif]
fn geodesic_direct<'a>(
    env: Env<'a>,
    lat1_deg: f64,
    lon1_deg: f64,
    azi1_deg: f64,
    s12_m: f64,
) -> Term<'a> {
    encode_result(
        env,
        core_geodesic_direct(lat1_deg, lon1_deg, azi1_deg, s12_m),
    )
}

#[derive(NifMap)]
#[rustler(encode)]
struct InverseResult {
    azi1_deg: f64,
    azi2_deg: f64,
    s12_m: f64,
    a12_deg: f64,
    m12_m: f64,
    scale12: f64,
    scale21: f64,
}

impl From<sidereon_core::GeodesicInverseResult> for InverseResult {
    fn from(value: sidereon_core::GeodesicInverseResult) -> Self {
        Self {
            azi1_deg: value.azi1_deg,
            azi2_deg: value.azi2_deg,
            s12_m: value.s12_m,
            a12_deg: value.a12_deg,
            m12_m: value.m12_m,
            scale12: value.scale12,
            scale21: value.scale21,
        }
    }
}

#[rustler::nif]
fn geodesic_inverse_detailed(
    env: Env<'_>,
    lat1_deg: f64,
    lon1_deg: f64,
    lat2_deg: f64,
    lon2_deg: f64,
) -> Term<'_> {
    let result = sidereon_core::geodesic_inverse_detailed(lat1_deg, lon1_deg, lat2_deg, lon2_deg)
        .map(InverseResult::from);
    encode_result(env, result)
}

#[derive(NifMap)]
#[rustler(encode)]
struct DirectResult {
    lat2_deg: f64,
    lon2_deg: f64,
    azi2_deg: f64,
    s12_m: f64,
    a12_deg: f64,
    m12_m: f64,
    scale12: f64,
    scale21: f64,
}

impl From<sidereon_core::GeodesicDirectResult> for DirectResult {
    fn from(value: sidereon_core::GeodesicDirectResult) -> Self {
        Self {
            lat2_deg: value.lat2_deg,
            lon2_deg: value.lon2_deg,
            azi2_deg: value.azi2_deg,
            s12_m: value.s12_m,
            a12_deg: value.a12_deg,
            m12_m: value.m12_m,
            scale12: value.scale12,
            scale21: value.scale21,
        }
    }
}

#[rustler::nif]
fn geodesic_direct_detailed(
    env: Env<'_>,
    lat1_deg: f64,
    lon1_deg: f64,
    azi1_deg: f64,
    s12_m: f64,
) -> Term<'_> {
    let result = sidereon_core::geodesic_direct_detailed(lat1_deg, lon1_deg, azi1_deg, s12_m)
        .map(DirectResult::from);
    encode_result(env, result)
}

#[derive(NifMap)]
#[rustler(encode)]
struct EllipsoidPropertiesTerm {
    equatorial_radius_m: f64,
    flattening: f64,
    polar_radius_m: f64,
    total_area_m2: f64,
}

#[derive(NifMap)]
#[rustler(encode)]
struct PolygonResultTerm {
    vertices: usize,
    perimeter_m: f64,
    area_m2: Option<f64>,
}

impl From<GeodesicPolygonResult> for PolygonResultTerm {
    fn from(value: GeodesicPolygonResult) -> Self {
        Self {
            vertices: value.vertices,
            perimeter_m: value.perimeter_m,
            area_m2: value.area_m2,
        }
    }
}

#[derive(NifMap)]
#[rustler(encode)]
struct PolygonWithHolesResultTerm {
    exterior_area_m2: f64,
    holes_area_m2: f64,
    area_m2: f64,
    perimeter_m: f64,
    hole_count: usize,
}

impl From<GeodesicPolygonWithHolesResult> for PolygonWithHolesResultTerm {
    fn from(value: GeodesicPolygonWithHolesResult) -> Self {
        Self {
            exterior_area_m2: value.exterior_area_m2,
            holes_area_m2: value.holes_area_m2,
            area_m2: value.area_m2,
            perimeter_m: value.perimeter_m,
            hole_count: value.hole_count,
        }
    }
}

#[derive(NifMap)]
#[rustler(encode)]
struct PolygonInfoTerm {
    count: usize,
    is_polyline: bool,
    ellipsoid: ResourceArc<GeodesicEllipsoidResource>,
    current_point_deg: Option<(f64, f64)>,
}

// --- GeodesicEllipsoid NIFs -----------------------------------------------

#[rustler::nif]
fn geodesic_ellipsoid_new<'a>(
    env: Env<'a>,
    equatorial_radius_m: Term<'a>,
    flattening: Term<'a>,
) -> Term<'a> {
    match (
        decode_f64(equatorial_radius_m, "equatorial_radius_m"),
        decode_f64(flattening, "flattening"),
    ) {
        (Ok(a), Ok(f)) => encode_result(
            env,
            GeodesicEllipsoid::new(a, f)
                .and_then(check_ellipsoid_finite)
                .map(|ellipsoid| ResourceArc::new(GeodesicEllipsoidResource { ellipsoid })),
        ),
        (Err(e), _) | (_, Err(e)) => (atoms::error(), e).encode(env),
    }
}

#[rustler::nif]
fn geodesic_ellipsoid_wgs84() -> ResourceArc<GeodesicEllipsoidResource> {
    ResourceArc::new(GeodesicEllipsoidResource {
        ellipsoid: GeodesicEllipsoid::wgs84(),
    })
}

#[rustler::nif]
fn geodesic_ellipsoid_grs80() -> ResourceArc<GeodesicEllipsoidResource> {
    ResourceArc::new(GeodesicEllipsoidResource {
        ellipsoid: GeodesicEllipsoid::grs80(),
    })
}

#[rustler::nif]
fn geodesic_ellipsoid_sphere<'a>(env: Env<'a>, radius_m: Term<'a>) -> Term<'a> {
    match decode_f64(radius_m, "equatorial_radius_m") {
        Ok(r) => encode_result(
            env,
            GeodesicEllipsoid::sphere(r)
                .and_then(check_ellipsoid_finite)
                .map(|ellipsoid| ResourceArc::new(GeodesicEllipsoidResource { ellipsoid })),
        ),
        Err(e) => (atoms::error(), e).encode(env),
    }
}

#[rustler::nif]
fn geodesic_ellipsoid_properties<'a>(env: Env<'a>, handle: Term<'a>) -> Term<'a> {
    match decode_ellipsoid(handle) {
        Ok(res) => (
            atoms::ok(),
            EllipsoidPropertiesTerm {
                equatorial_radius_m: res.ellipsoid.equatorial_radius_m(),
                flattening: res.ellipsoid.flattening(),
                polar_radius_m: res.ellipsoid.polar_radius_m(),
                total_area_m2: res.ellipsoid.total_area_m2(),
            },
        )
            .encode(env),
        Err(e) => (atoms::error(), e).encode(env),
    }
}

#[rustler::nif]
fn geodesic_ellipsoid_direct<'a>(
    env: Env<'a>,
    handle: Term<'a>,
    lat1_deg: Term<'a>,
    lon1_deg: Term<'a>,
    azi1_deg: Term<'a>,
    s12_m: Term<'a>,
) -> Term<'a> {
    let parsed: Result<_, GeodesicErrorTerm> = (|| {
        Ok((
            decode_ellipsoid(handle)?,
            decode_f64(lat1_deg, "lat1_deg")?,
            decode_f64(lon1_deg, "lon1_deg")?,
            decode_f64(azi1_deg, "azi1_deg")?,
            decode_f64(s12_m, "s12_m")?,
        ))
    })();
    match parsed {
        Ok((res, lat1, lon1, azi1, s12)) => encode_result(
            env,
            res.ellipsoid
                .direct(lat1, lon1, azi1, s12)
                .map(DirectResult::from)
                .and_then(check_direct_finite),
        ),
        Err(e) => (atoms::error(), e).encode(env),
    }
}

#[rustler::nif]
fn geodesic_ellipsoid_inverse<'a>(
    env: Env<'a>,
    handle: Term<'a>,
    lat1_deg: Term<'a>,
    lon1_deg: Term<'a>,
    lat2_deg: Term<'a>,
    lon2_deg: Term<'a>,
) -> Term<'a> {
    let parsed: Result<_, GeodesicErrorTerm> = (|| {
        Ok((
            decode_ellipsoid(handle)?,
            decode_f64(lat1_deg, "lat1_deg")?,
            decode_f64(lon1_deg, "lon1_deg")?,
            decode_f64(lat2_deg, "lat2_deg")?,
            decode_f64(lon2_deg, "lon2_deg")?,
        ))
    })();
    match parsed {
        Ok((res, lat1, lon1, lat2, lon2)) => encode_result(
            env,
            res.ellipsoid
                .inverse(lat1, lon1, lat2, lon2)
                .map(InverseResult::from)
                .and_then(check_inverse_finite),
        ),
        Err(e) => (atoms::error(), e).encode(env),
    }
}

#[rustler::nif(schedule = "DirtyCpu")]
fn geodesic_ellipsoid_polygon_area_perimeter<'a>(
    env: Env<'a>,
    handle: Term<'a>,
    vertices: Vec<(Term<'a>, Term<'a>)>,
    reverse: bool,
    signed: bool,
) -> Term<'a> {
    match (decode_ellipsoid(handle), decode_vertices(vertices)) {
        (Ok(res), Ok(pts)) => {
            let options = GeodesicPolygonOptions::new(reverse, signed);
            encode_result(
                env,
                res.ellipsoid
                    .polygon_area_perimeter_with(&pts, options)
                    .map(PolygonResultTerm::from)
                    .and_then(check_polygon_result_finite),
            )
        }
        (Err(e), _) | (_, Err(e)) => (atoms::error(), e).encode(env),
    }
}

#[rustler::nif(schedule = "DirtyCpu")]
fn geodesic_ellipsoid_polyline_length<'a>(
    env: Env<'a>,
    handle: Term<'a>,
    vertices: Vec<(Term<'a>, Term<'a>)>,
) -> Term<'a> {
    match (decode_ellipsoid(handle), decode_vertices(vertices)) {
        (Ok(res), Ok(pts)) => encode_result(
            env,
            res.ellipsoid
                .polyline_length(&pts)
                .map(PolygonResultTerm::from)
                .and_then(check_polygon_result_finite),
        ),
        (Err(e), _) | (_, Err(e)) => (atoms::error(), e).encode(env),
    }
}

#[rustler::nif(schedule = "DirtyCpu")]
fn geodesic_ellipsoid_polygon_with_holes_area_perimeter<'a>(
    env: Env<'a>,
    handle: Term<'a>,
    exterior: Vec<(Term<'a>, Term<'a>)>,
    holes: Vec<Vec<(Term<'a>, Term<'a>)>>,
    reverse: bool,
    signed: bool,
) -> Term<'a> {
    let parsed = (|| -> Result<_, GeodesicErrorTerm> {
        let res = decode_ellipsoid(handle)?;
        let ext = decode_vertices(exterior)?;
        let mut decoded_holes = Vec::with_capacity(holes.len());
        for hole in holes {
            decoded_holes.push(decode_vertices(hole)?);
        }
        Ok((res, ext, decoded_holes))
    })();
    match parsed {
        Ok((res, ext, decoded_holes)) => {
            let hole_slices: Vec<&[(f64, f64)]> = decoded_holes.iter().map(Vec::as_slice).collect();
            let options = GeodesicPolygonOptions::new(reverse, signed);
            encode_result(
                env,
                res.ellipsoid
                    .polygon_with_holes_area_perimeter_with(&ext, &hole_slices, options)
                    .map(PolygonWithHolesResultTerm::from)
                    .and_then(check_polygon_holes_result_finite),
            )
        }
        Err(e) => (atoms::error(), e).encode(env),
    }
}

// --- GeodesicPolygon NIFs -------------------------------------------------

#[rustler::nif]
fn geodesic_polygon_new<'a>(
    env: Env<'a>,
    ellipsoid_handle: Term<'a>,
    is_polyline: bool,
) -> Term<'a> {
    match decode_ellipsoid(ellipsoid_handle) {
        Ok(res) => {
            let polygon = if is_polyline {
                GeodesicPolygon::polyline(res.ellipsoid)
            } else {
                GeodesicPolygon::new(res.ellipsoid)
            };
            (
                atoms::ok(),
                ResourceArc::new(GeodesicPolygonResource { polygon }),
            )
                .encode(env)
        }
        Err(e) => (atoms::error(), e).encode(env),
    }
}

#[rustler::nif]
fn geodesic_polygon_wgs84(is_polyline: bool) -> ResourceArc<GeodesicPolygonResource> {
    let polygon = if is_polyline {
        GeodesicPolygon::wgs84_polyline()
    } else {
        GeodesicPolygon::wgs84()
    };
    ResourceArc::new(GeodesicPolygonResource { polygon })
}

#[rustler::nif]
fn geodesic_polygon_clear<'a>(env: Env<'a>, handle: Term<'a>) -> Term<'a> {
    match decode_polygon(handle) {
        Ok(res) => {
            let mut polygon = res.polygon;
            polygon.clear();
            (
                atoms::ok(),
                ResourceArc::new(GeodesicPolygonResource { polygon }),
            )
                .encode(env)
        }
        Err(e) => (atoms::error(), e).encode(env),
    }
}

#[rustler::nif]
fn geodesic_polygon_info<'a>(env: Env<'a>, handle: Term<'a>) -> Term<'a> {
    match decode_polygon(handle) {
        Ok(res) => (
            atoms::ok(),
            PolygonInfoTerm {
                count: res.polygon.count(),
                is_polyline: res.polygon.is_polyline(),
                ellipsoid: ResourceArc::new(GeodesicEllipsoidResource {
                    ellipsoid: res.polygon.ellipsoid(),
                }),
                current_point_deg: res.polygon.current_point_deg(),
            },
        )
            .encode(env),
        Err(e) => (atoms::error(), e).encode(env),
    }
}

#[rustler::nif]
fn geodesic_polygon_add_point<'a>(
    env: Env<'a>,
    handle: Term<'a>,
    lat_deg: Term<'a>,
    lon_deg: Term<'a>,
) -> Term<'a> {
    let parsed: Result<_, GeodesicErrorTerm> = (|| {
        Ok((
            decode_polygon(handle)?,
            decode_f64(lat_deg, "lat_deg")?,
            decode_f64(lon_deg, "lon_deg")?,
        ))
    })();
    match parsed {
        Ok((res, lat, lon)) => {
            let mut polygon = res.polygon;
            encode_result(
                env,
                polygon
                    .add_point(lat, lon)
                    .map(|()| ResourceArc::new(GeodesicPolygonResource { polygon })),
            )
        }
        Err(e) => (atoms::error(), e).encode(env),
    }
}

#[rustler::nif]
fn geodesic_polygon_add_edge<'a>(
    env: Env<'a>,
    handle: Term<'a>,
    azi_deg: Term<'a>,
    length_m: Term<'a>,
) -> Term<'a> {
    let parsed: Result<_, GeodesicErrorTerm> = (|| {
        Ok((
            decode_polygon(handle)?,
            decode_f64(azi_deg, "azi_deg")?,
            decode_f64(length_m, "length_m")?,
        ))
    })();
    match parsed {
        Ok((res, azi, len)) => {
            let mut polygon = res.polygon;
            encode_result(
                env,
                polygon
                    .add_edge(azi, len)
                    .map(|()| ResourceArc::new(GeodesicPolygonResource { polygon })),
            )
        }
        Err(e) => (atoms::error(), e).encode(env),
    }
}

#[rustler::nif]
fn geodesic_polygon_compute<'a>(
    env: Env<'a>,
    handle: Term<'a>,
    reverse: bool,
    signed: bool,
) -> Term<'a> {
    match decode_polygon(handle) {
        Ok(res) => {
            let options = GeodesicPolygonOptions::new(reverse, signed);
            encode_result(
                env,
                res.polygon
                    .compute_with(options)
                    .map(PolygonResultTerm::from)
                    .and_then(check_polygon_result_finite),
            )
        }
        Err(e) => (atoms::error(), e).encode(env),
    }
}

#[rustler::nif]
fn geodesic_polygon_test_point<'a>(
    env: Env<'a>,
    handle: Term<'a>,
    lat_deg: Term<'a>,
    lon_deg: Term<'a>,
    reverse: bool,
    signed: bool,
) -> Term<'a> {
    let parsed: Result<_, GeodesicErrorTerm> = (|| {
        Ok((
            decode_polygon(handle)?,
            decode_f64(lat_deg, "lat_deg")?,
            decode_f64(lon_deg, "lon_deg")?,
        ))
    })();
    match parsed {
        Ok((res, lat, lon)) => {
            let options = GeodesicPolygonOptions::new(reverse, signed);
            encode_result(
                env,
                res.polygon
                    .test_point_with(lat, lon, options)
                    .map(PolygonResultTerm::from)
                    .and_then(check_polygon_result_finite),
            )
        }
        Err(e) => (atoms::error(), e).encode(env),
    }
}

#[rustler::nif]
fn geodesic_polygon_test_edge<'a>(
    env: Env<'a>,
    handle: Term<'a>,
    azi_deg: Term<'a>,
    length_m: Term<'a>,
    reverse: bool,
    signed: bool,
) -> Term<'a> {
    let parsed: Result<_, GeodesicErrorTerm> = (|| {
        Ok((
            decode_polygon(handle)?,
            decode_f64(azi_deg, "azi_deg")?,
            decode_f64(length_m, "length_m")?,
        ))
    })();
    match parsed {
        Ok((res, azi, len)) => {
            let options = GeodesicPolygonOptions::new(reverse, signed);
            encode_result(
                env,
                res.polygon
                    .test_edge_with(azi, len, options)
                    .map(PolygonResultTerm::from)
                    .and_then(check_polygon_result_finite),
            )
        }
        Err(e) => (atoms::error(), e).encode(env),
    }
}

// --- Top-level WGS84 slice helpers ----------------------------------------

#[rustler::nif(schedule = "DirtyCpu")]
fn geodesic_polygon_area_perimeter_wgs84<'a>(
    env: Env<'a>,
    vertices: Vec<(Term<'a>, Term<'a>)>,
    reverse: bool,
    signed: bool,
) -> Term<'a> {
    match decode_vertices(vertices) {
        Ok(pts) => {
            let options = GeodesicPolygonOptions::new(reverse, signed);
            encode_result(
                env,
                geodesic_polygon_area_perimeter_with(&pts, options)
                    .map(PolygonResultTerm::from)
                    .and_then(check_polygon_result_finite),
            )
        }
        Err(e) => (atoms::error(), e).encode(env),
    }
}

#[rustler::nif(schedule = "DirtyCpu")]
fn geodesic_polyline_length_wgs84<'a>(
    env: Env<'a>,
    vertices: Vec<(Term<'a>, Term<'a>)>,
) -> Term<'a> {
    match decode_vertices(vertices) {
        Ok(pts) => encode_result(
            env,
            geodesic_polyline_length(&pts)
                .map(PolygonResultTerm::from)
                .and_then(check_polygon_result_finite),
        ),
        Err(e) => (atoms::error(), e).encode(env),
    }
}

#[rustler::nif(schedule = "DirtyCpu")]
fn geodesic_polygon_with_holes_area_perimeter_wgs84<'a>(
    env: Env<'a>,
    exterior: Vec<(Term<'a>, Term<'a>)>,
    holes: Vec<Vec<(Term<'a>, Term<'a>)>>,
    reverse: bool,
    signed: bool,
) -> Term<'a> {
    let parsed = (|| -> Result<_, GeodesicErrorTerm> {
        let ext = decode_vertices(exterior)?;
        let mut decoded_holes = Vec::with_capacity(holes.len());
        for hole in holes {
            decoded_holes.push(decode_vertices(hole)?);
        }
        Ok((ext, decoded_holes))
    })();
    match parsed {
        Ok((ext, decoded_holes)) => {
            let hole_slices: Vec<&[(f64, f64)]> = decoded_holes.iter().map(Vec::as_slice).collect();
            let options = GeodesicPolygonOptions::new(reverse, signed);
            encode_result(
                env,
                geodesic_polygon_with_holes_area_perimeter_with(&ext, &hole_slices, options)
                    .map(PolygonWithHolesResultTerm::from)
                    .and_then(check_polygon_holes_result_finite),
            )
        }
        Err(e) => (atoms::error(), e).encode(env),
    }
}

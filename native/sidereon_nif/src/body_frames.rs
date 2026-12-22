//! Rustler glue for `sidereon_core::astro::body_frames`.
//!
//! Exposes IAU WGCCRE 2015 rotational models, NAIF binary PCK readers and
//! kernel pools, lunar Principal-Axis (PA) and Mean-Earth (ME) frames,
//! triaxial ellipsoid geometry, planetocentric and planetographic coordinates,
//! sub-observer points, illumination angles, and frame-tagged surface
//! observers with light time, solar gravitational deflection, and aberration.

use crate::ephemeris::SpkResource;
use crate::time::decode_f64_or_non_finite;
use rustler::{Atom, Binary, Encoder, Env, NifMap, NifResult, ResourceArc, Term};
use sidereon_core::astro::body_frames::{
    body_fixed_to_planetocentric, body_fixed_to_planetographic, iau_orientation,
    iau_orientation_angles, iau_orientation_by_naif_id, moon_me_orientation_from_kernels,
    moon_me_orientation_from_pck, moon_me_to_pa_matrix, moon_me_to_pa_orientation,
    moon_me_to_pa_position, moon_me_to_pa_state, moon_pa_orientation_from_kernels,
    moon_pa_orientation_from_pck, moon_pa_to_me_matrix, moon_pa_to_me_orientation,
    moon_pa_to_me_position, moon_pa_to_me_state, observe_from_body_surface, parse_daf_pck,
    planetocentric_surface_to_body_fixed, planetocentric_to_body_fixed,
    planetographic_to_body_fixed, sub_observer_point_on_body, surface_illumination_angles,
    BinaryPck, BinaryPckKernels, BodyEllipsoid, BodyFixedFrame, BodyFixedPositionKm,
    BodyFixedStateKm, BodyFrameError, BodyInertialPositionKm, BodyInertialStateKm,
    BodyObserveError, BodyObserveOptions, BodyOrientation, BodySurfaceLookAngle,
    BodySurfaceObservation, BodySurfaceObserver, BodyTarget, DafPck, IauBody, IauOrientationAngles,
    IlluminationAngles, LocalEnuBasis, MoonFrameSeries, PckError, PckSegmentDescriptor,
    PckTransform, PlanetocentricPosition, PlanetographicPosition, PositiveLongitudeSense,
    SubPointMethod, SubPointResult, MOON_MEAN_RADIUS_KM, MOON_ME_DE421_FRAME_ID,
    MOON_ME_DE440_ME421_FRAME_ID, MOON_PA_DE421_FRAME_ID, MOON_PA_DE440_FRAME_ID, NAIF_MOON_ID,
};
use sidereon_core::astro::spk::{DafByteOrder, DafFileRecord, SpkError, SpkKernels};
use sidereon_core::astro::time::civil;
use sidereon_core::astro::time::scales::TimeScales;
use sidereon_core::astro::time::{Iso8601DateTime, Iso8601Options, TimeScale};

type Vec3 = (f64, f64, f64);
type Mat3Rows = Vec<Vec<f64>>;
type Mat6Rows = Vec<Vec<f64>>;

mod atoms {
    rustler::atoms! {
        ok,
        error,
        // non-finite sentinels
        infinity,
        neg_infinity,
        nan,
        // frame kinds
        iau,
        moon_pa,
        moon_me,
        pck_frame,
        // lunar series
        de421,
        de440,
        // longitude sense
        east,
        west,
        // sub-point method
        near_point,
        intercept,
        // byte orders
        little_endian,
        big_endian,
        // epoch tags
        et_tdb_s,
        utc_tuple,
        iso8601,
        // target tags
        spk,
        spk_kernels,
        barycentric_state,
        direct_barycentric_states,
        // BodyFrameError kinds
        invalid_input,
        unknown_body,
        frame_mismatch,
        center_mismatch,
        degenerate_geometry,
        non_finite,
        // PckError kinds
        io,
        truncated,
        unsupported_daf_id,
        unsupported_binary_format,
        unsupported_summary_shape,
        invalid_field,
        invalid_double_field,
        unknown_frame,
        out_of_coverage,
        coverage_gap,
        unsupported_segment_type,
        invalid_segment_layout,
        non_inertial_frame_rotation,
        // BodyObserveError kinds
        body_frame,
        observer_speed_exceeds_limit,
        // SpkError kinds
        no_segment_path,
        unsupported_state_segment_type,
        // detail map keys
        field,
        reason,
        naif_id,
        expected,
        actual,
        path,
        message,
        context,
        needed,
        id_word,
        binary_format,
        nd,
        ni,
        value,
        frame_id,
        et,
        start_et,
        stop_et,
        data_type,
        from,
        to,
        cause,
        speed_km_s,
        limit_km_s,
        body,
        target,
        center
    }
}

pub struct BinaryPckResource {
    pub pck: BinaryPck,
}

#[rustler::resource_impl]
impl rustler::Resource for BinaryPckResource {}

pub struct BinaryPckKernelsResource {
    pub kernels: BinaryPckKernels,
}

#[rustler::resource_impl]
impl rustler::Resource for BinaryPckKernelsResource {}

// ── helpers ───────────────────────────────────────────────────────────────────

fn iau_body_label(body: IauBody) -> &'static str {
    match body {
        IauBody::Sun => "sun",
        IauBody::Mercury => "mercury",
        IauBody::Venus => "venus",
        IauBody::Moon => "moon",
        IauBody::Earth => "earth",
        IauBody::Phobos => "phobos",
        IauBody::Deimos => "deimos",
        IauBody::Mars => "mars",
        IauBody::Io => "io",
        IauBody::Europa => "europa",
        IauBody::Ganymede => "ganymede",
        IauBody::Callisto => "callisto",
        IauBody::Amalthea => "amalthea",
        IauBody::Thebe => "thebe",
        IauBody::Adrastea => "adrastea",
        IauBody::Metis => "metis",
        IauBody::Jupiter => "jupiter",
        IauBody::Mimas => "mimas",
        IauBody::Enceladus => "enceladus",
        IauBody::Tethys => "tethys",
        IauBody::Dione => "dione",
        IauBody::Rhea => "rhea",
        IauBody::Titan => "titan",
        IauBody::Iapetus => "iapetus",
        IauBody::Phoebe => "phoebe",
        IauBody::Janus => "janus",
        IauBody::Epimetheus => "epimetheus",
        IauBody::Helene => "helene",
        IauBody::Telesto => "telesto",
        IauBody::Calypso => "calypso",
        IauBody::Atlas => "atlas",
        IauBody::Prometheus => "prometheus",
        IauBody::Pandora => "pandora",
        IauBody::Pan => "pan",
        IauBody::Saturn => "saturn",
        IauBody::Ariel => "ariel",
        IauBody::Umbriel => "umbriel",
        IauBody::Titania => "titania",
        IauBody::Oberon => "oberon",
        IauBody::Miranda => "miranda",
        IauBody::Cordelia => "cordelia",
        IauBody::Ophelia => "ophelia",
        IauBody::Bianca => "bianca",
        IauBody::Cressida => "cressida",
        IauBody::Desdemona => "desdemona",
        IauBody::Juliet => "juliet",
        IauBody::Portia => "portia",
        IauBody::Rosalind => "rosalind",
        IauBody::Belinda => "belinda",
        IauBody::Puck => "puck",
        IauBody::Uranus => "uranus",
        IauBody::Triton => "triton",
        IauBody::Naiad => "naiad",
        IauBody::Thalassa => "thalassa",
        IauBody::Despina => "despina",
        IauBody::Galatea => "galatea",
        IauBody::Larissa => "larissa",
        IauBody::Proteus => "proteus",
        IauBody::Neptune => "neptune",
        IauBody::Charon => "charon",
        IauBody::Pluto => "pluto",
        _ => "unknown",
    }
}

fn iau_body_from_str(label: &str) -> Option<IauBody> {
    IauBody::ALL
        .iter()
        .copied()
        .find(|body| iau_body_label(*body) == label)
}

fn moon_series_from_atom(atom: Atom) -> Option<MoonFrameSeries> {
    if atom == atoms::de421() {
        Some(MoonFrameSeries::De421)
    } else if atom == atoms::de440() {
        Some(MoonFrameSeries::De440)
    } else {
        None
    }
}

fn moon_series_atom(series: MoonFrameSeries) -> Atom {
    match series {
        MoonFrameSeries::De421 => atoms::de421(),
        MoonFrameSeries::De440 => atoms::de440(),
        _ => atoms::de440(),
    }
}

fn longitude_sense_from_atom(atom: Atom) -> Option<PositiveLongitudeSense> {
    if atom == atoms::east() {
        Some(PositiveLongitudeSense::East)
    } else if atom == atoms::west() {
        Some(PositiveLongitudeSense::West)
    } else {
        None
    }
}

fn longitude_sense_atom(sense: PositiveLongitudeSense) -> Atom {
    match sense {
        PositiveLongitudeSense::East => atoms::east(),
        PositiveLongitudeSense::West => atoms::west(),
        _ => atoms::east(),
    }
}

fn sub_point_method_from_atom(atom: Atom) -> Option<SubPointMethod> {
    if atom == atoms::near_point() {
        Some(SubPointMethod::NearPoint)
    } else if atom == atoms::intercept() {
        Some(SubPointMethod::Intercept)
    } else {
        None
    }
}

fn atom_from<'a>(env: Env<'a>, name: &str) -> Atom {
    Atom::from_str(env, name).expect("atom name")
}

fn map_put<'a, K: Encoder, V: Encoder>(map: Term<'a>, env: Env<'a>, key: K, value: V) -> Term<'a> {
    map.map_put(key.encode(env), value.encode(env))
        .expect("map_put")
}

fn encode_extended_f64<'a>(env: Env<'a>, value: f64) -> Term<'a> {
    if value.is_finite() {
        value.encode(env)
    } else if value.is_infinite() {
        if value.is_sign_positive() {
            atoms::infinity().encode(env)
        } else {
            atoms::neg_infinity().encode(env)
        }
    } else {
        atoms::nan().encode(env)
    }
}

fn decode_f64_field(term: Term<'_>, field: &'static str) -> Result<f64, BodyFrameError> {
    decode_f64_or_non_finite(term).ok_or(BodyFrameError::InvalidInput {
        field,
        reason: "must be a number",
    })
}

fn decode_vec3_field(term: Term<'_>, field: &'static str) -> Result<[f64; 3], BodyFrameError> {
    let (x, y, z): (Term<'_>, Term<'_>, Term<'_>) =
        term.decode().map_err(|_| BodyFrameError::InvalidInput {
            field,
            reason: "must be a 3-tuple of numbers",
        })?;
    Ok([
        decode_f64_field(x, field)?,
        decode_f64_field(y, field)?,
        decode_f64_field(z, field)?,
    ])
}

fn decode_mat3_field(term: Term<'_>, field: &'static str) -> Result<[[f64; 3]; 3], BodyFrameError> {
    let rows: Vec<Vec<Term<'_>>> = term.decode().map_err(|_| BodyFrameError::InvalidInput {
        field,
        reason: "must be a 3x3 list of numbers",
    })?;
    if rows.len() != 3 || rows.iter().any(|r| r.len() != 3) {
        return Err(BodyFrameError::InvalidInput {
            field,
            reason: "must be a 3x3 matrix",
        });
    }
    let mut out = [[0.0; 3]; 3];
    for (i, row) in rows.into_iter().enumerate() {
        for (j, cell) in row.into_iter().enumerate() {
            out[i][j] = decode_f64_field(cell, field)?;
        }
    }
    Ok(out)
}

fn vec3_to_tuple(v: [f64; 3]) -> Vec3 {
    (v[0], v[1], v[2])
}

fn mat3_to_rows(m: [[f64; 3]; 3]) -> Mat3Rows {
    m.iter().map(|r| r.to_vec()).collect()
}

fn mat6_to_rows(m: [[f64; 6]; 6]) -> Mat6Rows {
    m.iter().map(|r| r.to_vec()).collect()
}

// ── Frame & struct terms ──────────────────────────────────────────────────────

#[derive(NifMap)]
struct BodyFixedFrameTerm {
    kind: Atom,
    body: Option<Atom>,
    series: Option<Atom>,
    frame_id: Option<i32>,
    center_body_id: i32,
}

fn encode_frame(env: Env<'_>, frame: BodyFixedFrame) -> BodyFixedFrameTerm {
    match frame {
        BodyFixedFrame::Iau(body) => BodyFixedFrameTerm {
            kind: atoms::iau(),
            body: Some(atom_from(env, iau_body_label(body))),
            series: None,
            frame_id: None,
            center_body_id: body.naif_id(),
        },
        BodyFixedFrame::MoonPa(series) => BodyFixedFrameTerm {
            kind: atoms::moon_pa(),
            body: None,
            series: Some(moon_series_atom(series)),
            frame_id: None,
            center_body_id: NAIF_MOON_ID,
        },
        BodyFixedFrame::MoonMe(series) => BodyFixedFrameTerm {
            kind: atoms::moon_me(),
            body: None,
            series: Some(moon_series_atom(series)),
            frame_id: None,
            center_body_id: NAIF_MOON_ID,
        },
        BodyFixedFrame::PckFrame { frame_id, body_id } => BodyFixedFrameTerm {
            kind: atoms::pck_frame(),
            body: None,
            series: None,
            frame_id: Some(frame_id),
            center_body_id: body_id,
        },
        _ => BodyFixedFrameTerm {
            kind: atoms::pck_frame(),
            body: None,
            series: None,
            frame_id: Some(0),
            center_body_id: frame.center_body_id(),
        },
    }
}

fn decode_frame(term: Term<'_>) -> Result<BodyFixedFrame, BodyFrameError> {
    if let Ok((tag, body_label)) = term.decode::<(Atom, String)>() {
        if tag == atoms::iau() {
            let body = iau_body_from_str(&body_label).ok_or(BodyFrameError::InvalidInput {
                field: "frame",
                reason: "unknown IAU body",
            })?;
            return Ok(BodyFixedFrame::Iau(body));
        }
    }
    if let Ok((tag, series_atom)) = term.decode::<(Atom, Atom)>() {
        if tag == atoms::moon_pa() {
            let series =
                moon_series_from_atom(series_atom).ok_or(BodyFrameError::InvalidInput {
                    field: "frame",
                    reason: "unknown lunar frame series",
                })?;
            return Ok(BodyFixedFrame::MoonPa(series));
        }
        if tag == atoms::moon_me() {
            let series =
                moon_series_from_atom(series_atom).ok_or(BodyFrameError::InvalidInput {
                    field: "frame",
                    reason: "unknown lunar frame series",
                })?;
            return Ok(BodyFixedFrame::MoonMe(series));
        }
    }
    if let Ok((tag, frame_id, body_id)) = term.decode::<(Atom, i32, i32)>() {
        if tag == atoms::pck_frame() {
            return Ok(BodyFixedFrame::PckFrame { frame_id, body_id });
        }
    }
    Err(BodyFrameError::InvalidInput {
        field: "frame",
        reason: "invalid body-fixed frame",
    })
}

/// Resolve an epoch term (`{:et_tdb_s, f64}`, `{:utc_tuple, {{y,m,d},{h,m,s,us}}}`,
/// or `{:iso8601, text}`) to `et_tdb_s` using only engine time conversions.
type UtcTuple = ((i32, i32, i32), (i32, i32, i32, i32));

fn decode_epoch_et_tdb_s(term: Term<'_>) -> Result<f64, BodyFrameError> {
    if let Ok((tag, val)) = term.decode::<(Atom, Term<'_>)>() {
        if tag == atoms::et_tdb_s() {
            return decode_f64_field(val, "et_tdb_s");
        }
        if tag == atoms::utc_tuple() {
            let ((y, m, d), (h, min, s, us)): UtcTuple =
                val.decode().map_err(|_| BodyFrameError::InvalidInput {
                    field: "epoch",
                    reason: "invalid UTC datetime tuple",
                })?;
            let second_with_us = f64::from(s) + f64::from(us) / 1_000_000.0;
            let ts = TimeScales::from_utc(y, m, d, h, min, second_with_us).map_err(|_| {
                BodyFrameError::InvalidInput {
                    field: "epoch",
                    reason: "invalid UTC datetime or outside time-table coverage",
                }
            })?;
            return Ok(civil::j2000_seconds_from_split(
                ts.jd_whole,
                ts.tdb_fraction,
            ));
        }
        if tag == atoms::iso8601() {
            let text: String = val.decode().map_err(|_| BodyFrameError::InvalidInput {
                field: "epoch",
                reason: "expected ISO 8601 string",
            })?;
            let dt = Iso8601DateTime::parse(&text, TimeScale::Utc, Iso8601Options::new()).map_err(
                |_| BodyFrameError::InvalidInput {
                    field: "epoch",
                    reason: "invalid ISO 8601 timestamp",
                },
            )?;
            let ts = dt
                .to_time_scales()
                .map_err(|_| BodyFrameError::InvalidInput {
                    field: "epoch",
                    reason: "ISO 8601 timestamp outside time-table coverage",
                })?;
            return Ok(civil::j2000_seconds_from_split(
                ts.jd_whole,
                ts.tdb_fraction,
            ));
        }
    }
    Err(BodyFrameError::InvalidInput {
        field: "epoch",
        reason: "expected et_tdb_s, UTC datetime, or ISO 8601 string",
    })
}

fn decode_pck_epoch_et_tdb_s(term: Term<'_>) -> Result<f64, PckError> {
    decode_epoch_et_tdb_s(term).map_err(|_| PckError::InvalidDoubleField {
        field: "et_tdb_s",
        value: f64::NAN,
    })
}

// ── Error encoders ────────────────────────────────────────────────────────────

#[derive(NifMap)]
struct ErrorTerm<'a> {
    kind: Atom,
    detail: Term<'a>,
    message: String,
}

fn encode_body_frame_error<'a>(env: Env<'a>, err: &BodyFrameError) -> ErrorTerm<'a> {
    let mut detail = Term::map_new(env);
    let kind = match err {
        BodyFrameError::InvalidInput { field, reason } => {
            detail = map_put(detail, env, atoms::field(), *field);
            detail = map_put(detail, env, atoms::reason(), *reason);
            atoms::invalid_input()
        }
        BodyFrameError::UnknownBody { naif_id } => {
            detail = map_put(detail, env, atoms::naif_id(), *naif_id);
            atoms::unknown_body()
        }
        BodyFrameError::FrameMismatch { expected, actual } => {
            detail = map_put(detail, env, atoms::expected(), encode_frame(env, *expected));
            detail = map_put(detail, env, atoms::actual(), encode_frame(env, *actual));
            atoms::frame_mismatch()
        }
        BodyFrameError::CenterMismatch { expected, actual } => {
            detail = map_put(detail, env, atoms::expected(), *expected);
            detail = map_put(detail, env, atoms::actual(), *actual);
            atoms::center_mismatch()
        }
        BodyFrameError::DegenerateGeometry { reason } => {
            detail = map_put(detail, env, atoms::reason(), *reason);
            atoms::degenerate_geometry()
        }
        BodyFrameError::NonFinite => atoms::non_finite(),
        _ => atoms::invalid_input(),
    };
    ErrorTerm {
        kind,
        detail,
        message: err.to_string(),
    }
}

fn encode_pck_error<'a>(env: Env<'a>, err: &PckError) -> ErrorTerm<'a> {
    let mut detail = Term::map_new(env);
    let kind = match err {
        PckError::Io { path, message } => {
            detail = map_put(detail, env, atoms::path(), path.as_str());
            detail = map_put(detail, env, atoms::message(), message.as_str());
            atoms::io()
        }
        PckError::Truncated {
            context,
            needed,
            actual,
        } => {
            detail = map_put(detail, env, atoms::context(), *context);
            detail = map_put(detail, env, atoms::needed(), *needed);
            detail = map_put(detail, env, atoms::actual(), *actual);
            atoms::truncated()
        }
        PckError::UnsupportedDafId { id_word } => {
            detail = map_put(detail, env, atoms::id_word(), id_word.as_str());
            atoms::unsupported_daf_id()
        }
        PckError::UnsupportedBinaryFormat { binary_format } => {
            detail = map_put(detail, env, atoms::binary_format(), binary_format.as_str());
            atoms::unsupported_binary_format()
        }
        PckError::UnsupportedSummaryShape { nd, ni } => {
            detail = map_put(detail, env, atoms::nd(), *nd);
            detail = map_put(detail, env, atoms::ni(), *ni);
            atoms::unsupported_summary_shape()
        }
        PckError::InvalidField { field, value } => {
            detail = map_put(detail, env, atoms::field(), *field);
            detail = map_put(detail, env, atoms::value(), *value);
            atoms::invalid_field()
        }
        PckError::InvalidDoubleField { field, value } => {
            detail = map_put(detail, env, atoms::field(), *field);
            detail = map_put(
                detail,
                env,
                atoms::value(),
                encode_extended_f64(env, *value),
            );
            atoms::invalid_double_field()
        }
        PckError::UnknownFrame { frame_id } => {
            detail = map_put(detail, env, atoms::frame_id(), *frame_id);
            atoms::unknown_frame()
        }
        PckError::OutOfCoverage {
            et,
            start_et,
            stop_et,
        } => {
            detail = map_put(detail, env, atoms::et(), encode_extended_f64(env, *et));
            detail = map_put(
                detail,
                env,
                atoms::start_et(),
                encode_extended_f64(env, *start_et),
            );
            detail = map_put(
                detail,
                env,
                atoms::stop_et(),
                encode_extended_f64(env, *stop_et),
            );
            atoms::out_of_coverage()
        }
        PckError::CoverageGap { frame_id, et } => {
            detail = map_put(detail, env, atoms::frame_id(), *frame_id);
            detail = map_put(detail, env, atoms::et(), encode_extended_f64(env, *et));
            atoms::coverage_gap()
        }
        PckError::UnsupportedSegmentType { data_type } => {
            detail = map_put(detail, env, atoms::data_type(), *data_type);
            atoms::unsupported_segment_type()
        }
        PckError::InvalidSegmentLayout { context } => {
            detail = map_put(detail, env, atoms::context(), *context);
            atoms::invalid_segment_layout()
        }
        PckError::NonInertialFrameRotation { from, to } => {
            detail = map_put(detail, env, atoms::from(), *from);
            detail = map_put(detail, env, atoms::to(), *to);
            atoms::non_inertial_frame_rotation()
        }
        PckError::NonFinite => atoms::non_finite(),
        _ => atoms::invalid_field(),
    };
    ErrorTerm {
        kind,
        detail,
        message: err.to_string(),
    }
}

fn encode_spk_error_detail<'a>(env: Env<'a>, err: &SpkError) -> ErrorTerm<'a> {
    let mut detail = Term::map_new(env);
    let kind = match err {
        SpkError::Io { path, message } => {
            detail = map_put(detail, env, atoms::path(), path.as_str());
            detail = map_put(detail, env, atoms::message(), message.as_str());
            atoms::io()
        }
        SpkError::Truncated {
            context,
            needed,
            actual,
        } => {
            detail = map_put(detail, env, atoms::context(), *context);
            detail = map_put(detail, env, atoms::needed(), *needed);
            detail = map_put(detail, env, atoms::actual(), *actual);
            atoms::truncated()
        }
        SpkError::UnsupportedDafId { id_word } => {
            detail = map_put(detail, env, atoms::id_word(), id_word.as_str());
            atoms::unsupported_daf_id()
        }
        SpkError::UnsupportedBinaryFormat { binary_format } => {
            detail = map_put(detail, env, atoms::binary_format(), binary_format.as_str());
            atoms::unsupported_binary_format()
        }
        SpkError::UnsupportedSummaryShape { nd, ni } => {
            detail = map_put(detail, env, atoms::nd(), *nd);
            detail = map_put(detail, env, atoms::ni(), *ni);
            atoms::unsupported_summary_shape()
        }
        SpkError::InvalidField { field, value } => {
            detail = map_put(detail, env, atoms::field(), *field);
            detail = map_put(detail, env, atoms::value(), *value);
            atoms::invalid_field()
        }
        SpkError::InvalidDoubleField { field, value } => {
            detail = map_put(detail, env, atoms::field(), *field);
            detail = map_put(
                detail,
                env,
                atoms::value(),
                encode_extended_f64(env, *value),
            );
            atoms::invalid_double_field()
        }
        SpkError::OutOfCoverage {
            et,
            start_et,
            stop_et,
        } => {
            detail = map_put(detail, env, atoms::et(), encode_extended_f64(env, *et));
            detail = map_put(
                detail,
                env,
                atoms::start_et(),
                encode_extended_f64(env, *start_et),
            );
            detail = map_put(
                detail,
                env,
                atoms::stop_et(),
                encode_extended_f64(env, *stop_et),
            );
            atoms::out_of_coverage()
        }
        SpkError::UnsupportedSegmentType { expected, actual } => {
            detail = map_put(detail, env, atoms::expected(), *expected);
            detail = map_put(detail, env, atoms::actual(), *actual);
            atoms::unsupported_segment_type()
        }
        SpkError::InvalidSegmentLayout { context } => {
            detail = map_put(detail, env, atoms::context(), *context);
            atoms::invalid_segment_layout()
        }
        SpkError::UnknownBody { body } => {
            detail = map_put(detail, env, atoms::body(), *body);
            atoms::unknown_body()
        }
        SpkError::NoSegmentPath { target, center } => {
            detail = map_put(detail, env, atoms::target(), *target);
            detail = map_put(detail, env, atoms::center(), *center);
            atoms::no_segment_path()
        }
        SpkError::CoverageGap { target, center, et } => {
            detail = map_put(detail, env, atoms::target(), *target);
            detail = map_put(detail, env, atoms::center(), *center);
            detail = map_put(detail, env, atoms::et(), encode_extended_f64(env, *et));
            atoms::coverage_gap()
        }
        SpkError::UnsupportedStateSegmentType { data_type } => {
            detail = map_put(detail, env, atoms::data_type(), *data_type);
            atoms::unsupported_state_segment_type()
        }
        SpkError::NonInertialFrameRotation { from, to } => {
            detail = map_put(detail, env, atoms::from(), *from);
            detail = map_put(detail, env, atoms::to(), *to);
            atoms::non_inertial_frame_rotation()
        }
    };
    ErrorTerm {
        kind,
        detail,
        message: err.to_string(),
    }
}

fn encode_observe_error<'a>(env: Env<'a>, err: &BodyObserveError) -> ErrorTerm<'a> {
    let mut detail = Term::map_new(env);
    let kind = match err {
        BodyObserveError::BodyFrame(cause) => {
            detail = map_put(
                detail,
                env,
                atoms::cause(),
                encode_body_frame_error(env, cause),
            );
            atoms::body_frame()
        }
        BodyObserveError::Spk(cause) => {
            detail = map_put(
                detail,
                env,
                atoms::cause(),
                encode_spk_error_detail(env, cause),
            );
            atoms::spk()
        }
        BodyObserveError::ObserverSpeedExceedsLimit {
            speed_km_s,
            limit_km_s,
        } => {
            detail = map_put(
                detail,
                env,
                atoms::speed_km_s(),
                encode_extended_f64(env, *speed_km_s),
            );
            detail = map_put(detail, env, atoms::limit_km_s(), *limit_km_s);
            atoms::observer_speed_exceeds_limit()
        }
        BodyObserveError::NonFinite => atoms::non_finite(),
        BodyObserveError::DegenerateGeometry => atoms::degenerate_geometry(),
        _ => atoms::non_finite(),
    };
    ErrorTerm {
        kind,
        detail,
        message: err.to_string(),
    }
}

fn bf_result<'a, T: Encoder>(env: Env<'a>, res: Result<T, BodyFrameError>) -> Term<'a> {
    match res {
        Ok(val) => (atoms::ok(), val).encode(env),
        Err(err) => (atoms::error(), encode_body_frame_error(env, &err)).encode(env),
    }
}

fn pck_result<'a, T: Encoder>(env: Env<'a>, res: Result<T, PckError>) -> Term<'a> {
    match res {
        Ok(val) => (atoms::ok(), val).encode(env),
        Err(err) => (atoms::error(), encode_pck_error(env, &err)).encode(env),
    }
}

fn obs_result<'a, T: Encoder>(env: Env<'a>, res: Result<T, BodyObserveError>) -> Term<'a> {
    match res {
        Ok(val) => (atoms::ok(), val).encode(env),
        Err(err) => (atoms::error(), encode_observe_error(env, &err)).encode(env),
    }
}

// ── Value encodings ───────────────────────────────────────────────────────────

#[derive(NifMap)]
struct BodyFixedPositionTerm {
    frame: BodyFixedFrameTerm,
    position_km: Vec3,
}

#[derive(NifMap)]
struct BodyFixedStateTerm {
    frame: BodyFixedFrameTerm,
    position_km: Vec3,
    velocity_km_s: Vec3,
}

#[derive(NifMap)]
struct BodyInertialPositionTerm {
    center_body_id: i32,
    position_km: Vec3,
}

#[derive(NifMap)]
struct BodyInertialStateTerm {
    center_body_id: i32,
    position_km: Vec3,
    velocity_km_s: Vec3,
}

#[derive(NifMap)]
struct BodyOrientationTerm {
    frame: BodyFixedFrameTerm,
    et_tdb_s: f64,
    rotation_icrf_to_fixed: Mat3Rows,
    rotation_rate_icrf_to_fixed: Mat3Rows,
}

#[derive(NifMap)]
struct IauBodyInfoTerm {
    body: Atom,
    naif_id: i32,
    name: String,
    iau_frame_name: String,
    radii_km: Vec3,
    retrograde: bool,
    frame: BodyFixedFrameTerm,
    positive_longitude_sense: Atom,
}

#[derive(NifMap)]
struct IauOrientationAnglesTerm {
    body: Atom,
    et_tdb_s: f64,
    pole_ra_rad: f64,
    pole_dec_rad: f64,
    prime_meridian_rad: f64,
    pole_ra_rate_rad_s: f64,
    pole_dec_rate_rad_s: f64,
    prime_meridian_rate_rad_s: f64,
}

#[derive(NifMap)]
struct DafFileRecordTerm {
    id_word: String,
    file_type: String,
    double_components: i32,
    integer_components: i32,
    internal_name: String,
    forward_record: i32,
    backward_record: i32,
    free_address: i32,
    byte_order: Atom,
    binary_format: String,
}

#[derive(NifMap)]
struct PckSegmentDescriptorTerm {
    name: String,
    start_et: f64,
    stop_et: f64,
    frame_id: i32,
    base_frame_id: i32,
    data_type: i32,
    start_address: i32,
    end_address: i32,
}

#[derive(NifMap)]
struct DafPckTerm {
    file_record: DafFileRecordTerm,
    segments: Vec<PckSegmentDescriptorTerm>,
}

#[derive(NifMap)]
struct PckTransformTerm {
    frame_id: i32,
    base_frame_id: i32,
    et_tdb_s: f64,
    rotation: Mat3Rows,
    rotation_rate: Mat3Rows,
}

#[derive(NifMap)]
struct BodyEllipsoidTerm {
    a_km: f64,
    b_km: f64,
    c_km: f64,
}

#[derive(NifMap)]
struct PlanetocentricPositionTerm {
    longitude_east_rad: f64,
    latitude_rad: f64,
    radius_km: f64,
}

#[derive(NifMap)]
struct PlanetographicPositionTerm {
    longitude_rad: f64,
    latitude_rad: f64,
    altitude_km: f64,
    longitude_sense: Atom,
}

#[derive(NifMap)]
struct LocalEnuBasisTerm {
    east: Vec3,
    north: Vec3,
    up: Vec3,
}

#[derive(NifMap)]
struct BodySurfaceLookAngleTerm {
    azimuth_deg: f64,
    elevation_deg: f64,
    range_km: f64,
    azimuth_rad: f64,
    elevation_rad: f64,
    topocentric_enu_km: Vec3,
}

#[derive(NifMap)]
struct BodySurfaceObserverTerm {
    frame: BodyFixedFrameTerm,
    ellipsoid: BodyEllipsoidTerm,
    position_km: Vec3,
}

#[derive(NifMap)]
struct SubPointResultTerm {
    surface_point: BodyFixedPositionTerm,
    observer_to_surface_km: Vec3,
    range_km: f64,
    altitude_km: f64,
    surface_normal: Vec3,
}

#[derive(NifMap)]
struct IlluminationAnglesTerm {
    phase_rad: f64,
    incidence_rad: f64,
    emission_rad: f64,
}

#[derive(NifMap)]
struct BodySurfaceObservationTerm {
    look_angle: BodySurfaceLookAngleTerm,
    light_time_s: f64,
    astrometric_icrf_km: Vec3,
    apparent_icrf_km: Vec3,
    apparent_body_fixed_km: Vec3,
}

fn encode_fixed_pos(env: Env<'_>, v: BodyFixedPositionKm) -> BodyFixedPositionTerm {
    BodyFixedPositionTerm {
        frame: encode_frame(env, v.frame),
        position_km: vec3_to_tuple(v.position_km),
    }
}

fn encode_fixed_state(env: Env<'_>, v: BodyFixedStateKm) -> BodyFixedStateTerm {
    BodyFixedStateTerm {
        frame: encode_frame(env, v.frame),
        position_km: vec3_to_tuple(v.position_km),
        velocity_km_s: vec3_to_tuple(v.velocity_km_s),
    }
}

fn encode_inertial_pos(v: BodyInertialPositionKm) -> BodyInertialPositionTerm {
    BodyInertialPositionTerm {
        center_body_id: v.center_body_id,
        position_km: vec3_to_tuple(v.position_km),
    }
}

fn encode_inertial_state(v: BodyInertialStateKm) -> BodyInertialStateTerm {
    BodyInertialStateTerm {
        center_body_id: v.center_body_id,
        position_km: vec3_to_tuple(v.position_km),
        velocity_km_s: vec3_to_tuple(v.velocity_km_s),
    }
}

fn encode_orientation(env: Env<'_>, o: BodyOrientation) -> BodyOrientationTerm {
    BodyOrientationTerm {
        frame: encode_frame(env, o.frame),
        et_tdb_s: o.et_tdb_s,
        rotation_icrf_to_fixed: mat3_to_rows(o.rotation_icrf_to_fixed),
        rotation_rate_icrf_to_fixed: mat3_to_rows(o.rotation_rate_icrf_to_fixed),
    }
}

fn encode_file_record(rec: &DafFileRecord) -> DafFileRecordTerm {
    DafFileRecordTerm {
        id_word: rec.id_word.clone(),
        file_type: rec.file_type.clone(),
        double_components: rec.double_components,
        integer_components: rec.integer_components,
        internal_name: rec.internal_name.clone(),
        forward_record: rec.forward_record,
        backward_record: rec.backward_record,
        free_address: rec.free_address,
        byte_order: match rec.byte_order {
            DafByteOrder::LittleEndian => atoms::little_endian(),
            DafByteOrder::BigEndian => atoms::big_endian(),
        },
        binary_format: rec.binary_format.clone(),
    }
}

fn encode_pck_segment(seg: &PckSegmentDescriptor) -> Result<PckSegmentDescriptorTerm, PckError> {
    if !seg.start_et.is_finite() {
        return Err(PckError::InvalidDoubleField {
            field: "segment start ET",
            value: seg.start_et,
        });
    }
    if !seg.stop_et.is_finite() {
        return Err(PckError::InvalidDoubleField {
            field: "segment stop ET",
            value: seg.stop_et,
        });
    }
    Ok(PckSegmentDescriptorTerm {
        name: seg.name.clone(),
        start_et: seg.start_et,
        stop_et: seg.stop_et,
        frame_id: seg.frame_id,
        base_frame_id: seg.base_frame_id,
        data_type: seg.data_type,
        start_address: seg.start_address,
        end_address: seg.end_address,
    })
}

fn encode_daf_pck(daf: &DafPck) -> Result<DafPckTerm, PckError> {
    let segments = daf
        .segments
        .iter()
        .map(encode_pck_segment)
        .collect::<Result<Vec<_>, _>>()?;
    Ok(DafPckTerm {
        file_record: encode_file_record(&daf.file_record),
        segments,
    })
}

fn encode_pck_transform(t: PckTransform) -> PckTransformTerm {
    PckTransformTerm {
        frame_id: t.frame_id,
        base_frame_id: t.base_frame_id,
        et_tdb_s: t.et_tdb_s,
        rotation: mat3_to_rows(t.rotation),
        rotation_rate: mat3_to_rows(t.rotation_rate),
    }
}

fn encode_ellipsoid(e: BodyEllipsoid) -> BodyEllipsoidTerm {
    BodyEllipsoidTerm {
        a_km: e.a_km,
        b_km: e.b_km,
        c_km: e.c_km,
    }
}

fn encode_look_angle(l: BodySurfaceLookAngle) -> BodySurfaceLookAngleTerm {
    BodySurfaceLookAngleTerm {
        azimuth_deg: l.azimuth_deg,
        elevation_deg: l.elevation_deg,
        range_km: l.range_km,
        azimuth_rad: l.azimuth_rad,
        elevation_rad: l.elevation_rad,
        topocentric_enu_km: vec3_to_tuple(l.topocentric_enu_km),
    }
}

fn encode_observer(env: Env<'_>, obs: BodySurfaceObserver) -> BodySurfaceObserverTerm {
    BodySurfaceObserverTerm {
        frame: encode_frame(env, obs.frame),
        ellipsoid: encode_ellipsoid(obs.ellipsoid),
        position_km: vec3_to_tuple(obs.position_km),
    }
}

fn encode_observation(env: Env<'_>, obs: BodySurfaceObservation) -> BodySurfaceObservationTerm {
    let _ = env;
    BodySurfaceObservationTerm {
        look_angle: encode_look_angle(obs.look_angle),
        light_time_s: obs.light_time_s,
        astrometric_icrf_km: vec3_to_tuple(obs.astrometric_icrf_km),
        apparent_icrf_km: vec3_to_tuple(obs.apparent_icrf_km),
        apparent_body_fixed_km: vec3_to_tuple(obs.apparent_body_fixed_km),
    }
}

fn encode_iau_angles(env: Env<'_>, a: IauOrientationAngles) -> IauOrientationAnglesTerm {
    IauOrientationAnglesTerm {
        body: atom_from(env, iau_body_label(a.body)),
        et_tdb_s: a.et_tdb_s,
        pole_ra_rad: a.pole_ra_rad,
        pole_dec_rad: a.pole_dec_rad,
        prime_meridian_rad: a.prime_meridian_rad,
        pole_ra_rate_rad_s: a.pole_ra_rate_rad_s,
        pole_dec_rate_rad_s: a.pole_dec_rate_rad_s,
        prime_meridian_rate_rad_s: a.prime_meridian_rate_rad_s,
    }
}

fn decode_orientation_tuple(
    frame_term: Term<'_>,
    et_term: Term<'_>,
    rot_term: Term<'_>,
    rate_term: Term<'_>,
) -> Result<BodyOrientation, BodyFrameError> {
    let frame = decode_frame(frame_term)?;
    let et_tdb_s = decode_f64_field(et_term, "et_tdb_s")?;
    let rotation_icrf_to_fixed = decode_mat3_field(rot_term, "rotation_icrf_to_fixed")?;
    let rotation_rate_icrf_to_fixed = decode_mat3_field(rate_term, "rotation_rate_icrf_to_fixed")?;
    let mut orient = BodyOrientation::from_parts_checked(
        frame,
        et_tdb_s,
        rotation_icrf_to_fixed,
        rotation_rate_icrf_to_fixed,
    );
    let _ = &mut orient;
    Ok(orient)
}

trait BodyOrientationExt {
    fn from_parts_checked(
        frame: BodyFixedFrame,
        et_tdb_s: f64,
        rotation_icrf_to_fixed: [[f64; 3]; 3],
        rotation_rate_icrf_to_fixed: [[f64; 3]; 3],
    ) -> BodyOrientation;
}

impl BodyOrientationExt for BodyOrientation {
    fn from_parts_checked(
        frame: BodyFixedFrame,
        et_tdb_s: f64,
        rotation_icrf_to_fixed: [[f64; 3]; 3],
        rotation_rate_icrf_to_fixed: [[f64; 3]; 3],
    ) -> BodyOrientation {
        // Construct through a valid IAU template and overwrite its public fields
        // because BodyOrientation is #[non_exhaustive].
        let mut orient = iau_orientation(IauBody::Moon, 0.0).expect("J2000 Moon orientation");
        orient.frame = frame;
        orient.et_tdb_s = et_tdb_s;
        orient.rotation_icrf_to_fixed = rotation_icrf_to_fixed;
        orient.rotation_rate_icrf_to_fixed = rotation_rate_icrf_to_fixed;
        orient
    }
}

fn decode_ellipsoid_tuple(
    a_term: Term<'_>,
    b_term: Term<'_>,
    c_term: Term<'_>,
) -> Result<BodyEllipsoid, BodyFrameError> {
    let a = decode_f64_field(a_term, "a_km")?;
    let b = decode_f64_field(b_term, "b_km")?;
    let c = decode_f64_field(c_term, "c_km")?;
    BodyEllipsoid::triaxial(a, b, c)
}

fn decode_fixed_pos_unchecked(
    frame_term: Term<'_>,
    pos_term: Term<'_>,
) -> Result<BodyFixedPositionKm, BodyFrameError> {
    let frame = decode_frame(frame_term)?;
    let pos = decode_vec3_field(pos_term, "position_km")?;
    BodyFixedPositionKm::new(frame, pos)
}

fn decode_fixed_state_unchecked(
    frame_term: Term<'_>,
    pos_term: Term<'_>,
    vel_term: Term<'_>,
) -> Result<BodyFixedStateKm, BodyFrameError> {
    let frame = decode_frame(frame_term)?;
    let pos = decode_vec3_field(pos_term, "position_km")?;
    let vel = decode_vec3_field(vel_term, "velocity_km_s")?;
    BodyFixedStateKm::new(frame, pos, vel)
}

fn decode_observer_parts(
    frame_term: Term<'_>,
    ellipsoid_terms: (Term<'_>, Term<'_>, Term<'_>),
    pos_term: Term<'_>,
) -> Result<BodySurfaceObserver, BodyFrameError> {
    let pos = decode_fixed_pos_unchecked(frame_term, pos_term)?;
    let ellipsoid =
        decode_ellipsoid_tuple(ellipsoid_terms.0, ellipsoid_terms.1, ellipsoid_terms.2)?;
    BodySurfaceObserver::from_body_fixed(pos, ellipsoid)
}

// ── Constants & IAU body metadata ─────────────────────────────────────────────

#[rustler::nif]
fn body_frames_moon_constants() -> (i32, f64, i32, i32, i32, i32) {
    (
        NAIF_MOON_ID,
        MOON_MEAN_RADIUS_KM,
        MOON_PA_DE421_FRAME_ID,
        MOON_ME_DE421_FRAME_ID,
        MOON_PA_DE440_FRAME_ID,
        MOON_ME_DE440_ME421_FRAME_ID,
    )
}

#[rustler::nif]
fn body_frames_iau_bodies(env: Env<'_>) -> Vec<Atom> {
    IauBody::ALL
        .iter()
        .map(|body| atom_from(env, iau_body_label(*body)))
        .collect()
}

#[rustler::nif]
fn body_frames_iau_body_from_naif_id(env: Env<'_>, naif_id: i32) -> Term<'_> {
    let res = IauBody::from_naif_id(naif_id)
        .map(|body| atom_from(env, iau_body_label(body)))
        .ok_or(BodyFrameError::UnknownBody { naif_id });
    bf_result(env, res)
}

fn decode_iau_body_label(term: Term<'_>) -> Result<IauBody, BodyFrameError> {
    let label: String = term.decode().map_err(|_| BodyFrameError::InvalidInput {
        field: "body",
        reason: "expected valid UTF-8 IAU body name",
    })?;
    iau_body_from_str(&label).ok_or(BodyFrameError::InvalidInput {
        field: "body",
        reason: "unknown IAU body",
    })
}

#[rustler::nif]
fn body_frames_iau_body_info<'a>(env: Env<'a>, body_label: Term<'a>) -> Term<'a> {
    let res = decode_iau_body_label(body_label).map(|body| IauBodyInfoTerm {
        body: atom_from(env, iau_body_label(body)),
        naif_id: body.naif_id(),
        name: body.name().to_owned(),
        iau_frame_name: body.iau_frame_name().to_owned(),
        radii_km: vec3_to_tuple(body.radii_km()),
        retrograde: body.is_retrograde(),
        frame: encode_frame(env, body.frame()),
        positive_longitude_sense: longitude_sense_atom(PositiveLongitudeSense::for_iau_body(body)),
    });
    bf_result(env, res)
}

// ── Frame-tagged value constructors & BodyOrientation methods ─────────────────

#[rustler::nif]
fn body_frames_fixed_position_new<'a>(
    env: Env<'a>,
    frame_term: Term<'a>,
    pos_term: Term<'a>,
) -> Term<'a> {
    let res = decode_fixed_pos_unchecked(frame_term, pos_term).map(|v| encode_fixed_pos(env, v));
    bf_result(env, res)
}

#[rustler::nif]
fn body_frames_fixed_state_new<'a>(
    env: Env<'a>,
    frame_term: Term<'a>,
    pos_term: Term<'a>,
    vel_term: Term<'a>,
) -> Term<'a> {
    let res = decode_fixed_state_unchecked(frame_term, pos_term, vel_term)
        .map(|v| encode_fixed_state(env, v));
    bf_result(env, res)
}

#[rustler::nif]
fn body_frames_inertial_position_new<'a>(
    env: Env<'a>,
    center_body_id: i32,
    pos_term: Term<'a>,
) -> Term<'a> {
    let res = decode_vec3_field(pos_term, "position_km")
        .and_then(|pos| BodyInertialPositionKm::new(center_body_id, pos))
        .map(encode_inertial_pos);
    bf_result(env, res)
}

#[rustler::nif]
fn body_frames_inertial_state_new<'a>(
    env: Env<'a>,
    center_body_id: i32,
    pos_term: Term<'a>,
    vel_term: Term<'a>,
) -> Term<'a> {
    let res = decode_vec3_field(pos_term, "position_km")
        .and_then(|pos| {
            let vel = decode_vec3_field(vel_term, "velocity_km_s")?;
            BodyInertialStateKm::new(center_body_id, pos, vel)
        })
        .map(encode_inertial_state);
    bf_result(env, res)
}

#[rustler::nif]
fn body_frames_orientation_state_transform_6x6<'a>(
    env: Env<'a>,
    frame_term: Term<'a>,
    et_term: Term<'a>,
    rot_term: Term<'a>,
    rate_term: Term<'a>,
) -> Term<'a> {
    let res = decode_orientation_tuple(frame_term, et_term, rot_term, rate_term).and_then(|o| {
        if !o.et_tdb_s.is_finite()
            || !o
                .rotation_icrf_to_fixed
                .iter()
                .flatten()
                .all(|x| x.is_finite())
            || !o
                .rotation_rate_icrf_to_fixed
                .iter()
                .flatten()
                .all(|x| x.is_finite())
        {
            return Err(BodyFrameError::InvalidInput {
                field: "orientation",
                reason: "must be finite",
            });
        }
        let m = o.state_transform_6x6();
        if !m.iter().flatten().all(|x| x.is_finite()) {
            return Err(BodyFrameError::NonFinite);
        }
        Ok(mat6_to_rows(m))
    });
    bf_result(env, res)
}

#[rustler::nif]
fn body_frames_orientation_angular_velocity_icrf<'a>(
    env: Env<'a>,
    frame_term: Term<'a>,
    et_term: Term<'a>,
    rot_term: Term<'a>,
    rate_term: Term<'a>,
) -> Term<'a> {
    let res = decode_orientation_tuple(frame_term, et_term, rot_term, rate_term).and_then(|o| {
        if !o.et_tdb_s.is_finite()
            || !o
                .rotation_icrf_to_fixed
                .iter()
                .flatten()
                .all(|x| x.is_finite())
            || !o
                .rotation_rate_icrf_to_fixed
                .iter()
                .flatten()
                .all(|x| x.is_finite())
        {
            return Err(BodyFrameError::InvalidInput {
                field: "orientation",
                reason: "must be finite",
            });
        }
        let v = o.angular_velocity_icrf_rad_s();
        if !v.iter().all(|x| x.is_finite()) {
            return Err(BodyFrameError::NonFinite);
        }
        Ok(vec3_to_tuple(v))
    });
    bf_result(env, res)
}

#[rustler::nif]
fn body_frames_orientation_angular_velocity_fixed<'a>(
    env: Env<'a>,
    frame_term: Term<'a>,
    et_term: Term<'a>,
    rot_term: Term<'a>,
    rate_term: Term<'a>,
) -> Term<'a> {
    let res = decode_orientation_tuple(frame_term, et_term, rot_term, rate_term).and_then(|o| {
        if !o.et_tdb_s.is_finite()
            || !o
                .rotation_icrf_to_fixed
                .iter()
                .flatten()
                .all(|x| x.is_finite())
            || !o
                .rotation_rate_icrf_to_fixed
                .iter()
                .flatten()
                .all(|x| x.is_finite())
        {
            return Err(BodyFrameError::InvalidInput {
                field: "orientation",
                reason: "must be finite",
            });
        }
        let v = o.angular_velocity_fixed_rad_s();
        if !v.iter().all(|x| x.is_finite()) {
            return Err(BodyFrameError::NonFinite);
        }
        Ok(vec3_to_tuple(v))
    });
    bf_result(env, res)
}

#[rustler::nif]
#[allow(clippy::too_many_arguments)]
fn body_frames_icrf_to_body_fixed_position<'a>(
    env: Env<'a>,
    frame_term: Term<'a>,
    et_term: Term<'a>,
    rot_term: Term<'a>,
    rate_term: Term<'a>,
    center_body_id: i32,
    pos_term: Term<'a>,
) -> Term<'a> {
    let res = (|| {
        let orient = decode_orientation_tuple(frame_term, et_term, rot_term, rate_term)?;
        let pos = BodyInertialPositionKm::new(
            center_body_id,
            decode_vec3_field(pos_term, "position_km")?,
        )?;
        orient
            .icrf_to_body_fixed_position(pos)
            .map(|out| encode_fixed_pos(env, out))
    })();
    bf_result(env, res)
}

#[rustler::nif]
#[allow(clippy::too_many_arguments)]
fn body_frames_body_fixed_to_icrf_position<'a>(
    env: Env<'a>,
    frame_term: Term<'a>,
    et_term: Term<'a>,
    rot_term: Term<'a>,
    rate_term: Term<'a>,
    pos_frame_term: Term<'a>,
    pos_term: Term<'a>,
) -> Term<'a> {
    let res = (|| {
        let orient = decode_orientation_tuple(frame_term, et_term, rot_term, rate_term)?;
        let pos = decode_fixed_pos_unchecked(pos_frame_term, pos_term)?;
        orient
            .body_fixed_to_icrf_position(pos)
            .map(encode_inertial_pos)
    })();
    bf_result(env, res)
}

#[rustler::nif]
#[allow(clippy::too_many_arguments)]
fn body_frames_icrf_to_body_fixed_state<'a>(
    env: Env<'a>,
    frame_term: Term<'a>,
    et_term: Term<'a>,
    rot_term: Term<'a>,
    rate_term: Term<'a>,
    center_body_id: i32,
    pos_term: Term<'a>,
    vel_term: Term<'a>,
) -> Term<'a> {
    let res = (|| {
        let orient = decode_orientation_tuple(frame_term, et_term, rot_term, rate_term)?;
        let state = BodyInertialStateKm::new(
            center_body_id,
            decode_vec3_field(pos_term, "position_km")?,
            decode_vec3_field(vel_term, "velocity_km_s")?,
        )?;
        orient
            .icrf_to_body_fixed_state(state)
            .map(|out| encode_fixed_state(env, out))
    })();
    bf_result(env, res)
}

#[rustler::nif]
#[allow(clippy::too_many_arguments)]
fn body_frames_body_fixed_to_icrf_state<'a>(
    env: Env<'a>,
    frame_term: Term<'a>,
    et_term: Term<'a>,
    rot_term: Term<'a>,
    rate_term: Term<'a>,
    state_frame_term: Term<'a>,
    pos_term: Term<'a>,
    vel_term: Term<'a>,
) -> Term<'a> {
    let res = (|| {
        let orient = decode_orientation_tuple(frame_term, et_term, rot_term, rate_term)?;
        let state = decode_fixed_state_unchecked(state_frame_term, pos_term, vel_term)?;
        orient
            .body_fixed_to_icrf_state(state)
            .map(encode_inertial_state)
    })();
    bf_result(env, res)
}

// ── IAU WGCCRE 2015 models ────────────────────────────────────────────────────

#[rustler::nif]
fn body_frames_iau_orientation_angles<'a>(
    env: Env<'a>,
    body_label: Term<'a>,
    epoch_term: Term<'a>,
) -> Term<'a> {
    let res = (|| {
        let body = decode_iau_body_label(body_label)?;
        let et_tdb_s = decode_epoch_et_tdb_s(epoch_term)?;
        iau_orientation_angles(body, et_tdb_s).map(|a| encode_iau_angles(env, a))
    })();
    bf_result(env, res)
}

fn finite_bf_f64(value: f64) -> Result<f64, BodyFrameError> {
    if value.is_finite() {
        Ok(value)
    } else {
        Err(BodyFrameError::NonFinite)
    }
}

#[allow(clippy::too_many_arguments)]
fn decode_iau_angles(
    body_label: Term<'_>,
    et_term: Term<'_>,
    ra_term: Term<'_>,
    dec_term: Term<'_>,
    w_term: Term<'_>,
    dra_term: Term<'_>,
    ddec_term: Term<'_>,
    dw_term: Term<'_>,
) -> Result<IauOrientationAngles, BodyFrameError> {
    let body = decode_iau_body_label(body_label)?;
    let mut angles = iau_orientation_angles(body, 0.0)?;
    angles.et_tdb_s = decode_f64_field(et_term, "et_tdb_s")?;
    angles.pole_ra_rad = decode_f64_field(ra_term, "pole_ra_rad")?;
    angles.pole_dec_rad = decode_f64_field(dec_term, "pole_dec_rad")?;
    angles.prime_meridian_rad = decode_f64_field(w_term, "prime_meridian_rad")?;
    angles.pole_ra_rate_rad_s = decode_f64_field(dra_term, "pole_ra_rate_rad_s")?;
    angles.pole_dec_rate_rad_s = decode_f64_field(ddec_term, "pole_dec_rate_rad_s")?;
    angles.prime_meridian_rate_rad_s = decode_f64_field(dw_term, "prime_meridian_rate_rad_s")?;
    if !angles.et_tdb_s.is_finite()
        || !angles.pole_ra_rad.is_finite()
        || !angles.pole_dec_rad.is_finite()
        || !angles.prime_meridian_rad.is_finite()
        || !angles.pole_ra_rate_rad_s.is_finite()
        || !angles.pole_dec_rate_rad_s.is_finite()
        || !angles.prime_meridian_rate_rad_s.is_finite()
    {
        return Err(BodyFrameError::InvalidInput {
            field: "angles",
            reason: "must be finite",
        });
    }
    Ok(angles)
}

#[rustler::nif]
#[allow(clippy::too_many_arguments)]
fn body_frames_iau_angles_prime_meridian_0_2pi_rad<'a>(
    env: Env<'a>,
    body_label: Term<'a>,
    et_term: Term<'a>,
    ra_term: Term<'a>,
    dec_term: Term<'a>,
    w_term: Term<'a>,
    dra_term: Term<'a>,
    ddec_term: Term<'a>,
    dw_term: Term<'a>,
) -> Term<'a> {
    let res = decode_iau_angles(
        body_label, et_term, ra_term, dec_term, w_term, dra_term, ddec_term, dw_term,
    )
    .and_then(|angles| finite_bf_f64(angles.prime_meridian_0_2pi_rad()));
    bf_result(env, res)
}

#[rustler::nif]
#[allow(clippy::too_many_arguments)]
fn body_frames_iau_angles_pole_ra_0_2pi_rad<'a>(
    env: Env<'a>,
    body_label: Term<'a>,
    et_term: Term<'a>,
    ra_term: Term<'a>,
    dec_term: Term<'a>,
    w_term: Term<'a>,
    dra_term: Term<'a>,
    ddec_term: Term<'a>,
    dw_term: Term<'a>,
) -> Term<'a> {
    let res = decode_iau_angles(
        body_label, et_term, ra_term, dec_term, w_term, dra_term, ddec_term, dw_term,
    )
    .and_then(|angles| finite_bf_f64(angles.pole_ra_0_2pi_rad()));
    bf_result(env, res)
}

#[rustler::nif]
#[allow(clippy::too_many_arguments)]
fn body_frames_iau_angles_to_orientation<'a>(
    env: Env<'a>,
    body_label: Term<'a>,
    et_term: Term<'a>,
    ra_term: Term<'a>,
    dec_term: Term<'a>,
    w_term: Term<'a>,
    dra_term: Term<'a>,
    ddec_term: Term<'a>,
    dw_term: Term<'a>,
) -> Term<'a> {
    let res = decode_iau_angles(
        body_label, et_term, ra_term, dec_term, w_term, dra_term, ddec_term, dw_term,
    )
    .and_then(|angles| {
        let orient = angles.to_orientation();
        if !orient.et_tdb_s.is_finite()
            || !orient
                .rotation_icrf_to_fixed
                .iter()
                .flatten()
                .all(|x| x.is_finite())
            || !orient
                .rotation_rate_icrf_to_fixed
                .iter()
                .flatten()
                .all(|x| x.is_finite())
        {
            return Err(BodyFrameError::NonFinite);
        }
        Ok(encode_orientation(env, orient))
    });
    bf_result(env, res)
}

#[rustler::nif]
fn body_frames_iau_orientation<'a>(
    env: Env<'a>,
    body_label: Term<'a>,
    epoch_term: Term<'a>,
) -> Term<'a> {
    let res = (|| {
        let body = decode_iau_body_label(body_label)?;
        let et_tdb_s = decode_epoch_et_tdb_s(epoch_term)?;
        iau_orientation(body, et_tdb_s).map(|o| encode_orientation(env, o))
    })();
    bf_result(env, res)
}

#[rustler::nif]
fn body_frames_iau_orientation_by_naif_id<'a>(
    env: Env<'a>,
    naif_body_id: i32,
    epoch_term: Term<'a>,
) -> Term<'a> {
    let res = (|| {
        let et_tdb_s = decode_epoch_et_tdb_s(epoch_term)?;
        iau_orientation_by_naif_id(naif_body_id, et_tdb_s).map(|o| encode_orientation(env, o))
    })();
    bf_result(env, res)
}

// ── Binary PCK & kernel pool ──────────────────────────────────────────────────

#[rustler::nif(schedule = "DirtyCpu")]
fn body_frames_parse_daf_pck<'a>(env: Env<'a>, bytes: Binary<'a>) -> Term<'a> {
    let res = parse_daf_pck(bytes.as_slice()).and_then(|d| encode_daf_pck(&d));
    pck_result(env, res)
}

#[rustler::nif(schedule = "DirtyCpu")]
fn body_frames_pck_from_bytes<'a>(env: Env<'a>, bytes: Binary<'a>) -> Term<'a> {
    let res = BinaryPck::from_bytes(bytes.as_slice())
        .map(|pck| ResourceArc::new(BinaryPckResource { pck }));
    pck_result(env, res)
}

#[rustler::nif(schedule = "DirtyCpu")]
fn body_frames_pck_load<'a>(env: Env<'a>, path: String) -> Term<'a> {
    let res = BinaryPck::load(&path).map(|pck| ResourceArc::new(BinaryPckResource { pck }));
    pck_result(env, res)
}

#[rustler::nif]
fn body_frames_pck_file_record(handle: ResourceArc<BinaryPckResource>) -> DafFileRecordTerm {
    encode_file_record(handle.pck.file_record())
}

#[rustler::nif]
fn body_frames_pck_segments<'a>(env: Env<'a>, handle: ResourceArc<BinaryPckResource>) -> Term<'a> {
    let res = handle
        .pck
        .segments()
        .iter()
        .map(encode_pck_segment)
        .collect::<Result<Vec<_>, _>>();
    pck_result(env, res)
}

#[rustler::nif]
fn body_frames_pck_raw_transform<'a>(
    env: Env<'a>,
    handle: ResourceArc<BinaryPckResource>,
    frame_id: i32,
    epoch_term: Term<'a>,
) -> Term<'a> {
    let res = decode_pck_epoch_et_tdb_s(epoch_term)
        .and_then(|et| handle.pck.raw_transform(frame_id, et))
        .map(encode_pck_transform);
    pck_result(env, res)
}

#[rustler::nif]
fn body_frames_pck_orientation<'a>(
    env: Env<'a>,
    handle: ResourceArc<BinaryPckResource>,
    frame_id: i32,
    center_body_id: i32,
    epoch_term: Term<'a>,
) -> Term<'a> {
    let res = decode_pck_epoch_et_tdb_s(epoch_term)
        .and_then(|et| handle.pck.orientation(frame_id, center_body_id, et))
        .map(|o| encode_orientation(env, o));
    pck_result(env, res)
}

#[rustler::nif]
fn body_frames_pck_transform_from_inertial_frame<'a>(
    env: Env<'a>,
    handle: ResourceArc<BinaryPckResource>,
    frame_id: i32,
    inertial_frame_id: i32,
    epoch_term: Term<'a>,
) -> Term<'a> {
    let res = decode_pck_epoch_et_tdb_s(epoch_term)
        .and_then(|et| {
            handle
                .pck
                .transform_from_inertial_frame(frame_id, inertial_frame_id, et)
        })
        .map(encode_pck_transform);
    pck_result(env, res)
}

fn decode_pck_transform_as_orientation(
    frame_id: i32,
    base_frame_id: i32,
    et_term: Term<'_>,
    rot_term: Term<'_>,
    rate_term: Term<'_>,
) -> Result<BodyOrientation, BodyFrameError> {
    let et_tdb_s = decode_f64_field(et_term, "et_tdb_s")?;
    let rotation = decode_mat3_field(rot_term, "rotation")?;
    let rotation_rate = decode_mat3_field(rate_term, "rotation_rate")?;
    if !et_tdb_s.is_finite()
        || !rotation.iter().flatten().all(|v| v.is_finite())
        || !rotation_rate.iter().flatten().all(|v| v.is_finite())
    {
        return Err(BodyFrameError::InvalidInput {
            field: "transform",
            reason: "must be finite",
        });
    }
    // Obtain a PckTransform-shaped orientation via BodyOrientation (which shares
    // the exact same SPICE 6x6 and XF2RAV operations).
    Ok(BodyOrientation::from_parts_checked(
        BodyFixedFrame::PckFrame {
            frame_id,
            body_id: base_frame_id,
        },
        et_tdb_s,
        rotation,
        rotation_rate,
    ))
}

#[rustler::nif]
fn body_frames_pck_transform_state_transform_6x6<'a>(
    env: Env<'a>,
    frame_id: i32,
    base_frame_id: i32,
    et_term: Term<'a>,
    rot_term: Term<'a>,
    rate_term: Term<'a>,
) -> Term<'a> {
    let res =
        decode_pck_transform_as_orientation(frame_id, base_frame_id, et_term, rot_term, rate_term)
            .and_then(|orient| {
                let m6 = orient.state_transform_6x6();
                if m6.iter().flatten().all(|v| v.is_finite()) {
                    Ok(mat6_to_rows(m6))
                } else {
                    Err(BodyFrameError::NonFinite)
                }
            });
    bf_result(env, res)
}

#[rustler::nif]
fn body_frames_pck_transform_angular_velocity_base<'a>(
    env: Env<'a>,
    frame_id: i32,
    base_frame_id: i32,
    et_term: Term<'a>,
    rot_term: Term<'a>,
    rate_term: Term<'a>,
) -> Term<'a> {
    let res =
        decode_pck_transform_as_orientation(frame_id, base_frame_id, et_term, rot_term, rate_term)
            .and_then(|orient| {
                let av = orient.angular_velocity_icrf_rad_s();
                if av.iter().all(|v| v.is_finite()) {
                    Ok(vec3_to_tuple(av))
                } else {
                    Err(BodyFrameError::NonFinite)
                }
            });
    bf_result(env, res)
}

#[rustler::nif]
fn body_frames_pck_kernels_new() -> ResourceArc<BinaryPckKernelsResource> {
    ResourceArc::new(BinaryPckKernelsResource {
        kernels: BinaryPckKernels::new(),
    })
}

#[rustler::nif(schedule = "DirtyCpu")]
fn body_frames_pck_kernels_push(
    handle: ResourceArc<BinaryPckKernelsResource>,
    pck: ResourceArc<BinaryPckResource>,
) -> ResourceArc<BinaryPckKernelsResource> {
    let mut next = handle.kernels.clone();
    next.push(pck.pck.clone());
    ResourceArc::new(BinaryPckKernelsResource { kernels: next })
}

#[rustler::nif(schedule = "DirtyCpu")]
fn body_frames_pck_kernels_push_bytes<'a>(
    env: Env<'a>,
    handle: ResourceArc<BinaryPckKernelsResource>,
    bytes: Binary<'a>,
) -> Term<'a> {
    let mut next = handle.kernels.clone();
    let res = next
        .push_bytes(bytes.as_slice())
        .map(|()| ResourceArc::new(BinaryPckKernelsResource { kernels: next }));
    pck_result(env, res)
}

#[rustler::nif(schedule = "DirtyCpu")]
fn body_frames_pck_kernels_load<'a>(
    env: Env<'a>,
    handle: ResourceArc<BinaryPckKernelsResource>,
    path: String,
) -> Term<'a> {
    let mut next = handle.kernels.clone();
    let res = next
        .load(&path)
        .map(|()| ResourceArc::new(BinaryPckKernelsResource { kernels: next }));
    pck_result(env, res)
}

#[rustler::nif]
fn body_frames_pck_kernels_len(handle: ResourceArc<BinaryPckKernelsResource>) -> usize {
    handle.kernels.len()
}

#[rustler::nif]
fn body_frames_pck_kernels_is_empty(handle: ResourceArc<BinaryPckKernelsResource>) -> bool {
    handle.kernels.is_empty()
}

#[rustler::nif(schedule = "DirtyCpu")]
fn body_frames_pck_kernels_list(
    handle: ResourceArc<BinaryPckKernelsResource>,
) -> Vec<ResourceArc<BinaryPckResource>> {
    handle
        .kernels
        .kernels()
        .iter()
        .cloned()
        .map(|pck| ResourceArc::new(BinaryPckResource { pck }))
        .collect()
}

#[rustler::nif]
fn body_frames_pck_kernels_raw_transform<'a>(
    env: Env<'a>,
    handle: ResourceArc<BinaryPckKernelsResource>,
    frame_id: i32,
    epoch_term: Term<'a>,
) -> Term<'a> {
    let res = decode_pck_epoch_et_tdb_s(epoch_term)
        .and_then(|et| handle.kernels.raw_transform(frame_id, et))
        .map(encode_pck_transform);
    pck_result(env, res)
}

#[rustler::nif]
fn body_frames_pck_kernels_orientation<'a>(
    env: Env<'a>,
    handle: ResourceArc<BinaryPckKernelsResource>,
    frame_id: i32,
    center_body_id: i32,
    epoch_term: Term<'a>,
) -> Term<'a> {
    let res = decode_pck_epoch_et_tdb_s(epoch_term)
        .and_then(|et| handle.kernels.orientation(frame_id, center_body_id, et))
        .map(|o| encode_orientation(env, o));
    pck_result(env, res)
}

#[rustler::nif]
fn body_frames_pck_kernels_transform_from_inertial_frame<'a>(
    env: Env<'a>,
    handle: ResourceArc<BinaryPckKernelsResource>,
    frame_id: i32,
    inertial_frame_id: i32,
    epoch_term: Term<'a>,
) -> Term<'a> {
    let res = decode_pck_epoch_et_tdb_s(epoch_term)
        .and_then(|et| {
            handle
                .kernels
                .transform_from_inertial_frame(frame_id, inertial_frame_id, et)
        })
        .map(encode_pck_transform);
    pck_result(env, res)
}

// ── Lunar PA / ME frames ──────────────────────────────────────────────────────

#[rustler::nif]
fn body_frames_moon_series_info(env: Env<'_>, series_atom: Atom) -> Term<'_> {
    let res = moon_series_from_atom(series_atom)
        .ok_or(BodyFrameError::InvalidInput {
            field: "series",
            reason: "must be :de421 or :de440",
        })
        .map(|s| {
            (
                s.pa_frame_id(),
                s.me_frame_id(),
                vec3_to_tuple(s.me_to_pa_euler_arcsec()),
                encode_frame(env, s.pa_frame()),
                encode_frame(env, s.me_frame()),
            )
        });
    bf_result(env, res)
}

#[rustler::nif]
fn body_frames_moon_pa_to_me_matrix(env: Env<'_>, series_atom: Atom) -> Term<'_> {
    let res = moon_series_from_atom(series_atom)
        .ok_or(BodyFrameError::InvalidInput {
            field: "series",
            reason: "must be :de421 or :de440",
        })
        .map(|s| mat3_to_rows(moon_pa_to_me_matrix(s)));
    bf_result(env, res)
}

#[rustler::nif]
fn body_frames_moon_me_to_pa_matrix(env: Env<'_>, series_atom: Atom) -> Term<'_> {
    let res = moon_series_from_atom(series_atom)
        .ok_or(BodyFrameError::InvalidInput {
            field: "series",
            reason: "must be :de421 or :de440",
        })
        .map(|s| mat3_to_rows(moon_me_to_pa_matrix(s)));
    bf_result(env, res)
}

#[rustler::nif]
fn body_frames_moon_pa_to_me_position<'a>(
    env: Env<'a>,
    frame_term: Term<'a>,
    pos_term: Term<'a>,
) -> Term<'a> {
    let res = decode_fixed_pos_unchecked(frame_term, pos_term)
        .and_then(moon_pa_to_me_position)
        .map(|p| encode_fixed_pos(env, p));
    bf_result(env, res)
}

#[rustler::nif]
fn body_frames_moon_me_to_pa_position<'a>(
    env: Env<'a>,
    frame_term: Term<'a>,
    pos_term: Term<'a>,
) -> Term<'a> {
    let res = decode_fixed_pos_unchecked(frame_term, pos_term)
        .and_then(moon_me_to_pa_position)
        .map(|p| encode_fixed_pos(env, p));
    bf_result(env, res)
}

#[rustler::nif]
fn body_frames_moon_pa_to_me_state<'a>(
    env: Env<'a>,
    frame_term: Term<'a>,
    pos_term: Term<'a>,
    vel_term: Term<'a>,
) -> Term<'a> {
    let res = decode_fixed_state_unchecked(frame_term, pos_term, vel_term)
        .and_then(moon_pa_to_me_state)
        .map(|s| encode_fixed_state(env, s));
    bf_result(env, res)
}

#[rustler::nif]
fn body_frames_moon_me_to_pa_state<'a>(
    env: Env<'a>,
    frame_term: Term<'a>,
    pos_term: Term<'a>,
    vel_term: Term<'a>,
) -> Term<'a> {
    let res = decode_fixed_state_unchecked(frame_term, pos_term, vel_term)
        .and_then(moon_me_to_pa_state)
        .map(|s| encode_fixed_state(env, s));
    bf_result(env, res)
}

#[rustler::nif]
fn body_frames_moon_pa_to_me_orientation<'a>(
    env: Env<'a>,
    frame_term: Term<'a>,
    et_term: Term<'a>,
    rot_term: Term<'a>,
    rate_term: Term<'a>,
) -> Term<'a> {
    let res = decode_orientation_tuple(frame_term, et_term, rot_term, rate_term)
        .and_then(|o| moon_pa_to_me_orientation(&o))
        .map(|o| encode_orientation(env, o));
    bf_result(env, res)
}

#[rustler::nif]
fn body_frames_moon_me_to_pa_orientation<'a>(
    env: Env<'a>,
    frame_term: Term<'a>,
    et_term: Term<'a>,
    rot_term: Term<'a>,
    rate_term: Term<'a>,
) -> Term<'a> {
    let res = decode_orientation_tuple(frame_term, et_term, rot_term, rate_term)
        .and_then(|o| moon_me_to_pa_orientation(&o))
        .map(|o| encode_orientation(env, o));
    bf_result(env, res)
}

#[rustler::nif]
fn body_frames_moon_pa_orientation_from_pck<'a>(
    env: Env<'a>,
    handle: ResourceArc<BinaryPckResource>,
    series_atom: Atom,
    epoch_term: Term<'a>,
) -> Term<'a> {
    let res = (|| {
        let series = moon_series_from_atom(series_atom).ok_or(PckError::InvalidField {
            field: "series",
            value: 0,
        })?;
        let et = decode_pck_epoch_et_tdb_s(epoch_term)?;
        moon_pa_orientation_from_pck(&handle.pck, series, et).map(|o| encode_orientation(env, o))
    })();
    pck_result(env, res)
}

#[rustler::nif]
fn body_frames_moon_me_orientation_from_pck<'a>(
    env: Env<'a>,
    handle: ResourceArc<BinaryPckResource>,
    series_atom: Atom,
    epoch_term: Term<'a>,
) -> Term<'a> {
    let res = (|| {
        let series = moon_series_from_atom(series_atom).ok_or(PckError::InvalidField {
            field: "series",
            value: 0,
        })?;
        let et = decode_pck_epoch_et_tdb_s(epoch_term)?;
        moon_me_orientation_from_pck(&handle.pck, series, et).map(|o| encode_orientation(env, o))
    })();
    pck_result(env, res)
}

#[rustler::nif]
fn body_frames_moon_pa_orientation_from_kernels<'a>(
    env: Env<'a>,
    handle: ResourceArc<BinaryPckKernelsResource>,
    series_atom: Atom,
    epoch_term: Term<'a>,
) -> Term<'a> {
    let res = (|| {
        let series = moon_series_from_atom(series_atom).ok_or(PckError::InvalidField {
            field: "series",
            value: 0,
        })?;
        let et = decode_pck_epoch_et_tdb_s(epoch_term)?;
        moon_pa_orientation_from_kernels(&handle.kernels, series, et)
            .map(|o| encode_orientation(env, o))
    })();
    pck_result(env, res)
}

#[rustler::nif]
fn body_frames_moon_me_orientation_from_kernels<'a>(
    env: Env<'a>,
    handle: ResourceArc<BinaryPckKernelsResource>,
    series_atom: Atom,
    epoch_term: Term<'a>,
) -> Term<'a> {
    let res = (|| {
        let series = moon_series_from_atom(series_atom).ok_or(PckError::InvalidField {
            field: "series",
            value: 0,
        })?;
        let et = decode_pck_epoch_et_tdb_s(epoch_term)?;
        moon_me_orientation_from_kernels(&handle.kernels, series, et)
            .map(|o| encode_orientation(env, o))
    })();
    pck_result(env, res)
}

// ── Ellipsoid geometry ────────────────────────────────────────────────────────

#[rustler::nif]
fn body_frames_ellipsoid_triaxial<'a>(
    env: Env<'a>,
    a_term: Term<'a>,
    b_term: Term<'a>,
    c_term: Term<'a>,
) -> Term<'a> {
    let res = decode_ellipsoid_tuple(a_term, b_term, c_term).map(encode_ellipsoid);
    bf_result(env, res)
}

#[rustler::nif]
fn body_frames_ellipsoid_sphere<'a>(env: Env<'a>, r_term: Term<'a>) -> Term<'a> {
    let res = decode_f64_field(r_term, "radius_km")
        .and_then(BodyEllipsoid::sphere)
        .map(encode_ellipsoid);
    bf_result(env, res)
}

#[rustler::nif]
fn body_frames_ellipsoid_oblate<'a>(
    env: Env<'a>,
    eq_term: Term<'a>,
    polar_term: Term<'a>,
) -> Term<'a> {
    let res = (|| {
        let eq = decode_f64_field(eq_term, "equatorial_radius_km")?;
        let polar = decode_f64_field(polar_term, "polar_radius_km")?;
        BodyEllipsoid::oblate(eq, polar).map(encode_ellipsoid)
    })();
    bf_result(env, res)
}

#[rustler::nif]
fn body_frames_ellipsoid_from_flattening<'a>(
    env: Env<'a>,
    eq_term: Term<'a>,
    flat_term: Term<'a>,
) -> Term<'a> {
    let res = (|| {
        let eq = decode_f64_field(eq_term, "equatorial_radius_km")?;
        let f = decode_f64_field(flat_term, "flattening")?;
        BodyEllipsoid::from_flattening(eq, f).map(encode_ellipsoid)
    })();
    bf_result(env, res)
}

#[rustler::nif]
fn body_frames_ellipsoid_from_iau_body<'a>(env: Env<'a>, body_label: Term<'a>) -> Term<'a> {
    let res = decode_iau_body_label(body_label)
        .map(|b| encode_ellipsoid(BodyEllipsoid::from_iau_body(b)));
    bf_result(env, res)
}

#[rustler::nif]
fn body_frames_ellipsoid_is_biaxial<'a>(
    env: Env<'a>,
    a_term: Term<'a>,
    b_term: Term<'a>,
    c_term: Term<'a>,
) -> Term<'a> {
    let res = decode_ellipsoid_tuple(a_term, b_term, c_term).map(|e| e.is_biaxial());
    bf_result(env, res)
}

#[rustler::nif]
fn body_frames_ellipsoid_flattening<'a>(
    env: Env<'a>,
    a_term: Term<'a>,
    b_term: Term<'a>,
    c_term: Term<'a>,
) -> Term<'a> {
    let res =
        decode_ellipsoid_tuple(a_term, b_term, c_term).and_then(|e| finite_bf_f64(e.flattening()));
    bf_result(env, res)
}

#[rustler::nif]
fn body_frames_ellipsoid_surface_normal<'a>(
    env: Env<'a>,
    a_term: Term<'a>,
    b_term: Term<'a>,
    c_term: Term<'a>,
    pt_term: Term<'a>,
) -> Term<'a> {
    let res = (|| {
        let e = decode_ellipsoid_tuple(a_term, b_term, c_term)?;
        let pt = decode_vec3_field(pt_term, "surface_point_km")?;
        e.surface_normal(pt).map(vec3_to_tuple)
    })();
    bf_result(env, res)
}

#[rustler::nif]
fn body_frames_ellipsoid_nearest_point<'a>(
    env: Env<'a>,
    a_term: Term<'a>,
    b_term: Term<'a>,
    c_term: Term<'a>,
    pt_term: Term<'a>,
) -> Term<'a> {
    let res = (|| {
        let e = decode_ellipsoid_tuple(a_term, b_term, c_term)?;
        let pt = decode_vec3_field(pt_term, "point_km")?;
        e.nearest_point(pt).map(|(p, alt)| (vec3_to_tuple(p), alt))
    })();
    bf_result(env, res)
}

#[rustler::nif]
fn body_frames_ellipsoid_surface_point_at_direction<'a>(
    env: Env<'a>,
    a_term: Term<'a>,
    b_term: Term<'a>,
    c_term: Term<'a>,
    dir_term: Term<'a>,
) -> Term<'a> {
    let res = (|| {
        let e = decode_ellipsoid_tuple(a_term, b_term, c_term)?;
        let dir = decode_vec3_field(dir_term, "direction_km")?;
        e.surface_point_at_direction(dir).map(vec3_to_tuple)
    })();
    bf_result(env, res)
}

#[rustler::nif]
fn body_frames_ellipsoid_surface_intercept<'a>(
    env: Env<'a>,
    a_term: Term<'a>,
    b_term: Term<'a>,
    c_term: Term<'a>,
    origin_term: Term<'a>,
    dir_term: Term<'a>,
) -> Term<'a> {
    let res = (|| {
        let e = decode_ellipsoid_tuple(a_term, b_term, c_term)?;
        let origin = decode_vec3_field(origin_term, "origin_km")?;
        let dir = decode_vec3_field(dir_term, "direction_km")?;
        e.surface_intercept(origin, dir)
            .map(|opt| opt.map(vec3_to_tuple))
    })();
    bf_result(env, res)
}

// ── Planetocentric & planetographic coordinates ───────────────────────────────

#[rustler::nif]
fn body_frames_planetocentric_from_radians<'a>(
    env: Env<'a>,
    lon_term: Term<'a>,
    lat_term: Term<'a>,
    r_term: Term<'a>,
) -> Term<'a> {
    let res = (|| {
        let lon = decode_f64_field(lon_term, "longitude_east_rad")?;
        let lat = decode_f64_field(lat_term, "latitude_rad")?;
        let r = decode_f64_field(r_term, "radius_km")?;
        let p = PlanetocentricPosition::from_radians(lon, lat, r)?;
        Ok(PlanetocentricPositionTerm {
            longitude_east_rad: p.longitude_east_rad,
            latitude_rad: p.latitude_rad,
            radius_km: p.radius_km,
        })
    })();
    bf_result(env, res)
}

#[rustler::nif]
fn body_frames_planetocentric_from_degrees<'a>(
    env: Env<'a>,
    lon_term: Term<'a>,
    lat_term: Term<'a>,
    r_term: Term<'a>,
) -> Term<'a> {
    let res = (|| {
        let lon = decode_f64_field(lon_term, "longitude_east_deg")?;
        let lat = decode_f64_field(lat_term, "latitude_deg")?;
        let r = decode_f64_field(r_term, "radius_km")?;
        let p = PlanetocentricPosition::from_degrees(lon, lat, r)?;
        Ok(PlanetocentricPositionTerm {
            longitude_east_rad: p.longitude_east_rad,
            latitude_rad: p.latitude_rad,
            radius_km: p.radius_km,
        })
    })();
    bf_result(env, res)
}

#[rustler::nif]
fn body_frames_planetocentric_longitude_east_deg<'a>(
    env: Env<'a>,
    lon_term: Term<'a>,
    lat_term: Term<'a>,
    r_term: Term<'a>,
) -> Term<'a> {
    let res = (|| {
        let lon = decode_f64_field(lon_term, "longitude_east_rad")?;
        let lat = decode_f64_field(lat_term, "latitude_rad")?;
        let r = decode_f64_field(r_term, "radius_km")?;
        let p = PlanetocentricPosition::from_radians(lon, lat, r)?;
        finite_bf_f64(p.longitude_east_deg())
    })();
    bf_result(env, res)
}

#[rustler::nif]
fn body_frames_planetocentric_latitude_deg<'a>(
    env: Env<'a>,
    lon_term: Term<'a>,
    lat_term: Term<'a>,
    r_term: Term<'a>,
) -> Term<'a> {
    let res = (|| {
        let lon = decode_f64_field(lon_term, "longitude_east_rad")?;
        let lat = decode_f64_field(lat_term, "latitude_rad")?;
        let r = decode_f64_field(r_term, "radius_km")?;
        let p = PlanetocentricPosition::from_radians(lon, lat, r)?;
        finite_bf_f64(p.latitude_deg())
    })();
    bf_result(env, res)
}

#[rustler::nif]
fn body_frames_planetographic_longitude_deg<'a>(
    env: Env<'a>,
    lon_term: Term<'a>,
    lat_term: Term<'a>,
    alt_term: Term<'a>,
    sense_atom: Atom,
) -> Term<'a> {
    let res = (|| {
        let lon = decode_f64_field(lon_term, "longitude_rad")?;
        let lat = decode_f64_field(lat_term, "latitude_rad")?;
        let alt = decode_f64_field(alt_term, "altitude_km")?;
        let sense = longitude_sense_from_atom(sense_atom).ok_or(BodyFrameError::InvalidInput {
            field: "longitude_sense",
            reason: "must be :east or :west",
        })?;
        let p = PlanetographicPosition::from_radians(lon, lat, alt, sense)?;
        finite_bf_f64(p.longitude_deg())
    })();
    bf_result(env, res)
}

#[rustler::nif]
fn body_frames_planetographic_latitude_deg<'a>(
    env: Env<'a>,
    lon_term: Term<'a>,
    lat_term: Term<'a>,
    alt_term: Term<'a>,
    sense_atom: Atom,
) -> Term<'a> {
    let res = (|| {
        let lon = decode_f64_field(lon_term, "longitude_rad")?;
        let lat = decode_f64_field(lat_term, "latitude_rad")?;
        let alt = decode_f64_field(alt_term, "altitude_km")?;
        let sense = longitude_sense_from_atom(sense_atom).ok_or(BodyFrameError::InvalidInput {
            field: "longitude_sense",
            reason: "must be :east or :west",
        })?;
        let p = PlanetographicPosition::from_radians(lon, lat, alt, sense)?;
        finite_bf_f64(p.latitude_deg())
    })();
    bf_result(env, res)
}

#[rustler::nif]
fn body_frames_planetocentric_to_body_fixed<'a>(
    env: Env<'a>,
    frame_term: Term<'a>,
    lon_term: Term<'a>,
    lat_term: Term<'a>,
    r_term: Term<'a>,
) -> Term<'a> {
    let res = (|| {
        let frame = decode_frame(frame_term)?;
        let lon = decode_f64_field(lon_term, "longitude_east_rad")?;
        let lat = decode_f64_field(lat_term, "latitude_rad")?;
        let r = decode_f64_field(r_term, "radius_km")?;
        let coords = PlanetocentricPosition::from_radians(lon, lat, r)?;
        planetocentric_to_body_fixed(frame, coords).map(|p| encode_fixed_pos(env, p))
    })();
    bf_result(env, res)
}

#[rustler::nif]
fn body_frames_body_fixed_to_planetocentric<'a>(
    env: Env<'a>,
    frame_term: Term<'a>,
    pos_term: Term<'a>,
) -> Term<'a> {
    let res = (|| {
        let pos = decode_fixed_pos_unchecked(frame_term, pos_term)?;
        let p = body_fixed_to_planetocentric(pos)?;
        Ok(PlanetocentricPositionTerm {
            longitude_east_rad: p.longitude_east_rad,
            latitude_rad: p.latitude_rad,
            radius_km: p.radius_km,
        })
    })();
    bf_result(env, res)
}

#[rustler::nif]
#[allow(clippy::too_many_arguments)]
fn body_frames_planetocentric_surface_to_body_fixed<'a>(
    env: Env<'a>,
    frame_term: Term<'a>,
    a_term: Term<'a>,
    b_term: Term<'a>,
    c_term: Term<'a>,
    lon_term: Term<'a>,
    lat_term: Term<'a>,
) -> Term<'a> {
    let res = (|| {
        let frame = decode_frame(frame_term)?;
        let e = decode_ellipsoid_tuple(a_term, b_term, c_term)?;
        let lon = decode_f64_field(lon_term, "longitude_east_rad")?;
        let lat = decode_f64_field(lat_term, "latitude_rad")?;
        planetocentric_surface_to_body_fixed(frame, e, lon, lat).map(|p| encode_fixed_pos(env, p))
    })();
    bf_result(env, res)
}

#[rustler::nif]
fn body_frames_planetographic_from_radians<'a>(
    env: Env<'a>,
    lon_term: Term<'a>,
    lat_term: Term<'a>,
    alt_term: Term<'a>,
    sense_atom: Atom,
) -> Term<'a> {
    let res = (|| {
        let lon = decode_f64_field(lon_term, "longitude_rad")?;
        let lat = decode_f64_field(lat_term, "latitude_rad")?;
        let alt = decode_f64_field(alt_term, "altitude_km")?;
        let sense = longitude_sense_from_atom(sense_atom).ok_or(BodyFrameError::InvalidInput {
            field: "longitude_sense",
            reason: "must be :east or :west",
        })?;
        let p = PlanetographicPosition::from_radians(lon, lat, alt, sense)?;
        Ok(PlanetographicPositionTerm {
            longitude_rad: p.longitude_rad,
            latitude_rad: p.latitude_rad,
            altitude_km: p.altitude_km,
            longitude_sense: longitude_sense_atom(p.longitude_sense),
        })
    })();
    bf_result(env, res)
}

#[rustler::nif]
fn body_frames_planetographic_from_degrees<'a>(
    env: Env<'a>,
    lon_term: Term<'a>,
    lat_term: Term<'a>,
    alt_term: Term<'a>,
    sense_atom: Atom,
) -> Term<'a> {
    let res = (|| {
        let lon = decode_f64_field(lon_term, "longitude_deg")?;
        let lat = decode_f64_field(lat_term, "latitude_deg")?;
        let alt = decode_f64_field(alt_term, "altitude_km")?;
        let sense = longitude_sense_from_atom(sense_atom).ok_or(BodyFrameError::InvalidInput {
            field: "longitude_sense",
            reason: "must be :east or :west",
        })?;
        let p = PlanetographicPosition::from_degrees(lon, lat, alt, sense)?;
        Ok(PlanetographicPositionTerm {
            longitude_rad: p.longitude_rad,
            latitude_rad: p.latitude_rad,
            altitude_km: p.altitude_km,
            longitude_sense: longitude_sense_atom(p.longitude_sense),
        })
    })();
    bf_result(env, res)
}

#[rustler::nif]
#[allow(clippy::too_many_arguments)]
fn body_frames_planetographic_to_body_fixed<'a>(
    env: Env<'a>,
    frame_term: Term<'a>,
    a_term: Term<'a>,
    b_term: Term<'a>,
    c_term: Term<'a>,
    lon_term: Term<'a>,
    lat_term: Term<'a>,
    alt_term: Term<'a>,
    sense_atom: Atom,
) -> Term<'a> {
    let res = (|| {
        let frame = decode_frame(frame_term)?;
        let e = decode_ellipsoid_tuple(a_term, b_term, c_term)?;
        let lon = decode_f64_field(lon_term, "longitude_rad")?;
        let lat = decode_f64_field(lat_term, "latitude_rad")?;
        let alt = decode_f64_field(alt_term, "altitude_km")?;
        let sense = longitude_sense_from_atom(sense_atom).ok_or(BodyFrameError::InvalidInput {
            field: "longitude_sense",
            reason: "must be :east or :west",
        })?;
        let coords = PlanetographicPosition::from_radians(lon, lat, alt, sense)?;
        planetographic_to_body_fixed(frame, e, coords).map(|p| encode_fixed_pos(env, p))
    })();
    bf_result(env, res)
}

#[rustler::nif]
#[allow(clippy::too_many_arguments)]
fn body_frames_body_fixed_to_planetographic<'a>(
    env: Env<'a>,
    frame_term: Term<'a>,
    pos_term: Term<'a>,
    a_term: Term<'a>,
    b_term: Term<'a>,
    c_term: Term<'a>,
    sense_atom: Atom,
) -> Term<'a> {
    let res = (|| {
        let pos = decode_fixed_pos_unchecked(frame_term, pos_term)?;
        let e = decode_ellipsoid_tuple(a_term, b_term, c_term)?;
        let sense = longitude_sense_from_atom(sense_atom).ok_or(BodyFrameError::InvalidInput {
            field: "longitude_sense",
            reason: "must be :east or :west",
        })?;
        let p = body_fixed_to_planetographic(pos, e, sense)?;
        Ok(PlanetographicPositionTerm {
            longitude_rad: p.longitude_rad,
            latitude_rad: p.latitude_rad,
            altitude_km: p.altitude_km,
            longitude_sense: longitude_sense_atom(p.longitude_sense),
        })
    })();
    bf_result(env, res)
}

// ── Sub-observer point & illumination angles ──────────────────────────────────

#[rustler::nif]
#[allow(clippy::too_many_arguments)]
fn body_frames_sub_observer_point<'a>(
    env: Env<'a>,
    a_term: Term<'a>,
    b_term: Term<'a>,
    c_term: Term<'a>,
    obs_frame_term: Term<'a>,
    obs_pos_term: Term<'a>,
    method_atom: Atom,
) -> Term<'a> {
    let res = (|| {
        let e = decode_ellipsoid_tuple(a_term, b_term, c_term)?;
        let obs = decode_fixed_pos_unchecked(obs_frame_term, obs_pos_term)?;
        let method =
            sub_point_method_from_atom(method_atom).ok_or(BodyFrameError::InvalidInput {
                field: "method",
                reason: "must be :near_point or :intercept",
            })?;
        let SubPointResult {
            surface_point,
            observer_to_surface_km,
            range_km,
            altitude_km,
            surface_normal,
            ..
        } = sub_observer_point_on_body(e, obs, method)?;
        Ok(SubPointResultTerm {
            surface_point: encode_fixed_pos(env, surface_point),
            observer_to_surface_km: vec3_to_tuple(observer_to_surface_km),
            range_km,
            altitude_km,
            surface_normal: vec3_to_tuple(surface_normal),
        })
    })();
    bf_result(env, res)
}

#[rustler::nif]
#[allow(clippy::too_many_arguments)]
fn body_frames_surface_illumination_angles<'a>(
    env: Env<'a>,
    a_term: Term<'a>,
    b_term: Term<'a>,
    c_term: Term<'a>,
    surf_frame_term: Term<'a>,
    surf_pos_term: Term<'a>,
    obs_frame_term: Term<'a>,
    obs_pos_term: Term<'a>,
    illum_frame_term: Term<'a>,
    illum_pos_term: Term<'a>,
) -> Term<'a> {
    let res = (|| {
        let e = decode_ellipsoid_tuple(a_term, b_term, c_term)?;
        let surf = decode_fixed_pos_unchecked(surf_frame_term, surf_pos_term)?;
        let obs = decode_fixed_pos_unchecked(obs_frame_term, obs_pos_term)?;
        let illum = decode_fixed_pos_unchecked(illum_frame_term, illum_pos_term)?;
        let IlluminationAngles {
            phase_rad,
            incidence_rad,
            emission_rad,
            ..
        } = surface_illumination_angles(e, surf, obs, illum)?;
        Ok(IlluminationAnglesTerm {
            phase_rad,
            incidence_rad,
            emission_rad,
        })
    })();
    bf_result(env, res)
}

fn decode_illumination_angles(
    phase_term: Term<'_>,
    inc_term: Term<'_>,
    em_term: Term<'_>,
) -> Result<IlluminationAngles, BodyFrameError> {
    let phase_rad = decode_f64_field(phase_term, "phase_rad")?;
    let incidence_rad = decode_f64_field(inc_term, "incidence_rad")?;
    let emission_rad = decode_f64_field(em_term, "emission_rad")?;
    if !phase_rad.is_finite() || !incidence_rad.is_finite() || !emission_rad.is_finite() {
        return Err(BodyFrameError::InvalidInput {
            field: "angles",
            reason: "must be finite",
        });
    }
    // Build via an exact canonical surface_illumination_angles then assign fields
    // so the exact core `cspice_dpr()` degree conversion methods are exercised.
    let moon = BodyEllipsoid::from_iau_body(IauBody::Moon);
    let sp = BodyFixedPositionKm::new(IauBody::Moon.frame(), [1737.4, 0.0, 0.0])?;
    let obs = BodyFixedPositionKm::new(IauBody::Moon.frame(), [2737.4, 0.0, 0.0])?;
    let mut angles = surface_illumination_angles(moon, sp, obs, obs)?;
    angles.phase_rad = phase_rad;
    angles.incidence_rad = incidence_rad;
    angles.emission_rad = emission_rad;
    Ok(angles)
}

#[rustler::nif]
fn body_frames_illumination_phase_deg<'a>(
    env: Env<'a>,
    phase_term: Term<'a>,
    inc_term: Term<'a>,
    em_term: Term<'a>,
) -> Term<'a> {
    let res = decode_illumination_angles(phase_term, inc_term, em_term)
        .and_then(|angles| finite_bf_f64(angles.phase_deg()));
    bf_result(env, res)
}

#[rustler::nif]
fn body_frames_illumination_incidence_deg<'a>(
    env: Env<'a>,
    phase_term: Term<'a>,
    inc_term: Term<'a>,
    em_term: Term<'a>,
) -> Term<'a> {
    let res = decode_illumination_angles(phase_term, inc_term, em_term)
        .and_then(|angles| finite_bf_f64(angles.incidence_deg()));
    bf_result(env, res)
}

#[rustler::nif]
fn body_frames_illumination_emission_deg<'a>(
    env: Env<'a>,
    phase_term: Term<'a>,
    inc_term: Term<'a>,
    em_term: Term<'a>,
) -> Term<'a> {
    let res = decode_illumination_angles(phase_term, inc_term, em_term)
        .and_then(|angles| finite_bf_f64(angles.emission_deg()));
    bf_result(env, res)
}

#[rustler::nif]
fn body_frames_illumination_illuminator_elevation_deg<'a>(
    env: Env<'a>,
    phase_term: Term<'a>,
    inc_term: Term<'a>,
    em_term: Term<'a>,
) -> Term<'a> {
    let res = decode_illumination_angles(phase_term, inc_term, em_term)
        .and_then(|angles| finite_bf_f64(angles.illuminator_elevation_deg()));
    bf_result(env, res)
}

// ── Surface observer & topocentric observation ────────────────────────────────

#[rustler::nif]
fn body_frames_observer_from_body_fixed<'a>(
    env: Env<'a>,
    frame_term: Term<'a>,
    pos_term: Term<'a>,
    a_term: Term<'a>,
    b_term: Term<'a>,
    c_term: Term<'a>,
) -> Term<'a> {
    let res = decode_observer_parts(frame_term, (a_term, b_term, c_term), pos_term)
        .map(|obs| encode_observer(env, obs));
    bf_result(env, res)
}

#[rustler::nif]
#[allow(clippy::too_many_arguments)]
fn body_frames_observer_from_planetographic<'a>(
    env: Env<'a>,
    frame_term: Term<'a>,
    a_term: Term<'a>,
    b_term: Term<'a>,
    c_term: Term<'a>,
    lon_term: Term<'a>,
    lat_term: Term<'a>,
    alt_term: Term<'a>,
    sense_atom: Atom,
) -> Term<'a> {
    let res = (|| {
        let frame = decode_frame(frame_term)?;
        let e = decode_ellipsoid_tuple(a_term, b_term, c_term)?;
        let lon = decode_f64_field(lon_term, "longitude_rad")?;
        let lat = decode_f64_field(lat_term, "latitude_rad")?;
        let alt = decode_f64_field(alt_term, "altitude_km")?;
        let sense = longitude_sense_from_atom(sense_atom).ok_or(BodyFrameError::InvalidInput {
            field: "longitude_sense",
            reason: "must be :east or :west",
        })?;
        let coords = PlanetographicPosition::from_radians(lon, lat, alt, sense)?;
        BodySurfaceObserver::from_planetographic(frame, e, coords)
            .map(|obs| encode_observer(env, obs))
    })();
    bf_result(env, res)
}

#[rustler::nif]
#[allow(clippy::too_many_arguments)]
fn body_frames_observer_from_planetocentric<'a>(
    env: Env<'a>,
    frame_term: Term<'a>,
    a_term: Term<'a>,
    b_term: Term<'a>,
    c_term: Term<'a>,
    lon_term: Term<'a>,
    lat_term: Term<'a>,
    r_term: Term<'a>,
) -> Term<'a> {
    let res = (|| {
        let frame = decode_frame(frame_term)?;
        let e = decode_ellipsoid_tuple(a_term, b_term, c_term)?;
        let lon = decode_f64_field(lon_term, "longitude_east_rad")?;
        let lat = decode_f64_field(lat_term, "latitude_rad")?;
        let r = decode_f64_field(r_term, "radius_km")?;
        let coords = PlanetocentricPosition::from_radians(lon, lat, r)?;
        BodySurfaceObserver::from_planetocentric(frame, e, coords)
            .map(|obs| encode_observer(env, obs))
    })();
    bf_result(env, res)
}

#[rustler::nif]
fn body_frames_observer_surface_normal<'a>(
    env: Env<'a>,
    frame_term: Term<'a>,
    a_term: Term<'a>,
    b_term: Term<'a>,
    c_term: Term<'a>,
    pos_term: Term<'a>,
) -> Term<'a> {
    let res = decode_observer_parts(frame_term, (a_term, b_term, c_term), pos_term)
        .and_then(|obs| obs.surface_normal())
        .map(vec3_to_tuple);
    bf_result(env, res)
}

#[rustler::nif]
fn body_frames_observer_local_enu_basis<'a>(
    env: Env<'a>,
    frame_term: Term<'a>,
    a_term: Term<'a>,
    b_term: Term<'a>,
    c_term: Term<'a>,
    pos_term: Term<'a>,
) -> Term<'a> {
    let res = decode_observer_parts(frame_term, (a_term, b_term, c_term), pos_term)
        .and_then(|obs| obs.local_enu_basis())
        .map(
            |LocalEnuBasis {
                 east, north, up, ..
             }| LocalEnuBasisTerm {
                east: vec3_to_tuple(east),
                north: vec3_to_tuple(north),
                up: vec3_to_tuple(up),
            },
        );
    bf_result(env, res)
}

#[rustler::nif]
#[allow(clippy::too_many_arguments)]
fn body_frames_observer_look_angle<'a>(
    env: Env<'a>,
    frame_term: Term<'a>,
    a_term: Term<'a>,
    b_term: Term<'a>,
    c_term: Term<'a>,
    pos_term: Term<'a>,
    target_frame_term: Term<'a>,
    target_pos_term: Term<'a>,
) -> Term<'a> {
    let res = (|| {
        let obs = decode_observer_parts(frame_term, (a_term, b_term, c_term), pos_term)?;
        let target = decode_fixed_pos_unchecked(target_frame_term, target_pos_term)?;
        obs.look_angle_from_body_fixed(target)
            .map(encode_look_angle)
    })();
    bf_result(env, res)
}

#[rustler::nif(schedule = "DirtyCpu")]
#[allow(clippy::too_many_arguments)]
fn body_frames_observe_from_body_surface<'a>(
    env: Env<'a>,
    obs_frame_term: Term<'a>,
    a_term: Term<'a>,
    b_term: Term<'a>,
    c_term: Term<'a>,
    obs_pos_term: Term<'a>,
    orient_frame_term: Term<'a>,
    et_term: Term<'a>,
    rot_term: Term<'a>,
    rate_term: Term<'a>,
    target_term: Term<'a>,
    light_time: bool,
    deflection: bool,
    aberration: bool,
) -> NifResult<Term<'a>> {
    let options = BodyObserveOptions::default()
        .with_light_time(light_time)
        .with_deflection(deflection)
        .with_aberration(aberration);

    let res: Result<BodySurfaceObservationTerm, BodyObserveError> = (|| {
        let observer =
            decode_observer_parts(obs_frame_term, (a_term, b_term, c_term), obs_pos_term)
                .map_err(BodyObserveError::BodyFrame)?;
        let orientation = decode_orientation_tuple(orient_frame_term, et_term, rot_term, rate_term)
            .map_err(BodyObserveError::BodyFrame)?;

        if let Ok((tag, kernel, naif_id)) =
            target_term.decode::<(Atom, ResourceArc<SpkResource>, i32)>()
        {
            if tag == atoms::spk() {
                let obs = observe_from_body_surface(
                    &observer,
                    &orientation,
                    BodyTarget::Spk {
                        kernel: &kernel.spk,
                        naif_id,
                    },
                    options,
                )?;
                return Ok(encode_observation(env, obs));
            }
        }

        if let Ok((tag, kernels_vec, naif_id)) =
            target_term.decode::<(Atom, Vec<ResourceArc<SpkResource>>, i32)>()
        {
            if tag == atoms::spk_kernels() {
                let mut pool = SpkKernels::new();
                for k in kernels_vec {
                    pool.push(k.spk.clone());
                }
                let obs = observe_from_body_surface(
                    &observer,
                    &orientation,
                    BodyTarget::SpkKernels {
                        kernels: &pool,
                        naif_id,
                    },
                    options,
                )?;
                return Ok(encode_observation(env, obs));
            }
        }

        if let Ok((tag, kernel, pos_t, vel_t)) =
            target_term.decode::<(Atom, ResourceArc<SpkResource>, Term<'_>, Term<'_>)>()
        {
            if tag == atoms::barycentric_state() {
                let position_km =
                    decode_vec3_field(pos_t, "position_km").map_err(BodyObserveError::BodyFrame)?;
                let velocity_km_s = decode_vec3_field(vel_t, "velocity_km_s")
                    .map_err(BodyObserveError::BodyFrame)?;
                let obs = observe_from_body_surface(
                    &observer,
                    &orientation,
                    BodyTarget::BarycentricState {
                        kernel: &kernel.spk,
                        position_km,
                        velocity_km_s,
                    },
                    options,
                )?;
                return Ok(encode_observation(env, obs));
            }
        }

        if let Ok((tag, ob_p, ob_v, t_p, t_v, sun_term)) =
            target_term.decode::<(Atom, Term<'_>, Term<'_>, Term<'_>, Term<'_>, Term<'_>)>()
        {
            if tag == atoms::direct_barycentric_states() {
                let observer_body_position_km =
                    decode_vec3_field(ob_p, "observer_body_position_km")
                        .map_err(BodyObserveError::BodyFrame)?;
                let observer_body_velocity_km_s =
                    decode_vec3_field(ob_v, "observer_body_velocity_km_s")
                        .map_err(BodyObserveError::BodyFrame)?;
                let target_position_km = decode_vec3_field(t_p, "target_position_km")
                    .map_err(BodyObserveError::BodyFrame)?;
                let target_velocity_km_s = decode_vec3_field(t_v, "target_velocity_km_s")
                    .map_err(BodyObserveError::BodyFrame)?;
                let sun_position_km = if rustler::types::atom::nil() == sun_term {
                    None
                } else {
                    Some(
                        decode_vec3_field(sun_term, "sun_position_km")
                            .map_err(BodyObserveError::BodyFrame)?,
                    )
                };
                let obs = observe_from_body_surface(
                    &observer,
                    &orientation,
                    BodyTarget::DirectBarycentricStates {
                        observer_body_position_km,
                        observer_body_velocity_km_s,
                        target_position_km,
                        target_velocity_km_s,
                        sun_position_km,
                    },
                    options,
                )?;
                return Ok(encode_observation(env, obs));
            }
        }

        Err(BodyObserveError::BodyFrame(BodyFrameError::InvalidInput {
            field: "target",
            reason: "invalid BodyTarget specification",
        }))
    })();

    Ok(obs_result(env, res))
}

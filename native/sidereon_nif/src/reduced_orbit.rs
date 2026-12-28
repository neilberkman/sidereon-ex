//! Rustler boundary for the `sidereon-core` compact mean-element model.
//!
//! Pure glue: it decodes Erlang terms, calls the `sidereon_core::orbit`
//! public APIs, and encodes the results back. No fitting, element, or frame math
//! lives here; those belong to the crate. The fitted elements are a small flat
//! value (not a resource handle), so they travel back and forth as plain tuples;
//! the Elixir layer owns persistence (`to_map`/`from_map`).

use rustler::{Encoder, Env, Error, NifMap, NifResult, ResourceArc, Term};
use sidereon_core::astro::math::least_squares::{NetlibNumerics, SolveError, SolveOptions};
use sidereon_core::astro::sgp4::Satellite;
use sidereon_core::astro::time::model::TimeScale;
use sidereon_core::astro::time::{DegradeReason, Validated};
use sidereon_core::orbit::{
    self as ro, CalendarEpoch, DriftReport, EcefSample, Elements, FitStats, Frame, Model,
    PiecewiseOrbit, PiecewiseOrbitError, PiecewiseOrbitSourceFitOptions, PiecewiseSegment,
    ReducedOrbit, ReducedOrbitError, ReducedOrbitSource, ReducedOrbitSourceDrift,
    ReducedOrbitSourceDriftOptions, ReducedOrbitSourceError, ReducedOrbitSourceFitOptions,
    ReducedOrbitSourceSampling, ReducedOrbitSourceStepError, DEFAULT_MAX_SOURCE_STEPS,
};
use sidereon_core::GnssSatelliteId;

use crate::ppp_corrections::validity_mode;
use crate::sp3::Sp3Resource;
use crate::ssr_bias_exclusion::DegradeReasonTerm;

/// Map a time-scale abbreviation onto the core [`TimeScale`]. The epochs the
/// model carries (samples, t0, queries) are all interpreted in this scale.
fn scale_from_str(s: &str) -> NifResult<TimeScale> {
    crate::time::parse_time_scale_all(s)
        .ok_or_else(|| Error::Term(Box::new(format!("unknown time scale {s:?}"))))
}

mod atoms {
    rustler::atoms! {
        ok,
        error,
        too_few_samples,
        invalid_window,
        invalid_cadence,
        no_instant,
        invalid_satellite,
        no_position,
        propagate,
        frame_transform,
        singular,
        singular_jacobian,
        singular_plane_fit,
        raan_ambiguous,
        fit_did_not_converge,
        invalid_segment,
        out_of_range,
        circular_secular,
        eccentric_secular,
        unsupported_model,
        invalid_input,
    }
}

/// Map a model atom string onto the core [`Model`].
fn model_from_str(s: &str) -> Result<Model, &str> {
    match s {
        "circular_secular" => Ok(Model::CircularSecular),
        "eccentric_secular" => Ok(Model::EccentricSecular),
        _ => Err(s),
    }
}

type DateTuple = (i32, i32, i32);
type TimeTuple = (i32, i32, i32, i32);
type EpochTuple = (DateTuple, TimeTuple);
type Vec3 = (f64, f64, f64);

/// Decode an Elixir `{{y,m,d},{h,min,s,us}}` datetime tuple into a calendar
/// epoch (microseconds folded into fractional seconds).
fn cal_from_term(term: Term) -> NifResult<CalendarEpoch> {
    let (d, t): (DateTuple, TimeTuple) = term.decode()?;
    let second = t.2 as f64 + t.3 as f64 / 1_000_000.0;
    Ok(CalendarEpoch::new(d.0, d.1, d.2, t.0, t.1, second))
}

/// Decode the stored element floats plus the epoch tuple into [`Elements`].
///
/// The list length selects the model: eight floats is the circular model
/// (`[a_m, e, i, raan, raan_rate, raan_rate_j2, arg_lat, n]`); ten floats is the
/// eccentric evaluation model with `h` and `k` appended. The circular layout is unchanged,
/// so circular elements round-trip byte-for-byte.
fn elements_from_parts(epoch: Term, e: &[f64]) -> NifResult<Elements> {
    let (model, h, k, arg_perigee_rad) = match e.len() {
        8 => (Model::CircularSecular, 0.0, 0.0, 0.0),
        10 => {
            let h = e[8];
            let k = e[9];
            let omega = if (h * h + k * k) < 1.0e-24 {
                0.0
            } else {
                h.atan2(k)
            };
            (Model::EccentricSecular, h, k, omega)
        }
        _ => return Err(Error::Term(Box::new("expected 8 or 10 element values"))),
    };
    Ok(Elements {
        model,
        epoch: cal_from_term(epoch)?,
        a_m: e[0],
        e: e[1],
        i_rad: e[2],
        raan_rad: e[3],
        raan_rate_rad_s: e[4],
        raan_rate_j2_rad_s: e[5],
        arg_lat_rad: e[6],
        mean_motion_rad_s: e[7],
        h,
        k,
        arg_perigee_rad,
    })
}

fn frame_from_str(s: &str) -> NifResult<Frame> {
    match s {
        "gcrs" => Ok(Frame::Gcrs),
        "ecef" => Ok(Frame::Ecef),
        other => Err(Error::Term(Box::new(format!("unknown frame {other:?}")))),
    }
}

fn encode_error<'a>(env: Env<'a>, e: &ReducedOrbitError) -> Term<'a> {
    let reason = match e {
        ReducedOrbitError::TooFewSamples { got, required } => {
            (atoms::too_few_samples(), *got as i64, *required as i64).encode(env)
        }
        ReducedOrbitError::InvalidWindow => atoms::invalid_window().encode(env),
        ReducedOrbitError::SingularPlaneFit => atoms::singular_plane_fit().encode(env),
        ReducedOrbitError::RaanAmbiguous => atoms::raan_ambiguous().encode(env),
        // A rank-deficient refinement is surfaced as a non-convergent fit.
        ReducedOrbitError::Singular(_) | ReducedOrbitError::FitDidNotConverge => {
            atoms::fit_did_not_converge().encode(env)
        }
        // A non-finite or out-of-domain evaluation input.
        ReducedOrbitError::InvalidInput { .. } => atoms::invalid_input().encode(env),
        ReducedOrbitError::Ut1OutsideCoverage(reason) => {
            crate::errors::ut1_outside_coverage_term(env, *reason)
        }
    };
    (atoms::error(), reason).encode(env)
}

fn encode_gcrs_error<'a>(env: Env<'a>, error: &ReducedOrbitError) -> Term<'a> {
    let reason = match error {
        ReducedOrbitError::TooFewSamples { got, required } => {
            (atoms::too_few_samples(), got, required).encode(env)
        }
        ReducedOrbitError::InvalidWindow => atoms::invalid_window().encode(env),
        ReducedOrbitError::SingularPlaneFit => atoms::singular_plane_fit().encode(env),
        ReducedOrbitError::RaanAmbiguous => atoms::raan_ambiguous().encode(env),
        ReducedOrbitError::Singular(source) => {
            let detail = match source {
                SolveError::SingularJacobian => atoms::singular_jacobian().encode(env),
                SolveError::InvalidInput { field, reason } => {
                    (atoms::invalid_input(), field, reason).encode(env)
                }
            };
            (atoms::singular(), detail).encode(env)
        }
        ReducedOrbitError::FitDidNotConverge => atoms::fit_did_not_converge().encode(env),
        ReducedOrbitError::InvalidInput { field, reason } => {
            (atoms::invalid_input(), field, reason).encode(env)
        }
        ReducedOrbitError::Ut1OutsideCoverage(reason) => {
            crate::errors::ut1_outside_coverage_term(env, *reason)
        }
    };
    (atoms::error(), reason).encode(env)
}

fn encode_piecewise_error<'a>(env: Env<'a>, e: &PiecewiseOrbitError) -> Term<'a> {
    let reason = match e {
        PiecewiseOrbitError::InvalidSegment => atoms::invalid_segment().encode(env),
        PiecewiseOrbitError::OutOfRange => atoms::out_of_range().encode(env),
        PiecewiseOrbitError::TooFewSamples { got, required } => {
            (atoms::too_few_samples(), *got as i64, *required as i64).encode(env)
        }
        PiecewiseOrbitError::Reduced(e) => return encode_error(env, e),
    };
    (atoms::error(), reason).encode(env)
}

/// The departure of an evaluation from the UT1 table, `nil` inside it.
fn departure(degraded: Option<DegradeReason>) -> Option<DegradeReasonTerm> {
    degraded.map(DegradeReasonTerm::from)
}

/// The model with its elements, the epoch, the element values and the statistics.
type OrbitParts<'a> = (Term<'a>, EpochTuple, Vec<f64>, (f64, f64, i64));

fn encode_orbit_parts<'a>(env: Env<'a>, orbit: &ReducedOrbit) -> NifResult<OrbitParts<'a>> {
    let e = orbit.elements;
    let (model_atom, elements) = match e.model {
        Model::CircularSecular => (
            atoms::circular_secular().encode(env),
            vec![
                e.a_m,
                e.e,
                e.i_rad,
                e.raan_rad,
                e.raan_rate_rad_s,
                e.raan_rate_j2_rad_s,
                e.arg_lat_rad,
                e.mean_motion_rad_s,
            ],
        ),
        Model::EccentricSecular => (
            atoms::eccentric_secular().encode(env),
            vec![
                e.a_m,
                e.e,
                e.i_rad,
                e.raan_rad,
                e.raan_rate_rad_s,
                e.raan_rate_j2_rad_s,
                e.arg_lat_rad,
                e.mean_motion_rad_s,
                e.h,
                e.k,
                e.arg_perigee_rad,
            ],
        ),
    };
    let stats = (
        orbit.stats.rms_m,
        orbit.stats.max_m,
        orbit.stats.n_samples as i64,
    );
    Ok((model_atom, epoch_to_tuple(&e.epoch)?, elements, stats))
}

/// Fit the chosen model (`"circular_secular"` or `"eccentric_secular"`) to ECEF
/// samples.
///
/// `samples` is a list of `{ {{y,m,d},{h,min,s,us}}, x_m, y_m, z_m }`. On
/// success returns `{:ok, {model_atom, epoch_tuple, elements, {rms_m, max_m,
/// n_samples}}, degraded}` where `epoch_tuple` is the fitted reference epoch `t0` (the
/// earliest sample, chosen after ordering) and `elements` is
/// `[a_m, e, i, raan, raan_rate, raan_rate_j2, arg_lat, n]` for the circular
/// model, with `h, k, arg_perigee_rad` appended for the eccentric model. On a degenerate input or
/// an unknown model, `{:error, reason}`.
#[rustler::nif(schedule = "DirtyCpu")]
fn reduced_orbit_fit<'a>(
    env: Env<'a>,
    samples: Vec<(Term<'a>, f64, f64, f64)>,
    scale: String,
    model: String,
    validity: String,
) -> NifResult<Term<'a>> {
    let scale = scale_from_str(&scale)?;
    let model = match model_from_str(&model) {
        Ok(m) => m,
        Err(bad) => {
            let reason = (atoms::unsupported_model(), bad.to_string()).encode(env);
            return Ok((atoms::error(), reason).encode(env));
        }
    };
    let ecef = decode_samples(samples)?;
    let validity = validity_mode(&validity)?;

    match ro::fit_with_validity(&ecef, scale, model, validity) {
        Ok(fitted) => Ok((
            atoms::ok(),
            encode_orbit_parts(env, &fitted.value)?,
            departure(fitted.degraded),
        )
            .encode(env)),
        Err(e) => Ok(encode_error(env, &e)),
    }
}

fn decode_samples<'a>(samples: Vec<(Term<'a>, f64, f64, f64)>) -> NifResult<Vec<EcefSample>> {
    let mut ecef = Vec::with_capacity(samples.len());
    for (epoch, x_m, y_m, z_m) in samples {
        ecef.push(EcefSample::new(cal_from_term(epoch)?, x_m, y_m, z_m));
    }
    Ok(ecef)
}

type PiecewiseSegmentTerm<'a> = (Term<'a>, Term<'a>, Term<'a>, Vec<f64>);

fn piecewise_from_parts<'a>(
    window_start: Term<'a>,
    window_end: Term<'a>,
    segment_s: i64,
    segments: Vec<PiecewiseSegmentTerm<'a>>,
) -> NifResult<PiecewiseOrbit> {
    let mut decoded = Vec::with_capacity(segments.len());
    for (t0, t1, epoch, elements) in segments {
        let elements = elements_from_parts(epoch, &elements)?;
        decoded.push(PiecewiseSegment {
            t0: cal_from_term(t0)?,
            t1: cal_from_term(t1)?,
            orbit: ReducedOrbit {
                elements,
                stats: FitStats {
                    rms_m: 0.0,
                    max_m: 0.0,
                    n_samples: 0,
                },
            },
        });
    }
    let Some(first) = decoded.first() else {
        return Err(Error::Term(Box::new("empty piecewise model")));
    };
    Ok(PiecewiseOrbit {
        model: first.orbit.elements.model,
        t0: cal_from_term(window_start)?,
        t1: cal_from_term(window_end)?,
        segment_s,
        segments: decoded,
    })
}

/// Fit a piecewise reduced-orbit model over normalized ECEF samples.
#[rustler::nif(schedule = "DirtyCpu")]
#[allow(clippy::too_many_arguments)]
fn reduced_orbit_piecewise_fit<'a>(
    env: Env<'a>,
    samples: Vec<(Term<'a>, f64, f64, f64)>,
    scale: String,
    model: String,
    window_start: Term<'a>,
    window_end: Term<'a>,
    segment_s: i64,
    validity: String,
) -> NifResult<Term<'a>> {
    let scale = scale_from_str(&scale)?;
    let model = match model_from_str(&model) {
        Ok(m) => m,
        Err(bad) => {
            let reason = (atoms::unsupported_model(), bad.to_string()).encode(env);
            return Ok((atoms::error(), reason).encode(env));
        }
    };
    let samples = decode_samples(samples)?;
    let t0 = cal_from_term(window_start)?;
    let t1 = cal_from_term(window_end)?;

    match ro::fit_piecewise_with_validity(
        &samples,
        scale,
        model,
        t0,
        t1,
        segment_s,
        validity_mode(&validity)?,
    ) {
        Ok(fitted) => Ok((
            atoms::ok(),
            encode_piecewise(env, &fitted.value)?,
            departure(fitted.degraded),
        )
            .encode(env)),
        Err(e) => Ok(encode_piecewise_error(env, &e)),
    }
}

/// `{coverage_end, segment_s, segments}` of a fitted piecewise model.
fn encode_piecewise<'a>(env: Env<'a>, piecewise: &PiecewiseOrbit) -> NifResult<Term<'a>> {
    let segments: Vec<_> = piecewise
        .segments
        .iter()
        .map(|seg| {
            let (model_atom, epoch, elements, stats) = encode_orbit_parts(env, &seg.orbit)?;
            Ok((
                epoch_to_tuple(&seg.t0)?,
                epoch_to_tuple(&seg.t1)?,
                model_atom,
                epoch,
                elements,
                stats,
            ))
        })
        .collect::<NifResult<_>>()?;
    Ok((
        epoch_to_tuple(&piecewise.t1)?,
        piecewise.segment_s,
        segments,
    )
        .encode(env))
}

/// Encode a [`CalendarEpoch`] as the `{{y,m,d},{h,min,s,us}}` tuple the Elixir
/// layer reads, to the nearest microsecond. A second just below 60 is the next
/// minute.
fn epoch_to_tuple(cal: &CalendarEpoch) -> NifResult<EpochTuple> {
    crate::time::calendar_to_microseconds(
        (cal.year, cal.month, cal.day),
        (cal.hour, cal.minute, cal.second),
    )
    .map_err(crate::time::conversion_as_model_error)
    .map_err(crate::tropo::time_model_error_detail)
}

/// Evaluate the model position at `query` in `frame` (`"ecef"` or `"gcrs"`),
/// meters.
#[rustler::nif]
fn reduced_orbit_position<'a>(
    env: Env<'a>,
    epoch: Term<'a>,
    scale: String,
    elements: Vec<f64>,
    query: Term<'a>,
    frame: String,
    validity: String,
) -> NifResult<Term<'a>> {
    let e = elements_from_parts(epoch, &elements)?;
    let s = scale_from_str(&scale)?;
    let f = frame_from_str(&frame)?;
    let query = cal_from_term(query)?;
    match ro::position_with_validity(&e, query, s, f, validity_mode(&validity)?) {
        Ok(at) => {
            let [x, y, z] = at.value;
            Ok((atoms::ok(), (x, y, z), departure(at.degraded)).encode(env))
        }
        Err(e) => Ok(encode_error(env, &e)),
    }
}

/// Evaluate the model position and velocity at `query` in `frame`. Returns
/// `{:ok, {{x,y,z}_m, {vx,vy,vz}_m_s}, degraded}`.
#[rustler::nif]
fn reduced_orbit_position_velocity<'a>(
    env: Env<'a>,
    epoch: Term<'a>,
    scale: String,
    elements: Vec<f64>,
    query: Term<'a>,
    frame: String,
    validity: String,
) -> NifResult<Term<'a>> {
    let e = elements_from_parts(epoch, &elements)?;
    let s = scale_from_str(&scale)?;
    let f = frame_from_str(&frame)?;
    let query = cal_from_term(query)?;
    match ro::position_velocity_with_validity(&e, query, s, f, validity_mode(&validity)?) {
        Ok(at) => {
            let ([x, y, z], [vx, vy, vz]) = at.value;
            Ok((
                atoms::ok(),
                ((x, y, z), (vx, vy, vz)),
                departure(at.degraded),
            )
                .encode(env))
        }
        Err(e) => Ok(encode_error(env, &e)),
    }
}

/// Evaluate a piecewise model position at `query`.
#[rustler::nif]
#[allow(clippy::too_many_arguments)]
fn reduced_orbit_piecewise_position<'a>(
    env: Env<'a>,
    window_start: Term<'a>,
    window_end: Term<'a>,
    segment_s: i64,
    segments: Vec<PiecewiseSegmentTerm<'a>>,
    scale: String,
    query: Term<'a>,
    frame: String,
    validity: String,
) -> NifResult<Term<'a>> {
    let piecewise = piecewise_from_parts(window_start, window_end, segment_s, segments)?;
    let s = scale_from_str(&scale)?;
    let f = frame_from_str(&frame)?;
    let query = cal_from_term(query)?;
    match ro::piecewise_position_with_validity(&piecewise, query, s, f, validity_mode(&validity)?) {
        Ok(at) => {
            let [x, y, z] = at.value;
            Ok((atoms::ok(), (x, y, z), departure(at.degraded)).encode(env))
        }
        Err(e) => Ok(encode_piecewise_error(env, &e)),
    }
}

/// Select the piecewise segment index covering `query`.
#[rustler::nif]
fn reduced_orbit_piecewise_select_segment<'a>(
    env: Env<'a>,
    window_start: Term<'a>,
    window_end: Term<'a>,
    segment_s: i64,
    segments: Vec<PiecewiseSegmentTerm<'a>>,
    query: Term<'a>,
) -> NifResult<Term<'a>> {
    let piecewise = piecewise_from_parts(window_start, window_end, segment_s, segments)?;
    match ro::select_piecewise_segment(&piecewise, cal_from_term(query)?) {
        Ok(selected) => {
            let index = piecewise
                .segments
                .iter()
                .position(|candidate| core::ptr::eq(candidate, selected))
                .unwrap_or(0);
            Ok((atoms::ok(), index as i64).encode(env))
        }
        Err(e) => Ok(encode_piecewise_error(env, &e)),
    }
}

/// Evaluate a piecewise model position and velocity at `query`.
#[rustler::nif]
#[allow(clippy::too_many_arguments)]
fn reduced_orbit_piecewise_position_velocity<'a>(
    env: Env<'a>,
    window_start: Term<'a>,
    window_end: Term<'a>,
    segment_s: i64,
    segments: Vec<PiecewiseSegmentTerm<'a>>,
    scale: String,
    query: Term<'a>,
    frame: String,
    validity: String,
) -> NifResult<Term<'a>> {
    let piecewise = piecewise_from_parts(window_start, window_end, segment_s, segments)?;
    let s = scale_from_str(&scale)?;
    let f = frame_from_str(&frame)?;
    let query = cal_from_term(query)?;
    let validity = validity_mode(&validity)?;
    match ro::piecewise_position_velocity_with_validity(&piecewise, query, s, f, validity) {
        Ok(at) => {
            let ([x, y, z], [vx, vy, vz]) = at.value;
            Ok((
                atoms::ok(),
                ((x, y, z), (vx, vy, vz)),
                departure(at.degraded),
            )
                .encode(env))
        }
        Err(e) => Ok(encode_piecewise_error(env, &e)),
    }
}

/// `{[{epoch, error_m}], max_m, rms_m, threshold_index | nil}` of a drift, the
/// index that of the first sample whose error exceeds the threshold.
fn encode_drift<'a>(env: Env<'a>, report: &DriftReport) -> NifResult<Term<'a>> {
    let per_epoch: Vec<_> = report
        .per_epoch
        .iter()
        .map(|d| Ok((epoch_to_tuple(&d.epoch)?, d.error_m)))
        .collect::<NifResult<_>>()?;
    Ok((
        per_epoch,
        report.max_m,
        report.rms_m,
        report.threshold_index,
    )
        .encode(env))
}

/// Evaluate the model against truth ECEF samples. `truth` is a list of
/// `{ epoch_tuple, x_m, y_m, z_m }`.
#[rustler::nif(schedule = "DirtyCpu")]
#[allow(clippy::too_many_arguments)]
fn reduced_orbit_drift<'a>(
    env: Env<'a>,
    epoch: Term<'a>,
    scale: String,
    elements: Vec<f64>,
    truth: Vec<(Term<'a>, f64, f64, f64)>,
    threshold_m: f64,
    validity: String,
) -> NifResult<Term<'a>> {
    let e = elements_from_parts(epoch, &elements)?;
    let s = scale_from_str(&scale)?;
    let samples = decode_samples(truth)?;

    match ro::drift_with_validity(&e, &samples, s, threshold_m, validity_mode(&validity)?) {
        Ok(drift) => Ok((
            atoms::ok(),
            encode_drift(env, &drift.value)?,
            departure(drift.degraded),
        )
            .encode(env)),
        Err(e) => Ok(encode_error(env, &e)),
    }
}

/// Evaluate a piecewise model against truth ECEF samples.
#[rustler::nif(schedule = "DirtyCpu")]
#[allow(clippy::too_many_arguments)]
fn reduced_orbit_piecewise_drift<'a>(
    env: Env<'a>,
    window_start: Term<'a>,
    window_end: Term<'a>,
    segment_s: i64,
    segments: Vec<PiecewiseSegmentTerm<'a>>,
    scale: String,
    truth: Vec<(Term<'a>, f64, f64, f64)>,
    threshold_m: f64,
    validity: String,
) -> NifResult<Term<'a>> {
    let piecewise = piecewise_from_parts(window_start, window_end, segment_s, segments)?;
    let s = scale_from_str(&scale)?;
    let samples = decode_samples(truth)?;
    let validity = validity_mode(&validity)?;

    match ro::piecewise_drift_with_validity(&piecewise, &samples, s, threshold_m, validity) {
        Ok(drift) => Ok((
            atoms::ok(),
            encode_drift(env, &drift.value)?,
            departure(drift.degraded),
        )
            .encode(env)),
        Err(e) => Ok(encode_piecewise_error(env, &e)),
    }
}

/// What a source-backed fit or drift samples: a product with its satellite, or
/// an initialized SGP4 satellite.
enum Source {
    Sp3(ResourceArc<Sp3Resource>, GnssSatelliteId),
    Sgp4(Box<Satellite>),
}

impl Source {
    /// `{sp3_handle, satellite}` or `{elements_map, opsmode}`.
    fn decode<'a>(env: Env<'a>, term: Term<'a>) -> NifResult<Self> {
        if let Ok((product, satellite)) = term.decode::<(ResourceArc<Sp3Resource>, String)>() {
            let satellite = satellite
                .parse()
                .map_err(|_| Error::Term(Box::new(atoms::invalid_satellite())))?;
            return Ok(Self::Sp3(product, satellite));
        }
        let (elements, opsmode): (Term, Term) = term.decode()?;
        let elements = crate::propagation::elements_from_map(env, elements)?;
        let opsmode = crate::propagation::opsmode_from_term(env, opsmode)?;
        Satellite::from_elements_with_opsmode(&elements, opsmode)
            .map(|satellite| Self::Sgp4(Box::new(satellite)))
            .map_err(|error| Error::Term(Box::new(format!("SGP4 init: {error}"))))
    }

    fn as_core(&self) -> ReducedOrbitSource<'_> {
        match self {
            Self::Sp3(product, satellite) => ReducedOrbitSource::Sp3 {
                product: &product.sp3,
                satellite: *satellite,
            },
            Self::Sgp4(satellite) => ReducedOrbitSource::Sgp4 { satellite },
        }
    }

    fn scale(&self) -> TimeScale {
        match self {
            Self::Sp3(product, _) => product.sp3.header.time_scale,
            Self::Sgp4(_) => TimeScale::Utc,
        }
    }
}

/// `{start, end, cadence_s, max_steps | nil}`.
type SamplingTerm<'a> = (Term<'a>, Term<'a>, f64, Option<u64>);

fn sampling_from_term(term: SamplingTerm) -> NifResult<(ReducedOrbitSourceSampling, u64)> {
    let (t0, t1, cadence_s, max_steps) = term;
    let sampling =
        ReducedOrbitSourceSampling::new(cal_from_term(t0)?, cal_from_term(t1)?, cadence_s);
    Ok((sampling, max_steps.unwrap_or(DEFAULT_MAX_SOURCE_STEPS)))
}

fn encode_source_error<'a>(env: Env<'a>, error: &ReducedOrbitSourceError) -> Term<'a> {
    let reason = match error {
        ReducedOrbitSourceError::InvalidWindow => atoms::invalid_window().encode(env),
        ReducedOrbitSourceError::InvalidCadence => atoms::invalid_cadence().encode(env),
        ReducedOrbitSourceError::InvalidSegment => atoms::invalid_segment().encode(env),
        ReducedOrbitSourceError::TooFewSamples { got, required } => {
            (atoms::too_few_samples(), got, required).encode(env)
        }
        ReducedOrbitSourceError::Reduced(e)
        | ReducedOrbitSourceError::Piecewise(PiecewiseOrbitError::Reduced(e)) => {
            return encode_gcrs_error(env, e)
        }
        ReducedOrbitSourceError::Piecewise(e) => return encode_piecewise_error(env, e),
    };
    (atoms::error(), reason).encode(env)
}

/// The time scale of the epochs of a source, `"UTC"` for an element set.
#[rustler::nif]
fn reduced_orbit_source_time_scale<'a>(env: Env<'a>, source: Term<'a>) -> NifResult<&'static str> {
    Ok(Source::decode(env, source)?.scale().abbrev())
}

/// Sample a source and fit the chosen model to the samples:
/// `{:ok, fit, requested, degraded}`, the fit as in `reduced_orbit_fit`.
#[rustler::nif(schedule = "DirtyCpu")]
fn reduced_orbit_fit_source<'a>(
    env: Env<'a>,
    source: Term<'a>,
    sampling: SamplingTerm<'a>,
    model: String,
    validity: String,
) -> NifResult<Term<'a>> {
    let source = Source::decode(env, source)?;
    let (sampling, max_steps) = sampling_from_term(sampling)?;
    let model = model_from_str(&model).map_err(|_| Error::BadArg)?;
    let options = ReducedOrbitSourceFitOptions::new(sampling, model).with_max_steps(max_steps);
    match ro::fit_reduced_orbit_source_with_validity(
        source.as_core(),
        options,
        validity_mode(&validity)?,
    ) {
        Ok(fitted) => Ok((
            atoms::ok(),
            encode_orbit_parts(env, &fitted.value.orbit)?,
            fitted.value.requested_samples,
            departure(fitted.degraded),
        )
            .encode(env)),
        Err(e) => Ok(encode_source_error(env, &e)),
    }
}

/// Sample a source and fit a piecewise model to the samples:
/// `{:ok, fit, requested, degraded}`, the fit as in
/// `reduced_orbit_piecewise_fit`.
#[rustler::nif(schedule = "DirtyCpu")]
fn reduced_orbit_piecewise_fit_source<'a>(
    env: Env<'a>,
    source: Term<'a>,
    sampling: SamplingTerm<'a>,
    model: String,
    segment_s: f64,
    validity: String,
) -> NifResult<Term<'a>> {
    let source = Source::decode(env, source)?;
    let (sampling, max_steps) = sampling_from_term(sampling)?;
    let model = model_from_str(&model).map_err(|_| Error::BadArg)?;
    let options =
        PiecewiseOrbitSourceFitOptions::new(sampling, model, segment_s).with_max_steps(max_steps);
    match ro::fit_piecewise_reduced_orbit_source_with_validity(
        source.as_core(),
        options,
        validity_mode(&validity)?,
    ) {
        Ok(fitted) => Ok((
            atoms::ok(),
            encode_piecewise(env, &fitted.value.orbit)?,
            fitted.value.requested_samples,
            departure(fitted.degraded),
        )
            .encode(env)),
        Err(e) => Ok(encode_source_error(env, &e)),
    }
}

/// Compare a model with the samples of a source:
/// `{:ok, drift, requested, degraded}`, the drift as in
/// `reduced_orbit_drift`. The epoch of the model is in the scale of the source.
#[rustler::nif(schedule = "DirtyCpu")]
fn reduced_orbit_drift_source<'a>(
    env: Env<'a>,
    epoch: Term<'a>,
    elements: Vec<f64>,
    source: Term<'a>,
    sampling: SamplingTerm<'a>,
    threshold_m: f64,
    validity: String,
) -> NifResult<Term<'a>> {
    let elements = elements_from_parts(epoch, &elements)?;
    let source = Source::decode(env, source)?;
    let (sampling, max_steps) = sampling_from_term(sampling)?;
    let options =
        ReducedOrbitSourceDriftOptions::new(sampling, threshold_m).with_max_steps(max_steps);
    encode_source_drift(
        env,
        ro::drift_reduced_orbit_source_with_validity(
            &elements,
            source.as_core(),
            options,
            validity_mode(&validity)?,
        ),
    )
}

/// As `reduced_orbit_drift_source` for a piecewise model.
#[rustler::nif(schedule = "DirtyCpu")]
#[allow(clippy::too_many_arguments)]
fn reduced_orbit_piecewise_drift_source<'a>(
    env: Env<'a>,
    window_start: Term<'a>,
    window_end: Term<'a>,
    segment_s: i64,
    segments: Vec<PiecewiseSegmentTerm<'a>>,
    source: Term<'a>,
    sampling: SamplingTerm<'a>,
    threshold_m: f64,
    validity: String,
) -> NifResult<Term<'a>> {
    let piecewise = piecewise_from_parts(window_start, window_end, segment_s, segments)?;
    let source = Source::decode(env, source)?;
    let (sampling, max_steps) = sampling_from_term(sampling)?;
    let options =
        ReducedOrbitSourceDriftOptions::new(sampling, threshold_m).with_max_steps(max_steps);
    encode_source_drift(
        env,
        ro::drift_piecewise_reduced_orbit_source_with_validity(
            &piecewise,
            source.as_core(),
            options,
            validity_mode(&validity)?,
        ),
    )
}

fn encode_source_drift<'a>(
    env: Env<'a>,
    drift: Result<Validated<ReducedOrbitSourceDrift>, ReducedOrbitSourceError>,
) -> NifResult<Term<'a>> {
    match drift {
        Ok(drift) => Ok((
            atoms::ok(),
            encode_drift(env, &drift.value.report)?,
            drift.value.requested_samples,
            departure(drift.degraded),
        )
            .encode(env)),
        Err(e) => Ok(encode_source_error(env, &e)),
    }
}

/// The positions of a source at the steps of a window:
/// `{:ok, [{epoch, {:ok, {x_m, y_m, z_m}} | {:error, reason}}], degraded}`.
#[rustler::nif(schedule = "DirtyCpu")]
fn reduced_orbit_sample_source<'a>(
    env: Env<'a>,
    source: Term<'a>,
    sampling: SamplingTerm<'a>,
    validity: String,
) -> NifResult<Term<'a>> {
    let source = Source::decode(env, source)?;
    let (sampling, max_steps) = sampling_from_term(sampling)?;
    let sampled = match ro::sample_reduced_orbit_source_steps(
        source.as_core(),
        sampling,
        max_steps,
        validity_mode(&validity)?,
    ) {
        Ok(sampled) => sampled,
        Err(e) => return Ok(encode_source_error(env, &e)),
    };
    let steps: Vec<_> = sampled
        .value
        .iter()
        .map(|step| {
            let outcome = match &step.outcome {
                Ok(sample) => (atoms::ok(), (sample.x_m, sample.y_m, sample.z_m)).encode(env),
                Err(error) => (atoms::error(), encode_step_error(env, error)).encode(env),
            };
            Ok((epoch_to_tuple(&step.epoch)?, outcome))
        })
        .collect::<NifResult<_>>()?;
    Ok((atoms::ok(), steps, departure(sampled.degraded)).encode(env))
}

fn encode_step_error<'a>(env: Env<'a>, error: &ReducedOrbitSourceStepError) -> Term<'a> {
    match error {
        ReducedOrbitSourceStepError::Sp3(e) => (atoms::no_position(), e.to_string()).encode(env),
        ReducedOrbitSourceStepError::Sgp4(e) => (
            atoms::propagate(),
            crate::ndm_errors::sgp4_error_term(env, e),
        )
            .encode(env),
        ReducedOrbitSourceStepError::Frame(e) => {
            (atoms::frame_transform(), e.to_string()).encode(env)
        }
        // The label names no instant, the reason left of those the core states.
        _ => atoms::no_instant().encode(env),
    }
}

#[derive(NifMap)]
struct ReducedOrbitElementsTerm {
    model: String,
    year: i32,
    month: i32,
    day: i32,
    hour: i32,
    minute: i32,
    second: f64,
    a_m: f64,
    e: f64,
    i_rad: f64,
    raan_rad: f64,
    raan_rate_rad_s: f64,
    raan_rate_j2_rad_s: f64,
    arg_lat_rad: f64,
    mean_motion_rad_s: f64,
    h: f64,
    k: f64,
    arg_perigee_rad: f64,
}

impl ReducedOrbitElementsTerm {
    fn into_core(self) -> Result<Elements, String> {
        let model = model_from_str(&self.model).map_err(|bad| bad.to_string())?;
        Ok(Elements {
            model,
            epoch: CalendarEpoch::new(
                self.year,
                self.month,
                self.day,
                self.hour,
                self.minute,
                self.second,
            ),
            a_m: self.a_m,
            e: self.e,
            i_rad: self.i_rad,
            raan_rad: self.raan_rad,
            raan_rate_rad_s: self.raan_rate_rad_s,
            raan_rate_j2_rad_s: self.raan_rate_j2_rad_s,
            arg_lat_rad: self.arg_lat_rad,
            mean_motion_rad_s: self.mean_motion_rad_s,
            h: self.h,
            k: self.k,
            arg_perigee_rad: self.arg_perigee_rad,
        })
    }
}

#[rustler::nif(schedule = "DirtyCpu")]
#[allow(clippy::too_many_arguments)]
fn reduced_orbit_fit_gcrs_trust_region<'a>(
    env: Env<'a>,
    samples: Vec<(f64, Vec3)>,
    initial: ReducedOrbitElementsTerm,
    scale: String,
    parameter_scales: Vec<f64>,
    gtol: Option<f64>,
    ftol: Option<f64>,
    xtol: Option<f64>,
    max_nfev: Option<usize>,
) -> NifResult<Term<'a>> {
    let scale = scale_from_str(&scale)?;
    let initial = match initial.into_core() {
        Ok(elements) => elements,
        Err(bad) => {
            let reason = (atoms::unsupported_model(), bad).encode(env);
            return Ok((atoms::error(), reason).encode(env));
        }
    };
    let gcrs_samples: Vec<(f64, [f64; 3])> = samples
        .into_iter()
        .map(|(dt, (x, y, z))| (dt, [x, y, z]))
        .collect();
    let mut options = SolveOptions::default();
    if let Some(value) = gtol {
        options.gtol = value;
    }
    if let Some(value) = ftol {
        options.ftol = value;
    }
    if let Some(value) = xtol {
        options.xtol = value;
    }
    if let Some(value) = max_nfev {
        options.max_nfev = value;
    }
    match ro::fit_gcrs_trust_region(
        &gcrs_samples,
        &initial,
        scale,
        &parameter_scales,
        &options,
        &NetlibNumerics,
    ) {
        Ok(orbit) => Ok((atoms::ok(), encode_orbit_parts(env, &orbit)?).encode(env)),
        Err(e) => Ok(encode_gcrs_error(env, &e)),
    }
}

#[rustler::nif]
fn reduced_orbit_position_velocity_gcrs_at_offset<'a>(
    env: Env<'a>,
    elements: ReducedOrbitElementsTerm,
    offset_seconds: f64,
    scale: String,
) -> NifResult<Term<'a>> {
    let scale = scale_from_str(&scale)?;
    let elements = match elements.into_core() {
        Ok(elements) => elements,
        Err(bad) => {
            let reason = (atoms::unsupported_model(), bad).encode(env);
            return Ok((atoms::error(), reason).encode(env));
        }
    };
    match ro::position_velocity_gcrs_at_offset(&elements, offset_seconds, scale) {
        Ok(([x, y, z], [vx, vy, vz])) => Ok((atoms::ok(), ((x, y, z), (vx, vy, vz))).encode(env)),
        Err(e) => Ok(encode_gcrs_error(env, &e)),
    }
}

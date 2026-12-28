//! Rustler boundary for `sidereon_core::prediction_quality` (predicted orbit
//! and clock quality against truth, receiver-grid line-of-sight statistics, and
//! prediction continuity).

use crate::callback::nif_with_functions;
use crate::ephemeris_source::with_ephemeris_source;
use crate::errors::{detail_map, encode_result, Refusal};
use crate::Vec3;
use rustler::{Atom, Encoder, Env, NifMap, NifResult, NifUnitEnum, ResourceArc, Term};
use sidereon_core::orbit_scoring::{
    ClockDatum, ErrorStats, OrbitRegime, RtnComponents, SisreWeightSelection, SisreWeights,
    TriadVelocity,
};
use sidereon_core::prediction_quality::{
    assess_prediction, prediction_continuity, ComparedSource, LineOfSightErrorStats,
    PredictionContinuity, PredictionContinuityReport, PredictionCoverage, PredictionEpochQuality,
    PredictionQualityError, PredictionQualityOptions, PredictionQualityReport, PredictionSpan,
    ReceiverGrid, SatellitePredictionQuality, DEFAULT_GRID_LATITUDE_BANDS, DEFAULT_GRID_LONGITUDES,
    MAX_GRID_RECEIVERS, MAX_SPAN_EPOCHS,
};
use sidereon_core::GnssSatelliteId;

mod atoms {
    rustler::atoms! {
        ok,
        error,
        // ComparedSource
        predicted,
        truth,
        // SisreWeightSelection
        montenbruck2018,
        montenbruck_2018,
        fixed,
        radial,
        transverse_normal_squared,
        // OrbitRegime
        meo,
        igso,
        geo,
        // Error kinds
        invalid_input,
        time_scale_mismatch,
        source_refused,
        non_finite_state,
        degenerate_truth_state,
        no_sisre_weights,
        undetermined_orbit_regime,
        non_finite_result,
        // Detail keys
        field,
        reason,
        product,
        satellite,
        epoch_index,
        regime,
    }
}

pub struct ReceiverGridResource {
    pub grid: ReceiverGrid,
}

#[rustler::resource_impl]
impl rustler::Resource for ReceiverGridResource {}

#[derive(NifUnitEnum)]
enum TriadTerm {
    Inertial,
    EarthFixed,
}

impl From<TriadTerm> for TriadVelocity {
    fn from(value: TriadTerm) -> Self {
        match value {
            TriadTerm::Inertial => Self::Inertial,
            TriadTerm::EarthFixed => Self::EarthFixed,
        }
    }
}

impl From<TriadVelocity> for TriadTerm {
    fn from(value: TriadVelocity) -> Self {
        match value {
            TriadVelocity::Inertial => Self::Inertial,
            TriadVelocity::EarthFixed => Self::EarthFixed,
        }
    }
}

#[derive(NifUnitEnum)]
enum ClockDatumTerm {
    EpochSystemMedian,
    Unadjusted,
}

impl From<ClockDatumTerm> for ClockDatum {
    fn from(value: ClockDatumTerm) -> Self {
        match value {
            ClockDatumTerm::EpochSystemMedian => Self::EpochSystemMedian,
            ClockDatumTerm::Unadjusted => Self::Unadjusted,
        }
    }
}

impl From<ClockDatum> for ClockDatumTerm {
    fn from(value: ClockDatum) -> Self {
        match value {
            ClockDatum::EpochSystemMedian => Self::EpochSystemMedian,
            ClockDatum::Unadjusted => Self::Unadjusted,
        }
    }
}

fn encode_regime(regime: OrbitRegime) -> Atom {
    match regime {
        OrbitRegime::Meo => atoms::meo(),
        OrbitRegime::Igso => atoms::igso(),
        OrbitRegime::Geo => atoms::geo(),
    }
}

fn encode_compared_source(source: ComparedSource) -> Atom {
    match source {
        ComparedSource::Predicted => atoms::predicted(),
        ComparedSource::Truth => atoms::truth(),
        _ => unreachable!("unhandled ComparedSource variant"),
    }
}

#[derive(NifMap)]
struct SisreWeightsTerm {
    radial: f64,
    transverse_normal_squared: f64,
}

impl From<SisreWeights> for SisreWeightsTerm {
    fn from(w: SisreWeights) -> Self {
        Self {
            radial: w.radial(),
            transverse_normal_squared: w.transverse_normal_squared(),
        }
    }
}

fn decode_sisre_weights_selection(
    term: Term<'_>,
) -> NifResult<Result<SisreWeightSelection, String>> {
    if let Ok(atom) = term.decode::<Atom>() {
        if atom == atoms::montenbruck2018() || atom == atoms::montenbruck_2018() {
            return Ok(Ok(SisreWeightSelection::Montenbruck2018));
        }
        return Err(rustler::Error::BadArg);
    }
    let (tag, weights): (Atom, SisreWeightsTerm) = term.decode()?;
    if tag == atoms::fixed() {
        match SisreWeights::new(weights.radial, weights.transverse_normal_squared) {
            Ok(w) => Ok(Ok(SisreWeightSelection::Fixed(w))),
            Err(e) => Ok(Err(e.to_string())),
        }
    } else {
        Err(rustler::Error::BadArg)
    }
}

#[derive(NifMap)]
struct PredictionSpanTerm {
    start_j2000_s: f64,
    end_j2000_s: f64,
    step_s: f64,
}

impl From<PredictionSpan> for PredictionSpanTerm {
    fn from(span: PredictionSpan) -> Self {
        Self {
            start_j2000_s: span.start_j2000_s(),
            end_j2000_s: span.end_j2000_s(),
            step_s: span.step_s(),
        }
    }
}

#[derive(NifMap)]
struct PredictionQualityOptionsTerm<'a> {
    triad: TriadTerm,
    velocity_half_step_s: f64,
    sisre_weights: Term<'a>,
    clock_datum: ClockDatumTerm,
    grid: ResourceArc<ReceiverGridResource>,
    elevation_mask_deg: f64,
    chip_rate_hz: f64,
    carrier_hz: f64,
}

fn decode_options(
    term: PredictionQualityOptionsTerm<'_>,
) -> NifResult<Result<PredictionQualityOptions, (&'static str, String)>> {
    let sisre_weights = match decode_sisre_weights_selection(term.sisre_weights)? {
        Ok(selection) => selection,
        Err(reason) => return Ok(Err(("sisre_weights", reason))),
    };
    let mut opts = PredictionQualityOptions::default();
    opts.triad = term.triad.into();
    opts.velocity_half_step_s = term.velocity_half_step_s;
    opts.sisre_weights = sisre_weights;
    opts.clock_datum = term.clock_datum.into();
    opts.grid = term.grid.grid.clone();
    opts.elevation_mask_deg = term.elevation_mask_deg;
    opts.chip_rate_hz = term.chip_rate_hz;
    opts.carrier_hz = term.carrier_hz;
    Ok(Ok(opts))
}

#[derive(NifMap)]
struct RtnComponentsTerm {
    radial_m: f64,
    transverse_m: f64,
    normal_m: f64,
}

impl From<RtnComponents> for RtnComponentsTerm {
    fn from(c: RtnComponents) -> Self {
        Self {
            radial_m: c.radial_m,
            transverse_m: c.transverse_m,
            normal_m: c.normal_m,
        }
    }
}

#[derive(NifMap)]
struct ErrorStatsTerm {
    rms_m: f64,
    mean_m: f64,
    max_abs_m: f64,
}

impl From<ErrorStats> for ErrorStatsTerm {
    fn from(s: ErrorStats) -> Self {
        Self {
            rms_m: s.rms_m,
            mean_m: s.mean_m,
            max_abs_m: s.max_abs_m,
        }
    }
}

#[derive(NifMap)]
struct LineOfSightErrorStatsTerm {
    count: usize,
    range_max_abs_m: f64,
    range_rms_m: f64,
    range_rate_max_abs_m_s: f64,
    range_rate_rms_m_s: f64,
    code_phase_max_abs_chips: f64,
    code_phase_rms_chips: f64,
    doppler_max_abs_hz: f64,
    doppler_rms_hz: f64,
}

impl From<LineOfSightErrorStats> for LineOfSightErrorStatsTerm {
    fn from(s: LineOfSightErrorStats) -> Self {
        Self {
            count: s.count,
            range_max_abs_m: s.range_max_abs_m,
            range_rms_m: s.range_rms_m,
            range_rate_max_abs_m_s: s.range_rate_max_abs_m_s,
            range_rate_rms_m_s: s.range_rate_rms_m_s,
            code_phase_max_abs_chips: s.code_phase_max_abs_chips,
            code_phase_rms_chips: s.code_phase_rms_chips,
            doppler_max_abs_hz: s.doppler_max_abs_hz,
            doppler_rms_hz: s.doppler_rms_hz,
        }
    }
}

#[derive(NifMap)]
struct PredictionEpochQualityTerm {
    epoch_index: usize,
    t_j2000_s: f64,
    components: RtnComponentsTerm,
    orbit_3d_m: f64,
    clock_m: Option<f64>,
    clock_rate_m_s: Option<f64>,
    sisre_orbit_m: f64,
    sisre_m: Option<f64>,
    line_of_sight_orbit: Option<LineOfSightErrorStatsTerm>,
    line_of_sight: Option<LineOfSightErrorStatsTerm>,
}

impl From<PredictionEpochQuality> for PredictionEpochQualityTerm {
    fn from(ep: PredictionEpochQuality) -> Self {
        Self {
            epoch_index: ep.epoch_index,
            t_j2000_s: ep.t_j2000_s,
            components: ep.components.into(),
            orbit_3d_m: ep.orbit_3d_m,
            clock_m: ep.clock_m,
            clock_rate_m_s: ep.clock_rate_m_s,
            sisre_orbit_m: ep.sisre_orbit_m,
            sisre_m: ep.sisre_m,
            line_of_sight_orbit: ep.line_of_sight_orbit.map(Into::into),
            line_of_sight: ep.line_of_sight.map(Into::into),
        }
    }
}

#[derive(NifMap)]
struct PredictionCoverageTerm {
    epochs: usize,
    scored: usize,
    clocked: usize,
    truth_missing: usize,
    predicted_missing: usize,
}

impl From<PredictionCoverage> for PredictionCoverageTerm {
    fn from(c: PredictionCoverage) -> Self {
        Self {
            epochs: c.epochs,
            scored: c.scored,
            clocked: c.clocked,
            truth_missing: c.truth_missing,
            predicted_missing: c.predicted_missing,
        }
    }
}

#[derive(NifMap)]
struct SatellitePredictionQualityTerm {
    satellite: String,
    orbit_regime: Option<Atom>,
    sisre_weights: Option<SisreWeightsTerm>,
    epochs: Vec<PredictionEpochQualityTerm>,
    radial: Option<ErrorStatsTerm>,
    transverse: Option<ErrorStatsTerm>,
    normal: Option<ErrorStatsTerm>,
    orbit_3d: Option<ErrorStatsTerm>,
    sisre_orbit: Option<ErrorStatsTerm>,
    clock: Option<ErrorStatsTerm>,
    sisre: Option<ErrorStatsTerm>,
    line_of_sight_orbit: Option<LineOfSightErrorStatsTerm>,
    line_of_sight: Option<LineOfSightErrorStatsTerm>,
    coverage: PredictionCoverageTerm,
}

impl From<SatellitePredictionQuality> for SatellitePredictionQualityTerm {
    fn from(s: SatellitePredictionQuality) -> Self {
        Self {
            satellite: s.satellite.to_string(),
            orbit_regime: s.orbit_regime.map(encode_regime),
            sisre_weights: s.sisre_weights.map(Into::into),
            epochs: s.epochs.into_iter().map(Into::into).collect(),
            radial: s.radial.map(Into::into),
            transverse: s.transverse.map(Into::into),
            normal: s.normal.map(Into::into),
            orbit_3d: s.orbit_3d.map(Into::into),
            sisre_orbit: s.sisre_orbit.map(Into::into),
            clock: s.clock.map(Into::into),
            sisre: s.sisre.map(Into::into),
            line_of_sight_orbit: s.line_of_sight_orbit.map(Into::into),
            line_of_sight: s.line_of_sight.map(Into::into),
            coverage: s.coverage.into(),
        }
    }
}

#[derive(NifMap)]
struct PredictionQualityReportTerm {
    epochs_j2000_s: Vec<f64>,
    per_satellite: Vec<SatellitePredictionQualityTerm>,
}

impl From<PredictionQualityReport> for PredictionQualityReportTerm {
    fn from(r: PredictionQualityReport) -> Self {
        Self {
            epochs_j2000_s: r.epochs_j2000_s,
            per_satellite: r.per_satellite.into_iter().map(Into::into).collect(),
        }
    }
}

#[derive(NifMap)]
struct PredictionContinuityTerm {
    satellite: String,
    overlap_epochs: usize,
    overlap_start_j2000_s: Option<f64>,
    overlap_end_j2000_s: Option<f64>,
    orbit_3d_max_m: Option<f64>,
    clock_max_abs_m: Option<f64>,
    line_of_sight_orbit: Option<LineOfSightErrorStatsTerm>,
    line_of_sight: Option<LineOfSightErrorStatsTerm>,
}

impl From<PredictionContinuity> for PredictionContinuityTerm {
    fn from(c: PredictionContinuity) -> Self {
        Self {
            satellite: c.satellite.to_string(),
            overlap_epochs: c.overlap_epochs,
            overlap_start_j2000_s: c.overlap_start_j2000_s,
            overlap_end_j2000_s: c.overlap_end_j2000_s,
            orbit_3d_max_m: c.orbit_3d_max_m,
            clock_max_abs_m: c.clock_max_abs_m,
            line_of_sight_orbit: c.line_of_sight_orbit.map(Into::into),
            line_of_sight: c.line_of_sight.map(Into::into),
        }
    }
}

#[derive(NifMap)]
struct PredictionContinuityReportTerm {
    epochs_j2000_s: Vec<f64>,
    per_satellite: Vec<PredictionContinuityTerm>,
}

impl From<PredictionContinuityReport> for PredictionContinuityReportTerm {
    fn from(r: PredictionContinuityReport) -> Self {
        Self {
            epochs_j2000_s: r.epochs_j2000_s,
            per_satellite: r.per_satellite.into_iter().map(Into::into).collect(),
        }
    }
}

fn encode_error<'a>(env: Env<'a>, error: PredictionQualityError) -> Refusal<'a> {
    let message = error.to_string();
    let (kind, detail) = match error {
        PredictionQualityError::InvalidInput { field, reason } => (
            atoms::invalid_input(),
            detail_map(
                env,
                &[
                    (atoms::field(), field.encode(env)),
                    (atoms::reason(), reason.encode(env)),
                ],
            ),
        ),
        PredictionQualityError::TimeScaleMismatch { predicted, truth } => (
            atoms::time_scale_mismatch(),
            detail_map(
                env,
                &[
                    (atoms::predicted(), predicted.abbrev().encode(env)),
                    (atoms::truth(), truth.abbrev().encode(env)),
                ],
            ),
        ),
        PredictionQualityError::SourceRefused {
            product,
            satellite,
            epoch_index,
            error,
        } => (
            atoms::source_refused(),
            detail_map(
                env,
                &[
                    (
                        atoms::product(),
                        encode_compared_source(product).encode(env),
                    ),
                    (atoms::satellite(), satellite.to_string().encode(env)),
                    (atoms::epoch_index(), epoch_index.encode(env)),
                    (atoms::error(), error.to_string().encode(env)),
                ],
            ),
        ),
        PredictionQualityError::NonFiniteState {
            product,
            satellite,
            epoch_index,
        } => (
            atoms::non_finite_state(),
            detail_map(
                env,
                &[
                    (
                        atoms::product(),
                        encode_compared_source(product).encode(env),
                    ),
                    (atoms::satellite(), satellite.to_string().encode(env)),
                    (atoms::epoch_index(), epoch_index.encode(env)),
                ],
            ),
        ),
        PredictionQualityError::DegenerateTruthState {
            satellite,
            epoch_index,
        } => (
            atoms::degenerate_truth_state(),
            detail_map(
                env,
                &[
                    (atoms::satellite(), satellite.to_string().encode(env)),
                    (atoms::epoch_index(), epoch_index.encode(env)),
                ],
            ),
        ),
        PredictionQualityError::NoSisreWeights { satellite, regime } => (
            atoms::no_sisre_weights(),
            detail_map(
                env,
                &[
                    (atoms::satellite(), satellite.to_string().encode(env)),
                    (atoms::regime(), encode_regime(regime).encode(env)),
                ],
            ),
        ),
        PredictionQualityError::UndeterminedOrbitRegime { satellite } => (
            atoms::undetermined_orbit_regime(),
            detail_map(
                env,
                &[(atoms::satellite(), satellite.to_string().encode(env))],
            ),
        ),
        PredictionQualityError::NonFiniteResult { satellite } => (
            atoms::non_finite_result(),
            detail_map(
                env,
                &[(atoms::satellite(), satellite.to_string().encode(env))],
            ),
        ),
        _ => unreachable!("unhandled PredictionQualityError variant"),
    };
    Refusal {
        kind,
        detail,
        message,
    }
}

fn invalid_input_refusal<'a>(
    env: Env<'a>,
    field: &'static str,
    reason: impl Into<String>,
) -> Refusal<'a> {
    let reason = reason.into();
    let message = format!("invalid prediction quality {field}: {reason}");
    Refusal {
        kind: atoms::invalid_input(),
        detail: detail_map(
            env,
            &[
                (atoms::field(), field.encode(env)),
                (atoms::reason(), reason.encode(env)),
            ],
        ),
        message,
    }
}

fn decode_satellites(satellites: Vec<String>) -> Result<Vec<GnssSatelliteId>, String> {
    satellites
        .into_iter()
        .map(|s| {
            s.parse::<GnssSatelliteId>()
                .map_err(|_| format!("invalid satellite {s:?}"))
        })
        .collect()
}

// ── Constants & defaults ─────────────────────────────────────────────────────

#[rustler::nif]
fn prediction_quality_max_span_epochs() -> usize {
    MAX_SPAN_EPOCHS
}

#[rustler::nif]
fn prediction_quality_default_grid_latitude_bands() -> usize {
    DEFAULT_GRID_LATITUDE_BANDS
}

#[rustler::nif]
fn prediction_quality_default_grid_longitudes() -> usize {
    DEFAULT_GRID_LONGITUDES
}

#[rustler::nif]
fn prediction_quality_max_grid_receivers() -> usize {
    MAX_GRID_RECEIVERS
}

#[rustler::nif(schedule = "DirtyCpu")]
fn prediction_quality_options_default<'a>(env: Env<'a>) -> PredictionQualityOptionsTerm<'a> {
    let opts = PredictionQualityOptions::default();
    PredictionQualityOptionsTerm {
        triad: opts.triad.into(),
        velocity_half_step_s: opts.velocity_half_step_s,
        sisre_weights: atoms::montenbruck2018().encode(env),
        clock_datum: opts.clock_datum.into(),
        grid: ResourceArc::new(ReceiverGridResource { grid: opts.grid }),
        elevation_mask_deg: opts.elevation_mask_deg,
        chip_rate_hz: opts.chip_rate_hz,
        carrier_hz: opts.carrier_hz,
    }
}

// ── Span & ReceiverGrid ──────────────────────────────────────────────────────

#[rustler::nif]
fn prediction_span_new<'a>(
    env: Env<'a>,
    start_j2000_s: f64,
    end_j2000_s: f64,
    step_s: f64,
) -> Term<'a> {
    encode_result(
        env,
        PredictionSpan::new(start_j2000_s, end_j2000_s, step_s)
            .map(PredictionSpanTerm::from)
            .map_err(|e| encode_error(env, e)),
    )
}

#[rustler::nif]
fn prediction_span_instant<'a>(env: Env<'a>, t_j2000_s: f64) -> Term<'a> {
    encode_result(
        env,
        PredictionSpan::instant(t_j2000_s)
            .map(PredictionSpanTerm::from)
            .map_err(|e| encode_error(env, e)),
    )
}

#[rustler::nif(schedule = "DirtyCpu")]
fn prediction_span_epochs<'a>(env: Env<'a>, span: PredictionSpanTerm) -> Term<'a> {
    encode_result(
        env,
        PredictionSpan::new(span.start_j2000_s, span.end_j2000_s, span.step_s)
            .map(|s| s.epochs_j2000_s())
            .map_err(|e| encode_error(env, e)),
    )
}

#[rustler::nif(schedule = "DirtyCpu")]
fn prediction_receiver_grid_default() -> ResourceArc<ReceiverGridResource> {
    ResourceArc::new(ReceiverGridResource {
        grid: ReceiverGrid::default(),
    })
}

#[rustler::nif(schedule = "DirtyCpu")]
fn prediction_receiver_grid_equal_area<'a>(
    env: Env<'a>,
    latitude_bands: usize,
    longitudes: usize,
) -> Term<'a> {
    encode_result(
        env,
        ReceiverGrid::equal_area(latitude_bands, longitudes)
            .map(|grid| ResourceArc::new(ReceiverGridResource { grid }))
            .map_err(|e| encode_error(env, e)),
    )
}

#[rustler::nif(schedule = "DirtyCpu")]
fn prediction_receiver_grid_from_ecef_m<'a>(env: Env<'a>, positions: Vec<Vec3>) -> Term<'a> {
    encode_result(
        env,
        ReceiverGrid::from_ecef_m(positions.into_iter().map(|(x, y, z)| [x, y, z]))
            .map(|grid| ResourceArc::new(ReceiverGridResource { grid }))
            .map_err(|e| encode_error(env, e)),
    )
}

#[rustler::nif]
fn prediction_receiver_grid_count(grid: ResourceArc<ReceiverGridResource>) -> usize {
    grid.grid.receiver_count()
}

#[rustler::nif(schedule = "DirtyCpu")]
fn prediction_receiver_grid_positions_ecef_m(grid: ResourceArc<ReceiverGridResource>) -> Vec<Vec3> {
    grid.grid
        .positions_ecef_m()
        .map(|[x, y, z]| (x, y, z))
        .collect()
}

// ── Assessment & Continuity ──────────────────────────────────────────────────

fn prediction_quality_assess<'a>(
    env: Env<'a>,
    predicted: Term<'a>,
    truth: Term<'a>,
    satellites: Vec<String>,
    span: PredictionSpanTerm,
    options: PredictionQualityOptionsTerm<'a>,
) -> NifResult<Term<'a>> {
    let sats = match decode_satellites(satellites) {
        Ok(sats) => sats,
        Err(reason) => {
            return Ok(encode_result(
                env,
                Err::<(), _>(invalid_input_refusal(env, "satellites", reason)),
            ));
        }
    };
    let options = match decode_options(options)? {
        Ok(options) => options,
        Err((field, reason)) => {
            return Ok(encode_result(
                env,
                Err::<(), _>(invalid_input_refusal(env, field, reason)),
            ));
        }
    };
    let span = match PredictionSpan::new(span.start_j2000_s, span.end_j2000_s, span.step_s) {
        Ok(span) => span,
        Err(e) => return Ok(encode_result(env, Err::<(), _>(encode_error(env, e)))),
    };
    let result = with_ephemeris_source(predicted, |pred_source| {
        with_ephemeris_source(truth, |truth_source| {
            Ok(assess_prediction(
                pred_source,
                truth_source,
                &sats,
                &span,
                &options,
            ))
        })
    })?;
    Ok(encode_result(
        env,
        result
            .map(PredictionQualityReportTerm::from)
            .map_err(|e| encode_error(env, e)),
    ))
}

nif_with_functions!(prediction_quality_assess(
    predicted, truth, satellites, span, options
));

fn prediction_quality_continuity<'a>(
    env: Env<'a>,
    earlier: Term<'a>,
    later: Term<'a>,
    satellites: Vec<String>,
    span: PredictionSpanTerm,
    options: PredictionQualityOptionsTerm<'a>,
) -> NifResult<Term<'a>> {
    let sats = match decode_satellites(satellites) {
        Ok(sats) => sats,
        Err(reason) => {
            return Ok(encode_result(
                env,
                Err::<(), _>(invalid_input_refusal(env, "satellites", reason)),
            ));
        }
    };
    let options = match decode_options(options)? {
        Ok(options) => options,
        Err((field, reason)) => {
            return Ok(encode_result(
                env,
                Err::<(), _>(invalid_input_refusal(env, field, reason)),
            ));
        }
    };
    let span = match PredictionSpan::new(span.start_j2000_s, span.end_j2000_s, span.step_s) {
        Ok(span) => span,
        Err(e) => return Ok(encode_result(env, Err::<(), _>(encode_error(env, e)))),
    };
    let result = with_ephemeris_source(earlier, |earlier_source| {
        with_ephemeris_source(later, |later_source| {
            Ok(prediction_continuity(
                earlier_source,
                later_source,
                &sats,
                &span,
                &options,
            ))
        })
    })?;
    Ok(encode_result(
        env,
        result
            .map(PredictionContinuityReportTerm::from)
            .map_err(|e| encode_error(env, e)),
    ))
}

nif_with_functions!(prediction_quality_continuity(
    earlier, later, satellites, span, options
));

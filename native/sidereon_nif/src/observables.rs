//! Rustler boundary for GNSS observable prediction.
//!
//! Pure glue over `sidereon_core::observables`: decode the ephemeris source,
//! satellite token pieces, receive epoch, and receiver ECEF; call the crate's predictor; encode the result for Elixir.

use crate::narrow::Int;
use rustler::{Atom, Encoder, Env, Error, NifMap, NifResult, ResourceArc, Term};
use sidereon_core::atmosphere::ionosphere::{GalileoNequickCoeffs, IonoModel, KlobucharParams};
use sidereon_core::atmosphere::troposphere::{MappingModel, Met};
use sidereon_core::geometry::Wgs84Geodetic;
use sidereon_core::observables::{
    emission_media_batch_at_j2000_s, observable_media_corrections, predict, predict_batch,
    predict_batch_parallel, predict_batch_with_media, predict_batch_with_media_parallel,
    predict_ranges_with_media, predict_with_media, pseudorange_transmit_epoch_j2000_s,
    pseudorange_transmit_geometry, pseudorange_transmit_satellite_state,
    transmit_time_satellite_state, AppliedMediaCorrections, EmissionMediaBatch,
    EmissionMediaBatchOptions, EmissionMediaStatus, MediaPredictOptions, MediaPredictedObservables,
    MediaRangePrediction, ObservableEphemerisSource, ObservableIonosphereCorrection,
    ObservableMediaOptions, ObservableTroposphereCorrection, ObservablesError,
    ObservablesInputErrorKind, PredictOptions, PredictRequest, PredictedObservables,
    RangePrediction, RangePredictionRequest, TransmitTimeOptions, TransmitTimeSatelliteState,
};
use sidereon_core::positioning::ClockRelativity;
use sidereon_core::{Error as CoreError, GnssSatelliteId, GnssSystem};

use crate::callback::nif_with_functions;
use crate::ephemeris_source::{with_source, with_source_beyond_records};
use crate::errors::ut1_outside_coverage_term;
use crate::iono::{decode_slant_policy, IonexResource, SlantPolicyTerm};

type Vec3 = (f64, f64, f64);

mod atoms {
    rustler::atoms! {
        ok,
        error,
        no_ephemeris,
        outside_coverage,
        invalid_input,
        prediction_missing,
        valid,
        gap,
        below_elevation_cutoff,
        not_applicable,
        unavailable,
        split_jd,
        j2000_s,
        niell,
        vmf1,
        klobuchar,
        galileo_nequick_g,
        ionex,
        ionex_with_policy,
        invalid_option,
        troposphere,
        ionosphere,
        invalid_receiver
    }
}

/// The settings of a prediction.
#[derive(Clone, Copy, NifMap)]
#[rustler(decode)]
struct PredictTerm {
    /// Without a carrier there is no Doppler shift.
    carrier_hz: Option<f64>,
    light_time: bool,
    sagnac: bool,
    extrapolate: bool,
    /// Whether an error is a map with its causes.
    detailed: bool,
}

impl PredictTerm {
    fn options(self) -> PredictOptions {
        let options = PredictOptions::default()
            .with_light_time(self.light_time)
            .with_sagnac(self.sagnac)
            .with_extrapolate(self.extrapolate);
        match self.carrier_hz {
            Some(carrier_hz) => options.with_carrier_hz(carrier_hz),
            None => options,
        }
    }

    fn row(
        self,
        source: &dyn ObservableEphemerisSource,
        sat: GnssSatelliteId,
        obs: PredictedObservables,
    ) -> PredictionRow {
        let t_tx = obs.transmit_time_j2000_s;
        PredictionRow {
            clock_relativity: source.clock_relativity_s(sat, t_tx),
            single_frequency_group_delay_s: source.single_frequency_group_delay_s(sat, t_tx),
            doppler_hz: self.carrier_hz.map(|_| obs.doppler_hz),
            obs,
        }
    }

    /// `{:ok, value}`, or the error in the form that the caller asks for.
    fn encode<T: Encoder>(self, env: Env<'_>, result: Result<T, PredictFailure>) -> Term<'_> {
        match result {
            Ok(value) => (atoms::ok(), value).encode(env),
            Err(failure) if self.detailed => {
                (atoms::error(), detailed_failure_term(env, failure)).encode(env)
            }
            Err(failure) => (atoms::error(), failure_reason(env, failure)).encode(env),
        }
    }
}

/// One request: `{system_letter, prn, receiver_ecef_m, t_rx_j2000_s}`, the epoch in seconds
/// since J2000 of the time scale of the source.
type RequestTerm = (String, Int<u8>, Vec3, f64);

fn request((letter, prn, receiver, t_rx): &RequestTerm) -> Result<PredictRequest, PredictFailure> {
    Ok((
        sat_from_parts(letter, prn.0)?,
        vec3_to_array(*receiver),
        *t_rx,
    ))
}

/// Predict the requests that state a satellite in one batch, and put the errors of the
/// others in their places.
fn stitched<'a, T, P: Encoder>(
    env: Env<'a>,
    settings: PredictTerm,
    requests: &[RequestTerm],
    predict: impl FnOnce(&[PredictRequest]) -> Vec<Result<T, ObservablesError>>,
    row: impl Fn(GnssSatelliteId, T) -> P,
) -> Vec<Term<'a>> {
    let requests: Vec<_> = requests.iter().map(request).collect();
    let valid: Vec<PredictRequest> = requests.iter().filter_map(|r| r.clone().ok()).collect();
    let mut predicted = predict(&valid).into_iter();
    requests
        .into_iter()
        .map(|request| {
            let result = request.and_then(|(sat, _, _)| match predicted.next() {
                Some(result) => Ok(row(sat, result?)),
                None => Err(PredictFailure::Reason(
                    "core prediction result was missing for a valid request".to_owned(),
                )),
            });
            settings.encode(env, result)
        })
        .collect()
}

fn observables_predict<'a>(
    env: Env<'a>,
    source: Term<'a>,
    requested: RequestTerm,
    settings: PredictTerm,
) -> NifResult<Term<'a>> {
    with_source(source, |source| {
        let result = request(&requested).and_then(|(sat, receiver, t_rx)| {
            let obs = predict(source.states, sat, receiver, t_rx, settings.options())?;
            Ok(settings.row(source.states, sat, obs))
        });
        Ok(settings.encode(env, result))
    })
}

nif_with_functions!(observables_predict(source, requested, settings));

fn observables_predict_batch<'a>(
    env: Env<'a>,
    source: Term<'a>,
    requests: Vec<RequestTerm>,
    settings: PredictTerm,
    parallel: bool,
) -> NifResult<Term<'a>> {
    with_source(source, |source| {
        let options = settings.options();
        let predict = |requests: &[PredictRequest]| match source.shared.filter(|_| parallel) {
            Some(shared) => predict_batch_parallel(shared, requests, options),
            None => predict_batch(source.states, requests, options),
        };
        let row = |sat, obs| settings.row(source.states, sat, obs);
        let rows = stitched(env, settings, &requests, predict, row);
        Ok((atoms::ok(), rows).encode(env))
    })
}

nif_with_functions!(observables_predict_batch(
    source, requests, settings, parallel
));

#[derive(Debug, Clone)]
enum PredictFailure {
    InvalidInput,
    Reason(String),
    Observables(ObservablesError),
}

impl From<ObservablesError> for PredictFailure {
    fn from(value: ObservablesError) -> Self {
        Self::Observables(value)
    }
}

fn sat_from_parts(system_letter: &str, prn: u8) -> Result<GnssSatelliteId, PredictFailure> {
    let Some(letter) = system_letter.chars().next() else {
        return Err(PredictFailure::Reason(
            "empty GNSS system letter".to_string(),
        ));
    };
    let Some(system) = GnssSystem::from_letter(letter) else {
        return Err(PredictFailure::Reason(format!(
            "unknown GNSS system letter {system_letter:?}"
        )));
    };
    GnssSatelliteId::new(system, prn).map_err(|_| PredictFailure::InvalidInput)
}

fn vec3_to_array(vec: Vec3) -> [f64; 3] {
    [vec.0, vec.1, vec.2]
}

fn array_to_vec3(array: [f64; 3]) -> Vec3 {
    (array[0], array[1], array[2])
}

/// A prediction with the two clock terms a single-frequency positioning model
/// applies to the source's satellite clock at the transmit epoch: the
/// relativistic term a product clock leaves to the user, and the broadcast
/// group delay. The Doppler shift is on the carrier that the caller states.
struct PredictionRow {
    obs: PredictedObservables,
    doppler_hz: Option<f64>,
    clock_relativity: ClockRelativity,
    single_frequency_group_delay_s: Option<f64>,
}

impl Encoder for PredictionRow {
    fn encode<'a>(&self, env: Env<'a>) -> Term<'a> {
        let obs = &self.obs;
        let scalars = vec![
            obs.geometric_range_m.encode(env),
            obs.range_rate_m_s.encode(env),
            self.doppler_hz.encode(env),
            obs.sat_clock_s.encode(env),
            obs.elevation_deg.encode(env),
            obs.azimuth_deg.encode(env),
            obs.transmit_offset_us.encode(env),
            obs.transmit_time_j2000_s.encode(env),
            clock_relativity_term(env, self.clock_relativity),
            self.single_frequency_group_delay_s.encode(env),
        ];
        let vectors = vec![
            array_to_vec3(obs.los_unit).encode(env),
            array_to_vec3(obs.sat_pos_ecef_m).encode(env),
            array_to_vec3(obs.sat_velocity_m_s).encode(env),
        ];
        (scalars, vectors).encode(env)
    }
}

/// `{troposphere_m, ionosphere_m, total_m}`.
type MediaTerm = (f64, f64, f64);

fn media_term(media: AppliedMediaCorrections) -> MediaTerm {
    (media.troposphere_m, media.ionosphere_m, media.total_m)
}

fn clock_relativity_term<'a>(env: Env<'a>, relativity: ClockRelativity) -> Term<'a> {
    match relativity {
        ClockRelativity::NotApplicable => atoms::not_applicable().encode(env),
        ClockRelativity::Term(seconds) => seconds.encode(env),
        ClockRelativity::Unavailable => atoms::unavailable().encode(env),
    }
}

#[derive(NifMap)]
struct IonexMissingNodesDetailTerm {
    map_number: usize,
    lat_index: usize,
    lon_index: usize,
    lon_index_next: usize,
    missing: Vec<bool>,
}

#[derive(NifMap)]
struct CoreCauseDetailTerm {
    family: String,
    kind: String,
    message: String,
    satellite: Option<String>,
    nodes: Option<usize>,
    required: Option<usize>,
    input_message: Option<String>,
    coverage_reason: Option<String>,
    earlier_missing_nodes: Option<IonexMissingNodesDetailTerm>,
    later_missing_nodes: Option<IonexMissingNodesDetailTerm>,
    refusal_kind: Option<String>,
    map_number: Option<usize>,
    latitude_index: Option<usize>,
    longitude_index: Option<usize>,
    mapping_function_declaration: Option<String>,
    mapping_function_kind: Option<String>,
    mapping_function_code: Option<String>,
}

#[derive(NifMap)]
struct PredictionErrorDetailTerm {
    family: String,
    kind: String,
    message: String,
    field: Option<String>,
    reason: Option<String>,
    input_kind: Option<String>,
    cause: Option<CoreCauseDetailTerm>,
}

fn observables_input_kind_label(kind: ObservablesInputErrorKind) -> &'static str {
    match kind {
        ObservablesInputErrorKind::NonFinite => "NonFinite",
        ObservablesInputErrorKind::NotPositive => "NotPositive",
        ObservablesInputErrorKind::Negative => "Negative",
        ObservablesInputErrorKind::OutOfRange => "OutOfRange",
        ObservablesInputErrorKind::Missing => "Missing",
        ObservablesInputErrorKind::FloatParse => "FloatParse",
        ObservablesInputErrorKind::IntParse => "IntParse",
        ObservablesInputErrorKind::InvalidCivilDate => "InvalidCivilDate",
        ObservablesInputErrorKind::InvalidCivilTime => "InvalidCivilTime",
    }
}

fn ionex_missing_nodes_detail(
    nodes: sidereon_core::atmosphere::IonexMissingNodes,
) -> IonexMissingNodesDetailTerm {
    IonexMissingNodesDetailTerm {
        map_number: nodes.map_number,
        lat_index: nodes.lat_index,
        lon_index: nodes.lon_index,
        lon_index_next: nodes.lon_index_next,
        missing: nodes.missing.to_vec(),
    }
}

fn core_cause_detail(error: &CoreError) -> CoreCauseDetailTerm {
    use sidereon_core::atmosphere::{IonexCoverageError as Coverage, IonexSlantRefusal as Refusal};
    let mut detail = CoreCauseDetailTerm {
        family: "CoreError".to_owned(),
        kind: "UNMAPPED_CORE_ERROR".to_owned(),
        message: error.to_string(),
        satellite: None,
        nodes: None,
        required: None,
        input_message: None,
        coverage_reason: None,
        earlier_missing_nodes: None,
        later_missing_nodes: None,
        refusal_kind: None,
        map_number: None,
        latitude_index: None,
        longitude_index: None,
        mapping_function_declaration: None,
        mapping_function_kind: None,
        mapping_function_code: None,
    };
    match error {
        CoreError::UnknownSatellite(satellite) => {
            detail.kind = "UNKNOWN_SATELLITE".to_owned();
            detail.satellite = Some(satellite.to_string());
        }
        CoreError::EpochOutOfRange => detail.kind = "EPOCH_OUT_OF_RANGE".to_owned(),
        CoreError::InsufficientPreciseNodes {
            sat,
            nodes,
            required,
        } => {
            detail.kind = "INSUFFICIENT_PRECISE_NODES".to_owned();
            detail.satellite = Some(sat.to_string());
            detail.nodes = Some(*nodes);
            detail.required = Some(*required);
        }
        CoreError::InvalidInput(message) => {
            detail.kind = "INVALID_INPUT".to_owned();
            detail.input_message = Some(message.clone());
        }
        CoreError::MissingBroadcastGroupDelay(message) => {
            detail.kind = "MISSING_BROADCAST_GROUP_DELAY".to_owned();
            detail.input_message = Some(message.clone());
        }
        CoreError::Ut1OutsideCoverage(reason) => {
            detail.kind = "UT1_OUTSIDE_COVERAGE".to_owned();
            detail.coverage_reason = Some(format!("{reason:?}"));
        }
        CoreError::IonexOutOfCoverage(reason) => {
            detail.kind = "IONEX_OUT_OF_COVERAGE".to_owned();
            detail.coverage_reason = Some(
                match reason {
                    Coverage::EpochBeforeFirstMap => "EpochBeforeFirstMap",
                    Coverage::EpochAfterLastMap => "EpochAfterLastMap",
                    Coverage::LatitudeOutOfRange => "LatitudeOutOfRange",
                    Coverage::LongitudeOutOfRange => "LongitudeOutOfRange",
                }
                .to_owned(),
            );
        }
        CoreError::IonexNodesNotAvailable(gap) => {
            detail.kind = "IONEX_NODES_NOT_AVAILABLE".to_owned();
            detail.earlier_missing_nodes = gap.earlier.map(ionex_missing_nodes_detail);
            detail.later_missing_nodes = gap.later.map(ionex_missing_nodes_detail);
        }
        CoreError::IonexSlantUnavailable(refusal) => {
            detail.kind = "IONEX_SLANT_UNAVAILABLE".to_owned();
            match refusal {
                Refusal::VaryingHeights {
                    map_number,
                    lat_index,
                    lon_index,
                } => {
                    detail.refusal_kind = Some("VaryingHeights".to_owned());
                    detail.map_number = Some(*map_number);
                    detail.latitude_index = Some(*lat_index);
                    detail.longitude_index = Some(*lon_index);
                }
                Refusal::HeightNotAvailable {
                    map_number,
                    lat_index,
                    lon_index,
                } => {
                    detail.refusal_kind = Some("HeightNotAvailable".to_owned());
                    detail.map_number = Some(*map_number);
                    detail.latitude_index = Some(*lat_index);
                    detail.longitude_index = Some(*lon_index);
                }
                Refusal::MappingFunction(declaration) => {
                    detail.refusal_kind = Some("MappingFunction".to_owned());
                    match declaration {
                        sidereon_core::atmosphere::IonexMappingDeclaration::Declared(function) => {
                            detail.mapping_function_declaration = Some("Declared".to_owned());
                            detail.mapping_function_kind = Some(
                                match function {
                                    sidereon_core::atmosphere::IonexMappingFunction::NoMapping => {
                                        "NoMapping"
                                    }
                                    sidereon_core::atmosphere::IonexMappingFunction::CosZ => "CosZ",
                                    sidereon_core::atmosphere::IonexMappingFunction::QFactor => {
                                        "QFactor"
                                    }
                                    sidereon_core::atmosphere::IonexMappingFunction::Other(_) => {
                                        "Other"
                                    }
                                }
                                .to_owned(),
                            );
                            detail.mapping_function_code = Some(function.code().to_owned());
                        }
                        sidereon_core::atmosphere::IonexMappingDeclaration::Absent => {
                            detail.mapping_function_declaration = Some("Absent".to_owned());
                            detail.mapping_function_kind = None;
                        }
                    }
                }
                other => {
                    // `IonexSlantRefusal` is non-exhaustive. Preserve the core
                    // message without inventing a variant label.
                    detail.kind = "IONEX_SLANT_UNAVAILABLE_OTHER".to_owned();
                    detail.input_message = Some(other.to_string());
                }
            }
        }
        _ => {}
    }
    detail
}

fn detailed_failure_term<'a>(env: Env<'a>, failure: PredictFailure) -> Term<'a> {
    let detail = match failure {
        PredictFailure::Observables(ObservablesError::InvalidInput { field, kind }) => {
            PredictionErrorDetailTerm {
                family: "ObservablesError".to_owned(),
                kind: "INVALID_INPUT".to_owned(),
                message: format!("invalid observable input {field}: {kind}"),
                field: Some(field.to_owned()),
                reason: Some(kind.to_string()),
                input_kind: Some(observables_input_kind_label(kind).to_owned()),
                cause: None,
            }
        }
        PredictFailure::Observables(ObservablesError::NoEphemeris) => PredictionErrorDetailTerm {
            family: "ObservablesError".to_owned(),
            kind: "NO_EPHEMERIS".to_owned(),
            message: "no ephemeris".to_owned(),
            field: None,
            reason: None,
            input_kind: None,
            cause: None,
        },
        PredictFailure::Observables(ObservablesError::Media(error)) => PredictionErrorDetailTerm {
            family: "ObservablesError".to_owned(),
            kind: "MEDIA".to_owned(),
            message: error.to_string(),
            field: None,
            reason: None,
            input_kind: None,
            cause: Some(core_cause_detail(&error)),
        },
        PredictFailure::Observables(ObservablesError::Ephemeris(error)) => {
            PredictionErrorDetailTerm {
                family: "ObservablesError".to_owned(),
                kind: "EPHEMERIS".to_owned(),
                message: error.to_string(),
                field: None,
                reason: None,
                input_kind: None,
                cause: Some(core_cause_detail(&error)),
            }
        }
        PredictFailure::InvalidInput => PredictionErrorDetailTerm {
            family: "PredictionInputError".to_owned(),
            kind: "INVALID_SATELLITE".to_owned(),
            message: "satellite system and PRN do not identify a valid satellite".to_owned(),
            field: Some("satellite".to_owned()),
            reason: Some("invalid identifier".to_owned()),
            input_kind: None,
            cause: None,
        },
        PredictFailure::Reason(message) => PredictionErrorDetailTerm {
            family: "PredictionError".to_owned(),
            kind: "INPUT_OR_CORE_FAILURE".to_owned(),
            message,
            field: None,
            reason: None,
            input_kind: None,
            cause: None,
        },
    };
    detail.encode(env)
}

pub(crate) fn detailed_observables_error_term<'a>(
    env: Env<'a>,
    error: &ObservablesError,
) -> Term<'a> {
    detailed_failure_term(env, PredictFailure::Observables(error.clone()))
}

/// The error reason term for a prediction failure (without the `:error` tag):
/// a typed atom for the recognized failure classes, or the crate's message for
/// an ephemeris error passed through verbatim.
fn failure_reason(env: Env<'_>, failure: PredictFailure) -> Term<'_> {
    match failure {
        PredictFailure::InvalidInput => atoms::invalid_input().encode(env),
        PredictFailure::Reason(reason) => reason.encode(env),
        PredictFailure::Observables(ObservablesError::NoEphemeris) => {
            atoms::no_ephemeris().encode(env)
        }
        PredictFailure::Observables(
            ObservablesError::InvalidInput { .. } | ObservablesError::Media(_),
        ) => atoms::invalid_input().encode(env),
        PredictFailure::Observables(ObservablesError::Ephemeris(CoreError::EpochOutOfRange)) => {
            atoms::outside_coverage().encode(env)
        }
        PredictFailure::Observables(ObservablesError::Ephemeris(
            CoreError::Ut1OutsideCoverage(reason),
        )) => ut1_outside_coverage_term(env, reason),
        PredictFailure::Observables(ObservablesError::Ephemeris(error)) => {
            error.to_string().encode(env)
        }
    }
}

type EmissionRequestTerm = (String, Int<u8>, f64);
type Coeff4 = (f64, f64, f64, f64);
/// One range: `{geometric_range_m, sat_clock_s, transmit_time_j2000_s, sat_pos_ecef_m}`,
/// the range with the media delays, and these.
type RangeTerm = ((f64, Option<f64>, f64, Vec3), f64, MediaTerm);

fn range_term(row: &MediaRangePrediction) -> RangeTerm {
    let range = &row.prediction;
    (
        (
            range.geometric_range_m,
            range.sat_clock_s,
            range.transmit_time_j2000_s,
            array_to_vec3(range.sat_pos_ecef_m),
        ),
        row.range_m,
        media_term(row.media),
    )
}

/// Predict ranges for many requests, with the media delays that are stated. The first
/// request that fails fails the call.
fn observables_predict_ranges<'a>(
    env: Env<'a>,
    source: Term<'a>,
    requests: Vec<RequestTerm>,
    settings: PredictTerm,
    troposphere: Term<'a>,
    ionosphere: Term<'a>,
) -> NifResult<Term<'a>> {
    let media = MediaTerms::decode(troposphere, ionosphere)?;
    let requests: Result<Vec<_>, _> = requests
        .iter()
        .map(|requested| {
            let (sat, receiver, t_rx) = request(requested)?;
            Ok(RangePredictionRequest::new(sat, receiver, t_rx))
        })
        .collect();
    let requests = match requests {
        Ok(requests) => requests,
        Err(failure) => return Ok(settings.encode::<()>(env, Err(failure))),
    };
    with_source(source, |source| {
        let mut out = vec![NO_RANGE; requests.len()];
        let options = media.prediction(settings);
        let result = predict_ranges_with_media(source.states, &requests, options, &mut out);
        let rows = result.map(|()| out.iter().map(range_term).collect::<Vec<_>>());
        Ok(settings.encode(env, rows.map_err(PredictFailure::from)))
    })
}

nif_with_functions!(observables_predict_ranges(
    source,
    requests,
    settings,
    troposphere,
    ionosphere
));

const NO_RANGE: MediaRangePrediction = MediaRangePrediction {
    prediction: RangePrediction {
        geometric_range_m: 0.0,
        sat_clock_s: None,
        transmit_time_j2000_s: 0.0,
        sat_pos_ecef_m: [0.0; 3],
    },
    range_m: 0.0,
    media: AppliedMediaCorrections {
        troposphere_m: 0.0,
        ionosphere_m: 0.0,
        total_m: 0.0,
    },
};

/// The state of a satellite at the transmission of a signal.
struct StateRow(TransmitTimeSatelliteState);

impl Encoder for StateRow {
    fn encode<'a>(&self, env: Env<'a>) -> Term<'a> {
        let state = &self.0;
        (
            (
                state.transmit_time_j2000_s,
                state.signal_flight_time_s,
                state.transmit_offset_us,
                state.clock_s,
                state.geometric_range_m,
            ),
            array_to_vec3(state.transmit_position_ecef_m),
            array_to_vec3(state.position_ecef_m),
            array_to_vec3(state.velocity_m_s),
            array_to_vec3(state.los_unit),
        )
            .encode(env)
    }
}

fn observables_transmit_state<'a>(
    env: Env<'a>,
    source: Term<'a>,
    requested: RequestTerm,
    settings: PredictTerm,
) -> NifResult<Term<'a>> {
    let options = TransmitTimeOptions::default()
        .with_light_time(settings.light_time)
        .with_sagnac(settings.sagnac)
        .with_extrapolate(settings.extrapolate);
    with_source(source, |source| {
        let result = request(&requested).and_then(|(sat, receiver, t_rx)| {
            let state = transmit_time_satellite_state(source.states, sat, receiver, t_rx, options)?;
            Ok(StateRow(state))
        });
        Ok(settings.encode(env, result))
    })
}

nif_with_functions!(observables_transmit_state(source, requested, settings));

/// The state of a satellite at the transmission epoch of a pseudorange, as the positioning
/// models place it.
fn observables_pseudorange_transmit_state<'a>(
    env: Env<'a>,
    source: Term<'a>,
    requested: RequestTerm,
    pseudorange_m: f64,
    settings: PredictTerm,
) -> NifResult<Term<'a>> {
    with_source_beyond_records(source, settings.extrapolate, |source| {
        let result = request(&requested).and_then(|(sat, receiver, t_rx)| {
            let source = source.states;
            let t_tx = pseudorange_transmit_epoch_j2000_s(source, sat, t_rx, pseudorange_m)?;
            let sagnac = settings.sagnac;
            let state =
                pseudorange_transmit_satellite_state(source, sat, receiver, t_rx, t_tx, sagnac)?;
            Ok(StateRow(state))
        });
        Ok(settings.encode(env, result))
    })
}

nif_with_functions!(observables_pseudorange_transmit_state(
    source,
    requested,
    pseudorange_m,
    settings
));

/// The media delays in a direction: `{troposphere_m, ionosphere_m, total_m}`. The receiver
/// is `{lat_rad, lon_rad, height_m}`.
#[rustler::nif(schedule = "DirtyCpu")]
#[allow(clippy::too_many_arguments)]
fn observables_media_corrections<'a>(
    env: Env<'a>,
    receiver: Vec3,
    elevation_rad: f64,
    azimuth_rad: f64,
    t_rx_j2000_s: f64,
    carrier_hz: Option<f64>,
    troposphere: Term<'a>,
    ionosphere: Term<'a>,
) -> NifResult<Term<'a>> {
    let media = MediaTerms::decode(troposphere, ionosphere)?;
    let (lat_rad, lon_rad, height_m) = receiver;
    let Ok(receiver) = Wgs84Geodetic::new(lat_rad, lon_rad, height_m) else {
        return Ok((atoms::error(), atoms::invalid_receiver()).encode(env));
    };
    let result = observable_media_corrections(
        receiver,
        elevation_rad,
        azimuth_rad,
        t_rx_j2000_s,
        carrier_hz.unwrap_or(PredictOptions::default().carrier_hz),
        media.options(),
    );
    Ok(match result {
        Ok(media) => (atoms::ok(), media_term(media)).encode(env),
        Err(error) => (atoms::error(), failure_reason(env, error.into())).encode(env),
    })
}

/// The transmit-time geometry of a pseudorange, placed as the positioning
/// models place it (RTKLIB `satposs`): the transmission epoch is the reception
/// time tag less the pseudorange over `c`, less the satellite clock read there,
/// and the geometry is the source's state at that epoch with the `geodist`
/// range. The two clock terms a single-frequency model applies at that epoch
/// come with it.
///
/// Returns `{:ok, {scalars, vectors}}` with `scalars` =
/// `[transmit_time_j2000_s, signal_flight_time_s, transmit_offset_us,
/// sat_clock_s, geometric_range_m, elevation_deg, azimuth_deg,
/// sat_clock_relativity, single_frequency_group_delay_s]` and `vectors` =
/// `[sat_pos_ecef_m, los_unit]`, or `{:error, reason}`.
fn observables_pseudorange_transmit_geometry<'a>(
    env: Env<'a>,
    source: Term<'a>,
    requested: RequestTerm,
    pseudorange_m: f64,
    settings: PredictTerm,
) -> NifResult<Term<'a>> {
    let (sat, receiver, t_rx_j2000_s) = match request(&requested) {
        Ok(request) => request,
        Err(failure) => return Ok((atoms::error(), failure_reason(env, failure)).encode(env)),
    };
    with_source_beyond_records(source, settings.extrapolate, |source| {
        Ok(placed_geometry(
            env,
            source.states,
            sat,
            receiver,
            t_rx_j2000_s,
            pseudorange_m,
            settings.sagnac,
        ))
    })
}

nif_with_functions!(observables_pseudorange_transmit_geometry(
    source,
    requested,
    pseudorange_m,
    settings
));

fn placed_geometry<'a>(
    env: Env<'a>,
    source: &dyn ObservableEphemerisSource,
    sat: GnssSatelliteId,
    receiver_ecef_m: [f64; 3],
    t_rx_j2000_s: f64,
    pseudorange_m: f64,
    sagnac: bool,
) -> Term<'a> {
    let placed = pseudorange_transmit_epoch_j2000_s(source, sat, t_rx_j2000_s, pseudorange_m)
        .and_then(|t_tx| {
            pseudorange_transmit_geometry(source, sat, receiver_ecef_m, t_rx_j2000_s, t_tx, sagnac)
        });
    match placed {
        Ok(geometry) => {
            let t_tx = geometry.transmit_time_j2000_s;
            let scalars = vec![
                t_tx.encode(env),
                geometry.signal_flight_time_s.encode(env),
                geometry.transmit_offset_us.encode(env),
                geometry.sat_clock_s.encode(env),
                geometry.geometric_range_m.encode(env),
                geometry.elevation_deg.encode(env),
                geometry.azimuth_deg.encode(env),
                clock_relativity_term(env, source.clock_relativity_s(sat, t_tx)),
                source.single_frequency_group_delay_s(sat, t_tx).encode(env),
            ];
            let vectors = vec![
                array_to_vec3(geometry.sat_pos_ecef_m).encode(env),
                array_to_vec3(geometry.los_unit).encode(env),
            ];
            (atoms::ok(), (scalars, vectors)).encode(env)
        }
        Err(error) => (
            atoms::error(),
            failure_reason(env, PredictFailure::from(error)),
        )
            .encode(env),
    }
}

/// Predict emission-epoch state plus media corrections for many satellites.
#[allow(clippy::too_many_arguments)]
fn emission_media_batch<'a>(
    env: Env<'a>,
    source: Term<'a>,
    requests: Vec<EmissionRequestTerm>,
    receiver_ecef_m: Vec3,
    settings: PredictTerm,
    troposphere: Term<'a>,
    ionosphere: Term<'a>,
    min_elevation_rad: Option<f64>,
) -> NifResult<Term<'a>> {
    let requests: Result<Vec<_>, _> = requests
        .iter()
        .map(|(letter, prn, epoch)| Ok((sat_from_parts(letter, prn.0)?, *epoch)))
        .collect();
    let (satellites, epochs): (Vec<_>, Vec<_>) = match requests {
        Ok(requests) => requests.into_iter().unzip(),
        Err(failure) => return Ok(settings.encode::<()>(env, Err(failure))),
    };
    let media = MediaTerms::decode(troposphere, ionosphere)?;
    let options = EmissionMediaBatchOptions::default()
        .with_carrier_hz(settings.options().carrier_hz)
        .with_media(media.options())
        .with_min_elevation_rad(min_elevation_rad);
    with_source_beyond_records(source, settings.extrapolate, |source| {
        let batch = emission_media_batch_at_j2000_s(
            source.states,
            &satellites,
            &epochs,
            vec3_to_array(receiver_ecef_m),
            options,
        );
        let batch = batch.map(|batch| encode_emission_media_batch(env, &batch, settings.detailed));
        Ok(settings.encode(env, batch.map_err(PredictFailure::from)))
    })
}

nif_with_functions!(emission_media_batch(
    source,
    requests,
    receiver_ecef_m,
    settings,
    troposphere,
    ionosphere,
    min_elevation_rad
));

fn is_nil(term: Term<'_>) -> bool {
    term.is_atom()
        && term
            .atom_to_string()
            .map(|name| name == "nil")
            .unwrap_or(false)
}

fn encode_emission_media_batch<'a>(
    env: Env<'a>,
    batch: &EmissionMediaBatch,
    detailed: bool,
) -> Term<'a> {
    let positions: Vec<Term<'a>> = batch
        .positions_ecef_m
        .iter()
        .map(|position| match position {
            Some(position) => array_to_vec3(*position).encode(env),
            None => rustler::types::atom::nil().encode(env),
        })
        .collect();
    let statuses: Vec<Term<'a>> = batch
        .statuses
        .iter()
        .map(|status| emission_status_atom(*status).encode(env))
        .collect();
    let element_errors: Vec<Term<'a>> = batch
        .element_errors
        .iter()
        .map(|error| match error {
            Some(error) if detailed => {
                detailed_failure_term(env, PredictFailure::from(error.clone()))
            }
            Some(error) => failure_reason(env, PredictFailure::from(error.clone())),
            None => rustler::types::atom::nil().encode(env),
        })
        .collect();
    (
        positions,
        batch.clocks_s.clone(),
        batch.ionosphere_slant_delays_m.clone(),
        batch.troposphere_delays_m.clone(),
        statuses,
        element_errors,
    )
        .encode(env)
}

fn emission_status_atom(status: EmissionMediaStatus) -> rustler::Atom {
    match status {
        EmissionMediaStatus::Valid => atoms::valid(),
        EmissionMediaStatus::Gap => atoms::gap(),
        EmissionMediaStatus::BelowElevationCutoff => atoms::below_elevation_cutoff(),
        EmissionMediaStatus::Error => atoms::error(),
    }
}

fn decode_media_troposphere(term: Term<'_>) -> NifResult<Option<ObservableTroposphereCorrection>> {
    if is_nil(term) {
        return Ok(None);
    }
    if let Ok((pressure_hpa, temperature_k, relative_humidity)) = term.decode::<(f64, f64, f64)>() {
        let met = Met::new(pressure_hpa, temperature_k, relative_humidity)
            .map_err(crate::errors::invalid_input)?;
        return Ok(Some(ObservableTroposphereCorrection {
            met,
            mapping: MappingModel::Niell,
        }));
    }
    let (pressure_hpa, temperature_k, relative_humidity, mapping_term): (f64, f64, f64, Term) =
        term.decode()
            .map_err(|_| Error::Term(Box::new((atoms::invalid_option(), atoms::troposphere()))))?;
    let met = Met::new(pressure_hpa, temperature_k, relative_humidity)
        .map_err(crate::errors::invalid_input)?;
    let mapping = if let Ok(atom) = mapping_term.decode::<Atom>() {
        if atom == atoms::niell() {
            MappingModel::Niell
        } else {
            return Err(Error::Term(Box::new((
                atoms::invalid_option(),
                atoms::troposphere(),
            ))));
        }
    } else if let Ok((tag, ah, aw)) = mapping_term.decode::<(Atom, f64, f64)>() {
        if tag == atoms::vmf1() {
            MappingModel::Vmf1 { ah, aw }
        } else {
            return Err(Error::Term(Box::new((
                atoms::invalid_option(),
                atoms::troposphere(),
            ))));
        }
    } else {
        return Err(Error::Term(Box::new((
            atoms::invalid_option(),
            atoms::troposphere(),
        ))));
    };
    Ok(Some(ObservableTroposphereCorrection { met, mapping }))
}

/// The media corrections that a caller states.
struct MediaTerms {
    troposphere: Option<ObservableTroposphereCorrection>,
    ionosphere: OwnedIonosphereMedia,
}

impl MediaTerms {
    fn decode(troposphere: Term<'_>, ionosphere: Term<'_>) -> NifResult<Self> {
        Ok(Self {
            troposphere: decode_media_troposphere(troposphere)?,
            ionosphere: decode_media_ionosphere(ionosphere)?,
        })
    }

    fn options(&self) -> ObservableMediaOptions<'_> {
        ObservableMediaOptions::default()
            .with_troposphere(self.troposphere)
            .with_ionosphere(self.ionosphere.as_correction())
    }

    fn prediction(&self, settings: PredictTerm) -> MediaPredictOptions<'_> {
        MediaPredictOptions::default()
            .with_prediction(settings.options())
            .with_media(self.options())
    }
}

enum OwnedIonosphereMedia {
    None,
    Broadcast(IonoModel),
    Ionex(ResourceArc<IonexResource>),
    IonexWithPolicy(
        ResourceArc<IonexResource>,
        sidereon_core::atmosphere::IonexSlantPolicy,
    ),
}

impl OwnedIonosphereMedia {
    fn as_correction(&self) -> Option<ObservableIonosphereCorrection<'_>> {
        match self {
            Self::None => None,
            Self::Broadcast(model) => Some(ObservableIonosphereCorrection::Broadcast(*model)),
            Self::Ionex(res) => Some(ObservableIonosphereCorrection::Ionex(&res.ionex)),
            Self::IonexWithPolicy(res, policy) => Some(
                ObservableIonosphereCorrection::IonexWithPolicy(&res.ionex, *policy),
            ),
        }
    }
}

fn decode_media_ionosphere(term: Term<'_>) -> NifResult<OwnedIonosphereMedia> {
    if is_nil(term) {
        return Ok(OwnedIonosphereMedia::None);
    }
    if let Ok((tag, alpha, beta)) = term.decode::<(Atom, Coeff4, Coeff4)>() {
        if tag == atoms::klobuchar() {
            let model = IonoModel::Klobuchar(KlobucharParams {
                alpha: [alpha.0, alpha.1, alpha.2, alpha.3],
                beta: [beta.0, beta.1, beta.2, beta.3],
            });
            return Ok(OwnedIonosphereMedia::Broadcast(model));
        }
    }
    if let Ok((tag, alpha, beta)) = term.decode::<(String, Coeff4, Coeff4)>() {
        if tag == "klobuchar" {
            let model = IonoModel::Klobuchar(KlobucharParams {
                alpha: [alpha.0, alpha.1, alpha.2, alpha.3],
                beta: [beta.0, beta.1, beta.2, beta.3],
            });
            return Ok(OwnedIonosphereMedia::Broadcast(model));
        }
    }
    if let Ok((tag, ai0, ai1, ai2)) = term.decode::<(Atom, f64, f64, f64)>() {
        if tag == atoms::galileo_nequick_g() {
            let model = IonoModel::GalileoNequickG(GalileoNequickCoeffs { ai0, ai1, ai2 });
            return Ok(OwnedIonosphereMedia::Broadcast(model));
        }
    }
    if let Ok((tag, ionex)) = term.decode::<(Atom, ResourceArc<IonexResource>)>() {
        if tag == atoms::ionex() {
            return Ok(OwnedIonosphereMedia::Ionex(ionex));
        }
    }
    if let Ok((tag, ionex)) = term.decode::<(String, ResourceArc<IonexResource>)>() {
        if tag == "ionex" {
            return Ok(OwnedIonosphereMedia::Ionex(ionex));
        }
    }
    if let Ok((tag, ionex, policy_term)) =
        term.decode::<(Atom, ResourceArc<IonexResource>, SlantPolicyTerm)>()
    {
        if tag == atoms::ionex_with_policy() {
            let policy = decode_slant_policy(term.get_env(), policy_term)?;
            return Ok(OwnedIonosphereMedia::IonexWithPolicy(ionex, policy));
        }
    }
    Err(Error::Term(Box::new((
        atoms::invalid_option(),
        atoms::ionosphere(),
    ))))
}

/// A prediction, its range with the media delays, and these.
type MediaRow = (PredictionRow, f64, MediaTerm);

fn media_row(
    settings: PredictTerm,
    source: &dyn ObservableEphemerisSource,
    sat: GnssSatelliteId,
    predicted: MediaPredictedObservables,
) -> MediaRow {
    (
        settings.row(source, sat, predicted.prediction),
        predicted.range_m,
        media_term(predicted.media),
    )
}

fn observables_predict_with_media<'a>(
    env: Env<'a>,
    source: Term<'a>,
    requested: RequestTerm,
    settings: PredictTerm,
    troposphere: Term<'a>,
    ionosphere: Term<'a>,
) -> NifResult<Term<'a>> {
    let media = MediaTerms::decode(troposphere, ionosphere)?;
    with_source(source, |source| {
        let options = media.prediction(settings);
        let result = request(&requested).and_then(|(sat, receiver, t_rx)| {
            let predicted = predict_with_media(source.states, sat, receiver, t_rx, options)?;
            Ok(media_row(settings, source.states, sat, predicted))
        });
        Ok(settings.encode(env, result))
    })
}

nif_with_functions!(observables_predict_with_media(
    source,
    requested,
    settings,
    troposphere,
    ionosphere
));

fn observables_predict_batch_with_media<'a>(
    env: Env<'a>,
    source: Term<'a>,
    requests: Vec<RequestTerm>,
    settings: PredictTerm,
    troposphere: Term<'a>,
    ionosphere: Term<'a>,
    parallel: bool,
) -> NifResult<Term<'a>> {
    let media = MediaTerms::decode(troposphere, ionosphere)?;
    with_source(source, |source| {
        let options = media.prediction(settings);
        let predict = |requests: &[PredictRequest]| match source.shared.filter(|_| parallel) {
            Some(shared) => predict_batch_with_media_parallel(shared, requests, options),
            None => predict_batch_with_media(source.states, requests, options),
        };
        let row = |sat, predicted| media_row(settings, source.states, sat, predicted);
        let rows = stitched(env, settings, &requests, predict, row);
        Ok((atoms::ok(), rows).encode(env))
    })
}

nif_with_functions!(observables_predict_batch_with_media(
    source,
    requests,
    settings,
    troposphere,
    ionosphere,
    parallel
));

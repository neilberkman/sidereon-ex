use crate::narrow::Int;
use rustler::{
    Encoder, Env, Error, NifMap, NifResult, NifTaggedEnum, NifUnitEnum, OwnedBinary, ResourceArc,
    Term,
};
use sidereon_core::astro::time::instant_from_j2000_seconds;
use sidereon_core::astro::time::model::{Instant, TimeScale};
use sidereon_core::bias::{
    ionosphere_free_coefficients, BiasDeparture, BiasEpoch, BiasError, BiasInfoRow, BiasKind,
    BiasLineRole, BiasLineTerminator, BiasLookup, BiasMode, BiasNotice, BiasObservableFamily,
    BiasReadPolicy, BiasRecord, BiasSet, BiasSinexHeader, BiasSlopeReference, BiasSourceLine,
    BiasTarget, CodeDcbOptions, Parsed,
};
use sidereon_core::{GnssSatelliteId, GnssSystem};

use crate::errors;

pub struct BiasResource {
    pub set: BiasSet,
}

#[rustler::resource_impl]
impl rustler::Resource for BiasResource {}

mod atoms {
    rustler::atoms! {
        ok,
        error,
        invalid_input,
        absent,
        unsupported_scale,
        ambiguous,
        carrier_frequency_required,
        invalid_carrier_frequency,
        carrier_frequency_unknown,
        undefined_slope_reference,
        invalid_epoch,
        unhandled,
        departure,
        invalid_utf8,
        repeated_declaration,
        conflicting_declaration,
        overlap,
        dcb_time_system_assumed,
        dcb_time_system_alias,
        header_layout,
        other_version,
        missing_footer,
        content_after_footer,
        unexpected_control_line,
        unclosed_block,
        unopened_block_end,
        mismatched_block_end,
        nested_block,
        missing_block,
        unknown_block,
        block_start_suffix,
        data_outside_block,
        missing_declaration,
        unsupported_bias_mode,
        non_standard_time_system,
        header_mode_mismatch,
        unknown_dcb_time_system,
        estimate_count_mismatch,
        unknown_observable,
        unsupported_version,
        missing_dcb_metadata,
        missing_clock_reference,
        missing_writer_metadata,
        utf8,
        unsupported_time_system,
        dcb_record_mismatch,
        io,
        other
    }
}

#[derive(Debug, Clone, rustler::NifMap)]
struct BiasRecordTerm {
    kind: String,
    target: String,
    svn: Option<String>,
    obs1: String,
    obs2: Option<String>,
    valid_from: Option<String>,
    valid_until: Option<String>,
    value: f64,
    sigma: Option<f64>,
    slope: Option<f64>,
    slope_sigma: Option<f64>,
    family: String,
    unit: String,
    line: Option<u64>,
    slope_reference: SlopeReferenceTerm,
    epoch_text: (String, String),
}

/// The epoch a sloped value refers to.
#[derive(Debug, Clone, NifTaggedEnum)]
enum SlopeReferenceTerm {
    Midpoint(String, String),
    Start(String),
    End(String),
    Undefined,
}

impl From<BiasSlopeReference> for SlopeReferenceTerm {
    fn from(reference: BiasSlopeReference) -> Self {
        match reference {
            BiasSlopeReference::Midpoint { start, end } => {
                Self::Midpoint(start.format_sinex(), end.format_sinex())
            }
            BiasSlopeReference::Start(epoch) => Self::Start(epoch.format_sinex()),
            BiasSlopeReference::End(epoch) => Self::End(epoch.format_sinex()),
            BiasSlopeReference::Undefined => Self::Undefined,
        }
    }
}

/// The records an available lookup value comes from and the covering records a
/// later start overrides, as indices into the product's records.
#[derive(Debug, Clone, rustler::NifMap)]
struct LookupProvenanceTerm {
    records: Vec<u64>,
    overridden: Vec<u64>,
}

#[derive(Debug, Clone, rustler::NifMap)]
struct BiasInfoTerm {
    records: i64,
    skipped_records: i64,
    mode: String,
    time_scale: Option<String>,
    time_system_label: Option<String>,
}

#[derive(Debug, Clone, rustler::NifMap)]
struct CodeDcbOptionsTerm {
    obs1: String,
    obs2: String,
    year: i32,
    month: Int<u8>,
    time_scale: String,
    receiver_system: Option<String>,
}

fn parse_time_scale(value: &str) -> NifResult<TimeScale> {
    Ok(match value {
        "UTC" => TimeScale::Utc,
        "TAI" => TimeScale::Tai,
        "TT" => TimeScale::Tt,
        "TDB" => TimeScale::Tdb,
        "GPST" => TimeScale::Gpst,
        "GST" => TimeScale::Gst,
        "BDT" => TimeScale::Bdt,
        "GLONASST" => TimeScale::Glonasst,
        "QZSST" => TimeScale::Qzsst,
        _ => return Err(Error::Term(Box::new("unknown time scale"))),
    })
}

fn read_policy(label: &str) -> NifResult<BiasReadPolicy> {
    match label {
        "strict" => Ok(BiasReadPolicy::Strict),
        "lenient" => Ok(BiasReadPolicy::Lenient),
        _ => Err(Error::Term(Box::new("unknown bias read policy"))),
    }
}

fn dcb_options(term: Option<CodeDcbOptionsTerm>) -> NifResult<Option<CodeDcbOptions>> {
    term.map(|opts| {
        let receiver_system = match opts.receiver_system {
            Some(letter) => Some(crate::sp3::system_from_letter(&letter)?),
            None => None,
        };
        let mut options = CodeDcbOptions::new(
            (opts.obs1, opts.obs2),
            opts.year,
            opts.month.0,
            parse_time_scale(&opts.time_scale)?,
        );
        options.receiver_system = receiver_system;
        Ok(options)
    })
    .transpose()
}

fn sat_id(token: &str) -> NifResult<GnssSatelliteId> {
    if token.len() < 2 || !token.is_char_boundary(1) {
        return Err(Error::Term(Box::new("invalid satellite id")));
    }
    let (system, prn) = token.split_at(1);
    let system = crate::sp3::system_from_letter(system)?;
    let prn: u8 = prn
        .parse()
        .map_err(|_| Error::Term(Box::new("invalid satellite prn")))?;
    GnssSatelliteId::new(system, prn).map_err(errors::invalid_input)
}

/// The epoch of a lookup in the stated scale, or in that of the product.
fn query_instant(set: &BiasSet, scale: Option<String>, j2000_s: f64) -> NifResult<Instant> {
    let scale = match scale {
        Some(scale) => parse_time_scale(&scale)?,
        // A product without a scale gives no value in any scale, and the lookup says so.
        None => set.time_scale().unwrap_or(TimeScale::Gpst),
    };
    instant_from_j2000_seconds(scale, j2000_s)
        .map_err(crate::time::conversion_as_model_error)
        .map_err(crate::tropo::time_model_error_detail)
}

fn kind_label(kind: BiasKind) -> &'static str {
    match kind {
        BiasKind::Osb => "osb",
        BiasKind::Dsb => "dsb",
        BiasKind::Isb => "isb",
    }
}

fn target_label(target: &BiasTarget) -> String {
    match target {
        BiasTarget::System(system) => system.as_str().to_string(),
        BiasTarget::Satellite(sat) => sat.to_string(),
        BiasTarget::Receiver { system, station } => format!("{}:{station}", system.as_str()),
        BiasTarget::SatelliteReceiver { sat, station } => format!("{sat}:{station}"),
    }
}

fn record_term(record: &BiasRecord) -> BiasRecordTerm {
    BiasRecordTerm {
        kind: kind_label(record.kind).to_string(),
        target: target_label(&record.target),
        svn: record.svn.clone(),
        obs1: record.obs1.clone(),
        obs2: record.obs2.clone(),
        valid_from: record.valid_from.map(|e| e.format_sinex()),
        valid_until: record.valid_until.map(|e| e.format_sinex()),
        value: record.value,
        sigma: record.sigma,
        slope: record.slope,
        slope_sigma: record.slope_sigma,
        family: family_label(record.family).to_string(),
        unit: record.unit.label().to_string(),
        line: record.line.map(|line| line as u64),
        slope_reference: record.slope_reference().into(),
        epoch_text: record.raw_epochs.clone(),
    }
}

fn family_label(family: BiasObservableFamily) -> &'static str {
    match family {
        BiasObservableFamily::Code => "code",
        BiasObservableFamily::Phase => "phase",
        BiasObservableFamily::Mixed => "mixed",
    }
}

fn indices(values: &[usize]) -> Vec<u64> {
    values.iter().map(|&index| index as u64).collect()
}

/// `{:ok, value, %{records: [index], overridden: [index]}}` for an available
/// value, `{:error, reason}` for every other lookup status.
fn encode_lookup<'a>(env: Env<'a>, lookup: BiasLookup) -> Term<'a> {
    match lookup {
        BiasLookup::Available {
            value,
            records,
            overridden,
        } => {
            let provenance = LookupProvenanceTerm {
                records: indices(&records),
                overridden: indices(&overridden),
            };
            (atoms::ok(), value, provenance).encode(env)
        }
        BiasLookup::Absent => (atoms::error(), atoms::absent()).encode(env),
        BiasLookup::UnsupportedScale { product, query } => (
            atoms::error(),
            (
                atoms::unsupported_scale(),
                product.map(|scale| scale.abbrev().to_string()),
                query.abbrev().to_string(),
            ),
        )
            .encode(env),
        BiasLookup::Ambiguous { records } => {
            (atoms::error(), (atoms::ambiguous(), indices(&records))).encode(env)
        }
        BiasLookup::CarrierFrequencyRequired { record } => (
            atoms::error(),
            (atoms::carrier_frequency_required(), record as u64),
        )
            .encode(env),
        BiasLookup::InvalidCarrierFrequency => {
            (atoms::error(), atoms::invalid_carrier_frequency()).encode(env)
        }
        BiasLookup::CarrierFrequencyUnknown { observable } => (
            atoms::error(),
            (atoms::carrier_frequency_unknown(), observable),
        )
            .encode(env),
        BiasLookup::UndefinedSlopeReference { record } => (
            atoms::error(),
            (atoms::undefined_slope_reference(), record as u64),
        )
            .encode(env),
        BiasLookup::InvalidEpoch => (atoms::error(), atoms::invalid_epoch()).encode(env),
        other => (atoms::error(), (atoms::unhandled(), format!("{other:?}"))).encode(env),
    }
}

fn mode_label(mode: BiasMode) -> &'static str {
    match mode {
        BiasMode::Absolute => "absolute",
        BiasMode::Relative => "relative",
        BiasMode::Unspecified => "unspecified",
    }
}

fn encode_departure<'a>(env: Env<'a>, departure: &BiasDeparture) -> Term<'a> {
    match departure {
        BiasDeparture::HeaderLayout { reason } => (atoms::header_layout(), *reason).encode(env),
        BiasDeparture::OtherVersion { version } => {
            (atoms::other_version(), version.as_str()).encode(env)
        }
        BiasDeparture::MissingFooter => atoms::missing_footer().encode(env),
        BiasDeparture::ContentAfterFooter { line } => {
            (atoms::content_after_footer(), *line as u64).encode(env)
        }
        BiasDeparture::UnexpectedControlLine { line } => {
            (atoms::unexpected_control_line(), *line as u64).encode(env)
        }
        BiasDeparture::UnclosedBlock { name, line } => {
            (atoms::unclosed_block(), name.as_str(), *line as u64).encode(env)
        }
        BiasDeparture::UnopenedBlockEnd { name, line } => {
            (atoms::unopened_block_end(), name.as_str(), *line as u64).encode(env)
        }
        BiasDeparture::MismatchedBlockEnd { open, close, line } => (
            atoms::mismatched_block_end(),
            open.as_str(),
            close.as_str(),
            *line as u64,
        )
            .encode(env),
        BiasDeparture::NestedBlock { open, inner, line } => (
            atoms::nested_block(),
            open.as_str(),
            inner.as_str(),
            *line as u64,
        )
            .encode(env),
        BiasDeparture::MissingBlock { name } => (atoms::missing_block(), *name).encode(env),
        BiasDeparture::UnknownBlock { name, line } => {
            (atoms::unknown_block(), name.as_str(), *line as u64).encode(env)
        }
        BiasDeparture::BlockStartSuffix { line } => {
            (atoms::block_start_suffix(), *line as u64).encode(env)
        }
        BiasDeparture::DataOutsideBlock { line } => {
            (atoms::data_outside_block(), *line as u64).encode(env)
        }
        BiasDeparture::MissingDeclaration { keyword } => {
            (atoms::missing_declaration(), *keyword).encode(env)
        }
        BiasDeparture::UnsupportedBiasMode { line, label } => {
            (atoms::unsupported_bias_mode(), *line as u64, label.as_str()).encode(env)
        }
        BiasDeparture::NonStandardTimeSystem { line, label } => (
            atoms::non_standard_time_system(),
            *line as u64,
            label.as_str(),
        )
            .encode(env),
        BiasDeparture::HeaderModeMismatch {
            header,
            description,
        } => (
            atoms::header_mode_mismatch(),
            header.as_str(),
            mode_label(*description),
        )
            .encode(env),
        BiasDeparture::UnknownDcbTimeSystem { line, label } => (
            atoms::unknown_dcb_time_system(),
            *line as u64,
            label.as_str(),
        )
            .encode(env),
        BiasDeparture::EstimateCountMismatch {
            declared,
            solution_rows,
        } => (
            atoms::estimate_count_mismatch(),
            *declared,
            *solution_rows as u64,
        )
            .encode(env),
        other => (atoms::other(), format!("{other:?}")).encode(env),
    }
}

fn encode_notice<'a>(env: Env<'a>, notice: &BiasNotice) -> Term<'a> {
    match notice {
        BiasNotice::Departure(departure) => {
            (atoms::departure(), encode_departure(env, departure)).encode(env)
        }
        BiasNotice::InvalidUtf8 { line } => (atoms::invalid_utf8(), *line as u64).encode(env),
        BiasNotice::RepeatedDeclaration { line, keyword } => {
            (atoms::repeated_declaration(), *line as u64, *keyword).encode(env)
        }
        BiasNotice::ConflictingDeclaration { line, keyword } => {
            (atoms::conflicting_declaration(), *line as u64, *keyword).encode(env)
        }
        BiasNotice::Overlap { first, second } => {
            (atoms::overlap(), *first as u64, *second as u64).encode(env)
        }
        BiasNotice::DcbTimeSystemAssumed => atoms::dcb_time_system_assumed().encode(env),
        BiasNotice::DcbTimeSystemAlias { line, label } => {
            (atoms::dcb_time_system_alias(), *line as u64, label.as_str()).encode(env)
        }
        other => (atoms::other(), format!("{other:?}")).encode(env),
    }
}

fn encode_bias_error<'a>(env: Env<'a>, error: &BiasError) -> Term<'a> {
    match error {
        BiasError::InvalidInput { field, reason } => {
            (atoms::invalid_input(), *field, *reason).encode(env)
        }
        BiasError::InvalidEpoch => atoms::invalid_epoch().encode(env),
        BiasError::UnknownObservable { code } => {
            (atoms::unknown_observable(), code.as_str()).encode(env)
        }
        BiasError::UnsupportedVersion { version } => {
            (atoms::unsupported_version(), version.as_str()).encode(env)
        }
        BiasError::MissingDcbMetadata => atoms::missing_dcb_metadata().encode(env),
        BiasError::MissingClockReference => atoms::missing_clock_reference().encode(env),
        BiasError::MissingWriterMetadata { field } => {
            (atoms::missing_writer_metadata(), *field).encode(env)
        }
        BiasError::Utf8 => atoms::utf8().encode(env),
        BiasError::Departure { departure } => {
            (atoms::departure(), encode_departure(env, departure)).encode(env)
        }
        BiasError::InvalidUtf8Line { line } => (atoms::invalid_utf8(), *line as u64).encode(env),
        BiasError::UnsupportedTimeSystem { scale } => (
            atoms::unsupported_time_system(),
            scale.map(|value| value.abbrev()),
        )
            .encode(env),
        BiasError::DcbRecordMismatch { record, field } => {
            (atoms::dcb_record_mismatch(), *record as u64, *field).encode(env)
        }
    }
}

fn encode_bias_read_error<'a>(env: Env<'a>, error: &sidereon::Error) -> Term<'a> {
    if let sidereon::Error::Bias(error) = error {
        encode_bias_error(env, error)
    } else if let sidereon::Error::Io(error) = error {
        (atoms::io(), error.to_string()).encode(env)
    } else {
        (atoms::other(), error.to_string()).encode(env)
    }
}

fn encode_bias_set_result<'a>(env: Env<'a>, result: Result<BiasSet, sidereon::Error>) -> Term<'a> {
    match result {
        Ok(set) => ResourceArc::new(BiasResource { set }).encode(env),
        Err(error) => (atoms::error(), encode_bias_read_error(env, &error)).encode(env),
    }
}

fn encode_bias_parsed_result<'a>(
    env: Env<'a>,
    result: Result<Parsed<BiasSet>, sidereon::Error>,
) -> Term<'a> {
    match result {
        Ok(parsed) => (
            atoms::ok(),
            ResourceArc::new(BiasResource { set: parsed.value }),
            parsed.diagnostics.skips.len() as i64,
        )
            .encode(env),
        Err(error) => (atoms::error(), encode_bias_read_error(env, &error)).encode(env),
    }
}

fn bytes_to_binary<'a>(env: Env<'a>, bytes: &[u8]) -> Term<'a> {
    let mut binary = OwnedBinary::new(bytes.len()).expect("allocate bias product binary");
    binary.as_mut_slice().copy_from_slice(bytes);
    binary.release(env).encode(env)
}

fn info_term(set: &BiasSet) -> BiasInfoTerm {
    BiasInfoTerm {
        records: set.records().len() as i64,
        skipped_records: set.skipped_records() as i64,
        mode: mode_label(set.mode()).to_string(),
        time_scale: set.time_scale().map(|scale| scale.abbrev().to_string()),
        time_system_label: set.time_system_label().map(str::to_string),
    }
}

#[rustler::nif(schedule = "DirtyCpu")]
fn bias_parse_sinex<'a>(
    env: Env<'a>,
    bytes: rustler::Binary,
    policy: String,
) -> NifResult<Term<'a>> {
    Ok(encode_bias_set_result(
        env,
        sidereon::parse_bias_sinex_with_policy(bytes.as_slice(), read_policy(&policy)?),
    ))
}

#[rustler::nif(schedule = "DirtyCpu")]
fn bias_parse_sinex_lossy<'a>(
    env: Env<'a>,
    bytes: rustler::Binary,
    policy: String,
) -> NifResult<Term<'a>> {
    Ok(encode_bias_parsed_result(
        env,
        sidereon::parse_bias_sinex_lossy_with_policy(bytes.as_slice(), read_policy(&policy)?),
    ))
}

#[rustler::nif(schedule = "DirtyCpu")]
fn bias_load_sinex<'a>(env: Env<'a>, path: String, policy: String) -> NifResult<Term<'a>> {
    Ok(encode_bias_set_result(
        env,
        sidereon::load_bias_sinex_with_policy(path, read_policy(&policy)?),
    ))
}

#[rustler::nif(schedule = "DirtyCpu")]
fn bias_load_sinex_lossy<'a>(env: Env<'a>, path: String, policy: String) -> NifResult<Term<'a>> {
    Ok(encode_bias_parsed_result(
        env,
        sidereon::load_bias_sinex_lossy_with_policy(path, read_policy(&policy)?),
    ))
}

#[rustler::nif(schedule = "DirtyCpu")]
fn bias_parse_code_dcb<'a>(
    env: Env<'a>,
    bytes: rustler::Binary,
    options: Option<CodeDcbOptionsTerm>,
    policy: String,
) -> NifResult<Term<'a>> {
    Ok(encode_bias_set_result(
        env,
        sidereon::parse_code_dcb_with_policy(
            bytes.as_slice(),
            dcb_options(options)?,
            read_policy(&policy)?,
        ),
    ))
}

#[rustler::nif(schedule = "DirtyCpu")]
fn bias_parse_code_dcb_lossy<'a>(
    env: Env<'a>,
    bytes: rustler::Binary,
    options: Option<CodeDcbOptionsTerm>,
    policy: String,
) -> NifResult<Term<'a>> {
    Ok(encode_bias_parsed_result(
        env,
        sidereon::parse_code_dcb_lossy_with_policy(
            bytes.as_slice(),
            dcb_options(options)?,
            read_policy(&policy)?,
        ),
    ))
}

#[rustler::nif(schedule = "DirtyCpu")]
fn bias_load_code_dcb<'a>(
    env: Env<'a>,
    path: String,
    options: Option<CodeDcbOptionsTerm>,
    policy: String,
) -> NifResult<Term<'a>> {
    Ok(encode_bias_set_result(
        env,
        sidereon::load_code_dcb_with_policy(path, dcb_options(options)?, read_policy(&policy)?),
    ))
}

#[rustler::nif(schedule = "DirtyCpu")]
fn bias_load_code_dcb_lossy<'a>(
    env: Env<'a>,
    path: String,
    options: Option<CodeDcbOptionsTerm>,
    policy: String,
) -> NifResult<Term<'a>> {
    Ok(encode_bias_parsed_result(
        env,
        sidereon::load_code_dcb_lossy_with_policy(
            path,
            dcb_options(options)?,
            read_policy(&policy)?,
        ),
    ))
}

#[rustler::nif(schedule = "DirtyCpu")]
fn bias_write_sinex<'a>(env: Env<'a>, handle: ResourceArc<BiasResource>) -> Term<'a> {
    match sidereon::bias::write_bias_sinex(&handle.set) {
        Ok(text) => (atoms::ok(), text).encode(env),
        Err(error) => (atoms::error(), encode_bias_error(env, &error)).encode(env),
    }
}

#[rustler::nif(schedule = "DirtyCpu")]
fn bias_write_sinex_bytes<'a>(env: Env<'a>, handle: ResourceArc<BiasResource>) -> Term<'a> {
    match sidereon::bias::write_bias_sinex_bytes(&handle.set) {
        Ok(bytes) => (atoms::ok(), bytes_to_binary(env, &bytes)).encode(env),
        Err(error) => (atoms::error(), encode_bias_error(env, &error)).encode(env),
    }
}

#[rustler::nif(schedule = "DirtyCpu")]
fn bias_write_code_dcb<'a>(env: Env<'a>, handle: ResourceArc<BiasResource>) -> Term<'a> {
    match sidereon::bias::write_code_dcb(&handle.set) {
        Ok(text) => (atoms::ok(), text).encode(env),
        Err(error) => (atoms::error(), encode_bias_error(env, &error)).encode(env),
    }
}

#[rustler::nif(schedule = "DirtyCpu")]
fn bias_write_code_dcb_bytes<'a>(env: Env<'a>, handle: ResourceArc<BiasResource>) -> Term<'a> {
    match sidereon::bias::write_code_dcb_bytes(&handle.set) {
        Ok(bytes) => (atoms::ok(), bytes_to_binary(env, &bytes)).encode(env),
        Err(error) => (atoms::error(), encode_bias_error(env, &error)).encode(env),
    }
}

#[rustler::nif]
fn bias_info(handle: ResourceArc<BiasResource>) -> BiasInfoTerm {
    info_term(&handle.set)
}

/// Non-fatal findings about the product, each a tagged tuple.
#[rustler::nif(schedule = "DirtyCpu")]
fn bias_notices<'a>(env: Env<'a>, handle: ResourceArc<BiasResource>) -> Vec<Term<'a>> {
    handle
        .set
        .notices()
        .iter()
        .map(|notice| encode_notice(env, notice))
        .collect()
}

#[rustler::nif(schedule = "DirtyCpu")]
fn bias_records(handle: ResourceArc<BiasResource>) -> Vec<BiasRecordTerm> {
    handle.set.records().iter().map(record_term).collect()
}

#[rustler::nif]
fn bias_code_osb<'a>(
    env: Env<'a>,
    handle: ResourceArc<BiasResource>,
    satellite_id: String,
    obs: String,
    epoch_j2000_s: f64,
    scale: Option<String>,
) -> NifResult<Term<'a>> {
    let sat = sat_id(&satellite_id)?;
    let epoch = query_instant(&handle.set, scale, epoch_j2000_s)?;
    Ok(encode_lookup(
        env,
        handle.set.code_osb_seconds(sat, &obs, epoch),
    ))
}

#[rustler::nif]
fn bias_code_dsb<'a>(
    env: Env<'a>,
    handle: ResourceArc<BiasResource>,
    satellite_id: String,
    obs1: String,
    obs2: String,
    epoch_j2000_s: f64,
    scale: Option<String>,
) -> NifResult<Term<'a>> {
    let sat = sat_id(&satellite_id)?;
    let epoch = query_instant(&handle.set, scale, epoch_j2000_s)?;
    Ok(encode_lookup(
        env,
        handle.set.code_dsb_seconds(sat, &obs1, &obs2, epoch),
    ))
}

#[rustler::nif]
fn bias_phase_osb<'a>(
    env: Env<'a>,
    handle: ResourceArc<BiasResource>,
    satellite_id: String,
    obs: String,
    epoch_j2000_s: f64,
    carrier_hz: Option<f64>,
    scale: Option<String>,
) -> NifResult<Term<'a>> {
    let sat = sat_id(&satellite_id)?;
    let epoch = query_instant(&handle.set, scale, epoch_j2000_s)?;
    Ok(encode_lookup(
        env,
        handle.set.phase_osb_cycles(sat, &obs, epoch, carrier_hz),
    ))
}

/// Whose signal a receiver bias is for: every satellite of a system, or one satellite.
enum ReceiverSignal {
    System(GnssSystem),
    Satellite(GnssSatelliteId),
}

impl ReceiverSignal {
    fn read(token: &str) -> NifResult<Self> {
        if token.chars().count() == 1 {
            crate::sp3::system_from_letter(token).map(Self::System)
        } else {
            sat_id(token).map(Self::Satellite)
        }
    }
}

#[rustler::nif]
fn bias_receiver_code_osb<'a>(
    env: Env<'a>,
    handle: ResourceArc<BiasResource>,
    signal: String,
    station: String,
    obs: String,
    epoch_j2000_s: f64,
    scale: Option<String>,
) -> NifResult<Term<'a>> {
    let set = &handle.set;
    let epoch = query_instant(set, scale, epoch_j2000_s)?;
    let lookup = match ReceiverSignal::read(&signal)? {
        ReceiverSignal::System(system) => {
            set.receiver_code_osb_seconds(system, &station, &obs, epoch)
        }
        ReceiverSignal::Satellite(sat) => {
            set.sat_receiver_code_osb_seconds(sat, &station, &obs, epoch)
        }
    };
    Ok(encode_lookup(env, lookup))
}

#[rustler::nif]
#[allow(clippy::too_many_arguments)]
fn bias_receiver_code_dsb<'a>(
    env: Env<'a>,
    handle: ResourceArc<BiasResource>,
    signal: String,
    station: String,
    obs1: String,
    obs2: String,
    epoch_j2000_s: f64,
    scale: Option<String>,
) -> NifResult<Term<'a>> {
    let set = &handle.set;
    let epoch = query_instant(set, scale, epoch_j2000_s)?;
    let lookup = match ReceiverSignal::read(&signal)? {
        ReceiverSignal::System(system) => {
            set.receiver_code_dsb_seconds(system, &station, &obs1, &obs2, epoch)
        }
        ReceiverSignal::Satellite(sat) => {
            set.sat_receiver_code_dsb_seconds(sat, &station, &obs1, &obs2, epoch)
        }
    };
    Ok(encode_lookup(env, lookup))
}

#[rustler::nif]
#[allow(clippy::too_many_arguments)]
fn bias_code_bias_model<'a>(
    env: Env<'a>,
    handle: ResourceArc<BiasResource>,
    satellite_id: String,
    used: (String, String),
    used_frequencies_hz: (f64, f64),
    clock_reference: (String, String),
    epoch_j2000_s: f64,
    glonass_channel: Option<Int<i8>>,
    scale: Option<String>,
) -> NifResult<Term<'a>> {
    let glonass_channel = glonass_channel.map(|Int(value)| value);
    let sat = sat_id(&satellite_id)?;
    let epoch = query_instant(&handle.set, scale, epoch_j2000_s)?;
    Ok(encode_lookup(
        env,
        handle.set.code_bias_model_m(
            sat,
            (&used.0, &used.1),
            used_frequencies_hz,
            glonass_channel,
            (&clock_reference.0, &clock_reference.1),
            epoch,
        ),
    ))
}

/// The clock-reference observables of each system, by its letter.
#[rustler::nif]
fn bias_clock_reference(handle: ResourceArc<BiasResource>) -> Vec<(String, (String, String))> {
    handle
        .set
        .clock_reference()
        .per_system
        .iter()
        .map(|(system, pair)| (system.letter().to_string(), pair.clone()))
        .collect()
}

#[derive(NifMap)]
#[rustler(encode)]
struct InfoRowTerm {
    keyword: String,
    value: String,
    line: usize,
}

impl From<&BiasInfoRow> for InfoRowTerm {
    fn from(row: &BiasInfoRow) -> Self {
        Self {
            keyword: row.keyword.clone(),
            value: row.value.clone(),
            line: row.line,
        }
    }
}

/// Year, day of the year and second of the day.
type EpochTerm = (i32, Int<u16>, u32);

fn epoch_term(epoch: BiasEpoch) -> EpochTerm {
    (epoch.year, Int(epoch.day_of_year), epoch.second_of_day)
}

#[derive(NifMap)]
#[rustler(encode)]
struct SinexHeaderTerm {
    version: String,
    file_agency: Option<String>,
    creation_time: Option<String>,
    creation_epoch: Option<EpochTerm>,
    data_agency: Option<String>,
    start: Option<String>,
    end: Option<String>,
    mode: Option<String>,
    estimate_count: Option<String>,
    estimate_count_value: Option<u64>,
}

impl From<&BiasSinexHeader> for SinexHeaderTerm {
    fn from(header: &BiasSinexHeader) -> Self {
        Self {
            version: header.version.clone(),
            file_agency: header.file_agency.clone(),
            creation_time: header.creation_time.clone(),
            creation_epoch: header.creation_epoch().map(epoch_term),
            data_agency: header.data_agency.clone(),
            start: header.start.clone(),
            end: header.end.clone(),
            mode: header.mode.clone(),
            estimate_count: header.estimate_count.clone(),
            estimate_count_value: header.estimate_count_value(),
        }
    }
}

#[derive(NifMap)]
#[rustler(encode)]
struct HeaderTerm {
    sinex: Option<SinexHeaderTerm>,
    file_reference: Vec<InfoRowTerm>,
    description: Vec<InfoRowTerm>,
    dcb_meta: Option<CodeDcbOptionsTerm>,
}

#[rustler::nif]
fn bias_header(handle: ResourceArc<BiasResource>) -> HeaderTerm {
    let header = handle.set.header();
    HeaderTerm {
        sinex: header.sinex.as_ref().map(Into::into),
        file_reference: header.file_reference.iter().map(Into::into).collect(),
        description: header.description.iter().map(Into::into).collect(),
        dcb_meta: header.dcb_meta.as_ref().map(|meta| CodeDcbOptionsTerm {
            obs1: meta.pair.0.clone(),
            obs2: meta.pair.1.clone(),
            year: meta.year,
            month: Int(meta.month),
            time_scale: meta.time_scale.abbrev().to_string(),
            receiver_system: meta
                .receiver_system
                .map(|system| system.letter().to_string()),
        }),
    }
}

/// A copy of the set after `change`, or the reason the engine refuses the change.
fn changed<'a>(
    env: Env<'a>,
    handle: &BiasResource,
    change: impl FnOnce(&mut BiasSet) -> Result<(), BiasError>,
) -> Term<'a> {
    let mut set = handle.set.clone();
    match change(&mut set) {
        Ok(()) => ResourceArc::new(BiasResource { set }).encode(env),
        Err(error) => (atoms::error(), encode_bias_error(env, &error)).encode(env),
    }
}

#[rustler::nif(schedule = "DirtyCpu")]
fn bias_set_sinex_header<'a>(
    env: Env<'a>,
    handle: ResourceArc<BiasResource>,
    file_agency: String,
    creation_time: EpochTerm,
    data_agency: String,
    start: Option<EpochTerm>,
    end: Option<EpochTerm>,
) -> Term<'a> {
    let epoch = |(year, Int(day), second): EpochTerm| BiasEpoch::new(year, day, second);
    changed(env, &handle, |set| {
        set.set_sinex_header(BiasSinexHeader::new(
            &file_agency,
            epoch(creation_time)?,
            &data_agency,
            start.map(epoch).transpose()?,
            end.map(epoch).transpose()?,
        ))
    })
}

#[rustler::nif(schedule = "DirtyCpu")]
fn bias_set_dcb_meta<'a>(
    env: Env<'a>,
    handle: ResourceArc<BiasResource>,
    options: CodeDcbOptionsTerm,
) -> NifResult<Term<'a>> {
    let meta = dcb_options(Some(options))?.ok_or(Error::BadArg)?;
    Ok(changed(env, &handle, |set| set.set_dcb_meta(meta)))
}

/// Reads an epoch as Bias-SINEX writes it; `nil` for the undefined epoch.
#[rustler::nif]
fn bias_parse_epoch<'a>(env: Env<'a>, text: String) -> Term<'a> {
    match BiasEpoch::parse_sinex(&text) {
        Ok(epoch) => (atoms::ok(), epoch.map(epoch_term)).encode(env),
        Err(error) => (atoms::error(), encode_bias_error(env, &error)).encode(env),
    }
}

/// The skipped rows with their reasons, and the warnings.
#[rustler::nif(schedule = "DirtyCpu")]
fn bias_diagnostics(handle: ResourceArc<BiasResource>) -> crate::nmea::DiagnosticsTerm {
    crate::nmea::diagnostics_term(handle.set.diagnostics().clone())
}

#[derive(NifMap)]
#[rustler(encode)]
struct LineCountsTerm {
    lines: usize,
    header_footer: usize,
    comments: usize,
    blank: usize,
    block_delimiters: usize,
    info_rows: usize,
    records: usize,
    skipped: usize,
    block_body: usize,
    other: usize,
}

#[rustler::nif(schedule = "DirtyCpu")]
fn bias_line_counts(handle: ResourceArc<BiasResource>) -> LineCountsTerm {
    let counts = handle.set.line_counts();
    LineCountsTerm {
        lines: counts.lines,
        header_footer: counts.header_footer,
        comments: counts.comments,
        blank: counts.blank,
        block_delimiters: counts.block_delimiters,
        info_rows: counts.info_rows,
        records: counts.records,
        skipped: counts.skipped,
        block_body: counts.block_body,
        other: counts.other,
    }
}

#[derive(NifUnitEnum)]
enum TerminatorTerm {
    Lf,
    Crlf,
    None,
}

#[derive(NifTaggedEnum)]
enum RoleTerm {
    Header,
    Footer,
    Comment,
    Blank,
    BlockStart,
    BlockEnd,
    FileReference(usize),
    Description(usize),
    Record(usize),
    Skipped,
    BlockBody,
    Outside,
    Text,
}

impl From<BiasLineRole> for RoleTerm {
    fn from(role: BiasLineRole) -> Self {
        match role {
            BiasLineRole::Header => Self::Header,
            BiasLineRole::Footer => Self::Footer,
            BiasLineRole::Comment => Self::Comment,
            BiasLineRole::Blank => Self::Blank,
            BiasLineRole::BlockStart => Self::BlockStart,
            BiasLineRole::BlockEnd => Self::BlockEnd,
            BiasLineRole::FileReference(index) => Self::FileReference(index),
            BiasLineRole::Description(index) => Self::Description(index),
            BiasLineRole::Record(index) => Self::Record(index),
            BiasLineRole::Skipped => Self::Skipped,
            BiasLineRole::BlockBody => Self::BlockBody,
            BiasLineRole::Outside => Self::Outside,
            BiasLineRole::Text => Self::Text,
        }
    }
}

#[derive(NifMap)]
#[rustler(encode)]
struct SourceLineTerm<'a> {
    number: usize,
    text: String,
    raw: Term<'a>,
    terminator: TerminatorTerm,
    role: RoleTerm,
}

fn source_line_term<'a>(env: Env<'a>, line: &BiasSourceLine) -> SourceLineTerm<'a> {
    SourceLineTerm {
        number: line.number,
        text: line.text.clone(),
        raw: bytes_to_binary(env, line.raw()),
        terminator: match line.terminator {
            BiasLineTerminator::Lf => TerminatorTerm::Lf,
            BiasLineTerminator::CrLf => TerminatorTerm::Crlf,
            BiasLineTerminator::None => TerminatorTerm::None,
        },
        role: line.role.into(),
    }
}

#[rustler::nif(schedule = "DirtyCpu")]
fn bias_source_lines<'a>(
    env: Env<'a>,
    handle: ResourceArc<BiasResource>,
) -> Vec<SourceLineTerm<'a>> {
    let lines = handle.set.source_lines().iter();
    lines.map(|line| source_line_term(env, line)).collect()
}

#[rustler::nif(schedule = "DirtyCpu")]
fn bias_skipped_lines<'a>(
    env: Env<'a>,
    handle: ResourceArc<BiasResource>,
) -> Vec<SourceLineTerm<'a>> {
    let lines = handle.set.skipped_lines();
    lines.map(|line| source_line_term(env, line)).collect()
}

/// The two coefficients of the ionosphere-free combination.
#[rustler::nif]
fn iono_free_coefficients(f1_hz: f64, f2_hz: f64) -> Option<(f64, f64)> {
    ionosphere_free_coefficients(f1_hz, f2_hz)
}

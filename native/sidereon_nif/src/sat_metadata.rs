//! Rustler boundary for `sidereon_core::sat_metadata` (IGS satellite metadata
//! SINEX reader and dated lookups).

use crate::errors::{detail_map, encode_result, Refusal};
use rustler::{Atom, Encoder, Env, NifMap, NifResult, NifUnitEnum, ResourceArc, Term};
use sidereon_core::astro::passes::UtcInstant;
use sidereon_core::sat_metadata::{
    CenterOfMass, Eccentricity, FrequencyChannel, MetadataEpoch, OrbitalSlot, PrnAssignment,
    PrnReassignment, RawBlock, SatMetadataError, SatelliteIdentifier, SatelliteIdentity,
    SatelliteMass, SatelliteMetadata, SinexHeader, Svn, Technique, TransmitPower, Validity,
};
use sidereon_core::{GnssSatelliteId, GnssSystem};

mod atoms {
    rustler::atoms! {
        ok,
        error,
        // SatMetadataError kinds
        missing_header,
        invalid_header,
        invalid_line_start,
        unexpected_control_line,
        data_outside_block,
        missing_block_name,
        nested_block,
        unmatched_block_end,
        unterminated_block,
        duplicate_block,
        missing_footer,
        content_after_footer,
        invalid_field,
        overlapping_validity,
        overlapping_prn,
        duplicate_identifier,
        invalid_epoch,
        invalid_svn,
        // Detail keys
        line,
        other_line,
        block,
        open,
        found,
        field,
        prn,
        reason,
        // Systems
        gps,
        glonass,
        galileo,
        beidou,
        qzss,
        navic,
        sbas,
    }
}

pub struct SatMetadataResource {
    pub metadata: SatelliteMetadata,
}

#[rustler::resource_impl]
impl rustler::Resource for SatMetadataResource {}

// ── System / SVN / Epoch / Validity terms ────────────────────────────────────

pub(crate) fn system_to_atom(system: GnssSystem) -> Atom {
    match system {
        GnssSystem::Gps => atoms::gps(),
        GnssSystem::Glonass => atoms::glonass(),
        GnssSystem::Galileo => atoms::galileo(),
        GnssSystem::BeiDou => atoms::beidou(),
        GnssSystem::Qzss => atoms::qzss(),
        GnssSystem::Navic => atoms::navic(),
        GnssSystem::Sbas => atoms::sbas(),
    }
}

pub(crate) fn decode_system_letter(letter: &str) -> NifResult<GnssSystem> {
    let mut chars = letter.chars();
    let Some(c) = chars.next() else {
        return Err(rustler::Error::BadArg);
    };
    if chars.next().is_some() {
        return Err(rustler::Error::BadArg);
    }
    GnssSystem::from_letter(c).ok_or(rustler::Error::BadArg)
}

#[derive(NifMap)]
#[rustler(encode)]
pub(crate) struct SvnTerm {
    pub system: Atom,
    pub number: u16,
}

pub(crate) fn encode_svn(svn: Svn) -> SvnTerm {
    SvnTerm {
        system: system_to_atom(svn.system()),
        number: svn.number(),
    }
}

pub(crate) fn decode_svn(system_letter: &str, number: i64) -> NifResult<Svn> {
    let system = decode_system_letter(system_letter)?;
    let number = u16::try_from(number).map_err(|_| rustler::Error::BadArg)?;
    Svn::new(system, number).map_err(|_| rustler::Error::BadArg)
}

#[derive(NifMap)]
#[rustler(encode)]
pub(crate) struct MetadataEpochTerm {
    pub year: u16,
    pub day_of_year: u16,
    pub second_of_day: u32,
}

pub(crate) fn encode_metadata_epoch(epoch: MetadataEpoch) -> MetadataEpochTerm {
    MetadataEpochTerm {
        year: epoch.year(),
        day_of_year: epoch.day_of_year(),
        second_of_day: epoch.second_of_day(),
    }
}

pub(crate) fn decode_metadata_epoch(term: (i64, i64, i64)) -> NifResult<MetadataEpoch> {
    let year = u16::try_from(term.0).map_err(|_| rustler::Error::BadArg)?;
    let day_of_year = u16::try_from(term.1).map_err(|_| rustler::Error::BadArg)?;
    let second_of_day = u32::try_from(term.2).map_err(|_| rustler::Error::BadArg)?;
    MetadataEpoch::new(year, day_of_year, second_of_day).map_err(|_| rustler::Error::BadArg)
}

fn decode_prn(prn: &str) -> NifResult<GnssSatelliteId> {
    prn.parse().map_err(|_| rustler::Error::BadArg)
}

#[derive(NifMap)]
#[rustler(encode)]
struct ValidityTerm {
    start: Option<MetadataEpochTerm>,
    end: Option<MetadataEpochTerm>,
}

fn encode_validity(validity: Validity) -> ValidityTerm {
    ValidityTerm {
        start: validity.start().map(encode_metadata_epoch),
        end: validity.end().map(encode_metadata_epoch),
    }
}

#[derive(NifUnitEnum)]
enum TechniqueTerm {
    Doris,
    Slr,
    Gnss,
}

impl From<Technique> for TechniqueTerm {
    fn from(value: Technique) -> Self {
        match value {
            Technique::Doris => Self::Doris,
            Technique::Slr => Self::Slr,
            Technique::Gnss => Self::Gnss,
            _ => unreachable!("unhandled Technique variant"),
        }
    }
}

// ── Row encoders ─────────────────────────────────────────────────────────────

#[derive(NifMap)]
#[rustler(encode)]
struct SinexHeaderTerm {
    version: String,
    file_agency: String,
    created: Option<MetadataEpochTerm>,
    data_agency: String,
    data_start: Option<MetadataEpochTerm>,
    data_end: Option<MetadataEpochTerm>,
    line: String,
}

fn encode_header(header: &SinexHeader) -> SinexHeaderTerm {
    SinexHeaderTerm {
        version: header.version.clone(),
        file_agency: header.file_agency.clone(),
        created: header.created.map(encode_metadata_epoch),
        data_agency: header.data_agency.clone(),
        data_start: header.data_start.map(encode_metadata_epoch),
        data_end: header.data_end.map(encode_metadata_epoch),
        line: header.line.clone(),
    }
}

#[derive(NifMap)]
#[rustler(encode)]
struct SatelliteIdentifierTerm {
    svn: SvnTerm,
    cospar_id: Option<String>,
    norad_id: Option<u32>,
    block: Option<String>,
    comment: String,
    line: usize,
}

fn encode_identifier(row: &SatelliteIdentifier) -> SatelliteIdentifierTerm {
    SatelliteIdentifierTerm {
        svn: encode_svn(row.svn),
        cospar_id: row.cospar_id.clone(),
        norad_id: row.norad_id,
        block: row.block.clone(),
        comment: row.comment.clone(),
        line: row.line,
    }
}

#[derive(NifMap)]
#[rustler(encode)]
struct PrnAssignmentTerm {
    svn: SvnTerm,
    validity: ValidityTerm,
    prn: String,
    comment: String,
    line: usize,
}

fn encode_prn_assignment(row: &PrnAssignment) -> PrnAssignmentTerm {
    PrnAssignmentTerm {
        svn: encode_svn(row.svn),
        validity: encode_validity(row.validity),
        prn: row.prn.to_string(),
        comment: row.comment.clone(),
        line: row.line,
    }
}

#[derive(NifMap)]
#[rustler(encode)]
struct OrbitalSlotTerm {
    svn: SvnTerm,
    validity: ValidityTerm,
    plane: String,
    slot: String,
    comment: String,
    line: usize,
}

fn encode_orbital_slot(row: &OrbitalSlot) -> OrbitalSlotTerm {
    OrbitalSlotTerm {
        svn: encode_svn(row.svn),
        validity: encode_validity(row.validity),
        plane: row.plane.to_string(),
        slot: row.slot.clone(),
        comment: row.comment.clone(),
        line: row.line,
    }
}

#[derive(NifMap)]
#[rustler(encode)]
struct FrequencyChannelTerm {
    svn: SvnTerm,
    validity: ValidityTerm,
    channel: i8,
    comment: String,
    line: usize,
}

fn encode_frequency_channel(row: &FrequencyChannel) -> FrequencyChannelTerm {
    FrequencyChannelTerm {
        svn: encode_svn(row.svn),
        validity: encode_validity(row.validity),
        channel: row.channel,
        comment: row.comment.clone(),
        line: row.line,
    }
}

#[derive(NifMap)]
#[rustler(encode)]
struct SatelliteMassTerm {
    svn: SvnTerm,
    validity: ValidityTerm,
    mass_kg: f64,
    comment: String,
    line: usize,
}

fn encode_mass(row: &SatelliteMass) -> SatelliteMassTerm {
    SatelliteMassTerm {
        svn: encode_svn(row.svn),
        validity: encode_validity(row.validity),
        mass_kg: row.mass_kg,
        comment: row.comment.clone(),
        line: row.line,
    }
}

#[derive(NifMap)]
#[rustler(encode)]
struct CenterOfMassTerm {
    svn: SvnTerm,
    validity: ValidityTerm,
    position_m: (f64, f64, f64),
    comment: String,
    line: usize,
}

fn encode_center_of_mass(row: &CenterOfMass) -> CenterOfMassTerm {
    CenterOfMassTerm {
        svn: encode_svn(row.svn),
        validity: encode_validity(row.validity),
        position_m: (row.position_m[0], row.position_m[1], row.position_m[2]),
        comment: row.comment.clone(),
        line: row.line,
    }
}

#[derive(NifMap)]
#[rustler(encode)]
struct EccentricityTerm {
    svn: SvnTerm,
    equipment: String,
    technique: TechniqueTerm,
    position_m: (f64, f64, f64),
    comment: String,
    line: usize,
}

fn encode_eccentricity(row: &Eccentricity) -> EccentricityTerm {
    EccentricityTerm {
        svn: encode_svn(row.svn),
        equipment: row.equipment.clone(),
        technique: row.technique.into(),
        position_m: (row.position_m[0], row.position_m[1], row.position_m[2]),
        comment: row.comment.clone(),
        line: row.line,
    }
}

#[derive(NifMap)]
#[rustler(encode)]
struct TransmitPowerTerm {
    svn: SvnTerm,
    validity: ValidityTerm,
    power_w: u16,
    comment: String,
    line: usize,
}

fn encode_transmit_power(row: &TransmitPower) -> TransmitPowerTerm {
    TransmitPowerTerm {
        svn: encode_svn(row.svn),
        validity: encode_validity(row.validity),
        power_w: row.power_w,
        comment: row.comment.clone(),
        line: row.line,
    }
}

#[derive(NifMap)]
struct RawBlockTerm {
    name: String,
    title: String,
    line: usize,
    lines: Vec<String>,
}

fn encode_raw_block(block: &RawBlock) -> RawBlockTerm {
    RawBlockTerm {
        name: block.name.clone(),
        title: block.title.clone(),
        line: block.line,
        lines: block.lines.clone(),
    }
}

#[derive(NifMap)]
#[rustler(encode)]
struct PrnReassignmentTerm {
    prn: String,
    epoch: MetadataEpochTerm,
    from_svn: SvnTerm,
    from_end: MetadataEpochTerm,
    to_svn: SvnTerm,
}

fn encode_prn_reassignment(change: &PrnReassignment) -> PrnReassignmentTerm {
    PrnReassignmentTerm {
        prn: change.prn.to_string(),
        epoch: encode_metadata_epoch(change.epoch),
        from_svn: encode_svn(change.from_svn),
        from_end: encode_metadata_epoch(change.from_end),
        to_svn: encode_svn(change.to_svn),
    }
}

#[derive(NifMap)]
#[rustler(encode)]
struct SatelliteIdentityTerm {
    svn: SvnTerm,
    prn: Option<String>,
    cospar_id: Option<String>,
    norad_id: Option<u32>,
    block: Option<String>,
    launch_date: Option<MetadataEpochTerm>,
    decommission_epoch: Option<MetadataEpochTerm>,
    mass_kg: Option<f64>,
    tx_power_w: Option<u16>,
    frequency_channel: Option<i8>,
}

fn encode_satellite_identity(identity: &SatelliteIdentity) -> SatelliteIdentityTerm {
    SatelliteIdentityTerm {
        svn: encode_svn(identity.svn),
        prn: identity.prn.map(|prn| prn.to_string()),
        cospar_id: identity.cospar_id.clone(),
        norad_id: identity.norad_id,
        block: identity.block.clone(),
        launch_date: identity.launch_date.map(encode_metadata_epoch),
        decommission_epoch: identity.decommission_epoch.map(encode_metadata_epoch),
        mass_kg: identity.mass_kg,
        tx_power_w: identity.tx_power_w,
        frequency_channel: identity.frequency_channel,
    }
}

// ── Error encoder ────────────────────────────────────────────────────────────

fn encode_sat_metadata_error<'a>(env: Env<'a>, error: SatMetadataError) -> Refusal<'a> {
    let message = error.to_string();
    let (kind, detail) = match error {
        SatMetadataError::MissingHeader => (atoms::missing_header(), detail_map(env, &[])),
        SatMetadataError::InvalidHeader { field, reason } => (
            atoms::invalid_header(),
            detail_map(
                env,
                &[
                    (atoms::field(), field.encode(env)),
                    (atoms::reason(), reason.encode(env)),
                ],
            ),
        ),
        SatMetadataError::InvalidLineStart { line } => (
            atoms::invalid_line_start(),
            detail_map(env, &[(atoms::line(), line.encode(env))]),
        ),
        SatMetadataError::UnexpectedControlLine { line } => (
            atoms::unexpected_control_line(),
            detail_map(env, &[(atoms::line(), line.encode(env))]),
        ),
        SatMetadataError::DataOutsideBlock { line } => (
            atoms::data_outside_block(),
            detail_map(env, &[(atoms::line(), line.encode(env))]),
        ),
        SatMetadataError::MissingBlockName { line } => (
            atoms::missing_block_name(),
            detail_map(env, &[(atoms::line(), line.encode(env))]),
        ),
        SatMetadataError::NestedBlock { line, open, found } => (
            atoms::nested_block(),
            detail_map(
                env,
                &[
                    (atoms::line(), line.encode(env)),
                    (atoms::open(), open.encode(env)),
                    (atoms::found(), found.encode(env)),
                ],
            ),
        ),
        SatMetadataError::UnmatchedBlockEnd { line, found, open } => (
            atoms::unmatched_block_end(),
            detail_map(
                env,
                &[
                    (atoms::line(), line.encode(env)),
                    (atoms::found(), found.encode(env)),
                    (atoms::open(), open.encode(env)),
                ],
            ),
        ),
        SatMetadataError::UnterminatedBlock { line, block } => (
            atoms::unterminated_block(),
            detail_map(
                env,
                &[
                    (atoms::line(), line.encode(env)),
                    (atoms::block(), block.encode(env)),
                ],
            ),
        ),
        SatMetadataError::DuplicateBlock { line, block } => (
            atoms::duplicate_block(),
            detail_map(
                env,
                &[
                    (atoms::line(), line.encode(env)),
                    (atoms::block(), block.encode(env)),
                ],
            ),
        ),
        SatMetadataError::MissingFooter => (atoms::missing_footer(), detail_map(env, &[])),
        SatMetadataError::ContentAfterFooter { line } => (
            atoms::content_after_footer(),
            detail_map(env, &[(atoms::line(), line.encode(env))]),
        ),
        SatMetadataError::InvalidField {
            line,
            block,
            field,
            reason,
        } => (
            atoms::invalid_field(),
            detail_map(
                env,
                &[
                    (atoms::line(), line.encode(env)),
                    (atoms::block(), block.encode(env)),
                    (atoms::field(), field.encode(env)),
                    (atoms::reason(), reason.encode(env)),
                ],
            ),
        ),
        SatMetadataError::OverlappingValidity {
            line,
            other_line,
            block,
        } => (
            atoms::overlapping_validity(),
            detail_map(
                env,
                &[
                    (atoms::line(), line.encode(env)),
                    (atoms::other_line(), other_line.encode(env)),
                    (atoms::block(), block.encode(env)),
                ],
            ),
        ),
        SatMetadataError::OverlappingPrn {
            line,
            other_line,
            prn,
        } => (
            atoms::overlapping_prn(),
            detail_map(
                env,
                &[
                    (atoms::line(), line.encode(env)),
                    (atoms::other_line(), other_line.encode(env)),
                    (atoms::prn(), prn.to_string().encode(env)),
                ],
            ),
        ),
        SatMetadataError::DuplicateIdentifier {
            line,
            other_line,
            field,
        } => (
            atoms::duplicate_identifier(),
            detail_map(
                env,
                &[
                    (atoms::line(), line.encode(env)),
                    (atoms::other_line(), other_line.encode(env)),
                    (atoms::field(), field.encode(env)),
                ],
            ),
        ),
        SatMetadataError::InvalidEpoch { reason } => (
            atoms::invalid_epoch(),
            detail_map(env, &[(atoms::reason(), reason.encode(env))]),
        ),
        SatMetadataError::InvalidSvn { reason } => (
            atoms::invalid_svn(),
            detail_map(env, &[(atoms::reason(), reason.encode(env))]),
        ),
        _ => unreachable!("unhandled SatMetadataError variant"),
    };
    Refusal {
        kind,
        detail,
        message,
    }
}

// ── Value constructors & helpers ─────────────────────────────────────────────

#[rustler::nif]
fn sat_metadata_svn_new<'a>(env: Env<'a>, system_letter: String, number: i64) -> Term<'a> {
    let result = match (decode_system_letter(&system_letter), u16::try_from(number)) {
        (Ok(system), Ok(num)) => Svn::new(system, num)
            .map(encode_svn)
            .map_err(|e| encode_sat_metadata_error(env, e)),
        (Err(_), _) => Err(encode_sat_metadata_error(
            env,
            SatMetadataError::InvalidSvn {
                reason: "unknown constellation letter",
            },
        )),
        (_, Err(_)) => Err(encode_sat_metadata_error(
            env,
            SatMetadataError::InvalidSvn {
                reason: "number above 999",
            },
        )),
    };
    encode_result(env, result)
}

#[rustler::nif]
fn sat_metadata_svn_parse<'a>(env: Env<'a>, text: String) -> Term<'a> {
    let result = text
        .parse::<Svn>()
        .map(encode_svn)
        .map_err(|e| encode_sat_metadata_error(env, e));
    encode_result(env, result)
}

#[rustler::nif]
fn sat_metadata_svn_to_string(system_letter: String, number: i64) -> NifResult<String> {
    Ok(decode_svn(&system_letter, number)?.to_string())
}

#[rustler::nif]
fn sat_metadata_epoch_new<'a>(
    env: Env<'a>,
    year: i64,
    day_of_year: i64,
    second_of_day: i64,
) -> Term<'a> {
    let result = match (
        u16::try_from(year),
        u16::try_from(day_of_year),
        u32::try_from(second_of_day),
    ) {
        (Ok(y), Ok(doy), Ok(sod)) => MetadataEpoch::new(y, doy, sod)
            .map(encode_metadata_epoch)
            .map_err(|e| encode_sat_metadata_error(env, e)),
        (Err(_), _, _) => Err(encode_sat_metadata_error(
            env,
            SatMetadataError::InvalidEpoch {
                reason: "year outside 1..=9999",
            },
        )),
        (_, Err(_), _) => Err(encode_sat_metadata_error(
            env,
            SatMetadataError::InvalidEpoch {
                reason: "day of year outside the year",
            },
        )),
        (_, _, Err(_)) => Err(encode_sat_metadata_error(
            env,
            SatMetadataError::InvalidEpoch {
                reason: "second of day above 86400",
            },
        )),
    };
    encode_result(env, result)
}

#[rustler::nif]
fn sat_metadata_epoch_from_calendar<'a>(
    env: Env<'a>,
    year: i64,
    month: i64,
    day: i64,
    second_of_day: i64,
) -> Term<'a> {
    let result = match (
        u16::try_from(year),
        u8::try_from(month),
        u8::try_from(day),
        u32::try_from(second_of_day),
    ) {
        (Ok(y), Ok(m), Ok(d), Ok(sod)) => MetadataEpoch::from_calendar(y, m, d, sod)
            .map(encode_metadata_epoch)
            .map_err(|e| encode_sat_metadata_error(env, e)),
        (Err(_), _, _, _) => Err(encode_sat_metadata_error(
            env,
            SatMetadataError::InvalidEpoch {
                reason: "year outside 1..=9999",
            },
        )),
        (_, Err(_), _, _) | (_, _, Err(_), _) => Err(encode_sat_metadata_error(
            env,
            SatMetadataError::InvalidEpoch {
                reason: "no such calendar date",
            },
        )),
        (_, _, _, Err(_)) => Err(encode_sat_metadata_error(
            env,
            SatMetadataError::InvalidEpoch {
                reason: "second of day above 86400",
            },
        )),
    };
    encode_result(env, result)
}

#[rustler::nif]
fn sat_metadata_epoch_from_unix_us<'a>(env: Env<'a>, unix_us: i64) -> Term<'a> {
    let instant = UtcInstant::from_unix_microseconds(unix_us);
    let result = MetadataEpoch::from_utc_instant(instant)
        .map(encode_metadata_epoch)
        .map_err(|e| encode_sat_metadata_error(env, e));
    encode_result(env, result)
}

#[rustler::nif]
fn sat_metadata_epoch_parse<'a>(env: Env<'a>, text: String) -> Term<'a> {
    let result = text
        .parse::<MetadataEpoch>()
        .map(encode_metadata_epoch)
        .map_err(|e| encode_sat_metadata_error(env, e));
    encode_result(env, result)
}

#[rustler::nif]
fn sat_metadata_epoch_to_unix_us(epoch: (i64, i64, i64)) -> NifResult<i64> {
    Ok(decode_metadata_epoch(epoch)?
        .to_utc_instant()
        .unix_microseconds())
}

#[rustler::nif]
fn sat_metadata_epoch_calendar_date(epoch: (i64, i64, i64)) -> NifResult<(u16, u8, u8)> {
    Ok(decode_metadata_epoch(epoch)?.calendar_date())
}

#[rustler::nif]
fn sat_metadata_epoch_to_string(epoch: (i64, i64, i64)) -> NifResult<String> {
    Ok(decode_metadata_epoch(epoch)?.to_string())
}

#[rustler::nif]
fn sat_metadata_validity_contains(
    start: Option<(i64, i64, i64)>,
    end: Option<(i64, i64, i64)>,
    epoch: (i64, i64, i64),
) -> NifResult<bool> {
    let start = start.map(decode_metadata_epoch).transpose()?;
    let end = end.map(decode_metadata_epoch).transpose()?;
    let epoch = decode_metadata_epoch(epoch)?;
    Ok(start.is_none_or(|s| s <= epoch) && end.is_none_or(|e| epoch < e))
}

// ── File parser & block accessors ────────────────────────────────────────────

#[rustler::nif(schedule = "DirtyCpu")]
fn sat_metadata_parse<'a>(env: Env<'a>, text: String) -> Term<'a> {
    let result = SatelliteMetadata::parse(&text)
        .map(|metadata| ResourceArc::new(SatMetadataResource { metadata }))
        .map_err(|e| encode_sat_metadata_error(env, e));
    encode_result(env, result)
}

#[rustler::nif]
fn sat_metadata_header(resource: ResourceArc<SatMetadataResource>) -> SinexHeaderTerm {
    encode_header(resource.metadata.header())
}

#[rustler::nif(schedule = "DirtyCpu")]
fn sat_metadata_identifiers(
    resource: ResourceArc<SatMetadataResource>,
) -> Vec<SatelliteIdentifierTerm> {
    resource
        .metadata
        .identifiers()
        .iter()
        .map(encode_identifier)
        .collect()
}

#[rustler::nif(schedule = "DirtyCpu")]
fn sat_metadata_orbital_slots(resource: ResourceArc<SatMetadataResource>) -> Vec<OrbitalSlotTerm> {
    resource
        .metadata
        .orbital_slots()
        .iter()
        .map(encode_orbital_slot)
        .collect()
}

#[rustler::nif(schedule = "DirtyCpu")]
fn sat_metadata_prn_assignments(
    resource: ResourceArc<SatMetadataResource>,
) -> Vec<PrnAssignmentTerm> {
    resource
        .metadata
        .prn_assignments()
        .iter()
        .map(encode_prn_assignment)
        .collect()
}

#[rustler::nif(schedule = "DirtyCpu")]
fn sat_metadata_frequency_channels(
    resource: ResourceArc<SatMetadataResource>,
) -> Vec<FrequencyChannelTerm> {
    resource
        .metadata
        .frequency_channels()
        .iter()
        .map(encode_frequency_channel)
        .collect()
}

#[rustler::nif(schedule = "DirtyCpu")]
fn sat_metadata_masses(resource: ResourceArc<SatMetadataResource>) -> Vec<SatelliteMassTerm> {
    resource.metadata.masses().iter().map(encode_mass).collect()
}

#[rustler::nif(schedule = "DirtyCpu")]
fn sat_metadata_centers_of_mass(
    resource: ResourceArc<SatMetadataResource>,
) -> Vec<CenterOfMassTerm> {
    resource
        .metadata
        .centers_of_mass()
        .iter()
        .map(encode_center_of_mass)
        .collect()
}

#[rustler::nif(schedule = "DirtyCpu")]
fn sat_metadata_eccentricities(
    resource: ResourceArc<SatMetadataResource>,
) -> Vec<EccentricityTerm> {
    resource
        .metadata
        .eccentricities()
        .iter()
        .map(encode_eccentricity)
        .collect()
}

#[rustler::nif(schedule = "DirtyCpu")]
fn sat_metadata_transmit_powers(
    resource: ResourceArc<SatMetadataResource>,
) -> Vec<TransmitPowerTerm> {
    resource
        .metadata
        .transmit_powers()
        .iter()
        .map(encode_transmit_power)
        .collect()
}

#[rustler::nif(schedule = "DirtyCpu")]
fn sat_metadata_other_blocks(resource: ResourceArc<SatMetadataResource>) -> Vec<RawBlockTerm> {
    resource
        .metadata
        .other_blocks()
        .iter()
        .map(encode_raw_block)
        .collect()
}

// ── Identifier and dated lookups ─────────────────────────────────────────────

#[rustler::nif]
fn sat_metadata_identifier(
    resource: ResourceArc<SatMetadataResource>,
    system_letter: String,
    number: i64,
) -> NifResult<Option<SatelliteIdentifierTerm>> {
    let svn = decode_svn(&system_letter, number)?;
    Ok(resource.metadata.identifier(svn).map(encode_identifier))
}

#[rustler::nif]
fn sat_metadata_cospar_id(
    resource: ResourceArc<SatMetadataResource>,
    system_letter: String,
    number: i64,
) -> NifResult<Option<String>> {
    let svn = decode_svn(&system_letter, number)?;
    Ok(resource.metadata.cospar_id(svn).map(str::to_string))
}

#[rustler::nif]
fn sat_metadata_norad_id(
    resource: ResourceArc<SatMetadataResource>,
    system_letter: String,
    number: i64,
) -> NifResult<Option<u32>> {
    let svn = decode_svn(&system_letter, number)?;
    Ok(resource.metadata.norad_id(svn))
}

#[rustler::nif]
fn sat_metadata_block(
    resource: ResourceArc<SatMetadataResource>,
    system_letter: String,
    number: i64,
) -> NifResult<Option<String>> {
    let svn = decode_svn(&system_letter, number)?;
    Ok(resource.metadata.block(svn).map(str::to_string))
}

#[rustler::nif]
fn sat_metadata_svn_for_norad_id(
    resource: ResourceArc<SatMetadataResource>,
    norad_id: i64,
) -> NifResult<Option<SvnTerm>> {
    let Ok(id) = u32::try_from(norad_id) else {
        return Ok(None);
    };
    Ok(resource.metadata.svn_for_norad_id(id).map(encode_svn))
}

#[rustler::nif]
fn sat_metadata_svn_for_cospar_id(
    resource: ResourceArc<SatMetadataResource>,
    cospar_id: String,
) -> Option<SvnTerm> {
    resource
        .metadata
        .svn_for_cospar_id(&cospar_id)
        .map(encode_svn)
}

#[rustler::nif]
fn sat_metadata_launch_date(
    resource: ResourceArc<SatMetadataResource>,
    system_letter: String,
    number: i64,
) -> NifResult<Option<MetadataEpochTerm>> {
    let svn = decode_svn(&system_letter, number)?;
    Ok(resource
        .metadata
        .launch_date(svn)
        .map(encode_metadata_epoch))
}

#[rustler::nif]
fn sat_metadata_decommission_epoch(
    resource: ResourceArc<SatMetadataResource>,
    system_letter: String,
    number: i64,
) -> NifResult<Option<MetadataEpochTerm>> {
    let svn = decode_svn(&system_letter, number)?;
    Ok(resource
        .metadata
        .decommission_epoch(svn)
        .map(encode_metadata_epoch))
}

#[rustler::nif]
fn sat_metadata_prn_at(
    resource: ResourceArc<SatMetadataResource>,
    system_letter: String,
    number: i64,
    epoch: (i64, i64, i64),
) -> NifResult<Option<String>> {
    let svn = decode_svn(&system_letter, number)?;
    let epoch = decode_metadata_epoch(epoch)?;
    Ok(resource
        .metadata
        .prn_at(svn, epoch)
        .map(|prn| prn.to_string()))
}

#[rustler::nif]
fn sat_metadata_svn_at(
    resource: ResourceArc<SatMetadataResource>,
    prn: String,
    epoch: (i64, i64, i64),
) -> NifResult<Option<SvnTerm>> {
    let prn = decode_prn(&prn)?;
    let epoch = decode_metadata_epoch(epoch)?;
    Ok(resource.metadata.svn_at(prn, epoch).map(encode_svn))
}

#[rustler::nif]
fn sat_metadata_prn_history(
    resource: ResourceArc<SatMetadataResource>,
    prn: String,
) -> NifResult<Vec<PrnAssignmentTerm>> {
    let prn = decode_prn(&prn)?;
    Ok(resource
        .metadata
        .prn_history(prn)
        .into_iter()
        .map(encode_prn_assignment)
        .collect())
}

#[rustler::nif(schedule = "DirtyCpu")]
fn sat_metadata_prn_reassignments(
    resource: ResourceArc<SatMetadataResource>,
    start: (i64, i64, i64),
    end: (i64, i64, i64),
) -> NifResult<Vec<PrnReassignmentTerm>> {
    let start = decode_metadata_epoch(start)?;
    let end = decode_metadata_epoch(end)?;
    Ok(resource
        .metadata
        .prn_reassignments(start, end)
        .iter()
        .map(encode_prn_reassignment)
        .collect())
}

#[rustler::nif]
fn sat_metadata_orbital_slot_at(
    resource: ResourceArc<SatMetadataResource>,
    system_letter: String,
    number: i64,
    epoch: (i64, i64, i64),
) -> NifResult<Option<OrbitalSlotTerm>> {
    let svn = decode_svn(&system_letter, number)?;
    let epoch = decode_metadata_epoch(epoch)?;
    Ok(resource
        .metadata
        .orbital_slot_at(svn, epoch)
        .map(encode_orbital_slot))
}

#[rustler::nif]
fn sat_metadata_frequency_channel_at(
    resource: ResourceArc<SatMetadataResource>,
    system_letter: String,
    number: i64,
    epoch: (i64, i64, i64),
) -> NifResult<Option<i8>> {
    let svn = decode_svn(&system_letter, number)?;
    let epoch = decode_metadata_epoch(epoch)?;
    Ok(resource.metadata.frequency_channel_at(svn, epoch))
}

#[rustler::nif]
fn sat_metadata_mass_kg_at(
    resource: ResourceArc<SatMetadataResource>,
    system_letter: String,
    number: i64,
    epoch: (i64, i64, i64),
) -> NifResult<Option<f64>> {
    let svn = decode_svn(&system_letter, number)?;
    let epoch = decode_metadata_epoch(epoch)?;
    Ok(resource.metadata.mass_kg_at(svn, epoch))
}

#[rustler::nif]
fn sat_metadata_center_of_mass_at(
    resource: ResourceArc<SatMetadataResource>,
    system_letter: String,
    number: i64,
    epoch: (i64, i64, i64),
) -> NifResult<Option<(f64, f64, f64)>> {
    let svn = decode_svn(&system_letter, number)?;
    let epoch = decode_metadata_epoch(epoch)?;
    Ok(resource
        .metadata
        .center_of_mass_at(svn, epoch)
        .map(|[x, y, z]| (x, y, z)))
}

#[rustler::nif]
fn sat_metadata_tx_power_w_at(
    resource: ResourceArc<SatMetadataResource>,
    system_letter: String,
    number: i64,
    epoch: (i64, i64, i64),
) -> NifResult<Option<u16>> {
    let svn = decode_svn(&system_letter, number)?;
    let epoch = decode_metadata_epoch(epoch)?;
    Ok(resource.metadata.tx_power_w_at(svn, epoch))
}

#[rustler::nif]
fn sat_metadata_eccentricities_of(
    resource: ResourceArc<SatMetadataResource>,
    system_letter: String,
    number: i64,
) -> NifResult<Vec<EccentricityTerm>> {
    let svn = decode_svn(&system_letter, number)?;
    Ok(resource
        .metadata
        .eccentricities_of(svn)
        .map(encode_eccentricity)
        .collect())
}

#[rustler::nif]
fn sat_metadata_identity_at(
    resource: ResourceArc<SatMetadataResource>,
    system_letter: String,
    number: i64,
    epoch: (i64, i64, i64),
) -> NifResult<Option<SatelliteIdentityTerm>> {
    let svn = decode_svn(&system_letter, number)?;
    let epoch = decode_metadata_epoch(epoch)?;
    Ok(resource
        .metadata
        .identity_at(svn, epoch)
        .as_ref()
        .map(encode_satellite_identity))
}

#[rustler::nif]
fn sat_metadata_identity_for_prn_at(
    resource: ResourceArc<SatMetadataResource>,
    prn: String,
    epoch: (i64, i64, i64),
) -> NifResult<Option<SatelliteIdentityTerm>> {
    let prn = decode_prn(&prn)?;
    let epoch = decode_metadata_epoch(epoch)?;
    Ok(resource
        .metadata
        .identity_for_prn_at(prn, epoch)
        .as_ref()
        .map(encode_satellite_identity))
}

#[rustler::nif(schedule = "DirtyCpu")]
fn sat_metadata_satellites_at(
    resource: ResourceArc<SatMetadataResource>,
    epoch: (i64, i64, i64),
) -> NifResult<Vec<SatelliteIdentityTerm>> {
    let epoch = decode_metadata_epoch(epoch)?;
    Ok(resource
        .metadata
        .satellites_at(epoch)
        .iter()
        .map(encode_satellite_identity)
        .collect())
}

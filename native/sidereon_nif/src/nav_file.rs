//! Rustler boundary for a whole RINEX navigation file: its header and every block of its
//! body, read into terms and written back from them.
//!
//! An entry that was read keeps a reference to the engine's own entry (its `origin`), which
//! holds what a term cannot restate: the departures the writer compares with, and the block
//! that is kept as text only. The item comes from the term, so a changed one is written. No
//! grammar lives here.

use crate::broadcast::{
    decode_glonass_record, decode_iono_corrections, decode_modern_record_raw, decode_nav_epoch,
    decode_record_detail, decode_sbas_record, encode_nav_parse_error, glonass_record_term,
    iono_corrections_term, modern_record_to_term, nav_epoch_term, record_detail_term,
    sbas_record_term, BroadcastRecordDetailTerm, GlonassRecordTuple, IonoCorrectionsTerm,
    ModernBroadcastRecordTerm, NavEpochTerm, SbasRecordTerm,
};
use crate::narrow::Int;
use crate::rinex_obs::{leap_seconds_term, LeapSecondsTerm, ProgramRunByDateTerm};
use rustler::{Encoder, Env, ResourceArc, Term};
use sidereon_core::rinex::nav::{
    encode_nav_file, parse_nav_file, EarthOrientation, GalileoNequickCoeffs, HeaderIonoRow,
    IonosphereFrame, IonosphereModel, KlobucharAlphaBeta, NavEntry, NavEntryKind, NavFile,
    NavHeader, NavItem, NavVersion, NavWriteError, NavicNequick, NavicNequickRegion,
    SystemTimeOffset, TimeSystemCorrection, UndecodedBlock, UndecodedReason,
};
use sidereon_core::rinex::observations::{ObsLeapSeconds, PgmRunByDate};
use sidereon_core::{GnssSatelliteId, GnssSystem};

mod atoms {
    rustler::atoms! {
        ok,
        error,
        invalid_input,
        invalid_entry,
        not_representable
    }
}

/// The entries of a file as the engine read them.
pub struct NavFileEntries(Vec<NavEntry>);

#[rustler::resource_impl]
impl rustler::Resource for NavFileEntries {}

/// Why a term is no part of a file.
enum Refusal {
    Invalid(String),
    Write(NavWriteError),
}

impl From<String> for Refusal {
    fn from(text: String) -> Self {
        Self::Invalid(text)
    }
}

impl From<NavWriteError> for Refusal {
    fn from(error: NavWriteError) -> Self {
        Self::Write(error)
    }
}

impl Encoder for Refusal {
    fn encode<'a>(&self, env: Env<'a>) -> Term<'a> {
        match self {
            Self::Invalid(text) => (atoms::invalid_input(), text).encode(env),
            Self::Write(NavWriteError::NotRepresentable { line, reason }) => {
                (atoms::not_representable(), *line as u64, *reason).encode(env)
            }
        }
    }
}

fn answer<'a, T: Encoder>(env: Env<'a>, result: Result<T, Refusal>) -> Term<'a> {
    match result {
        Ok(value) => (atoms::ok(), value).encode(env),
        Err(refusal) => (atoms::error(), refusal).encode(env),
    }
}

#[derive(Debug, Clone, rustler::NifMap)]
struct IonoRowTerm {
    label: String,
    values: Vec<Option<f64>>,
    time_mark: Option<String>,
    satellite: Option<String>,
}

#[derive(Debug, Clone, rustler::NifMap)]
struct TimeSystemCorrectionTerm {
    code: String,
    a0_s: f64,
    a1_s_s: Option<f64>,
    reference_time_s: Option<f64>,
    reference_week: Option<f64>,
    source: Option<String>,
    utc_id: Option<String>,
}

#[derive(Debug, Clone, rustler::NifMap)]
struct HeaderTerm {
    version: (Int<u8>, Int<u8>),
    file_type: String,
    satellite_system: Option<String>,
    program_run_by_date: Option<ProgramRunByDateTerm>,
    comments: Vec<String>,
    iono: IonoCorrectionsTerm,
    iono_rows: Vec<IonoRowTerm>,
    time_system_corrections: Vec<TimeSystemCorrectionTerm>,
    leap_seconds: Option<LeapSecondsTerm>,
    other_records: Vec<String>,
    text: Vec<String>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, rustler::NifUnitEnum)]
enum KindTerm {
    Ephemeris,
    SystemTimeOffset,
    EarthOrientation,
    Ionosphere,
    Stray,
}

#[derive(Debug, Clone, rustler::NifMap)]
struct SystemTimeOffsetTerm {
    satellite_id: Option<String>,
    system: Option<String>,
    message_token: String,
    reference_epoch: NavEpochTerm,
    offset_code: String,
    sbas_id: Option<String>,
    utc_id: Option<String>,
    transmission_time_sow: f64,
    a0_s: f64,
    a1_s_s: Option<f64>,
    a2_s_s2: Option<f64>,
}

type Triple = (Option<f64>, Option<f64>, Option<f64>);

#[derive(Debug, Clone, rustler::NifMap)]
struct EarthOrientationTerm {
    satellite_id: Option<String>,
    system: Option<String>,
    message_token: String,
    reference_epoch: NavEpochTerm,
    xp: Triple,
    yp: Triple,
    transmission_time_sow: f64,
    dut1: Triple,
}

#[derive(Debug, Clone, rustler::NifMap)]
struct IonosphereFrameTerm {
    satellite_id: Option<String>,
    system: Option<String>,
    message_token: String,
    transmission_epoch: NavEpochTerm,
    values: Vec<Option<f64>>,
    region_code: Option<f64>,
}

#[derive(Debug, Clone, rustler::NifMap)]
struct NavicNequickRegionTerm {
    coefficients: (f64, f64, f64),
    disturbance_flag: Option<f64>,
    longitude_deg: (f64, f64),
    modip_deg: (f64, f64),
}

#[derive(Debug, Clone, rustler::NifMap)]
struct NavicNequickTerm {
    satellite_id: Option<String>,
    transmission_epoch: NavEpochTerm,
    issue_of_data: Option<f64>,
    regions: Vec<NavicNequickRegionTerm>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, rustler::NifUnitEnum)]
enum ReasonTerm {
    NotDecoded,
    Malformed,
    Stray,
}

#[derive(Debug, Clone, PartialEq, rustler::NifMap)]
struct UndecodedTerm {
    satellite: String,
    message_token: Option<String>,
    reason: ReasonTerm,
    error: Option<String>,
}

#[allow(clippy::large_enum_variant)]
#[derive(Debug, Clone, rustler::NifTaggedEnum)]
enum ItemTerm {
    Ephemeris(BroadcastRecordDetailTerm),
    Modern(ModernBroadcastRecordTerm),
    Glonass(GlonassRecordTuple),
    Sbas(SbasRecordTerm),
    SystemTimeOffset(SystemTimeOffsetTerm),
    EarthOrientation(EarthOrientationTerm),
    IonosphereFrame(IonosphereFrameTerm),
    NavicNequick(NavicNequickTerm),
    Undecoded(UndecodedTerm),
}

type Origin = (ResourceArc<NavFileEntries>, u64);

#[derive(rustler::NifMap)]
struct EntryTerm {
    line: u64,
    kind: KindTerm,
    system: Option<String>,
    item: ItemTerm,
    departures: Vec<String>,
    text: Vec<String>,
    origin: Option<Origin>,
}

/// The part of an entry the writer reads.
#[derive(rustler::NifMap)]
struct EntryInput {
    item: ItemTerm,
    text: Vec<String>,
    origin: Option<Origin>,
}

#[derive(rustler::NifMap)]
struct HeaderDepartureTerm {
    line: u64,
    satellite: String,
    message: String,
}

#[derive(rustler::NifMap)]
struct FileTerm {
    header: HeaderTerm,
    entries: Vec<EntryTerm>,
    crlf: bool,
    final_newline: bool,
    header_departures: Vec<HeaderDepartureTerm>,
}

// --- The header --------------------------------------------------------------

fn one_char(text: &str, name: &str) -> Result<char, String> {
    let mut chars = text.chars();
    match (chars.next(), chars.next()) {
        (Some(one), None) => Ok(one),
        _ => Err(format!("{name} is one character")),
    }
}

fn iono_row_term(row: &HeaderIonoRow) -> IonoRowTerm {
    IonoRowTerm {
        label: row.label.clone(),
        values: row.values.to_vec(),
        time_mark: row.time_mark.map(String::from),
        satellite: row.satellite.clone(),
    }
}

fn decode_iono_row(term: IonoRowTerm) -> Result<HeaderIonoRow, String> {
    Ok(HeaderIonoRow {
        label: term.label,
        values: term
            .values
            .try_into()
            .map_err(|_| "an ionosphere coefficient row has four values".to_string())?,
        time_mark: term
            .time_mark
            .map(|mark| one_char(&mark, "time_mark"))
            .transpose()?,
        satellite: term.satellite,
    })
}

fn header_term(header: &NavHeader) -> HeaderTerm {
    HeaderTerm {
        version: (Int(header.version.major), Int(header.version.minor)),
        file_type: header.file_type.to_string(),
        satellite_system: header.satellite_system.map(String::from),
        program_run_by_date: header.program.as_ref().map(|program| ProgramRunByDateTerm {
            program: program.program.clone(),
            run_by: program.run_by.clone(),
            date: program.date.clone(),
        }),
        comments: header.comments.clone(),
        iono: iono_corrections_term(header.iono),
        iono_rows: header.iono_rows.iter().map(iono_row_term).collect(),
        time_system_corrections: header
            .time_system_corrections
            .iter()
            .map(|correction| TimeSystemCorrectionTerm {
                code: correction.code.clone(),
                a0_s: correction.a0_s,
                a1_s_s: correction.a1_s_s,
                reference_time_s: correction.reference_time_s,
                reference_week: correction.reference_week,
                source: correction.source.clone(),
                utc_id: correction.utc_id.clone(),
            })
            .collect(),
        leap_seconds: header.leap_seconds.as_ref().map(leap_seconds_term),
        other_records: header.other_records.clone(),
        text: header.text.clone(),
    }
}

fn decode_header(term: HeaderTerm) -> Result<NavHeader, String> {
    let mut header = NavHeader::new(NavVersion::new(term.version.0 .0, term.version.1 .0));
    header.file_type = one_char(&term.file_type, "file_type")?;
    header.satellite_system = term
        .satellite_system
        .map(|system| one_char(&system, "satellite_system"))
        .transpose()?;
    header.program = term.program_run_by_date.map(|program| PgmRunByDate {
        program: program.program,
        run_by: program.run_by,
        date: program.date,
    });
    header.comments = term.comments;
    header.iono = decode_iono_corrections(&term.iono)?;
    header.iono_rows = term
        .iono_rows
        .into_iter()
        .map(decode_iono_row)
        .collect::<Result<_, _>>()?;
    header.time_system_corrections = term
        .time_system_corrections
        .into_iter()
        .map(|correction| TimeSystemCorrection {
            code: correction.code,
            a0_s: correction.a0_s,
            a1_s_s: correction.a1_s_s,
            reference_time_s: correction.reference_time_s,
            reference_week: correction.reference_week,
            source: correction.source,
            utc_id: correction.utc_id,
        })
        .collect();
    header.leap_seconds = term.leap_seconds.map(|leap| ObsLeapSeconds {
        current: leap.current,
        delta_future: leap.delta_future,
        week: leap.week,
        day: leap.day,
        time_system: leap.time_system,
    });
    header.other_records = term.other_records;
    header.text = term.text;
    Ok(header)
}

// --- The items ---------------------------------------------------------------

/// The number of a frame marker that states only its system.
const NO_SATELLITE_NUMBER: u8 = 0;

fn system_term(satellite: GnssSatelliteId) -> Option<String> {
    Some(satellite.system.letter().to_string())
}

/// The satellite of a frame marker: a satellite, or the system alone.
fn marker_satellite(
    satellite: Option<&str>,
    system: Option<&str>,
) -> Result<GnssSatelliteId, String> {
    let system = system
        .map(|letter| {
            one_char(letter, "system")
                .ok()
                .and_then(GnssSystem::from_letter)
                .ok_or_else(|| format!("unknown system {letter:?}"))
        })
        .transpose()?;
    match (satellite, system) {
        (Some(token), system) => {
            let satellite = token
                .parse::<GnssSatelliteId>()
                .map_err(|_| format!("invalid satellite_id {token:?}"))?;
            if system.is_some_and(|system| system != satellite.system) {
                return Err(format!("{token} is not of the stated system"));
            }
            Ok(satellite)
        }
        (None, Some(system)) => Ok(GnssSatelliteId {
            system,
            prn: NO_SATELLITE_NUMBER,
        }),
        (None, None) => Err("a frame without a satellite_id has to state its system".to_string()),
    }
}

fn triple(values: [Option<f64>; 3]) -> Triple {
    (values[0], values[1], values[2])
}

fn system_time_offset_term(frame: &SystemTimeOffset) -> SystemTimeOffsetTerm {
    SystemTimeOffsetTerm {
        satellite_id: frame.satellite().map(|satellite| satellite.to_string()),
        system: system_term(frame.satellite_id),
        message_token: frame.message_token.clone(),
        reference_epoch: nav_epoch_term(&frame.reference_epoch),
        offset_code: frame.offset_code.clone(),
        sbas_id: frame.sbas_id.clone(),
        utc_id: frame.utc_id.clone(),
        transmission_time_sow: frame.transmission_time_sow,
        a0_s: frame.a0_s,
        a1_s_s: frame.a1_s_s,
        a2_s_s2: frame.a2_s_s2,
    }
}

fn decode_system_time_offset(term: &SystemTimeOffsetTerm) -> Result<SystemTimeOffset, String> {
    Ok(SystemTimeOffset {
        satellite_id: marker_satellite(term.satellite_id.as_deref(), term.system.as_deref())?,
        message_token: term.message_token.clone(),
        reference_epoch: decode_nav_epoch(&term.reference_epoch),
        offset_code: term.offset_code.clone(),
        sbas_id: term.sbas_id.clone(),
        utc_id: term.utc_id.clone(),
        transmission_time_sow: term.transmission_time_sow,
        a0_s: term.a0_s,
        a1_s_s: term.a1_s_s,
        a2_s_s2: term.a2_s_s2,
    })
}

fn earth_orientation_term(frame: &EarthOrientation) -> EarthOrientationTerm {
    EarthOrientationTerm {
        satellite_id: frame.satellite().map(|satellite| satellite.to_string()),
        system: system_term(frame.satellite_id),
        message_token: frame.message_token.clone(),
        reference_epoch: nav_epoch_term(&frame.reference_epoch),
        xp: triple(frame.xp),
        yp: triple(frame.yp),
        transmission_time_sow: frame.transmission_time_sow,
        dut1: triple(frame.dut1),
    }
}

fn decode_earth_orientation(term: &EarthOrientationTerm) -> Result<EarthOrientation, String> {
    let array = |(value, rate, rate2): Triple| [value, rate, rate2];
    Ok(EarthOrientation {
        satellite_id: marker_satellite(term.satellite_id.as_deref(), term.system.as_deref())?,
        message_token: term.message_token.clone(),
        reference_epoch: decode_nav_epoch(&term.reference_epoch),
        xp: array(term.xp),
        yp: array(term.yp),
        transmission_time_sow: term.transmission_time_sow,
        dut1: array(term.dut1),
    })
}

/// The values of a Klobuchar set and its region code, the ninth.
const KLOBUCHAR_VALUES: usize = 9;

fn ionosphere_frame_term(frame: &IonosphereFrame) -> IonosphereFrameTerm {
    // A region among the values is stated there; the field has one of the marker.
    let region_code = match frame.model {
        IonosphereModel::Klobuchar { region_code, .. } if frame.values.len() < KLOBUCHAR_VALUES => {
            region_code
        }
        _ => None,
    };
    IonosphereFrameTerm {
        satellite_id: frame.satellite().map(|satellite| satellite.to_string()),
        system: system_term(frame.satellite_id),
        message_token: frame.message_token.clone(),
        transmission_epoch: nav_epoch_term(&frame.transmission_epoch),
        values: frame.values.clone(),
        region_code,
    }
}

/// The model the values of a frame form, by its system and message token.
fn ionosphere_model(
    system: GnssSystem,
    token: &str,
    values: &[Option<f64>],
    region_code: Option<f64>,
) -> Result<IonosphereModel, String> {
    let need = |place: usize| {
        values
            .get(place)
            .copied()
            .flatten()
            .ok_or_else(|| format!("the frame requires a value at place {place} of values"))
    };
    let at_most = |count: usize| {
        if values.len() > count {
            Err(format!("the frame has at most {count} values"))
        } else {
            Ok(())
        }
    };
    let set = |alpha: usize| {
        Ok::<_, String>(KlobucharAlphaBeta {
            alpha: [
                need(alpha)?,
                need(alpha + 1)?,
                need(alpha + 2)?,
                need(alpha + 3)?,
            ],
            beta: [
                need(alpha + 4)?,
                need(alpha + 5)?,
                need(alpha + 6)?,
                need(alpha + 7)?,
            ],
        })
    };
    if let Some(code) = region_code {
        if system != GnssSystem::Qzss {
            return Err("only a QZSS frame states a region_code".to_string());
        }
        if values.len() >= KLOBUCHAR_VALUES {
            return Err("the region is stated twice, in values and as region_code".to_string());
        }
        if code != 0.0 && code != 1.0 {
            return Err("region_code is 0 (wide area) or 1 (Japan)".to_string());
        }
    }
    match (system, token) {
        (GnssSystem::Gps | GnssSystem::Qzss, "LNAV" | "CNVX")
        | (GnssSystem::BeiDou, "D1D2")
        | (GnssSystem::Navic, "LNAV") => {
            at_most(KLOBUCHAR_VALUES)?;
            Ok(IonosphereModel::Klobuchar {
                coefficients: set(0)?,
                region_code: region_code
                    .or_else(|| values.get(KLOBUCHAR_VALUES - 1).copied().flatten()),
            })
        }
        (GnssSystem::Navic, "L1NV") => {
            at_most(15)?;
            if values.iter().skip(1).take(2).any(Option::is_some) {
                return Err("the values at places 1 and 2 of the frame are blank".to_string());
            }
            Ok(IonosphereModel::Klobuchar {
                coefficients: set(3)?,
                region_code: None,
            })
        }
        (GnssSystem::Galileo, "IFNV") => {
            at_most(4)?;
            Ok(IonosphereModel::NequickG {
                coefficients: GalileoNequickCoeffs {
                    ai0: need(0)?,
                    ai1: need(1)?,
                    ai2: need(2)?,
                },
                disturbance_flags: values.get(3).copied().flatten(),
            })
        }
        (GnssSystem::BeiDou, "CNVX") => {
            at_most(9)?;
            let mut coefficients = [0.0; 9];
            for (place, value) in coefficients.iter_mut().enumerate() {
                *value = need(place)?;
            }
            Ok(IonosphereModel::Bdgim(coefficients))
        }
        _ => Err(format!(
            "no ionosphere frame of system {} has the message_token {token:?}",
            system.letter()
        )),
    }
}

fn decode_ionosphere_frame(term: &IonosphereFrameTerm) -> Result<IonosphereFrame, String> {
    let satellite_id = marker_satellite(term.satellite_id.as_deref(), term.system.as_deref())?;
    let mut values = term.values.clone();
    while values.last().is_some_and(Option::is_none) {
        values.pop();
    }
    let model = ionosphere_model(
        satellite_id.system,
        &term.message_token,
        &values,
        term.region_code,
    )?;
    Ok(IonosphereFrame {
        satellite_id,
        message_token: term.message_token.clone(),
        transmission_epoch: decode_nav_epoch(&term.transmission_epoch),
        values,
        model,
    })
}

fn navic_nequick_term(frame: &NavicNequick) -> NavicNequickTerm {
    NavicNequickTerm {
        satellite_id: frame.satellite.map(|satellite| satellite.to_string()),
        transmission_epoch: nav_epoch_term(&frame.transmission_epoch),
        issue_of_data: frame.issue_of_data,
        regions: frame
            .regions
            .iter()
            .map(|region| NavicNequickRegionTerm {
                coefficients: (
                    region.coefficients[0],
                    region.coefficients[1],
                    region.coefficients[2],
                ),
                disturbance_flag: region.disturbance_flag,
                longitude_deg: (region.longitude_deg[0], region.longitude_deg[1]),
                modip_deg: (region.modip_deg[0], region.modip_deg[1]),
            })
            .collect(),
    }
}

fn decode_navic_nequick(term: &NavicNequickTerm) -> Result<NavicNequick, String> {
    let regions: Vec<NavicNequickRegion> = term
        .regions
        .iter()
        .map(|region| {
            let (a0, a1, a2) = region.coefficients;
            let mut decoded = NavicNequickRegion::new(
                [a0, a1, a2],
                [region.longitude_deg.0, region.longitude_deg.1],
                [region.modip_deg.0, region.modip_deg.1],
            );
            decoded.disturbance_flag = region.disturbance_flag;
            decoded
        })
        .collect();
    let regions = regions
        .try_into()
        .map_err(|_| "a NavIC NeQuick-N frame has three regions".to_string())?;
    let mut frame = NavicNequick::new(decode_nav_epoch(&term.transmission_epoch), regions);
    frame.satellite = term
        .satellite_id
        .as_deref()
        .map(|token| marker_satellite(Some(token), Some("I")))
        .transpose()?;
    frame.issue_of_data = term.issue_of_data;
    Ok(frame)
}

fn undecoded_term(block: &UndecodedBlock, unread: Option<String>) -> UndecodedTerm {
    let (reason, error) = match (&block.reason, unread) {
        (UndecodedReason::Malformed(error), _) => (ReasonTerm::Malformed, Some(error.to_string())),
        (UndecodedReason::Stray, _) => (ReasonTerm::Stray, None),
        (UndecodedReason::NotDecoded, Some(error)) => (ReasonTerm::Malformed, Some(error)),
        (UndecodedReason::NotDecoded, None) => (ReasonTerm::NotDecoded, None),
    };
    UndecodedTerm {
        satellite: block.satellite.clone(),
        message_token: block.message_token.clone(),
        reason,
        error,
    }
}

/// What an entry holds. A message the engine keeps as text and reads on request is given
/// as its record; one that does not read then is a malformed block.
fn item_term(entry: &NavEntry) -> ItemTerm {
    match &entry.item {
        NavItem::Ephemeris(record) => ItemTerm::Ephemeris(record_detail_term(record)),
        NavItem::Glonass(record) => ItemTerm::Glonass(glonass_record_term(record)),
        NavItem::Sbas(record) => ItemTerm::Sbas(sbas_record_term(record)),
        NavItem::SystemTimeOffset(frame) => {
            ItemTerm::SystemTimeOffset(system_time_offset_term(frame))
        }
        NavItem::EarthOrientation(frame) => {
            ItemTerm::EarthOrientation(earth_orientation_term(frame))
        }
        NavItem::Ionosphere(frame) => ItemTerm::IonosphereFrame(ionosphere_frame_term(frame)),
        NavItem::Undecoded(block) => match (entry.modern_ephemeris(), entry.navic_nequick()) {
            (Ok(Some(record)), _) => ItemTerm::Modern(modern_record_to_term(&record)),
            (_, Ok(Some(frame))) => ItemTerm::NavicNequick(navic_nequick_term(&frame)),
            (Err(error), _) | (_, Err(error)) => {
                ItemTerm::Undecoded(undecoded_term(block, Some(error.to_string())))
            }
            (Ok(None), Ok(None)) => ItemTerm::Undecoded(undecoded_term(block, None)),
        },
    }
}

fn kind_term(kind: NavEntryKind) -> KindTerm {
    match kind {
        NavEntryKind::Ephemeris => KindTerm::Ephemeris,
        NavEntryKind::SystemTimeOffset => KindTerm::SystemTimeOffset,
        NavEntryKind::EarthOrientation => KindTerm::EarthOrientation,
        NavEntryKind::Ionosphere => KindTerm::Ionosphere,
        NavEntryKind::Stray => KindTerm::Stray,
    }
}

fn entry_term(entry: &NavEntry, origin: Option<Origin>) -> EntryTerm {
    EntryTerm {
        line: entry.line as u64,
        kind: kind_term(entry.kind),
        system: entry.system.map(|system| system.letter().to_string()),
        item: item_term(entry),
        departures: entry.departures.iter().map(ToString::to_string).collect(),
        text: entry.text.clone(),
        origin,
    }
}

/// The engine's entry of a term: the item of the term, with its text, and the line and the
/// departures of the entry it was read from.
fn decode_entry(term: EntryInput) -> Result<NavEntry, Refusal> {
    let read = match &term.origin {
        Some((entries, index)) => Some(
            usize::try_from(*index)
                .ok()
                .and_then(|index| entries.0.get(index))
                .ok_or_else(|| "the origin of the entry names no entry".to_string())?,
        ),
        None => None,
    };
    // A message kept as text: the text of the term where it still reads as the record.
    let restated = read.map(|read| NavEntry {
        text: term.text.clone(),
        ..read.clone()
    });
    let item = match &term.item {
        ItemTerm::Ephemeris(record) => NavItem::Ephemeris(decode_record_detail(record.clone())?),
        ItemTerm::Glonass(record) => NavItem::Glonass(decode_glonass_record(record)?),
        ItemTerm::Sbas(record) => NavItem::Sbas(decode_sbas_record(record)?),
        ItemTerm::SystemTimeOffset(frame) => {
            NavItem::SystemTimeOffset(decode_system_time_offset(frame)?)
        }
        ItemTerm::EarthOrientation(frame) => {
            NavItem::EarthOrientation(decode_earth_orientation(frame)?)
        }
        ItemTerm::IonosphereFrame(frame) => NavItem::Ionosphere(decode_ionosphere_frame(frame)?),
        ItemTerm::Modern(record) => {
            let record = decode_modern_record_raw(record)?;
            return match restated {
                Some(entry)
                    if entry.modern_ephemeris().ok().flatten().as_ref() == Some(&record) =>
                {
                    Ok(entry)
                }
                _ => Ok(NavEntry::from_modern_ephemeris(&record)?),
            };
        }
        ItemTerm::NavicNequick(frame) => {
            let frame = decode_navic_nequick(frame)?;
            return match restated {
                Some(entry) if entry.navic_nequick().ok().flatten().as_ref() == Some(&frame) => {
                    Ok(entry)
                }
                _ => Ok(NavEntry::from_navic_nequick(&frame)?),
            };
        }
        ItemTerm::Undecoded(block) => {
            let unchanged = read.filter(
                |read| matches!(item_term(read), ItemTerm::Undecoded(found) if found == *block),
            );
            return match (unchanged, restated) {
                (Some(_), Some(entry)) => Ok(entry),
                _ => Err(Refusal::Invalid(
                    "a block that is not decoded can only be one that was read, unchanged"
                        .to_string(),
                )),
            };
        }
    };
    let mut entry = NavEntry::new(item);
    entry.text = term.text;
    if let Some(read) = read {
        entry.line = read.line;
        entry.departures = read.departures.clone();
    }
    Ok(entry)
}

// --- The functions -----------------------------------------------------------

#[rustler::nif(schedule = "DirtyCpu")]
fn nav_file_parse<'a>(env: Env<'a>, text: String) -> Term<'a> {
    let file = match parse_nav_file(&text) {
        Ok(file) => file,
        Err(error) => return encode_nav_parse_error(env, error),
    };
    let header_departures = file
        .header_departures()
        .into_iter()
        .map(|found| HeaderDepartureTerm {
            line: found.line as u64,
            satellite: found.satellite,
            message: found.error.to_string(),
        })
        .collect();
    let header = header_term(&file.header);
    let entries = ResourceArc::new(NavFileEntries(file.entries));
    let terms = entries
        .0
        .iter()
        .enumerate()
        .map(|(index, entry)| entry_term(entry, Some((entries.clone(), index as u64))))
        .collect();
    (
        atoms::ok(),
        FileTerm {
            header,
            entries: terms,
            crlf: file.crlf,
            final_newline: file.final_newline,
            header_departures,
        },
    )
        .encode(env)
}

#[rustler::nif(schedule = "DirtyCpu")]
fn nav_file_encode<'a>(
    env: Env<'a>,
    header: HeaderTerm,
    entries: Vec<EntryInput>,
    crlf: bool,
    final_newline: bool,
) -> Term<'a> {
    let refuse = |index: usize, refusal: Refusal| {
        (
            atoms::error(),
            (atoms::invalid_entry(), index as u64, refusal),
        )
            .encode(env)
    };
    let header = match decode_header(header) {
        Ok(header) => header,
        Err(text) => return answer::<String>(env, Err(text.into())),
    };
    let mut file = NavFile::new(header);
    file.crlf = crlf;
    file.final_newline = final_newline;
    for (index, entry) in entries.into_iter().enumerate() {
        match decode_entry(entry) {
            Ok(entry) => file.entries.push(entry),
            Err(refusal) => return refuse(index, refusal),
        }
    }
    match encode_nav_file(&file) {
        Ok(text) => (atoms::ok(), text).encode(env),
        Err(error) => {
            // The writer names the line in the file read, which a built entry does not have.
            let found = file
                .entries
                .iter()
                .position(|entry| file.check_entry(entry).as_ref() == Err(&error));
            match found {
                Some(index) => refuse(index, error.into()),
                None => answer::<String>(env, Err(error.into())),
            }
        }
    }
}

/// `{:ok, entry}` as the file would hold it, or why the writer refuses the entry.
#[rustler::nif(schedule = "DirtyCpu")]
fn nav_file_check_entry<'a>(env: Env<'a>, header: HeaderTerm, entry: EntryInput) -> Term<'a> {
    let checked = || -> Result<bool, Refusal> {
        let file = NavFile::new(decode_header(header)?);
        file.check_entry(&decode_entry(entry)?)?;
        Ok(true)
    };
    answer(env, checked())
}

/// The kind, the system and the item of an entry built from `item`.
#[rustler::nif]
fn nav_file_new_entry<'a>(env: Env<'a>, item: ItemTerm) -> Term<'a> {
    let built = || -> Result<(KindTerm, Option<String>), Refusal> {
        let entry = decode_entry(EntryInput {
            item,
            text: Vec::new(),
            origin: None,
        })?;
        let system = entry.system.map(|system| system.letter().to_string());
        Ok((kind_term(entry.kind), system))
    };
    answer(env, built())
}

/// `{iono, iono_rows}` of a header with these rows.
#[rustler::nif]
fn nav_file_set_iono_rows<'a>(
    env: Env<'a>,
    header: HeaderTerm,
    rows: Vec<IonoRowTerm>,
) -> Term<'a> {
    let set = || -> Result<(IonoCorrectionsTerm, Vec<IonoRowTerm>), Refusal> {
        let mut header = decode_header(header)?;
        let rows = rows
            .into_iter()
            .map(decode_iono_row)
            .collect::<Result<_, _>>()?;
        header.set_iono_rows(rows).map_err(|error| match error {
            sidereon_core::Error::InvalidInput(text) => text,
            other => other.to_string(),
        })?;
        Ok((
            iono_corrections_term(header.iono),
            header.iono_rows.iter().map(iono_row_term).collect(),
        ))
    };
    answer(env, set())
}

/// What an ionosphere frame says beside its fields.
#[derive(rustler::NifMap)]
struct IonosphereViewTerm {
    model: ModelTerm,
    area: Option<((f64, f64), (f64, f64))>,
    issue_of_data: Option<f64>,
    transmission_gpst_j2000_s: f64,
}

#[derive(rustler::NifTaggedEnum)]
enum ModelTerm {
    Klobuchar(Vec<f64>, Vec<f64>, Option<f64>),
    NequickG((f64, f64, f64), Option<f64>),
    Bdgim(Vec<f64>),
}

#[rustler::nif]
fn nav_file_ionosphere_view<'a>(env: Env<'a>, frame: IonosphereFrameTerm) -> Term<'a> {
    let view = || -> Result<IonosphereViewTerm, Refusal> {
        let frame = decode_ionosphere_frame(&frame)?;
        let model = match frame.model {
            IonosphereModel::Klobuchar {
                coefficients,
                region_code,
            } => ModelTerm::Klobuchar(
                coefficients.alpha.to_vec(),
                coefficients.beta.to_vec(),
                region_code,
            ),
            IonosphereModel::NequickG {
                coefficients,
                disturbance_flags,
            } => ModelTerm::NequickG(
                (coefficients.ai0, coefficients.ai1, coefficients.ai2),
                disturbance_flags,
            ),
            IonosphereModel::Bdgim(coefficients) => ModelTerm::Bdgim(coefficients.to_vec()),
        };
        Ok(IonosphereViewTerm {
            model,
            area: frame.area().map(|area| {
                (
                    (area.longitude_deg[0], area.longitude_deg[1]),
                    (area.latitude_deg[0], area.latitude_deg[1]),
                )
            }),
            issue_of_data: frame.issue_of_data(),
            transmission_gpst_j2000_s: frame.transmission_gpst_j2000_s(),
        })
    };
    answer(env, view())
}

/// The transmission time of a system time offset or Earth orientation frame, `nil` where it
/// is stated as not known.
#[rustler::nif]
fn nav_file_known_transmission_time<'a>(env: Env<'a>, item: ItemTerm) -> Term<'a> {
    let known = match &item {
        ItemTerm::SystemTimeOffset(frame) => {
            decode_system_time_offset(frame).map(|frame| frame.known_transmission_time_sow())
        }
        ItemTerm::EarthOrientation(frame) => {
            decode_earth_orientation(frame).map(|frame| frame.known_transmission_time_sow())
        }
        _ => Err("the item states no transmission time of its own".to_string()),
    };
    answer(env, known.map_err(Refusal::from))
}

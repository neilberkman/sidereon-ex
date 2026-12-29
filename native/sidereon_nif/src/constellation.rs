//! Rustler boundary for `sidereon_core::constellation` (multi-system GNSS
//! identity catalogs).
//!
//! Pure glue over the core crate: decode Erlang terms, call the core
//! constellation surface, and encode the results back. No PRN/slot/SVID parsing,
//! NAVCEN HTML scanning, FDMA channel table, block-type detection, validation,
//! or diff logic lives here; all of that is `sidereon_core::constellation`,
//! which covers GPS, Galileo, GLONASS, BeiDou, and QZSS.

use crate::errors;
use crate::ndm_errors::omm_error_term;
use crate::sat_metadata::{
    decode_metadata_epoch, encode_metadata_epoch, encode_svn, SatMetadataResource,
};
use rustler::types::atom::Atom;
use rustler::{Decoder, Encoder, Env, NifResult, ResourceArc, Term};
use sidereon_core::astro::omm::{parse_json_array, Omm, OmmEpoch, OmmSkippedRecord};
use sidereon_core::astro::passes::UtcInstant;
use sidereon_core::constellation::{
    self as cc, BoolStyle, CelestrakSource, ConstellationError, DatedCatalog, DatedRecord, Diff,
    NavcenAssessment, NavcenSource, NavcenStatus, NavcenTiming, Record, RecordSource,
    SatMetadataSource, Validation,
};
use sidereon_core::GnssSystem;

mod atoms {
    rustler::atoms! {
        ok,
        error,
        missing_prn,
        missing_norad_id,
        unreadable_record,
    }
}

// ── system letter helpers ────────────────────────────────────────────────────

fn system_from_letter(letter: &str) -> NifResult<GnssSystem> {
    let c = letter
        .chars()
        .next()
        .ok_or_else(|| rustler::Error::Term(Box::new("empty GNSS system letter")))?;
    GnssSystem::from_letter(c).ok_or_else(|| {
        rustler::Error::Term(Box::new(format!("unknown GNSS system letter {letter:?}")))
    })
}

fn system_letter(system: GnssSystem) -> String {
    system.letter().to_string()
}

// ── small term helpers ───────────────────────────────────────────────────────

fn put<'a>(env: Env<'a>, map: Term<'a>, key: &str, value: impl Encoder) -> Term<'a> {
    let atom = Atom::from_str(env, key).expect("atom key");
    map.map_put(atom.to_term(env), value).expect("map_put")
}

/// Required map value: errors (BadArg) if the key is absent or mistyped. Used for
/// fields the Elixir wrapper always provides.
fn req<'a, T: Decoder<'a>>(env: Env<'a>, map: Term<'a>, key: &str) -> NifResult<T> {
    let atom = Atom::from_str(env, key)?;
    map.map_get(atom.to_term(env))?.decode()
}

/// The value of a key, `None` where it is absent or `nil`.
fn stated<'a>(env: Env<'a>, map: Term<'a>, key: &str) -> Option<Term<'a>> {
    let atom = Atom::from_str(env, key).ok()?;
    let value = map.map_get(atom.to_term(env)).ok()?;
    let absent = value.is_atom() && value == rustler::types::atom::nil().to_term(env);
    (!absent).then_some(value)
}

fn refused(reason: String) -> rustler::Error {
    rustler::Error::Term(Box::new(reason))
}

/// A text that a map may leave out. A term of another kind is refused with its key.
fn text<'a>(env: Env<'a>, map: Term<'a>, key: &str) -> NifResult<Option<String>> {
    stated(env, map, key)
        .map(|value| {
            value
                .decode()
                .map_err(|_| refused(format!("{key} is not a text")))
        })
        .transpose()
}

/// A flag that a map may leave out. A term of another kind is refused with its key.
fn flag<'a>(env: Env<'a>, map: Term<'a>, key: &str) -> NifResult<Option<bool>> {
    stated(env, map, key)
        .map(|value| {
            value
                .decode()
                .map_err(|_| refused(format!("{key} is not true or false")))
        })
        .transpose()
}

/// An integer that a map may leave out. One that the type cannot hold, however large, and
/// a term of another kind are refused with the key.
fn optional_integer<'a, T: TryFrom<i64>>(
    env: Env<'a>,
    map: Term<'a>,
    key: &str,
) -> NifResult<Option<T>> {
    let Some(value) = stated(env, map, key) else {
        return Ok(None);
    };
    if !value.is_integer() {
        return Err(refused(format!("{key} is not an integer")));
    }
    let number = value.decode::<i64>().ok().and_then(|v| T::try_from(v).ok());
    let held = std::any::type_name::<T>();
    number
        .map(Some)
        .ok_or_else(|| refused(format!("{key} out of range for {held}")))
}

/// An integer that a map has to state.
fn integer<'a, T: TryFrom<i64>>(env: Env<'a>, map: Term<'a>, key: &str) -> NifResult<T> {
    optional_integer(env, map, key)?.ok_or_else(|| refused(format!("{key} is not an integer")))
}

/// A nested map, or `None` where the key is absent or `nil`.
fn submap<'a>(env: Env<'a>, map: Term<'a>, key: &str) -> NifResult<Option<Term<'a>>> {
    match stated(env, map, key) {
        Some(value) if !value.is_map() => Err(refused(format!("{key} is not a map"))),
        value => Ok(value),
    }
}

// ── OMM-lite decode → core Omm ───────────────────────────────────────────────

/// Build a minimal core [`Omm`] from the identity fields the constellation
/// catalog reads (`OBJECT_NAME`, `NORAD_CAT_ID`, `OBJECT_ID`, `EPOCH`). The
/// mean elements are never consulted by `sidereon_core::constellation`, so the
/// required ones are placeholders and the optional ones are absent. A `nil`
/// `norad_id` is an OMM that states no `NORAD_CAT_ID`, which the core refuses
/// or skips by name.
fn omm_from_term<'a>(env: Env<'a>, term: Term<'a>) -> NifResult<Omm> {
    let object_name = text(env, term, "object_name")?;
    let norad_cat_id = optional_integer(env, term, "norad_id")?;
    let object_id = text(env, term, "object_id")?;
    let epoch = text(env, term, "epoch")?;

    Ok(Omm {
        ccsds_omm_vers: None,
        classification: None,
        creation_date: None,
        originator: None,
        message_id: None,
        object_name,
        object_id,
        center_name: None,
        ref_frame: None,
        ref_frame_epoch: None,
        time_system: None,
        mean_element_theory: None,
        epoch: parse_epoch(epoch.as_deref()),
        mean_motion: None,
        semi_major_axis_km: None,
        eccentricity: 0.0,
        inclination_deg: 0.0,
        ra_of_asc_node_deg: 0.0,
        arg_of_pericenter_deg: 0.0,
        mean_anomaly_deg: 0.0,
        gm_km3_s2: None,
        spacecraft: None,
        ephemeris_type: None,
        classification_type: None,
        norad_cat_id,
        element_set_no: None,
        rev_at_epoch: None,
        bstar: None,
        bterm_m2_kg: None,
        mean_motion_dot: None,
        mean_motion_ddot: None,
        agom_m2_kg: None,
        covariance: None,
        user_defined: Vec::new(),
        comments: Default::default(),
        exact_sgp4_epoch: None,
        quantize_tle_derived_fields: true,
    })
}

/// Parse an OMM `EPOCH` string into the split [`OmmEpoch`] the core re-renders
/// into record provenance, delegating to the public
/// `sidereon_core::astro::omm::parse_epoch` (the same parser the full OMM decode
/// uses). Any unparseable / absent value yields a zero epoch; the catalog
/// identity does not depend on the epoch value.
fn parse_epoch(s: Option<&str>) -> OmmEpoch {
    let zero = OmmEpoch {
        year: 0,
        month: 0,
        day: 0,
        hour: 0,
        minute: 0,
        second: 0,
        microsecond: 0,
        femtosecond: 0,
    };
    s.and_then(|text| sidereon_core::astro::omm::parse_epoch(text).ok())
        .unwrap_or(zero)
}

// ── Record decode (Elixir map → core Record) ─────────────────────────────────

fn decode_record<'a>(env: Env<'a>, term: Term<'a>) -> NifResult<Record> {
    let system = system_from_letter(&req::<String>(env, term, "system")?)?;
    let prn = integer(env, term, "prn")?;
    let svn = optional_integer(env, term, "svn")?;
    let norad_id = integer(env, term, "norad_id")?;
    let sp3_id = req::<String>(env, term, "sp3_id")?;
    let fdma_channel = optional_integer(env, term, "fdma_channel")?;
    let active = req::<bool>(env, term, "active")?;
    let usable = req::<bool>(env, term, "usable")?;
    let source = decode_source(env, term)?;

    Ok(Record {
        system,
        prn,
        svn,
        norad_id,
        sp3_id,
        fdma_channel,
        active,
        usable,
        source,
    })
}

/// Decode the structured `source` provenance. The map may be absent or sparse (a
/// hand-built record may carry only `%{}` or unrelated keys); a key that it states
/// has to hold a value of its kind.
fn decode_source<'a>(env: Env<'a>, record: Term<'a>) -> NifResult<RecordSource> {
    let Some(source) = submap(env, record, "source")? else {
        return Ok(RecordSource::default());
    };

    Ok(RecordSource {
        celestrak: submap(env, source, "celestrak")?
            .map(|c| -> NifResult<_> {
                Ok(CelestrakSource {
                    group: text(env, c, "group")?.unwrap_or_default(),
                    object_name: text(env, c, "object_name")?,
                    object_id: text(env, c, "object_id")?,
                    epoch: text(env, c, "epoch")?,
                    block_type: text(env, c, "block_type")?,
                })
            })
            .transpose()?,
        navcen: decode_navcen_source(env, source, "navcen")?,
        navcen_conflict: decode_navcen_source(env, source, "navcen_conflict")?,
    })
}

fn decode_navcen_source<'a>(
    env: Env<'a>,
    source: Term<'a>,
    key: &str,
) -> NifResult<Option<NavcenSource>> {
    let Some(n) = submap(env, source, key)? else {
        return Ok(None);
    };
    Ok(Some(NavcenSource {
        svn: optional_integer(env, n, "svn")?,
        block_type: text(env, n, "block_type")?,
        plane: text(env, n, "plane")?,
        slot: text(env, n, "slot")?,
        clock: text(env, n, "clock")?,
        nanu_type: text(env, n, "nanu_type")?,
        nanu_subject: text(env, n, "nanu_subject")?,
        active_nanu: flag(env, n, "active_nanu")?.unwrap_or(false),
    }))
}

fn decode_records<'a>(env: Env<'a>, terms: Vec<Term<'a>>) -> NifResult<Vec<Record>> {
    terms.into_iter().map(|t| decode_record(env, t)).collect()
}

// ── NavcenStatus decode (Elixir map → core NavcenStatus) ─────────────────────

fn decode_navcen_status<'a>(env: Env<'a>, term: Term<'a>) -> NifResult<NavcenStatus> {
    Ok(NavcenStatus {
        system: system_from_letter(&req::<String>(env, term, "system")?)?,
        prn: integer(env, term, "prn")?,
        svn: optional_integer(env, term, "svn")?,
        usable: req::<bool>(env, term, "usable")?,
        active_nanu: req::<bool>(env, term, "active_nanu")?,
        nanu_type: text(env, term, "nanu_type")?,
        nanu_subject: text(env, term, "nanu_subject")?,
        plane: text(env, term, "plane")?,
        slot: text(env, term, "slot")?,
        block_type: text(env, term, "block_type")?,
        clock: text(env, term, "clock")?,
    })
}

// ── encoders (core → Elixir map) ─────────────────────────────────────────────

fn encode_celestrak<'a>(env: Env<'a>, c: &CelestrakSource) -> Term<'a> {
    let m = Term::map_new(env);
    let m = put(env, m, "group", c.group.clone());
    let m = put(env, m, "object_name", c.object_name.clone());
    let m = put(env, m, "object_id", c.object_id.clone());
    let m = put(env, m, "epoch", c.epoch.clone());
    put(env, m, "block_type", c.block_type.clone())
}

fn encode_navcen_source<'a>(env: Env<'a>, n: &NavcenSource) -> Term<'a> {
    let m = Term::map_new(env);
    let m = put(env, m, "svn", n.svn.map(i64::from));
    let m = put(env, m, "block_type", n.block_type.clone());
    let m = put(env, m, "plane", n.plane.clone());
    let m = put(env, m, "slot", n.slot.clone());
    let m = put(env, m, "clock", n.clock.clone());
    let m = put(env, m, "nanu_type", n.nanu_type.clone());
    let m = put(env, m, "nanu_subject", n.nanu_subject.clone());
    put(env, m, "active_nanu", n.active_nanu)
}

fn encode_source<'a>(env: Env<'a>, source: &RecordSource) -> Term<'a> {
    let m = Term::map_new(env);
    let m = put(
        env,
        m,
        "celestrak",
        source.celestrak.as_ref().map(|c| encode_celestrak(env, c)),
    );
    let m = put(
        env,
        m,
        "navcen",
        source.navcen.as_ref().map(|n| encode_navcen_source(env, n)),
    );
    put(
        env,
        m,
        "navcen_conflict",
        source
            .navcen_conflict
            .as_ref()
            .map(|n| encode_navcen_source(env, n)),
    )
}

fn encode_record<'a>(env: Env<'a>, r: &Record) -> Term<'a> {
    let m = Term::map_new(env);
    let m = put(env, m, "system", system_letter(r.system));
    let m = put(env, m, "prn", i64::from(r.prn));
    let m = put(env, m, "svn", r.svn.map(i64::from));
    let m = put(env, m, "norad_id", i64::from(r.norad_id));
    let m = put(env, m, "sp3_id", r.sp3_id.clone());
    let m = put(env, m, "fdma_channel", r.fdma_channel.map(i64::from));
    let m = put(env, m, "active", r.active);
    let m = put(env, m, "usable", r.usable);
    put(env, m, "source", encode_source(env, &r.source))
}

fn encode_records<'a>(env: Env<'a>, records: &[Record]) -> Term<'a> {
    records
        .iter()
        .map(|r| encode_record(env, r))
        .collect::<Vec<_>>()
        .encode(env)
}

fn encode_navcen_status<'a>(env: Env<'a>, s: &NavcenStatus) -> Term<'a> {
    let m = Term::map_new(env);
    let m = put(env, m, "system", system_letter(s.system));
    let m = put(env, m, "prn", i64::from(s.prn));
    let m = put(env, m, "svn", s.svn.map(i64::from));
    let m = put(env, m, "usable", s.usable);
    let m = put(env, m, "active_nanu", s.active_nanu);
    let m = put(env, m, "nanu_type", s.nanu_type.clone());
    let m = put(env, m, "nanu_subject", s.nanu_subject.clone());
    let m = put(env, m, "plane", s.plane.clone());
    let m = put(env, m, "slot", s.slot.clone());
    let m = put(env, m, "block_type", s.block_type.clone());
    put(env, m, "clock", s.clock.clone())
}

fn encode_navcen_assessment<'a>(env: Env<'a>, assessment: &NavcenAssessment) -> Term<'a> {
    let (timing, effective_start_unix_us, effective_end_unix_us) = match assessment.timing {
        NavcenTiming::NotApplicable => ("not_applicable", None, None),
        NavcenTiming::Parsed(interval) => (
            "parsed",
            Some(interval.start_utc.unix_microseconds()),
            Some(interval.end_utc.unix_microseconds()),
        ),
        NavcenTiming::Unparseable => ("unparseable", None, None),
    };

    let m = Term::map_new(env);
    let m = put(
        env,
        m,
        "status",
        encode_navcen_status(env, &assessment.status),
    );
    let m = put(
        env,
        m,
        "evaluated_at_unix_us",
        assessment.evaluated_at_utc.unix_microseconds(),
    );
    let m = put(env, m, "outage_start", assessment.outage_start.clone());
    let m = put(env, m, "timing", timing);
    let m = put(env, m, "effective_start_unix_us", effective_start_unix_us);
    put(env, m, "effective_end_unix_us", effective_end_unix_us)
}

fn encode_change<'a, V: Encoder>(
    env: Env<'a>,
    system: GnssSystem,
    prn: u16,
    from: V,
    to: V,
) -> Term<'a> {
    let m = Term::map_new(env);
    let m = put(env, m, "system", system_letter(system));
    let m = put(env, m, "prn", i64::from(prn));
    let m = put(env, m, "from", from);
    put(env, m, "to", to)
}

fn encode_validation<'a>(env: Env<'a>, v: &Validation) -> Term<'a> {
    let prn_pairs = |pairs: &[(GnssSystem, u16)]| -> Vec<(String, i64)> {
        pairs
            .iter()
            .map(|(sys, prn)| (system_letter(*sys), i64::from(*prn)))
            .collect()
    };

    let m = Term::map_new(env);
    let m = put(env, m, "missing_sp3_ids", v.missing_sp3_ids.clone());
    let m = put(env, m, "duplicate_prns", prn_pairs(&v.duplicate_prns));
    let m = put(
        env,
        m,
        "duplicate_norad_ids",
        v.duplicate_norad_ids
            .iter()
            .map(|id| i64::from(*id))
            .collect::<Vec<_>>(),
    );
    let m = put(
        env,
        m,
        "inactive_unusable_prns",
        prn_pairs(&v.inactive_unusable_prns),
    );
    put(env, m, "extra_sp3_ids", v.extra_sp3_ids.clone())
}

fn encode_diff<'a>(env: Env<'a>, diff: &Diff) -> Term<'a> {
    let m = Term::map_new(env);
    let m = put(env, m, "added", encode_records(env, &diff.added));
    let m = put(env, m, "removed", encode_records(env, &diff.removed));
    let m = put(
        env,
        m,
        "norad_reassigned",
        diff.norad_reassigned
            .iter()
            .map(|c| encode_change(env, c.system, c.prn, i64::from(c.from), i64::from(c.to)))
            .collect::<Vec<_>>(),
    );
    let m = put(
        env,
        m,
        "sp3_id_changed",
        diff.sp3_id_changed
            .iter()
            .map(|c| encode_change(env, c.system, c.prn, c.from.clone(), c.to.clone()))
            .collect::<Vec<_>>(),
    );
    let m = put(
        env,
        m,
        "svn_changed",
        diff.svn_changed
            .iter()
            .map(|c| {
                encode_change(
                    env,
                    c.system,
                    c.prn,
                    c.from.map(i64::from),
                    c.to.map(i64::from),
                )
            })
            .collect::<Vec<_>>(),
    );
    let m = put(
        env,
        m,
        "fdma_channel_changed",
        diff.fdma_channel_changed
            .iter()
            .map(|c| {
                encode_change(
                    env,
                    c.system,
                    c.prn,
                    c.from.map(i64::from),
                    c.to.map(i64::from),
                )
            })
            .collect::<Vec<_>>(),
    );
    let m = put(
        env,
        m,
        "activity_changed",
        diff.activity_changed
            .iter()
            .map(|c| encode_change(env, c.system, c.prn, c.from, c.to))
            .collect::<Vec<_>>(),
    );
    put(
        env,
        m,
        "usability_changed",
        diff.usability_changed
            .iter()
            .map(|c| encode_change(env, c.system, c.prn, c.from, c.to))
            .collect::<Vec<_>>(),
    )
}

fn missing_prn_term<'a>(env: Env<'a>, name: Option<String>) -> Term<'a> {
    (atoms::error(), (atoms::missing_prn(), name)).encode(env)
}

/// The strict catalog result: records, `{:missing_prn, name}`,
/// `{:missing_norad_id, name}`, or the core error text.
fn strict_catalog_term<'a>(
    env: Env<'a>,
    result: Result<Vec<Record>, ConstellationError>,
) -> Term<'a> {
    match result {
        Ok(records) => (atoms::ok(), encode_records(env, &records)).encode(env),
        Err(ConstellationError::MissingPrn(name)) => missing_prn_term(env, name),
        Err(ConstellationError::MissingNoradId(name)) => {
            (atoms::error(), (atoms::missing_norad_id(), name)).encode(env)
        }
        Err(e) => (atoms::error(), e.to_string()).encode(env),
    }
}

/// The GP JSON array elements the OMM reader could not read, as
/// `{index, reason}` with the reader's typed reason.
fn unread_records<'a>(env: Env<'a>, skipped: &[OmmSkippedRecord]) -> Vec<Term<'a>> {
    skipped
        .iter()
        .map(|record| (record.index as u64, omm_error_term(env, &record.reason)).encode(env))
        .collect()
}

fn encode_catalog<'a>(env: Env<'a>, catalog: &cc::Catalog, unread: Vec<Term<'a>>) -> Term<'a> {
    let skipped: Vec<Term> = catalog
        .skipped
        .iter()
        .map(|s| {
            let m = Term::map_new(env);
            let m = put(env, m, "object_name", s.object_name.clone());
            put(env, m, "norad_id", s.norad_id.map(i64::from))
        })
        .collect();

    let result = Term::map_new(env);
    let result = put(
        env,
        result,
        "records",
        encode_records(env, &catalog.records),
    );
    let result = put(env, result, "skipped", skipped);
    put(env, result, "unread", unread)
}

// ── NIFs ─────────────────────────────────────────────────────────────────────

#[rustler::nif(schedule = "DirtyCpu")]
pub fn constellation_from_celestrak_omm<'a>(
    env: Env<'a>,
    system_letter: String,
    omms: Vec<Term<'a>>,
) -> NifResult<Term<'a>> {
    let system = system_from_letter(&system_letter)?;
    let core_omms: Vec<Omm> = omms
        .into_iter()
        .map(|t| omm_from_term(env, t))
        .collect::<NifResult<_>>()?;

    Ok(strict_catalog_term(
        env,
        cc::from_celestrak_omm(system, &core_omms),
    ))
}

/// Strict JSON catalog: a GP JSON array element the OMM reader cannot read is
/// refused as `{:unreadable_record, index, reason}`, as an entry that does not
/// resolve is refused, rather than left out of the catalog.
#[rustler::nif(schedule = "DirtyCpu")]
pub fn constellation_from_celestrak_json<'a>(
    env: Env<'a>,
    system_letter: String,
    json: String,
) -> NifResult<Term<'a>> {
    let system = system_from_letter(&system_letter)?;
    let parsed = match parse_json_array(&json) {
        Ok(parsed) => parsed,
        Err(e) => return Ok((atoms::error(), omm_error_term(env, &e)).encode(env)),
    };
    if let Some(record) = parsed.skipped.first() {
        return Ok((
            atoms::error(),
            (
                atoms::unreadable_record(),
                record.index as u64,
                omm_error_term(env, &record.reason),
            ),
        )
            .encode(env));
    }

    Ok(strict_catalog_term(
        env,
        cc::from_celestrak_omm(system, &parsed.omms),
    ))
}

#[rustler::nif(schedule = "DirtyCpu")]
pub fn constellation_from_celestrak_omm_lenient<'a>(
    env: Env<'a>,
    system_letter: String,
    omms: Vec<Term<'a>>,
) -> NifResult<Term<'a>> {
    let system = system_from_letter(&system_letter)?;
    let core_omms: Vec<Omm> = omms
        .into_iter()
        .map(|t| omm_from_term(env, t))
        .collect::<NifResult<_>>()?;

    let catalog = cc::from_celestrak_omm_lenient(system, &core_omms);
    Ok((atoms::ok(), encode_catalog(env, &catalog, Vec::new())).encode(env))
}

#[rustler::nif(schedule = "DirtyCpu")]
pub fn constellation_from_celestrak_json_lenient<'a>(
    env: Env<'a>,
    system_letter: String,
    json: String,
) -> NifResult<Term<'a>> {
    let system = system_from_letter(&system_letter)?;
    let parsed = match parse_json_array(&json) {
        Ok(parsed) => parsed,
        Err(e) => return Ok((atoms::error(), omm_error_term(env, &e)).encode(env)),
    };

    let catalog = cc::from_celestrak_omm_lenient(system, &parsed.omms);
    let unread = unread_records(env, &parsed.skipped);
    Ok((atoms::ok(), encode_catalog(env, &catalog, unread)).encode(env))
}

#[rustler::nif(schedule = "DirtyCpu")]
pub fn constellation_parse_navcen<'a>(env: Env<'a>, html: String) -> Term<'a> {
    match cc::parse_navcen(html.as_bytes()) {
        Ok(statuses) => {
            let encoded: Vec<Term> = statuses
                .iter()
                .map(|s| encode_navcen_status(env, s))
                .collect();
            (atoms::ok(), encoded).encode(env)
        }
        Err(e) => (atoms::error(), e.to_string()).encode(env),
    }
}

#[rustler::nif(schedule = "DirtyCpu")]
pub fn constellation_parse_navcen_at<'a>(
    env: Env<'a>,
    html: String,
    evaluated_at_unix_us: i64,
) -> Term<'a> {
    let evaluated_at_utc = UtcInstant::from_unix_microseconds(evaluated_at_unix_us);
    match cc::parse_navcen_at(html.as_bytes(), evaluated_at_utc) {
        Ok(assessments) => {
            let encoded: Vec<Term> = assessments
                .iter()
                .map(|assessment| encode_navcen_assessment(env, assessment))
                .collect();
            (atoms::ok(), encoded).encode(env)
        }
        Err(e) => (atoms::error(), e.to_string()).encode(env),
    }
}

#[rustler::nif(schedule = "DirtyCpu")]
pub fn constellation_merge_navcen<'a>(
    env: Env<'a>,
    records: Vec<Term<'a>>,
    statuses: Vec<Term<'a>>,
) -> NifResult<Term<'a>> {
    let records = decode_records(env, records)?;
    let statuses: Vec<NavcenStatus> = statuses
        .into_iter()
        .map(|t| decode_navcen_status(env, t))
        .collect::<NifResult<_>>()?;

    let merged = cc::merge_navcen(&records, &statuses);
    Ok(encode_records(env, &merged))
}

#[rustler::nif(schedule = "DirtyCpu")]
pub fn constellation_to_csv<'a>(
    env: Env<'a>,
    records: Vec<Term<'a>>,
    booleans: String,
) -> NifResult<String> {
    let records = decode_records(env, records)?;
    let style = match booleans.as_str() {
        "title" => BoolStyle::Title,
        _ => BoolStyle::Lower,
    };
    Ok(cc::to_csv(&records, style))
}

#[rustler::nif(schedule = "DirtyCpu")]
pub fn constellation_validate<'a>(env: Env<'a>, records: Vec<Term<'a>>) -> NifResult<Term<'a>> {
    let records = decode_records(env, records)?;
    Ok(encode_validation(env, &cc::validate(&records)))
}

#[rustler::nif(schedule = "DirtyCpu")]
pub fn constellation_validate_against_sp3_ids<'a>(
    env: Env<'a>,
    records: Vec<Term<'a>>,
    sp3_ids: Vec<String>,
) -> NifResult<Term<'a>> {
    let records = decode_records(env, records)?;
    let ids: Vec<&str> = sp3_ids.iter().map(String::as_str).collect();
    Ok(encode_validation(
        env,
        &cc::validate_against_sp3_ids(&records, &ids),
    ))
}

#[rustler::nif(schedule = "DirtyCpu")]
pub fn constellation_validate_against_sp3_ids_strict<'a>(
    env: Env<'a>,
    records: Vec<Term<'a>>,
    sp3_ids: Vec<String>,
) -> NifResult<Term<'a>> {
    let records = decode_records(env, records)?;
    let ids: Vec<&str> = sp3_ids.iter().map(String::as_str).collect();
    match cc::validate_against_sp3_ids_strict(&records, &ids) {
        Ok(()) => Ok(atoms::ok().encode(env)),
        Err(e) => Ok((atoms::error(), e.to_string()).encode(env)),
    }
}

#[rustler::nif(schedule = "DirtyCpu")]
pub fn constellation_diff<'a>(
    env: Env<'a>,
    previous: Vec<Term<'a>>,
    current: Vec<Term<'a>>,
) -> NifResult<Term<'a>> {
    let previous = decode_records(env, previous)?;
    let current = decode_records(env, current)?;
    Ok(encode_diff(env, &cc::diff(&previous, &current)))
}

#[rustler::nif]
pub fn constellation_glonass_fdma_channel(slot: i64) -> Option<i64> {
    u16::try_from(slot)
        .ok()
        .and_then(cc::glonass_fdma_channel)
        .map(i64::from)
}

#[rustler::nif]
pub fn constellation_galileo_prn_for_gsat(gsat: i64) -> Option<i64> {
    u16::try_from(gsat)
        .ok()
        .and_then(cc::galileo_prn_for_gsat)
        .map(i64::from)
}

#[rustler::nif]
pub fn constellation_glonass_slot_for_number(number: i64) -> Option<i64> {
    u16::try_from(number)
        .ok()
        .and_then(cc::glonass_slot_for_number)
        .map(i64::from)
}

#[rustler::nif]
pub fn constellation_sp3_id(system_letter: String, prn: i64) -> NifResult<String> {
    let system = system_from_letter(&system_letter)?;
    let prn = u16::try_from(prn).map_err(errors::invalid_input)?;
    Ok(cc::gnss_sp3_id(system, prn))
}

fn encode_sat_metadata_source<'a>(env: Env<'a>, source: &SatMetadataSource) -> Term<'a> {
    let m = Term::map_new(env);
    let m = put(env, m, "svn", encode_svn(source.svn));
    let m = put(env, m, "norad_id", source.norad_id.map(i64::from));
    let m = put(env, m, "cospar_id", source.cospar_id.clone());
    let m = put(env, m, "block", source.block.clone());
    put(
        env,
        m,
        "frequency_channel",
        source.frequency_channel.map(i64::from),
    )
}

fn encode_dated_record<'a>(env: Env<'a>, dated: &DatedRecord) -> Term<'a> {
    let m = Term::map_new(env);
    let m = put(env, m, "record", encode_record(env, &dated.record));
    let m = put(
        env,
        m,
        "metadata",
        dated
            .metadata
            .as_ref()
            .map(|s| encode_sat_metadata_source(env, s)),
    );
    put(
        env,
        m,
        "metadata_conflict",
        dated
            .metadata_conflict
            .as_ref()
            .map(|s| encode_sat_metadata_source(env, s)),
    )
}

fn encode_dated_catalog<'a>(env: Env<'a>, catalog: &DatedCatalog) -> Term<'a> {
    let records: Vec<Term> = catalog
        .records
        .iter()
        .map(|dated| encode_dated_record(env, dated))
        .collect();
    let without_norad_id: Vec<_> = catalog
        .without_norad_id
        .iter()
        .copied()
        .map(encode_svn)
        .collect();
    let m = Term::map_new(env);
    let m = put(env, m, "epoch", encode_metadata_epoch(catalog.epoch));
    let m = put(env, m, "records", records);
    put(env, m, "without_norad_id", without_norad_id)
}

#[rustler::nif(schedule = "DirtyCpu")]
pub fn constellation_from_sat_metadata_at<'a>(
    env: Env<'a>,
    system_letter: String,
    metadata: ResourceArc<SatMetadataResource>,
    epoch: (i64, i64, i64),
) -> NifResult<Term<'a>> {
    let system = system_from_letter(&system_letter)?;
    let epoch = decode_metadata_epoch(epoch)?;
    let catalog = cc::from_sat_metadata_at(system, &metadata.metadata, epoch);
    Ok(encode_dated_catalog(env, &catalog))
}

#[rustler::nif(schedule = "DirtyCpu")]
pub fn constellation_merge_sat_metadata_at<'a>(
    env: Env<'a>,
    records: Vec<Term<'a>>,
    metadata: ResourceArc<SatMetadataResource>,
    epoch: (i64, i64, i64),
) -> NifResult<Term<'a>> {
    let records = decode_records(env, records)?;
    let epoch = decode_metadata_epoch(epoch)?;
    let dated = cc::merge_sat_metadata_at(&records, &metadata.metadata, epoch);
    Ok(dated
        .iter()
        .map(|item| encode_dated_record(env, item))
        .collect::<Vec<_>>()
        .encode(env))
}

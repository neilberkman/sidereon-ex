//! Rustler bridge to the shared exact-product cache implementation.

use crate::data::product_identity;
use rustler::{Binary, Encoder, Env, NifMap, OwnedBinary, ResourceArc, Term};
use sidereon_core::data::DistributionSource;
use sidereon_core::exact_cache::{
    build_commit_record, identity_sha256, prune_exact_cache, verify_commit_record,
    CommittedExactCacheEntry, ExactCacheError, ExactCacheFlight, ExactCacheFlightRequest,
    ExactCacheFlightStep, ExactCacheGuard, ExactCacheOwner, ExactCachePruneAction,
    ExactCachePruneError, ExactCachePruneItem, ExactCachePruneOptions, ExactCachePruneReason,
    ExactCacheSingleFlightOptions, ExactProductCache,
};
use std::path::Path;
use std::sync::Mutex;
use std::time::{Duration, SystemTime};

mod atoms {
    rustler::atoms! {
        ok,
        error,
        miss,
        hit,
        owner,
        wait,
        invalid_entry_id,
        invalid_commit,
        no_limit,
        invalid_option,
        unsupported_platform,
        single_flight_timeout,
        single_flight_ownership_lost,
        invalid_single_flight_options,
    }
}

pub struct ExactCacheResource {
    cache: ExactProductCache,
    guard: Mutex<Option<ExactCacheGuard>>,
}

#[rustler::resource_impl]
impl rustler::Resource for ExactCacheResource {}

pub struct ExactCacheOwnerResource {
    owner: Mutex<Option<ExactCacheOwner>>,
}

#[rustler::resource_impl]
impl rustler::Resource for ExactCacheOwnerResource {}

impl Drop for ExactCacheOwnerResource {
    // Garbage collection runs this on a normal scheduler, and an owner that
    // gives up its claim can wait for a lock, so another thread drops it.
    fn drop(&mut self) {
        let owner = match self.owner.get_mut() {
            Ok(owner) => owner.take(),
            Err(poisoned) => poisoned.into_inner().take(),
        };
        if let Some(owner) = owner {
            std::thread::spawn(move || drop(owner));
        }
    }
}

pub struct ExactCacheFlightResource {
    flight: Mutex<ExactCacheFlight>,
}

#[rustler::resource_impl]
impl rustler::Resource for ExactCacheFlightResource {}

fn source(value: &str) -> Option<DistributionSource> {
    match value {
        "direct" => Some(DistributionSource::Direct),
        "nasa_cddis" => Some(DistributionSource::NasaCddis),
        "local_file" => Some(DistributionSource::LocalFile),
        "in_memory" => Some(DistributionSource::InMemory),
        _ => None,
    }
}

fn binary<'a>(env: Env<'a>, bytes: &[u8]) -> Term<'a> {
    let mut binary = OwnedBinary::new(bytes.len()).expect("allocate exact-cache binary");
    binary.as_mut_slice().copy_from_slice(bytes);
    binary.release(env).encode(env)
}

fn encode_error<'a>(env: Env<'a>, error: impl std::fmt::Display) -> Term<'a> {
    (atoms::error(), error.to_string()).encode(env)
}

fn encode_single_flight_error<'a>(env: Env<'a>, error: ExactCacheError) -> Term<'a> {
    let reason = match error {
        ExactCacheError::SingleFlightTimeout => atoms::single_flight_timeout().encode(env),
        ExactCacheError::SingleFlightOwnershipLost => {
            atoms::single_flight_ownership_lost().encode(env)
        }
        ExactCacheError::InvalidSingleFlightOptions => {
            atoms::invalid_single_flight_options().encode(env)
        }
        ExactCacheError::InvalidEntryId => atoms::invalid_entry_id().encode(env),
        other => other.to_string().encode(env),
    };
    (atoms::error(), reason).encode(env)
}

fn encode_entry<'a>(env: Env<'a>, tag: rustler::Atom, entry: CommittedExactCacheEntry) -> Term<'a> {
    rustler::types::tuple::make_tuple(
        env,
        &[
            tag.encode(env),
            entry
                .product_path
                .to_string_lossy()
                .into_owned()
                .encode(env),
            entry
                .archive_path
                .to_string_lossy()
                .into_owned()
                .encode(env),
            entry
                .provenance_path
                .to_string_lossy()
                .into_owned()
                .encode(env),
            entry.entry_id.encode(env),
            binary(env, &entry.product),
            binary(env, &entry.archive),
            binary(env, &entry.provenance),
        ],
    )
}

fn encode_read<'a>(
    env: Env<'a>,
    result: Result<
        Option<sidereon_core::exact_cache::CommittedExactCacheEntry>,
        impl std::fmt::Display,
    >,
) -> Term<'a> {
    match result {
        Ok(None) => atoms::miss().encode(env),
        Ok(Some(entry)) => encode_entry(env, atoms::ok(), entry),
        Err(error) => encode_error(env, error),
    }
}

#[rustler::nif(schedule = "DirtyIo")]
pub fn data_exact_cache_open<'a>(
    env: Env<'a>,
    path: String,
    identity_fields: Vec<String>,
    source_code: String,
    timeout_ms: u64,
) -> Term<'a> {
    let result = product_identity(identity_fields)
        .map_err(|error| error.to_string())
        .and_then(|identity| {
            let source =
                source(&source_code).ok_or_else(|| "unknown distribution source".to_string())?;
            ExactProductCache::new(path, identity, source).map_err(|error| error.to_string())
        })
        .and_then(|cache| {
            cache
                .lock(Duration::from_millis(timeout_ms))
                .map(|guard| ExactCacheResource {
                    cache,
                    guard: Mutex::new(Some(guard)),
                })
                .map_err(|error| error.to_string())
        });
    match result {
        Ok(cache) => (atoms::ok(), ResourceArc::new(cache)).encode(env),
        Err(error) => encode_error(env, error),
    }
}

#[rustler::nif(schedule = "DirtyIo")]
#[allow(clippy::too_many_arguments)]
pub fn data_exact_cache_begin_single_flight<'a>(
    env: Env<'a>,
    path: String,
    identity_fields: Vec<String>,
    source_code: String,
    poll_interval_ms: u64,
    heartbeat_interval_ms: u64,
    liveness_timeout_ms: u64,
    wait_timeout_ms: u64,
    replace_entry: Option<String>,
    replace_unreadable: bool,
) -> Term<'a> {
    let result = product_identity(identity_fields)
        .map_err(|error| error.to_string())
        .and_then(|identity| {
            let source =
                source(&source_code).ok_or_else(|| "unknown distribution source".to_string())?;
            ExactProductCache::new(path, identity, source).map_err(|error| error.to_string())
        });
    let cache = match result {
        Ok(cache) => cache,
        Err(error) => return encode_error(env, error),
    };
    let mut options = ExactCacheSingleFlightOptions::default();
    options.poll_interval = Duration::from_millis(poll_interval_ms);
    options.heartbeat_interval = Duration::from_millis(heartbeat_interval_ms);
    options.liveness_timeout = Duration::from_millis(liveness_timeout_ms);
    options.wait_timeout = Duration::from_millis(wait_timeout_ms);
    let mut request = ExactCacheFlightRequest::default();
    request.replace_entry = replace_entry;
    request.replace_unreadable = replace_unreadable;
    match cache.begin_single_flight(options, request) {
        Ok(flight) => (
            atoms::ok(),
            ResourceArc::new(ExactCacheFlightResource {
                flight: Mutex::new(flight),
            }),
        )
            .encode(env),
        Err(error) => encode_single_flight_error(env, error),
    }
}

#[rustler::nif(schedule = "DirtyIo")]
pub fn data_exact_cache_poll_single_flight<'a>(
    env: Env<'a>,
    flight: ResourceArc<ExactCacheFlightResource>,
) -> Term<'a> {
    let Ok(mut flight) = flight.flight.lock() else {
        return encode_error(env, "exact-cache single-flight wait was poisoned");
    };
    match flight.poll() {
        Ok(ExactCacheFlightStep::Hit(entry)) => encode_entry(env, atoms::hit(), entry),
        Ok(ExactCacheFlightStep::Owner(owner)) => (
            atoms::owner(),
            ResourceArc::new(ExactCacheOwnerResource {
                owner: Mutex::new(Some(owner)),
            }),
        )
            .encode(env),
        Ok(ExactCacheFlightStep::Wait(delay)) => {
            // At least one, so that a wait below one millisecond is not a busy loop.
            let millis = u64::try_from(delay.as_millis()).unwrap_or(u64::MAX).max(1);
            (atoms::wait(), millis).encode(env)
        }
        Ok(_) => encode_error(env, "unknown exact-cache single-flight step"),
        Err(error) => encode_single_flight_error(env, error),
    }
}

#[rustler::nif(schedule = "DirtyIo")]
pub fn data_exact_cache_owner_heartbeat<'a>(
    env: Env<'a>,
    resource: ResourceArc<ExactCacheOwnerResource>,
) -> Term<'a> {
    let owner = match resource.owner.lock() {
        Ok(owner) => owner,
        Err(_) => return encode_error(env, "exact-cache single-flight owner was poisoned"),
    };
    let Some(owner) = owner.as_ref() else {
        return encode_error(env, "exact-cache single-flight owner is closed");
    };
    match owner.heartbeat() {
        Ok(()) => atoms::ok().encode(env),
        Err(error) => encode_single_flight_error(env, error),
    }
}

#[rustler::nif(schedule = "DirtyIo")]
pub fn data_exact_cache_owner_publish<'a>(
    env: Env<'a>,
    resource: ResourceArc<ExactCacheOwnerResource>,
    product: Binary<'a>,
    archive: Binary<'a>,
    provenance: Binary<'a>,
) -> Term<'a> {
    let owner = match resource.owner.lock() {
        Ok(mut owner) => owner.take(),
        Err(_) => return encode_error(env, "exact-cache single-flight owner was poisoned"),
    };
    let Some(owner) = owner else {
        return encode_error(env, "exact-cache single-flight owner is closed");
    };
    match owner.publish(&product, &archive, &provenance) {
        Ok(entry) => encode_entry(env, atoms::ok(), entry),
        Err(error) => encode_single_flight_error(env, error),
    }
}

#[rustler::nif(schedule = "DirtyIo")]
pub fn data_exact_cache_owner_abandon<'a>(
    env: Env<'a>,
    resource: ResourceArc<ExactCacheOwnerResource>,
) -> Term<'a> {
    let owner = match resource.owner.lock() {
        Ok(mut owner) => owner.take(),
        Err(_) => return encode_error(env, "exact-cache single-flight owner was poisoned"),
    };
    drop(owner);
    atoms::ok().encode(env)
}

#[rustler::nif(schedule = "DirtyIo")]
pub fn data_exact_cache_read<'a>(env: Env<'a>, cache: ResourceArc<ExactCacheResource>) -> Term<'a> {
    let open = cache
        .guard
        .lock()
        .map(|guard| guard.is_some())
        .unwrap_or(false);
    if !open {
        return encode_error(env, "exact-product cache lock is closed");
    }
    encode_read(env, cache.cache.read())
}

#[rustler::nif(schedule = "DirtyIo")]
pub fn data_exact_cache_read_unlocked<'a>(
    env: Env<'a>,
    path: String,
    identity_fields: Vec<String>,
    source_code: String,
) -> Term<'a> {
    let result = product_identity(identity_fields)
        .map_err(|error| error.to_string())
        .and_then(|identity| {
            let source =
                source(&source_code).ok_or_else(|| "unknown distribution source".to_string())?;
            ExactProductCache::new(path, identity, source).map_err(|error| error.to_string())
        });
    match result {
        Ok(cache) => encode_read(env, cache.read()),
        Err(error) => encode_error(env, error),
    }
}

#[rustler::nif(schedule = "DirtyIo")]
pub fn data_exact_cache_publish<'a>(
    env: Env<'a>,
    cache: ResourceArc<ExactCacheResource>,
    product: Binary<'a>,
    archive: Binary<'a>,
    provenance: Binary<'a>,
) -> Term<'a> {
    let guard = match cache.guard.lock() {
        Ok(guard) => guard,
        Err(_) => return encode_error(env, "exact-product cache lock was poisoned"),
    };
    let Some(guard) = guard.as_ref() else {
        return encode_error(env, "exact-product cache lock is closed");
    };
    encode_read(
        env,
        cache
            .cache
            .publish(guard, &product, &archive, &provenance)
            .map(Some),
    )
}

#[rustler::nif(schedule = "DirtyIo")]
pub fn data_exact_cache_cleanup<'a>(
    env: Env<'a>,
    cache: ResourceArc<ExactCacheResource>,
) -> Term<'a> {
    let guard = match cache.guard.lock() {
        Ok(guard) => guard,
        Err(_) => return encode_error(env, "exact-product cache lock was poisoned"),
    };
    let Some(guard) = guard.as_ref() else {
        return encode_error(env, "exact-product cache lock is closed");
    };
    match cache.cache.cleanup_abandoned(guard) {
        Ok(()) => atoms::ok().encode(env),
        Err(error) => encode_error(env, error),
    }
}

#[rustler::nif(schedule = "DirtyIo")]
pub fn data_exact_cache_close<'a>(
    env: Env<'a>,
    cache: ResourceArc<ExactCacheResource>,
) -> Term<'a> {
    match cache.guard.lock() {
        Ok(mut guard) => {
            guard.take();
            atoms::ok().encode(env)
        }
        Err(_) => encode_error(env, "exact-product cache lock was poisoned"),
    }
}

#[derive(NifMap)]
struct PruneItemTerm {
    relative_path: String,
    source: String,
    bytes: u64,
    committed_at_unix_us: Option<i64>,
    reason: String,
    action: String,
    detail: Option<String>,
}

#[derive(NifMap)]
struct PruneUntouchedTerm {
    relative_path: String,
    detail: String,
}

#[derive(NifMap)]
struct PruneReportTerm {
    dry_run: bool,
    entries_seen: u64,
    bytes_before: u64,
    bytes_after: u64,
    bytes_retired: u64,
    bytes_removed: u64,
    bytes_over_limit: u64,
    bytes_uncommitted: u64,
    items: Vec<PruneItemTerm>,
    untouched: Vec<PruneUntouchedTerm>,
}

fn unix_micros(time: SystemTime) -> i64 {
    match time.duration_since(SystemTime::UNIX_EPOCH) {
        Ok(after) => i64::try_from(after.as_micros()).unwrap_or(i64::MAX),
        Err(before) => {
            i64::try_from(before.duration().as_micros()).map_or(i64::MIN, |micros| -micros)
        }
    }
}

fn prune_item(item: ExactCachePruneItem) -> PruneItemTerm {
    PruneItemTerm {
        relative_path: item.relative_path,
        source: item.source,
        bytes: item.bytes,
        committed_at_unix_us: item.committed_at.map(unix_micros),
        reason: match item.reason {
            ExactCachePruneReason::Age => "age",
            ExactCachePruneReason::TotalSize => "total_size",
            ExactCachePruneReason::Abandoned => "abandoned",
            _ => "other",
        }
        .to_string(),
        action: match item.action {
            ExactCachePruneAction::Retired => "retired",
            ExactCachePruneAction::Removed => "removed",
            ExactCachePruneAction::SkippedLocked => "skipped_locked",
            ExactCachePruneAction::SkippedInFlight => "skipped_in_flight",
            ExactCachePruneAction::SkippedChanged => "skipped_changed",
            ExactCachePruneAction::Failed => "failed",
            _ => "other",
        }
        .to_string(),
        detail: item.detail,
    }
}

fn invalid_option<'a>(env: Env<'a>, key: &str) -> Term<'a> {
    let key = rustler::Atom::from_str(env, key).expect("option name");
    (atoms::error(), (atoms::invalid_option(), key)).encode(env)
}

#[rustler::nif(schedule = "DirtyIo")]
pub fn data_exact_cache_prune<'a>(
    env: Env<'a>,
    cache_root: String,
    max_age_s: Option<f64>,
    max_total_bytes: Option<u64>,
    path_grace_s: f64,
    dry_run: bool,
) -> Term<'a> {
    let mut options = ExactCachePruneOptions::default();
    options.max_age = match max_age_s.map(Duration::try_from_secs_f64).transpose() {
        Ok(max_age) => max_age,
        Err(_) => return invalid_option(env, "max_age_s"),
    };
    options.max_total_bytes = max_total_bytes;
    options.path_grace = match Duration::try_from_secs_f64(path_grace_s) {
        Ok(path_grace) => path_grace,
        Err(_) => return invalid_option(env, "path_grace_s"),
    };
    options.dry_run = dry_run;
    match prune_exact_cache(Path::new(&cache_root), &options) {
        Ok(report) => (
            atoms::ok(),
            PruneReportTerm {
                dry_run: report.dry_run,
                entries_seen: report.entries_seen,
                bytes_before: report.bytes_before,
                bytes_after: report.bytes_after,
                bytes_retired: report.bytes_retired,
                bytes_removed: report.bytes_removed,
                bytes_over_limit: report.bytes_over_limit,
                bytes_uncommitted: report.bytes_uncommitted,
                items: report.items.into_iter().map(prune_item).collect(),
                untouched: report
                    .untouched
                    .into_iter()
                    .map(|path| PruneUntouchedTerm {
                        relative_path: path.relative_path,
                        detail: path.detail,
                    })
                    .collect(),
            },
        )
            .encode(env),
        Err(ExactCachePruneError::NoLimit) => (atoms::error(), atoms::no_limit()).encode(env),
        Err(ExactCachePruneError::UnsupportedPlatform) => {
            (atoms::error(), atoms::unsupported_platform()).encode(env)
        }
        Err(error) => encode_error(env, error),
    }
}

/// The digests and lengths that a commit record binds.
#[derive(rustler::NifMap)]
#[rustler(encode)]
struct CommitTerm {
    entry_id: String,
    identity_sha256: String,
    distribution_source: String,
    product_sha256: String,
    product_byte_length: u64,
    archive_sha256: String,
    archive_byte_length: u64,
    provenance_sha256: String,
    provenance_byte_length: u64,
}

fn identity_and_source(
    fields: Vec<String>,
    code: &str,
) -> Result<(sidereon_core::data::ProductIdentity, DistributionSource), String> {
    let source = source(code).ok_or_else(|| "unknown distribution source".to_string())?;
    let identity = product_identity(fields).map_err(|error| error.to_string())?;
    Ok((identity, source))
}

#[rustler::nif(schedule = "DirtyCpu")]
fn data_exact_cache_build_commit<'a>(
    env: Env<'a>,
    fields: Vec<String>,
    source: String,
    entry_id: String,
    product: rustler::Binary<'a>,
    archive: rustler::Binary<'a>,
    provenance: rustler::Binary<'a>,
) -> Term<'a> {
    let (identity, source) = match identity_and_source(fields, &source) {
        Ok(found) => found,
        Err(error) => return encode_error(env, error),
    };
    match build_commit_record(
        &identity,
        source,
        &entry_id,
        &product,
        &archive,
        &provenance,
    ) {
        Ok(record) => (atoms::ok(), binary(env, &record)).encode(env),
        Err(error) => commit_error(env, error),
    }
}

#[rustler::nif(schedule = "DirtyCpu")]
fn data_exact_cache_verify_commit<'a>(
    env: Env<'a>,
    fields: Vec<String>,
    source: String,
    record: rustler::Binary<'a>,
    product: rustler::Binary<'a>,
    archive: rustler::Binary<'a>,
    provenance: rustler::Binary<'a>,
) -> Term<'a> {
    let (identity, source) = match identity_and_source(fields, &source) {
        Ok(found) => found,
        Err(error) => return encode_error(env, error),
    };
    match verify_commit_record(&identity, source, &record, &product, &archive, &provenance) {
        Ok(commit) => {
            let digests = commit.digests;
            (
                atoms::ok(),
                CommitTerm {
                    entry_id: commit.entry_id,
                    identity_sha256: digests.identity_sha256,
                    distribution_source: digests.distribution_source,
                    product_sha256: digests.product_sha256,
                    product_byte_length: digests.product_byte_length,
                    archive_sha256: digests.archive_sha256,
                    archive_byte_length: digests.archive_byte_length,
                    provenance_sha256: digests.provenance_sha256,
                    provenance_byte_length: digests.provenance_byte_length,
                },
            )
                .encode(env)
        }
        Err(error) => commit_error(env, error),
    }
}

#[rustler::nif]
fn data_exact_cache_identity_sha256(env: Env<'_>, fields: Vec<String>) -> Term<'_> {
    let digest = product_identity(fields)
        .map_err(ExactCacheError::from)
        .and_then(|identity| identity_sha256(&identity));
    match digest {
        Ok(digest) => (atoms::ok(), digest).encode(env),
        Err(error) => encode_error(env, error),
    }
}

fn commit_error(env: Env<'_>, error: ExactCacheError) -> Term<'_> {
    let reason = match error {
        ExactCacheError::InvalidEntryId => atoms::invalid_entry_id().encode(env),
        ExactCacheError::InvalidCommit(detail) => (atoms::invalid_commit(), detail).encode(env),
        other => other.to_string().encode(env),
    };
    (atoms::error(), reason).encode(env)
}

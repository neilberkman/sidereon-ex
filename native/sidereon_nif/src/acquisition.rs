//! Decisions of a product fetch, asked of the core at each step. The caller owns
//! transport, credentials and cache files.

use rustler::{Encoder, Env, Term};
use sidereon_core::acquisition::{
    candidate_walk_step, catalog_source_action, product_request_target, resolve_product_redirect,
    summarize_catalog_sources, AcquisitionFailure, AcquisitionFailureKind, CandidateAttempt,
    CandidateWalkStep, CenterAbsenceReason, CenterIssueOutcome, CommonIssueError, CommonIssuePlan,
    CommonIssueRequirement, CommonIssueStep, ProductRequestRefusal, ProductRequestTarget,
    ProductSourceAction, ProductSourceOutcome, ProductSourceSummary, TransportFailureKind,
};
use sidereon_core::data::{AnalysisCenter, ProductDateTime, UltraIssue, PRODUCT_CACHE_LAYOUT_ROOT};

use crate::data::{
    center, distribution_source, encode_catalog_error, encode_result, product_date,
    product_datetime, product_identity, product_identity_fields,
};

mod atoms {
    rustler::atoms! {
        ok,
        error,
        absent,
        failed,
        probe,
        selected,
        exhausted,
        no_issue_centers,
        invalid_requirement,
        unexpected_outcome,
        invalid_outcome,
        ask,
        stopped,
    }
}

fn target_term<'a>(
    env: Env<'a>,
    target: Result<ProductRequestTarget, ProductRequestRefusal>,
) -> Term<'a> {
    match target {
        Ok(target) => (
            atoms::ok(),
            (
                target.url,
                target.host,
                target.credentials.code(),
                target.upgraded_from_http,
            ),
        )
            .encode(env),
        Err(refusal) => (atoms::error(), refusal.code()).encode(env),
    }
}

/// The checked first address of a product request.
#[rustler::nif]
fn data_product_request_target<'a>(env: Env<'a>, source: String, url: String) -> Term<'a> {
    match distribution_source(&source) {
        Ok(source) => target_term(env, product_request_target(source, &url)),
        Err(error) => encode_catalog_error(env, error),
    }
}

/// The checked address a redirect leads to.
#[rustler::nif]
fn data_resolve_product_redirect<'a>(
    env: Env<'a>,
    source: String,
    current: String,
    location: String,
    redirects_followed: u8,
) -> Term<'a> {
    match distribution_source(&source) {
        Ok(source) => target_term(
            env,
            resolve_product_redirect(source, &current, &location, redirects_followed),
        ),
        Err(error) => encode_catalog_error(env, error),
    }
}

const SOURCE_OUTCOMES: [(&str, ProductSourceOutcome); 7] = [
    ("not_published", ProductSourceOutcome::NotPublished),
    ("offline_miss", ProductSourceOutcome::OfflineMiss),
    ("retired", ProductSourceOutcome::Retired),
    ("not_carried", ProductSourceOutcome::NotCarried),
    ("unavailable", ProductSourceOutcome::Unavailable),
    ("login_failed", ProductSourceOutcome::LoginFailed),
    ("rejected", ProductSourceOutcome::Rejected),
];

fn source_outcome(code: &str) -> Option<ProductSourceOutcome> {
    SOURCE_OUTCOMES
        .iter()
        .find(|(name, _)| *name == code)
        .map(|(_, outcome)| *outcome)
}

fn failure_kind(code: &str) -> rustler::NifResult<AcquisitionFailureKind> {
    AcquisitionFailureKind::from_code(code).ok_or(rustler::Error::BadArg)
}

/// The names of the failures of a fetch, each with whether its cause is on the
/// caller's own host.
#[rustler::nif]
fn data_acquisition_failure_kinds() -> Vec<(&'static str, bool)> {
    AcquisitionFailureKind::ALL
        .iter()
        .map(|kind| (kind.code(), kind.is_own_host()))
        .collect()
}

/// The reasons an absent center can have, each with whether it is a failure.
#[rustler::nif]
fn data_center_absence_reasons() -> Vec<(&'static str, bool)> {
    CenterAbsenceReason::ALL
        .iter()
        .map(|reason| (reason.code(), reason.is_failure()))
        .collect()
}

/// The name of the failure that a final HTTP status is.
#[rustler::nif]
fn data_acquisition_failure_from_status(
    status: u16,
    credentials_stated: bool,
) -> Option<&'static str> {
    AcquisitionFailureKind::from_status(status, credentials_stated).map(|kind| kind.code())
}

/// Whether this is the name of a kind of transport failure.
#[rustler::nif]
fn data_transport_failure_known(code: String) -> bool {
    TransportFailureKind::from_code(&code).is_some()
}

/// How a failure at one source counts for the next source and candidate.
#[rustler::nif]
fn data_acquisition_failure_outcome(
    kind: String,
    source: String,
    status: Option<u16>,
    transport: Option<String>,
    url: Option<String>,
) -> rustler::NifResult<&'static str> {
    let source = distribution_source(&source).map_err(|_| rustler::Error::BadArg)?;
    let outcome = AcquisitionFailure::new(failure_kind(&kind)?, source)
        .with_status(status)
        .with_transport(
            transport
                .as_deref()
                .and_then(TransportFailureKind::from_code),
        )
        .with_url(url.as_deref())
        .outcome();
    SOURCE_OUTCOMES
        .iter()
        .find(|(_, known)| *known == outcome)
        .map(|(name, _)| *name)
        .ok_or(rustler::Error::BadArg)
}

/// The next step of a walk over candidates after these attempts, each with the
/// positions of its candidate and source and its outcome, `nil` for a product.
#[rustler::nif]
fn data_candidate_walk_step<'a>(
    env: Env<'a>,
    candidates: usize,
    sources: usize,
    attempts: Vec<(usize, usize, Option<String>)>,
) -> rustler::NifResult<Term<'a>> {
    let attempts = attempts
        .iter()
        .map(|(candidate, source, outcome)| match outcome {
            None => Ok(CandidateAttempt::delivered(*candidate, *source)),
            Some(outcome) => source_outcome(outcome)
                .map(|outcome| CandidateAttempt::failed(*candidate, *source, outcome))
                .ok_or(rustler::Error::BadArg),
        })
        .collect::<Result<Vec<_>, _>>()?;
    match candidate_walk_step(candidates, sources, &attempts) {
        Ok(CandidateWalkStep::Ask { candidate, source }) => {
            Ok((atoms::ask(), candidate, source).encode(env))
        }
        Ok(CandidateWalkStep::Stopped { attempt }) => Ok((atoms::stopped(), attempt).encode(env)),
        Ok(CandidateWalkStep::Exhausted { failure }) => {
            Ok((atoms::exhausted(), failure).encode(env))
        }
        _ => Err(rustler::Error::BadArg),
    }
}

/// Whether a catalog fetch asks its next source after this outcome.
#[rustler::nif]
fn data_catalog_source_continues(outcome: String) -> rustler::NifResult<bool> {
    let outcome = source_outcome(&outcome).ok_or(rustler::Error::BadArg)?;
    Ok(catalog_source_action(outcome) == ProductSourceAction::Continue)
}

/// How a catalog fetch ends in which no source gave the product.
#[rustler::nif]
fn data_summarize_catalog_sources<'a>(
    env: Env<'a>,
    outcomes: Vec<String>,
) -> rustler::NifResult<Term<'a>> {
    let outcomes = outcomes
        .iter()
        .map(|outcome| source_outcome(outcome).ok_or(rustler::Error::BadArg))
        .collect::<Result<Vec<_>, _>>()?;
    match summarize_catalog_sources(&outcomes) {
        Some(ProductSourceSummary::Absent) => Ok(atoms::absent().encode(env)),
        Some(ProductSourceSummary::Failed { attempt }) => {
            Ok((atoms::failed(), attempt).encode(env))
        }
        _ => Err(rustler::Error::BadArg),
    }
}

type IssueTerm = (i32, u8, u8, String);
type OutcomeTerm = (String, IssueTerm, String);

fn issue_term(issue: &UltraIssue) -> IssueTerm {
    (
        issue.date.year,
        issue.date.month,
        issue.date.day,
        issue.issue.clone(),
    )
}

enum PlanError {
    Common(CommonIssueError),
    Catalog(sidereon_core::data::DataCatalogError),
    Outcome,
}

impl From<CommonIssueError> for PlanError {
    fn from(error: CommonIssueError) -> Self {
        Self::Common(error)
    }
}

impl From<sidereon_core::data::DataCatalogError> for PlanError {
    fn from(error: sidereon_core::data::DataCatalogError) -> Self {
        Self::Catalog(error)
    }
}

fn plan_step(
    centers: &[String],
    target: ProductDateTime,
    at_least: Option<usize>,
    outcomes: Vec<OutcomeTerm>,
) -> Result<CommonIssueStep, PlanError> {
    let centers = centers
        .iter()
        .map(|code| center(code))
        .collect::<Result<Vec<AnalysisCenter>, _>>()?;
    let requirement = at_least.map_or(CommonIssueRequirement::All, CommonIssueRequirement::AtLeast);
    let mut plan = CommonIssuePlan::new(&centers, target, requirement)?;
    for (code, (year, month, day, issue), outcome) in outcomes {
        let outcome = match outcome.as_str() {
            "available" => CenterIssueOutcome::Available,
            "absent" => CenterIssueOutcome::Absent,
            "failed" => CenterIssueOutcome::Failed,
            _ => return Err(PlanError::Outcome),
        };
        let issue = UltraIssue {
            date: product_date(year, i32::from(month), i32::from(day))?,
            issue,
        };
        plan.record(center(&code)?, &issue, outcome)?;
    }
    Ok(plan.step())
}

/// The next step of a search for the newest issue that enough centers have,
/// after the outcomes recorded so far, in the order of their probes.
#[rustler::nif]
fn data_common_issue_step<'a>(
    env: Env<'a>,
    centers: Vec<String>,
    target: (i32, i32, i32, i32, i32, i32),
    at_least: Option<usize>,
    outcomes: Vec<OutcomeTerm>,
) -> Term<'a> {
    let (year, month, day, hour, minute, second) = target;
    let step = product_datetime(year, month, day, hour, minute, second)
        .map_err(PlanError::from)
        .and_then(|target| plan_step(&centers, target, at_least, outcomes));
    match step {
        Ok(CommonIssueStep::Probe { center, issue }) => {
            (atoms::probe(), center.code(), issue_term(&issue)).encode(env)
        }
        Ok(CommonIssueStep::Selected { issue, available }) => (
            atoms::selected(),
            issue_term(&issue),
            available
                .iter()
                .map(|center| center.code())
                .collect::<Vec<_>>(),
        )
            .encode(env),
        Ok(_) => atoms::exhausted().encode(env),
        Err(PlanError::Catalog(error))
        | Err(PlanError::Common(CommonIssueError::Catalog(error))) => {
            encode_catalog_error(env, error)
        }
        Err(PlanError::Common(CommonIssueError::NoIssueCenters)) => {
            (atoms::error(), atoms::no_issue_centers()).encode(env)
        }
        Err(PlanError::Common(CommonIssueError::InvalidRequirement)) => {
            (atoms::error(), atoms::invalid_requirement()).encode(env)
        }
        Err(PlanError::Common(_)) => (atoms::error(), atoms::unexpected_outcome()).encode(env),
        Err(PlanError::Outcome) => (atoms::error(), atoms::invalid_outcome()).encode(env),
    }
}

/// The directory of the exact product cache below a cache root.
#[rustler::nif]
fn data_cache_layout_root() -> &'static str {
    PRODUCT_CACHE_LAYOUT_ROOT
}

/// The path of an identity's entry below a cache root.
#[rustler::nif]
fn data_cache_product_relpath<'a>(env: Env<'a>, fields: Vec<String>, source: String) -> Term<'a> {
    let path = product_identity(fields).and_then(|identity| {
        distribution_source(&source).and_then(|source| identity.cache_product_relpath(source))
    });
    encode_result(env, path, |env, path| path.encode(env))
}

/// The cache key of an identity.
#[rustler::nif]
fn data_product_identity_key<'a>(env: Env<'a>, fields: Vec<String>) -> Term<'a> {
    let key = product_identity(fields).and_then(|identity| identity.key());
    encode_result(env, key, |env, key| key.encode(env))
}

/// Other identities whose cached entry may hold the product, in reading order.
#[rustler::nif]
fn data_cache_lookup_alternatives<'a>(env: Env<'a>, fields: Vec<String>) -> Term<'a> {
    let alternatives =
        product_identity(fields).and_then(|identity| identity.cache_lookup_alternatives());
    encode_result(env, alternatives, |env, alternatives| {
        alternatives
            .iter()
            .map(product_identity_fields)
            .collect::<Vec<_>>()
            .encode(env)
    })
}

/// Whether a cached entry of `entry_source` with the resolved identity
/// `entry_fields` may serve the request.
#[rustler::nif]
fn data_is_served_by_cached<'a>(
    env: Env<'a>,
    fields: Vec<String>,
    source: String,
    entry_source: String,
    entry_fields: Vec<String>,
) -> Term<'a> {
    let served = product_identity(fields).and_then(|identity| {
        Ok(identity.is_served_by_cached(
            distribution_source(&source)?,
            distribution_source(&entry_source)?,
            &product_identity(entry_fields)?,
        ))
    });
    encode_result(env, served, |env, served| served.encode(env))
}

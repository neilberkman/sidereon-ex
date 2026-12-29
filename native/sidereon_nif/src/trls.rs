//! Rustler boundary for the generic data-driven trust-region least-squares
//! engine.
//!
//! Pure glue over `trust_region_least_squares`: it selects a built-in residual
//! kind, fills a [`DataProblem`] field-by-field from the decoded Elixir terms,
//! and runs the whole trust-region iteration in Rust via
//! [`solve_data_problem`] (or the leave-one-out
//! [`solve_data_problem_drop_one`]). The residual and Jacobian are evaluated
//! entirely inside the crate, so a solve pays one boundary crossing in and one
//! out, never one per function evaluation. No solver math lives here.
//!
//! The default backend is the in-crate nalgebra thin SVD (works everywhere).
//! Passing `backend = "lapack"` injects the host-LAPACK backend
//! ([`LapackSvd::from_env`]) for bit-for-bit SciPy parity; that path needs the
//! `TRUST_REGION_LEAST_SQUARES_LAPACK_PATH` env var pointed at a host
//! LAPACK/numpy BLAS and is only exercised by the Linux-x86_64 parity tests.

use crate::narrow::{values, Int};
use rustler::{Atom, Encoder, Env, NifResult, Term};
use trust_region_least_squares::batch::{
    solve_data_problem_drop_one, solve_data_problem_drop_one_with,
};
use trust_region_least_squares::data::{
    solve_data_problem, solve_data_problem_with, BuiltinResidual, DataProblem,
};
use trust_region_least_squares::hostlapack::LapackSvd;
use trust_region_least_squares::loss::Loss;
use trust_region_least_squares::lsq_linear::{
    lsq_linear_bvls, BvlsOptions, BvlsStatus, LeastSquaresStart, LinearLeastSquaresError,
};
use trust_region_least_squares::model::{
    solve_model_with_host_and_options, solve_model_with_options, ResidualModel,
};
use trust_region_least_squares::nnls::{nnls_with_options, NnlsOptions};
use trust_region_least_squares::numdiff::{
    compute_absolute_step_2point_with_diff_step, compute_absolute_step_2point_with_x_scale,
    DiffStep, FiniteDiffScaling,
};
use trust_region_least_squares::qp::{solve_dense_qp, QpConstraint, QpError, QpOptions, QpStatus};
use trust_region_least_squares::trf::{
    solve_lsq_trust_region_lmpar, BackendError, HostNumerics, OutOfRange, TrfError, TrfResult,
    TrfSolveOptions, TrustRegionSubproblem, XScale,
};
use trust_region_least_squares::NetlibNumerics;

mod atoms {
    rustler::atoms! {
        ok,
        error,
        // non-finite float sentinels
        infinity,
        neg_infinity,
        nan,
        // typed TRF solver errors
        empty_residual,
        empty_parameters,
        non_finite_parameters,
        non_finite_initial_residual,
        insufficient_rows,
        size_overflow,
        degree_overflow,
        invalid_max_nfev,
        invalid_f_scale,
        invalid_x_scale_length,
        invalid_x_scale_value,
        invalid_jacobian_length,
        invalid_residual_length,
        invalid_slice_length,
        invalid_svd_output,
        svd_backend_error,
        out_of_range,
        initial_cost,
        step_cost,
        gradient,
        parameter_norm,
        step,
        unknown_residual_kind,
        unknown_loss,
        unknown_backend,
        unknown_x_scale,
        unknown_subproblem,
        unknown_diff_step,
        unknown_diff_step_scaling,
        unknown_start,
        lapack_unavailable,
        // BVLS / NNLS statuses and errors
        iteration_limit,
        optimality,
        cost_change,
        unconstrained,
        invalid_argument,
        numerical_failure,
        // QP statuses, constraints, and errors
        optimal,
        relaxed,
        unknown,
        equality,
        inequality,
        lower_bound,
        upper_bound,
        fixed_bound,
        infeasible,
        unbounded,
        non_convex,
        semidefinite_hessian,
        cycling,
        step_limit
    }
}

/// Construct the host-LAPACK SVD backend and prove it is actually usable.
///
/// `LapackSvd::from_env` only stashes the configuration; the real work (resolving
/// `TRUST_REGION_LEAST_SQUARES_LAPACK_PATH`, the `dlopen`, and the symbol lookup)
/// happens lazily on the first decomposition. A missing/invalid path or a failed
/// dynamic load is a runtime configuration condition, not a panic: probe it here
/// with a trivial 1x1 SVD and surface `:lapack_unavailable` so the libloading
/// path can never unwind across the NIF boundary. Once the probe succeeds, any
/// later SVD failure is a genuine numerical error reported as `:svd_backend_error`.
fn lapack_backend() -> Result<LapackSvd, rustler::types::atom::Atom> {
    let backend = LapackSvd::from_env();
    match backend.svd(&[1.0], 1, 1) {
        Ok(_) => Ok(backend),
        Err(_) => Err(atoms::lapack_unavailable()),
    }
}

/// Encode a float that may legitimately be `±Inf` (such as an overflowing
/// TRF `cost` or `cost_delta`), rejecting `NaN` with `:svd_backend_error`.
fn encode_extended_float<'a>(env: Env<'a>, value: f64) -> Result<Term<'a>, Term<'a>> {
    if value.is_finite() {
        Ok(value.encode(env))
    } else if value.is_infinite() {
        if value.is_sign_positive() {
            Ok(atoms::infinity().encode(env))
        } else {
            Ok(atoms::neg_infinity().encode(env))
        }
    } else {
        Err(atoms::svd_backend_error().encode(env))
    }
}

fn all_finite(values: &[f64]) -> bool {
    values.iter().all(|v| v.is_finite())
}

/// Encode a single [`TrfResult`] as the nested tuple the Elixir layer decodes
/// (rustler's tuple `Encoder` does not reach 12-arity, so the twelve fields are
/// split into two 6-tuples). The Jacobian is returned as a flat row-major list
/// together with `(m, n)` so the binding can reshape it; reshaping here would
/// copy the buffer twice.
///
/// `cost` may be `+Infinity` when `0.5 * ||r||^2` overflows binary64 and is
/// encoded as `:infinity`; every other float field must be finite.
fn encode_trf_result<'a>(env: Env<'a>, result: &TrfResult) -> Result<Term<'a>, Term<'a>> {
    if !all_finite(&result.x) || !all_finite(&result.fun) || !all_finite(&result.jac) {
        return Err(atoms::svd_backend_error().encode(env));
    }
    if !result.optimality.is_finite() || !all_finite(&result.grad) {
        return Err((atoms::out_of_range(), atoms::gradient()).encode(env));
    }
    let cost_term = encode_extended_float(env, result.cost)?;
    let n = result.x.len();
    let m = result.fun.len();
    Ok((
        (&result.x, cost_term, &result.fun, &result.jac, m, n),
        (
            &result.grad,
            result.optimality,
            result.nfev,
            result.njev,
            result.status,
            result.success(),
        ),
    )
        .encode(env))
}

fn encode_drop_one_result<'a>(
    env: Env<'a>,
    base: &TrfResult,
    drops: &[TrfResult],
    cost_delta: &[f64],
) -> Result<Term<'a>, Term<'a>> {
    let base_term = encode_trf_result(env, base)?;
    let mut drop_terms = Vec::with_capacity(drops.len());
    for drop in drops {
        drop_terms.push(encode_trf_result(env, drop)?);
    }
    let mut delta_terms = Vec::with_capacity(cost_delta.len());
    for &delta in cost_delta {
        delta_terms.push(encode_extended_float(env, delta)?);
    }
    Ok((base_term, drop_terms, delta_terms).encode(env))
}

/// Build a [`BuiltinResidual`] from the decoded kind discriminant and data
/// arrays. Only the arrays relevant to the selected kind are consulted; the
/// crate's own `validate` is the authoritative shape gate at solve time.
#[allow(clippy::too_many_arguments)]
fn builtin_residual(
    kind: &str,
    a: Vec<f64>,
    b: Vec<f64>,
    m: usize,
    n: usize,
    t: Vec<f64>,
    y: Vec<f64>,
    degree: usize,
) -> Option<BuiltinResidual> {
    match kind {
        "linear" => Some(BuiltinResidual::Linear { a, b, m, n }),
        "polynomial" => Some(BuiltinResidual::Polynomial { degree, t, y }),
        "exponential" => Some(BuiltinResidual::Exponential { t, y }),
        _ => None,
    }
}

fn x_scale_from(kind: &str, values: Vec<f64>) -> Option<XScale> {
    Some(match kind {
        "unit" => XScale::Unit,
        "jac" => XScale::Jac,
        "values" => XScale::Values(values),
        _ => return None,
    })
}

/// Assemble a fully specified [`DataProblem`] or report which discriminant the
/// caller passed wrong, as a typed atom.
#[allow(clippy::too_many_arguments)]
fn build_problem(
    kind: String,
    a: Vec<f64>,
    b: Vec<f64>,
    m: usize,
    n: usize,
    t: Vec<f64>,
    y: Vec<f64>,
    degree: usize,
    x0: Vec<f64>,
    loss: String,
    f_scale: f64,
    x_scale_kind: String,
    x_scale_values: Vec<f64>,
    max_nfev: i64,
    ftol: f64,
    xtol: f64,
    gtol: f64,
) -> Result<DataProblem, rustler::types::atom::Atom> {
    let Some(residual) = builtin_residual(&kind, a, b, m, n, t, y, degree) else {
        return Err(atoms::unknown_residual_kind());
    };
    let Some(loss) = Loss::from_label(&loss) else {
        return Err(atoms::unknown_loss());
    };
    let Some(x_scale) = x_scale_from(&x_scale_kind, x_scale_values) else {
        return Err(atoms::unknown_x_scale());
    };
    let mut problem = DataProblem::new(residual, x0);
    problem.loss = loss;
    problem.f_scale = f_scale;
    problem.x_scale = x_scale;
    // A negative budget marks "use the SciPy default (100 * n)".
    problem.max_nfev = (max_nfev >= 0).then_some(max_nfev as usize);
    problem.ftol = ftol;
    problem.xtol = xtol;
    problem.gtol = gtol;
    Ok(problem)
}

fn trf_error_atom(err: &TrfError) -> rustler::types::atom::Atom {
    match err {
        TrfError::EmptyResidual => atoms::empty_residual(),
        TrfError::EmptyParameters => atoms::empty_parameters(),
        TrfError::NonFiniteParameters => atoms::non_finite_parameters(),
        TrfError::NonFiniteInitialResidual => atoms::non_finite_initial_residual(),
        TrfError::InsufficientRows { .. } => atoms::insufficient_rows(),
        TrfError::SizeOverflow { .. } => atoms::size_overflow(),
        TrfError::DegreeOverflow { .. } => atoms::degree_overflow(),
        TrfError::InvalidMaxNfev => atoms::invalid_max_nfev(),
        TrfError::InvalidFScale { .. } => atoms::invalid_f_scale(),
        TrfError::InvalidXScaleLength { .. } => atoms::invalid_x_scale_length(),
        TrfError::InvalidXScaleValue { .. } => atoms::invalid_x_scale_value(),
        TrfError::InvalidJacobianLength { .. } => atoms::invalid_jacobian_length(),
        TrfError::InvalidResidualLength { .. } => atoms::invalid_residual_length(),
        TrfError::InvalidSliceLength { .. } => atoms::invalid_slice_length(),
        TrfError::InvalidSvdOutput(_) => atoms::invalid_svd_output(),
        TrfError::Backend(_) => atoms::svd_backend_error(),
    }
}

/// `{:out_of_range, number}` where a number beyond the range of a double ended
/// the solve, else the atom of the error.
fn trf_error_term<'a>(env: Env<'a>, err: &TrfError) -> Term<'a> {
    let number = match err.out_of_range() {
        Some(OutOfRange::InitialCost) => atoms::initial_cost(),
        Some(OutOfRange::StepCost) => atoms::step_cost(),
        Some(OutOfRange::Gradient) => atoms::gradient(),
        Some(OutOfRange::ParameterNorm) => atoms::parameter_norm(),
        Some(OutOfRange::Step) => atoms::step(),
        _ => return trf_error_atom(err).encode(env),
    };
    (atoms::out_of_range(), number).encode(env)
}

/// Solve a generic data-driven least-squares problem entirely in Rust.
#[rustler::nif(schedule = "DirtyCpu")]
#[allow(clippy::too_many_arguments)]
pub fn trls_solve<'a>(
    env: Env<'a>,
    kind: String,
    a: Vec<f64>,
    b: Vec<f64>,
    m: usize,
    n: usize,
    t: Vec<f64>,
    y: Vec<f64>,
    degree: usize,
    x0: Vec<f64>,
    loss: String,
    f_scale: f64,
    x_scale_kind: String,
    x_scale_values: Vec<f64>,
    max_nfev: i64,
    ftol: f64,
    xtol: f64,
    gtol: f64,
    backend: String,
) -> Term<'a> {
    let problem = match build_problem(
        kind,
        a,
        b,
        m,
        n,
        t,
        y,
        degree,
        x0,
        loss,
        f_scale,
        x_scale_kind,
        x_scale_values,
        max_nfev,
        ftol,
        xtol,
        gtol,
    ) {
        Ok(problem) => problem,
        Err(atom) => return (atoms::error(), atom).encode(env),
    };

    let solved = match backend.as_str() {
        "native" => solve_data_problem(&problem),
        "lapack" => match lapack_backend() {
            Ok(lapack) => solve_data_problem_with(&problem, &lapack),
            Err(atom) => return (atoms::error(), atom).encode(env),
        },
        _ => return (atoms::error(), atoms::unknown_backend()).encode(env),
    };

    match solved {
        Ok(result) => match encode_trf_result(env, &result) {
            Ok(term) => (atoms::ok(), term).encode(env),
            Err(atom) => (atoms::error(), atom).encode(env),
        },
        Err(err) => (atoms::error(), trf_error_term(env, &err)).encode(env),
    }
}

/// Leave-one-out sweep: the base solve plus one re-solve per masked residual
/// row (RAIM/FDE), with the per-row cost deltas.
#[rustler::nif(schedule = "DirtyCpu")]
#[allow(clippy::too_many_arguments)]
pub fn trls_solve_drop_one<'a>(
    env: Env<'a>,
    kind: String,
    a: Vec<f64>,
    b: Vec<f64>,
    m: usize,
    n: usize,
    t: Vec<f64>,
    y: Vec<f64>,
    degree: usize,
    x0: Vec<f64>,
    loss: String,
    f_scale: f64,
    x_scale_kind: String,
    x_scale_values: Vec<f64>,
    max_nfev: i64,
    ftol: f64,
    xtol: f64,
    gtol: f64,
    backend: String,
) -> Term<'a> {
    let problem = match build_problem(
        kind,
        a,
        b,
        m,
        n,
        t,
        y,
        degree,
        x0,
        loss,
        f_scale,
        x_scale_kind,
        x_scale_values,
        max_nfev,
        ftol,
        xtol,
        gtol,
    ) {
        Ok(problem) => problem,
        Err(atom) => return (atoms::error(), atom).encode(env),
    };

    let solved = match backend.as_str() {
        "native" => solve_data_problem_drop_one(&problem),
        "lapack" => match lapack_backend() {
            Ok(lapack) => solve_data_problem_drop_one_with(&problem, &lapack),
            Err(atom) => return (atoms::error(), atom).encode(env),
        },
        _ => return (atoms::error(), atoms::unknown_backend()).encode(env),
    };

    match solved {
        Ok(report) => {
            match encode_drop_one_result(env, &report.base, &report.drops, &report.cost_delta) {
                Ok(term) => (atoms::ok(), term).encode(env),
                Err(atom) => (atoms::error(), atom).encode(env),
            }
        }
        Err(err) => (atoms::error(), trf_error_term(env, &err)).encode(env),
    }
}

/// The trust-region step of a fit, `:scipy` or `:minpack_lmpar`.
#[derive(Clone, Copy, Debug, rustler::NifUnitEnum)]
pub(crate) enum SubproblemTerm {
    Scipy,
    MinpackLmpar,
}

impl From<SubproblemTerm> for TrustRegionSubproblem {
    fn from(term: SubproblemTerm) -> Self {
        match term {
            SubproblemTerm::Scipy => Self::SciPy,
            SubproblemTerm::MinpackLmpar => Self::MinpackLmpar,
        }
    }
}

impl From<TrustRegionSubproblem> for SubproblemTerm {
    fn from(subproblem: TrustRegionSubproblem) -> Self {
        match subproblem {
            TrustRegionSubproblem::SciPy => Self::Scipy,
            _ => Self::MinpackLmpar,
        }
    }
}

fn subproblem_from_str(kind: &str) -> Option<TrustRegionSubproblem> {
    match kind {
        "scipy" => Some(TrustRegionSubproblem::SciPy),
        "minpack_lmpar" => Some(TrustRegionSubproblem::MinpackLmpar),
        _ => None,
    }
}

fn diff_step_from(kind: &str, values: Vec<f64>) -> Option<DiffStep> {
    match kind {
        "default" => Some(DiffStep::Default),
        "scalar" if values.len() == 1 => Some(DiffStep::Scalar(values[0])),
        "per_parameter" => Some(DiffStep::PerParameter(values)),
        _ => None,
    }
}

fn diff_step_scaling_from_str(kind: &str) -> Option<FiniteDiffScaling> {
    match kind {
        "unscaled" => Some(FiniteDiffScaling::Unscaled),
        "from_x_scale" => Some(FiniteDiffScaling::FromXScale),
        _ => None,
    }
}

fn build_solve_options(
    problem: &DataProblem,
    subproblem: &str,
    diff_step_kind: &str,
    diff_step_values: Vec<f64>,
    diff_step_scaling: &str,
) -> Result<TrfSolveOptions, Atom> {
    let Some(subproblem) = subproblem_from_str(subproblem) else {
        return Err(atoms::unknown_subproblem());
    };
    let Some(diff_step) = diff_step_from(diff_step_kind, diff_step_values) else {
        return Err(atoms::unknown_diff_step());
    };
    let Some(scaling) = diff_step_scaling_from_str(diff_step_scaling) else {
        return Err(atoms::unknown_diff_step_scaling());
    };
    Ok(TrfSolveOptions::from_trf(problem.options())
        .with_subproblem(subproblem)
        .with_diff_step(diff_step)
        .with_diff_step_scaling(scaling))
}

struct DropRow<'a, M: ?Sized> {
    inner: &'a M,
    drop: usize,
}

impl<M: ResidualModel + ?Sized> ResidualModel for DropRow<'_, M> {
    fn residual(&self, x: &[f64], out: &mut Vec<f64>) {
        let mut full = Vec::new();
        self.inner.residual(x, &mut full);
        out.clear();
        for (i, value) in full.into_iter().enumerate() {
            if i != self.drop {
                out.push(value);
            }
        }
    }
}

fn solve_drop_one_with_options_and_host(
    problem: &DataProblem,
    host: &dyn HostNumerics,
    options: &TrfSolveOptions,
) -> Result<(TrfResult, Vec<TrfResult>, Vec<f64>), TrfError> {
    problem.kind.validate(&problem.x0)?;
    let base = solve_model_with_host_and_options(&problem.kind, &problem.x0, host, options)?;
    let m = base.fun.len();
    let mut drops = Vec::with_capacity(m);
    for drop in 0..m {
        let masked = DropRow {
            inner: &problem.kind,
            drop,
        };
        drops.push(solve_model_with_host_and_options(
            &masked,
            &problem.x0,
            host,
            options,
        )?);
    }
    let cost_delta = drops
        .iter()
        .map(|drop| {
            let delta = drop.cost - base.cost;
            if delta.is_nan() {
                Err(BackendError::Failed("undefined cost difference".to_string()).into())
            } else {
                Ok(delta)
            }
        })
        .collect::<Result<Vec<f64>, TrfError>>()?;
    Ok((base, drops, cost_delta))
}

#[rustler::nif(schedule = "DirtyCpu")]
#[allow(clippy::too_many_arguments)]
pub fn trls_solve_with_options<'a>(
    env: Env<'a>,
    kind: String,
    a: Vec<f64>,
    b: Vec<f64>,
    m: usize,
    n: usize,
    t: Vec<f64>,
    y: Vec<f64>,
    degree: usize,
    x0: Vec<f64>,
    loss: String,
    f_scale: f64,
    x_scale_kind: String,
    x_scale_values: Vec<f64>,
    max_nfev: i64,
    ftol: f64,
    xtol: f64,
    gtol: f64,
    backend: String,
    subproblem: String,
    diff_step_kind: String,
    diff_step_values: Vec<f64>,
    diff_step_scaling: String,
) -> Term<'a> {
    let problem = match build_problem(
        kind,
        a,
        b,
        m,
        n,
        t,
        y,
        degree,
        x0,
        loss,
        f_scale,
        x_scale_kind,
        x_scale_values,
        max_nfev,
        ftol,
        xtol,
        gtol,
    ) {
        Ok(problem) => problem,
        Err(atom) => return (atoms::error(), atom).encode(env),
    };
    let options = match build_solve_options(
        &problem,
        &subproblem,
        &diff_step_kind,
        diff_step_values,
        &diff_step_scaling,
    ) {
        Ok(options) => options,
        Err(atom) => return (atoms::error(), atom).encode(env),
    };
    if let Err(err) = problem.kind.validate(&problem.x0) {
        return (atoms::error(), trf_error_term(env, &err)).encode(env);
    }

    let solved = match backend.as_str() {
        "native" => solve_model_with_options(&problem.kind, &problem.x0, &options),
        "lapack" => match lapack_backend() {
            Ok(lapack) => {
                solve_model_with_host_and_options(&problem.kind, &problem.x0, &lapack, &options)
            }
            Err(atom) => return (atoms::error(), atom).encode(env),
        },
        _ => return (atoms::error(), atoms::unknown_backend()).encode(env),
    };

    match solved {
        Ok(result) => match encode_trf_result(env, &result) {
            Ok(term) => (atoms::ok(), term).encode(env),
            Err(atom) => (atoms::error(), atom).encode(env),
        },
        Err(err) => (atoms::error(), trf_error_term(env, &err)).encode(env),
    }
}

#[rustler::nif(schedule = "DirtyCpu")]
#[allow(clippy::too_many_arguments)]
pub fn trls_solve_drop_one_with_options<'a>(
    env: Env<'a>,
    kind: String,
    a: Vec<f64>,
    b: Vec<f64>,
    m: usize,
    n: usize,
    t: Vec<f64>,
    y: Vec<f64>,
    degree: usize,
    x0: Vec<f64>,
    loss: String,
    f_scale: f64,
    x_scale_kind: String,
    x_scale_values: Vec<f64>,
    max_nfev: i64,
    ftol: f64,
    xtol: f64,
    gtol: f64,
    backend: String,
    subproblem: String,
    diff_step_kind: String,
    diff_step_values: Vec<f64>,
    diff_step_scaling: String,
) -> Term<'a> {
    let problem = match build_problem(
        kind,
        a,
        b,
        m,
        n,
        t,
        y,
        degree,
        x0,
        loss,
        f_scale,
        x_scale_kind,
        x_scale_values,
        max_nfev,
        ftol,
        xtol,
        gtol,
    ) {
        Ok(problem) => problem,
        Err(atom) => return (atoms::error(), atom).encode(env),
    };
    let options = match build_solve_options(
        &problem,
        &subproblem,
        &diff_step_kind,
        diff_step_values,
        &diff_step_scaling,
    ) {
        Ok(options) => options,
        Err(atom) => return (atoms::error(), atom).encode(env),
    };

    let solved = match backend.as_str() {
        "native" => solve_drop_one_with_options_and_host(&problem, &NetlibNumerics, &options),
        "lapack" => match lapack_backend() {
            Ok(lapack) => solve_drop_one_with_options_and_host(&problem, &lapack, &options),
            Err(atom) => return (atoms::error(), atom).encode(env),
        },
        _ => return (atoms::error(), atoms::unknown_backend()).encode(env),
    };

    match solved {
        Ok((base, drops, cost_delta)) => {
            match encode_drop_one_result(env, &base, &drops, &cost_delta) {
                Ok(term) => (atoms::ok(), term).encode(env),
                Err(atom) => (atoms::error(), atom).encode(env),
            }
        }
        Err(err) => (atoms::error(), trf_error_term(env, &err)).encode(env),
    }
}

#[rustler::nif(schedule = "DirtyCpu")]
#[allow(clippy::too_many_arguments)]
pub fn trls_solve_lsq_trust_region_lmpar<'a>(
    env: Env<'a>,
    n: usize,
    m: usize,
    uf: Vec<f64>,
    s: Vec<f64>,
    vt: Vec<f64>,
    delta: f64,
    initial_alpha: f64,
) -> Term<'a> {
    match solve_lsq_trust_region_lmpar(n, m, &uf, &s, &vt, delta, initial_alpha) {
        Ok((step, alpha)) => {
            if all_finite(&step) && alpha.is_finite() {
                (atoms::ok(), (step, alpha)).encode(env)
            } else {
                (atoms::error(), atoms::svd_backend_error()).encode(env)
            }
        }
        Err(err) => (atoms::error(), trf_error_term(env, &err)).encode(env),
    }
}

#[rustler::nif]
pub fn trls_compute_absolute_step_2point<'a>(
    env: Env<'a>,
    x0: Vec<f64>,
    f0: Vec<f64>,
    diff_step_kind: String,
    diff_step_values: Vec<f64>,
    x_scale: Option<Vec<f64>>,
) -> Term<'a> {
    let Some(diff_step) = diff_step_from(&diff_step_kind, diff_step_values) else {
        return (atoms::error(), atoms::unknown_diff_step()).encode(env);
    };
    let result = match x_scale {
        Some(scale) => compute_absolute_step_2point_with_x_scale(&diff_step, &scale, &x0, &f0),
        None => compute_absolute_step_2point_with_diff_step(&diff_step, &x0, &f0),
    };
    match result {
        Ok(steps) => {
            if all_finite(&steps) {
                (atoms::ok(), steps).encode(env)
            } else {
                (atoms::error(), atoms::svd_backend_error()).encode(env)
            }
        }
        Err(err) => (atoms::error(), trf_error_term(env, &err)).encode(env),
    }
}

fn decode_bound_float(term: Term<'_>) -> NifResult<f64> {
    if let Ok(value) = term.decode::<f64>() {
        return Ok(value);
    }
    if let Ok(atom) = term.decode::<Atom>() {
        if atom == atoms::infinity() {
            return Ok(f64::INFINITY);
        }
        if atom == atoms::neg_infinity() {
            return Ok(f64::NEG_INFINITY);
        }
        if atom == atoms::nan() {
            return Ok(f64::NAN);
        }
    }
    Err(rustler::Error::BadArg)
}

fn decode_bound_vec(terms: Vec<Term<'_>>) -> NifResult<Vec<f64>> {
    terms.into_iter().map(decode_bound_float).collect()
}

fn decode_start(
    start_kind: &str,
    start_params: Vec<f64>,
    start_mask: Vec<i8>,
) -> Result<Option<LeastSquaresStart>, Atom> {
    match start_kind {
        "none" => Ok(None),
        "parameters" => Ok(Some(LeastSquaresStart::Parameters(start_params))),
        "active_mask" => Ok(Some(LeastSquaresStart::ActiveMask(start_mask))),
        _ => Err(atoms::unknown_start()),
    }
}

fn linear_lsq_error_term<'a>(env: Env<'a>, err: &LinearLeastSquaresError) -> Term<'a> {
    match err {
        LinearLeastSquaresError::InvalidArgument { argument, reason } => {
            (atoms::invalid_argument(), *argument, *reason).encode(env)
        }
        LinearLeastSquaresError::NumericalFailure { operation } => {
            (atoms::numerical_failure(), *operation).encode(env)
        }
        LinearLeastSquaresError::IterationLimit { limit } => {
            (atoms::iteration_limit(), *limit).encode(env)
        }
        _ => (atoms::numerical_failure(), "unknown").encode(env),
    }
}

fn bvls_status_atom(status: BvlsStatus) -> Atom {
    match status {
        BvlsStatus::IterationLimit => atoms::iteration_limit(),
        BvlsStatus::Optimality => atoms::optimality(),
        BvlsStatus::CostChange => atoms::cost_change(),
        BvlsStatus::Unconstrained => atoms::unconstrained(),
        _ => atoms::iteration_limit(),
    }
}

#[derive(Debug, Clone, rustler::NifMap)]
#[rustler(encode)]
struct BvlsResultTerm {
    x: Vec<f64>,
    cost: f64,
    fun: Vec<f64>,
    optimality: f64,
    active_mask: Vec<i8>,
    nit: usize,
    factorizations: usize,
    status: Atom,
    success: bool,
}

#[rustler::nif(schedule = "DirtyCpu")]
#[allow(clippy::too_many_arguments)]
pub fn trls_lsq_linear_bvls<'a>(
    env: Env<'a>,
    a: Vec<f64>,
    b: Vec<f64>,
    m: usize,
    n: usize,
    lb: Vec<Term<'a>>,
    ub: Vec<Term<'a>>,
    tol: f64,
    max_iter: Option<usize>,
    start_kind: String,
    start_params: Vec<f64>,
    start_mask: Vec<Int<i8>>,
) -> NifResult<Term<'a>> {
    let start_mask = values(start_mask);
    let lb = decode_bound_vec(lb)?;
    let ub = decode_bound_vec(ub)?;
    let start = match decode_start(&start_kind, start_params, start_mask) {
        Ok(start) => start,
        Err(atom) => return Ok((atoms::error(), atom).encode(env)),
    };
    let options = BvlsOptions::new(tol, max_iter).with_start(start);
    Ok(match lsq_linear_bvls(&a, &b, m, n, &lb, &ub, &options) {
        Ok(res) => {
            if !res.cost.is_finite()
                || !res.optimality.is_finite()
                || !all_finite(&res.x)
                || !all_finite(&res.fun)
            {
                return Ok((
                    atoms::error(),
                    (atoms::numerical_failure(), "non-finite result"),
                )
                    .encode(env));
            }
            let success = res.success();
            let term = BvlsResultTerm {
                x: res.x,
                cost: res.cost,
                fun: res.fun,
                optimality: res.optimality,
                active_mask: res.active_mask,
                nit: res.nit,
                factorizations: res.factorizations,
                status: bvls_status_atom(res.status),
                success,
            };
            (atoms::ok(), term).encode(env)
        }
        Err(err) => (atoms::error(), linear_lsq_error_term(env, &err)).encode(env),
    })
}

#[derive(Debug, Clone, rustler::NifMap)]
#[rustler(encode)]
struct NnlsResultTerm {
    x: Vec<f64>,
    residual_norm: f64,
    active_mask: Vec<i8>,
    factorizations: usize,
}

#[rustler::nif(schedule = "DirtyCpu")]
#[allow(clippy::too_many_arguments)]
pub fn trls_nnls<'a>(
    env: Env<'a>,
    a: Vec<f64>,
    b: Vec<f64>,
    m: usize,
    n: usize,
    max_iter: Option<usize>,
    start_kind: String,
    start_params: Vec<f64>,
    start_mask: Vec<Int<i8>>,
) -> Term<'a> {
    let start_mask = values(start_mask);
    let start = match decode_start(&start_kind, start_params, start_mask) {
        Ok(start) => start,
        Err(atom) => return (atoms::error(), atom).encode(env),
    };
    let options = NnlsOptions::new(max_iter, start);
    match nnls_with_options(&a, &b, m, n, &options) {
        Ok(res) => {
            if !res.residual_norm.is_finite() || !all_finite(&res.x) {
                return (
                    atoms::error(),
                    (atoms::numerical_failure(), "non-finite result"),
                )
                    .encode(env);
            }
            (
                atoms::ok(),
                NnlsResultTerm {
                    x: res.x,
                    residual_norm: res.residual_norm,
                    active_mask: res.active_mask,
                    factorizations: res.factorizations,
                },
            )
                .encode(env)
        }
        Err(err) => (atoms::error(), linear_lsq_error_term(env, &err)).encode(env),
    }
}

#[rustler::nif]
pub fn trls_qp_default_options() -> (f64, usize) {
    let defaults = QpOptions::default();
    (defaults.tolerance, defaults.max_steps)
}

fn qp_constraint_tuple(c: QpConstraint) -> (Atom, usize) {
    match c {
        QpConstraint::Equality(i) => (atoms::equality(), i),
        QpConstraint::Inequality(i) => (atoms::inequality(), i),
        QpConstraint::LowerBound(i) => (atoms::lower_bound(), i),
        QpConstraint::UpperBound(i) => (atoms::upper_bound(), i),
        QpConstraint::FixedBound(i) => (atoms::fixed_bound(), i),
        _ => (atoms::equality(), 0),
    }
}

fn qp_status_atom(status: QpStatus) -> Atom {
    match status {
        QpStatus::Optimal => atoms::optimal(),
        QpStatus::Relaxed => atoms::relaxed(),
        // A status that this version does not know must not read as optimal.
        _ => atoms::unknown(),
    }
}

fn qp_error_term<'a>(env: Env<'a>, err: &QpError) -> Term<'a> {
    match err {
        QpError::InvalidArgument { argument, reason } => {
            (atoms::invalid_argument(), *argument, *reason).encode(env)
        }
        QpError::Infeasible => atoms::infeasible().encode(env),
        QpError::Unbounded => atoms::unbounded().encode(env),
        QpError::NonConvex => atoms::non_convex().encode(env),
        QpError::SemidefiniteHessian => atoms::semidefinite_hessian().encode(env),
        QpError::Cycling => atoms::cycling().encode(env),
        QpError::StepLimit { limit } => (atoms::step_limit(), *limit).encode(env),
        QpError::NumericalFailure => atoms::numerical_failure().encode(env),
        _ => atoms::numerical_failure().encode(env),
    }
}

#[derive(Debug, Clone, rustler::NifMap)]
struct QpResultTerm {
    x: Vec<f64>,
    objective: f64,
    equality_multipliers: Vec<f64>,
    inequality_multipliers: Vec<f64>,
    lower_multipliers: Vec<f64>,
    upper_multipliers: Vec<f64>,
    active_set: Vec<(Atom, usize)>,
    steps: usize,
    status: Atom,
}

#[rustler::nif(schedule = "DirtyCpu")]
#[allow(clippy::too_many_arguments)]
pub fn trls_solve_dense_qp<'a>(
    env: Env<'a>,
    h: Vec<f64>,
    c: Vec<f64>,
    eq: Option<(Vec<f64>, Vec<f64>)>,
    ineq: Option<(Vec<f64>, Vec<f64>)>,
    lb: Vec<Term<'a>>,
    ub: Vec<Term<'a>>,
    tolerance: f64,
    max_steps: usize,
) -> NifResult<Term<'a>> {
    let lb = decode_bound_vec(lb)?;
    let ub = decode_bound_vec(ub)?;
    let eq_ref = eq
        .as_ref()
        .map(|(mat, rhs)| (mat.as_slice(), rhs.as_slice()));
    let ineq_ref = ineq
        .as_ref()
        .map(|(mat, rhs)| (mat.as_slice(), rhs.as_slice()));
    let options = QpOptions::new(tolerance, max_steps);
    Ok(
        match solve_dense_qp(&h, &c, eq_ref, ineq_ref, &lb, &ub, &options) {
            Ok(res) => {
                if !res.objective.is_finite()
                    || !all_finite(&res.x)
                    || !all_finite(&res.equality_multipliers)
                    || !all_finite(&res.inequality_multipliers)
                    || !all_finite(&res.lower_multipliers)
                    || !all_finite(&res.upper_multipliers)
                {
                    return Ok((atoms::error(), atoms::numerical_failure()).encode(env));
                }
                (
                    atoms::ok(),
                    QpResultTerm {
                        x: res.x,
                        objective: res.objective,
                        equality_multipliers: res.equality_multipliers,
                        inequality_multipliers: res.inequality_multipliers,
                        lower_multipliers: res.lower_multipliers,
                        upper_multipliers: res.upper_multipliers,
                        active_set: res
                            .active_set
                            .into_iter()
                            .map(qp_constraint_tuple)
                            .collect(),
                        steps: res.steps,
                        status: qp_status_atom(res.status),
                    },
                )
                    .encode(env)
            }
            Err(err) => (atoms::error(), qp_error_term(env, &err)).encode(env),
        },
    )
}

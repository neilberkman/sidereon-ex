use serde_json::{json, Value};
use trust_region_least_squares::data::{BuiltinResidual, DataProblem};
use trust_region_least_squares::lsq_linear::{
    lsq_linear_bvls, BvlsOptions, BvlsStatus, LeastSquaresStart,
};
use trust_region_least_squares::model::solve_model_with_options;
use trust_region_least_squares::nnls::{nnls, nnls_with_options, NnlsOptions};
use trust_region_least_squares::numdiff::{
    compute_absolute_step_2point_with_diff_step, compute_absolute_step_2point_with_x_scale,
    DiffStep, FiniteDiffScaling,
};
use trust_region_least_squares::qp::{solve_dense_qp, QpConstraint, QpOptions, QpStatus};
use trust_region_least_squares::trf::{
    solve_lsq_trust_region_lmpar, TrfSolveOptions, TrustRegionSubproblem, XScale,
};

use super::{goldens_dir, h, hv, source, write, Context};

pub(super) fn write_goldens(ctx: &Context) {
    let out = json!({
        "source": source(ctx, "4.7 least-squares BVLS, NNLS, dense QP, lmpar subproblem, and diff_step"),
        "bvls": bvls_section(),
        "nnls": nnls_section(),
        "dense_qp": qp_section(),
        "lmpar_subproblem": lmpar_section(),
        "diff_step": diff_step_section(),
    });
    write(&goldens_dir(ctx), "least_squares_47.json", &out);
}

fn bvls_status_str(status: BvlsStatus) -> &'static str {
    match status {
        BvlsStatus::IterationLimit => "iteration_limit",
        BvlsStatus::Optimality => "optimality",
        BvlsStatus::CostChange => "cost_change",
        BvlsStatus::Unconstrained => "unconstrained",
        _ => "iteration_limit",
    }
}

fn bvls_section() -> Value {
    // 4x3 bounded least-squares problem with lower, upper, unbounded, and fixed bounds.
    let a = vec![
        1.0, 2.0, -1.0, //
        3.0, -1.0, 2.0, //
        0.5, 1.5, 1.0, //
        2.0, 0.5, -0.5,
    ];
    let b = vec![4.0, 1.0, 2.5, 3.0];
    let lb = vec![0.0, -0.5, 1.25];
    let ub = vec![1.0, f64::INFINITY, 1.25];
    let cold = lsq_linear_bvls(&a, &b, 4, 3, &lb, &ub, &BvlsOptions::default()).unwrap();

    let mut warm_params_opts = BvlsOptions::default();
    warm_params_opts.start = Some(LeastSquaresStart::Parameters(vec![0.5, 0.5, 1.25]));
    let warm_params = lsq_linear_bvls(&a, &b, 4, 3, &lb, &ub, &warm_params_opts).unwrap();

    let mut warm_mask_opts = BvlsOptions::default();
    warm_mask_opts.start = Some(LeastSquaresStart::ActiveMask(cold.active_mask.clone()));
    let warm_mask = lsq_linear_bvls(&a, &b, 4, 3, &lb, &ub, &warm_mask_opts).unwrap();

    let unc = lsq_linear_bvls(
        &a,
        &b,
        4,
        3,
        &[f64::NEG_INFINITY; 3],
        &[f64::INFINITY; 3],
        &BvlsOptions::default(),
    )
    .unwrap();
    assert_eq!(unc.status, BvlsStatus::Unconstrained);

    let encode = |r: &trust_region_least_squares::lsq_linear::BvlsResult| {
        json!({
            "x": hv(&r.x),
            "cost": h(r.cost),
            "fun": hv(&r.fun),
            "optimality": h(r.optimality),
            "active_mask": r.active_mask,
            "nit": r.nit,
            "factorizations": r.factorizations,
            "status": bvls_status_str(r.status),
            "success": r.success(),
        })
    };

    json!({
        "a": [
            hv(&a[0..3]),
            hv(&a[3..6]),
            hv(&a[6..9]),
            hv(&a[9..12]),
        ],
        "b": hv(&b),
        "cold": encode(&cold),
        "warm_params": encode(&warm_params),
        "warm_mask": encode(&warm_mask),
        "unconstrained": encode(&unc),
    })
}

fn nnls_section() -> Value {
    let a = vec![
        1.0, 2.0, -1.0, //
        2.0, 0.5, 1.5, //
        -1.0, 1.0, 2.0, //
        0.5, -0.5, 1.0,
    ];
    let b = vec![1.0, 2.0, -0.5, 0.25];
    let cold = nnls(&a, &b, 4, 3, None).unwrap();

    let warm_opts = NnlsOptions::new(
        Some(20),
        Some(LeastSquaresStart::Parameters(vec![0.5, 0.5, 0.0])),
    );
    let warm = nnls_with_options(&a, &b, 4, 3, &warm_opts).unwrap();

    let mask_opts = NnlsOptions::new(
        None,
        Some(LeastSquaresStart::ActiveMask(cold.active_mask.clone())),
    );
    let warm_mask = nnls_with_options(&a, &b, 4, 3, &mask_opts).unwrap();

    let encode = |r: &trust_region_least_squares::nnls::NnlsResult| {
        json!({
            "x": hv(&r.x),
            "residual_norm": h(r.residual_norm),
            "active_mask": r.active_mask,
            "factorizations": r.factorizations,
        })
    };

    json!({
        "a": [
            hv(&a[0..3]),
            hv(&a[3..6]),
            hv(&a[6..9]),
            hv(&a[9..12]),
        ],
        "b": hv(&b),
        "cold": encode(&cold),
        "warm_params": encode(&warm),
        "warm_mask": encode(&warm_mask),
    })
}

fn qp_section() -> Value {
    let defaults = QpOptions::default();
    // 3-variable strictly convex QP with 1 equality, 2 inequalities, and box bounds.
    let h_mat = vec![
        4.0, 1.0, 0.5, //
        1.0, 3.0, 0.2, //
        0.5, 0.2, 2.0,
    ];
    let c = vec![-5.0, -2.0, -3.0];
    let eq_mat = vec![1.0, 1.0, 1.0];
    let eq_rhs = vec![2.0];
    let ineq_mat = vec![
        1.0, -1.0, 0.0, //
        0.0, 1.0, 1.0,
    ];
    let ineq_rhs = vec![0.25, 0.5];
    let lb = vec![0.0, 0.0, 0.2];
    let ub = vec![1.5, f64::INFINITY, 1.0];

    let fit = solve_dense_qp(
        &h_mat,
        &c,
        Some((&eq_mat, &eq_rhs)),
        Some((&ineq_mat, &ineq_rhs)),
        &lb,
        &ub,
        &defaults,
    )
    .unwrap();

    let active_set: Vec<Value> = fit
        .active_set
        .iter()
        .map(|entry| match *entry {
            QpConstraint::Equality(i) => json!(["equality", i]),
            QpConstraint::Inequality(i) => json!(["inequality", i]),
            QpConstraint::LowerBound(i) => json!(["lower_bound", i]),
            QpConstraint::UpperBound(i) => json!(["upper_bound", i]),
            QpConstraint::FixedBound(i) => json!(["fixed_bound", i]),
            _ => json!(["other", 0]),
        })
        .collect();

    // x1 = 0.1, x2 = 0.2 and x1 + x2 = 0.3 contradict each other by rounding.
    let relaxed = solve_dense_qp(
        &[2.0, 0.0, 0.0, 2.0],
        &[0.0, 0.0],
        Some((&[1.0, 0.0, 0.0, 1.0, 1.0, 1.0], &[0.1, 0.2, 0.3])),
        None,
        &[f64::NEG_INFINITY; 2],
        &[f64::INFINITY; 2],
        &defaults,
    )
    .unwrap();
    assert_eq!(relaxed.status, QpStatus::Relaxed);

    json!({
        "relaxed": {
            "x": hv(&relaxed.x),
            "objective": h(relaxed.objective),
            "equality_multipliers": hv(&relaxed.equality_multipliers),
        },
        "default_tolerance": h(defaults.tolerance),
        "default_max_steps": defaults.max_steps,
        "h": [hv(&h_mat[0..3]), hv(&h_mat[3..6]), hv(&h_mat[6..9])],
        "c": hv(&c),
        "eq": [ [hv(&eq_mat)], hv(&eq_rhs) ],
        "ineq": [ [hv(&ineq_mat[0..3]), hv(&ineq_mat[3..6])], hv(&ineq_rhs) ],
        "x": hv(&fit.x),
        "objective": h(fit.objective),
        "equality_multipliers": hv(&fit.equality_multipliers),
        "inequality_multipliers": hv(&fit.inequality_multipliers),
        "lower_multipliers": hv(&fit.lower_multipliers),
        "upper_multipliers": hv(&fit.upper_multipliers),
        "active_set": active_set,
        "steps": fit.steps,
    })
}

fn lmpar_section() -> Value {
    // 1. Direct rank-deficient subproblem from crate docstring.
    let (step_rd, alpha_rd) = solve_lsq_trust_region_lmpar(
        2,
        2,
        &[-1.0e-3, 0.0],
        &[1.0, 0.0],
        &[1.0, 0.0, 0.0, 1.0],
        1.0,
        0.0,
    )
    .unwrap();

    // 2. Active-boundary subproblem where alpha > 0.
    let (step_bd, alpha_bd) = solve_lsq_trust_region_lmpar(
        2,
        2,
        &[100.0, 1.0],
        &[100.0, 1.0],
        &[1.0, 0.0, 0.0, 1.0],
        2.0_f64.sqrt() * (1.0 - 1.0e-8),
        0.0,
    )
    .unwrap();
    assert!(alpha_bd > 0.0);

    // 3. Full TRF solve on rank-deficient 2x2 linear problem comparing SciPy vs MinpackLmpar.
    let problem = DataProblem::new(
        BuiltinResidual::Linear {
            a: vec![1.0, 0.0, 0.0, 0.0],
            b: vec![1.0e-3, 0.0],
            m: 2,
            n: 2,
        },
        vec![0.0, 0.0],
    );
    let scipy_opts =
        TrfSolveOptions::from_trf(problem.options()).with_subproblem(TrustRegionSubproblem::SciPy);
    let lmpar_opts = TrfSolveOptions::from_trf(problem.options())
        .with_subproblem(TrustRegionSubproblem::MinpackLmpar);
    let res_scipy = solve_model_with_options(&problem.kind, &problem.x0, &scipy_opts).unwrap();
    let res_lmpar = solve_model_with_options(&problem.kind, &problem.x0, &lmpar_opts).unwrap();
    assert_ne!(res_scipy.nfev, res_lmpar.nfev);

    json!({
        "rank_deficient_step": hv(&step_rd),
        "rank_deficient_alpha": h(alpha_rd),
        "boundary_delta": h(2.0_f64.sqrt() * (1.0 - 1.0e-8)),
        "boundary_step": hv(&step_bd),
        "boundary_alpha": h(alpha_bd),
        "trf_scipy_x": hv(&res_scipy.x),
        "trf_scipy_cost": h(res_scipy.cost),
        "trf_scipy_nfev": res_scipy.nfev,
        "trf_lmpar_x": hv(&res_lmpar.x),
        "trf_lmpar_cost": h(res_lmpar.cost),
        "trf_lmpar_nfev": res_lmpar.nfev,
    })
}

fn diff_step_section() -> Value {
    let x0 = vec![0.0, 2.0];
    let f0 = vec![0.0, 0.0];
    let step_default =
        compute_absolute_step_2point_with_diff_step(&DiffStep::Default, &x0, &f0).unwrap();
    let step_scalar =
        compute_absolute_step_2point_with_diff_step(&DiffStep::Scalar(1.0e-5), &x0, &f0).unwrap();
    let step_per_param = compute_absolute_step_2point_with_diff_step(
        &DiffStep::PerParameter(vec![1.0e-4, 1.0e-6]),
        &x0,
        &f0,
    )
    .unwrap();
    let step_scaled =
        compute_absolute_step_2point_with_x_scale(&DiffStep::Default, &[1.0e-9, 100.0], &x0, &f0)
            .unwrap();
    assert_ne!(step_default[0].to_bits(), step_scaled[0].to_bits());

    // Exponential nonlinear fit comparing default vs diff_step + FromXScale.
    let t = vec![0.0, 1.0, 2.0, 3.0, 4.0, 5.0];
    let y: Vec<f64> = t
        .iter()
        .map(|&ti| 2.5 * (-0.001_f64 * ti).exp() + 0.75)
        .collect();
    let mut problem = DataProblem::new(
        BuiltinResidual::Exponential {
            t: t.clone(),
            y: y.clone(),
        },
        vec![2.0, 0.0, 0.5],
    );
    problem.x_scale = XScale::Values(vec![1.0, 1.0e-4, 1.0]);

    let opts_unscaled = TrfSolveOptions::from_trf(problem.options())
        .with_diff_step(DiffStep::Scalar(1.0e-5))
        .with_diff_step_scaling(FiniteDiffScaling::Unscaled);
    let opts_scaled = TrfSolveOptions::from_trf(problem.options())
        .with_subproblem(TrustRegionSubproblem::MinpackLmpar)
        .with_diff_step(DiffStep::PerParameter(vec![1.0e-6, 1.0e-5, 1.0e-6]))
        .with_diff_step_scaling(FiniteDiffScaling::FromXScale);

    let fit_unscaled =
        solve_model_with_options(&problem.kind, &problem.x0, &opts_unscaled).unwrap();
    let fit_scaled = solve_model_with_options(&problem.kind, &problem.x0, &opts_scaled).unwrap();

    // Drop-one under the same :minpack_lmpar + :diff_step + :from_x_scale options.
    let mut drop_entries = Vec::with_capacity(t.len());
    let mut drop_cost_deltas = Vec::with_capacity(t.len());
    for drop_idx in 0..t.len() {
        let mut t_sub = Vec::with_capacity(t.len() - 1);
        let mut y_sub = Vec::with_capacity(y.len() - 1);
        for (i, (&ti, &yi)) in t.iter().zip(y.iter()).enumerate() {
            if i != drop_idx {
                t_sub.push(ti);
                y_sub.push(yi);
            }
        }
        let sub_kind = BuiltinResidual::Exponential { t: t_sub, y: y_sub };
        let drop_fit = solve_model_with_options(&sub_kind, &problem.x0, &opts_scaled).unwrap();
        drop_cost_deltas.push(h(drop_fit.cost - fit_scaled.cost));
        drop_entries.push(json!({
            "x": hv(&drop_fit.x),
            "cost": h(drop_fit.cost),
            "nfev": drop_fit.nfev,
        }));
    }

    json!({
        "step_default": hv(&step_default),
        "step_scalar": hv(&step_scalar),
        "step_per_param": hv(&step_per_param),
        "step_scaled": hv(&step_scaled),
        "exp_t": hv(&t),
        "exp_y": hv(&y),
        "exp_unscaled_x": hv(&fit_unscaled.x),
        "exp_unscaled_cost": h(fit_unscaled.cost),
        "exp_unscaled_nfev": fit_unscaled.nfev,
        "exp_scaled_x": hv(&fit_scaled.x),
        "exp_scaled_cost": h(fit_scaled.cost),
        "exp_scaled_nfev": fit_scaled.nfev,
        "exp_scaled_drop_one": {
            "drops": drop_entries,
            "cost_delta": drop_cost_deltas,
        },
    })
}

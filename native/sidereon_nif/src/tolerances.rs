//! Rustler boundary for `sidereon_core::tolerances`.

use rustler::NifMap;
use sidereon_core::tolerances;

#[derive(Debug, Clone, NifMap)]
struct TolerancesTerm {
    pivot_epsilon: f64,
    frequency_match_eps_hz: f64,
    frequency_denominator_eps_hz: f64,
    whole_second_eps_s: f64,
    eccentricity_zero_eps: f64,
    vector_norm_zero_eps: f64,
    yaw_singularity_eps_rad: f64,
    glonass_time_eps_s: f64,
    doppler_grid_edge_eps_hz: f64,
    sbas_igp_coord_eps_deg: f64,
    ppp_frequency_rel_eps: f64,
    ppp_frequency_abs_eps_hz: f64,
    lambda_reduction_eps: f64,
    reduced_orbit_solver_tol: f64,
    reduced_orbit_kepler_step_eps_rad: f64,
}

#[rustler::nif]
fn tolerances_all() -> TolerancesTerm {
    TolerancesTerm {
        pivot_epsilon: tolerances::PIVOT_EPSILON,
        frequency_match_eps_hz: tolerances::FREQUENCY_MATCH_EPS_HZ,
        frequency_denominator_eps_hz: tolerances::FREQUENCY_DENOMINATOR_EPS_HZ,
        whole_second_eps_s: tolerances::WHOLE_SECOND_EPS_S,
        eccentricity_zero_eps: tolerances::ECCENTRICITY_ZERO_EPS,
        vector_norm_zero_eps: tolerances::VECTOR_NORM_ZERO_EPS,
        yaw_singularity_eps_rad: tolerances::YAW_SINGULARITY_EPS_RAD,
        glonass_time_eps_s: tolerances::GLONASS_TIME_EPS_S,
        doppler_grid_edge_eps_hz: tolerances::DOPPLER_GRID_EDGE_EPS_HZ,
        sbas_igp_coord_eps_deg: tolerances::SBAS_IGP_COORD_EPS_DEG,
        ppp_frequency_rel_eps: tolerances::PPP_FREQUENCY_REL_EPS,
        ppp_frequency_abs_eps_hz: tolerances::PPP_FREQUENCY_ABS_EPS_HZ,
        lambda_reduction_eps: tolerances::LAMBDA_REDUCTION_EPS,
        reduced_orbit_solver_tol: tolerances::REDUCED_ORBIT_SOLVER_TOL,
        reduced_orbit_kepler_step_eps_rad: tolerances::REDUCED_ORBIT_KEPLER_STEP_EPS_RAD,
    }
}

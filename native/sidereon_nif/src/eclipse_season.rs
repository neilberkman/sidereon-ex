//! Rustler boundary for `sidereon_core::astro::events::season` (eclipse
//! seasons, GNSS yaw-turn seasons, turn limits, and constellation batching).

use crate::eclipse::model_from_string;
use crate::errors::{detail_map, encode_result, Refusal};
use crate::gnss_attitude::{attitude_mode_atom, decode_law, gnss_attitude_error, Trajectory};
use crate::orbit_scoring::orbit_score_error;
use crate::Vec3;
use rustler::{Atom, Encoder, Env, NifMap, NifResult, Term};
use sidereon_core::astro::attitude::gnss::{AttitudeSample, AttitudeTrajectory};
use sidereon_core::astro::events::eclipse::{EarthShadowModel, EclipseError};
use sidereon_core::astro::events::season::{
    constellation_seasons_parallel, constellation_seasons_serial, eclipse_seasons,
    gnss_turn_limits, gnss_turn_seasons, season_geometry, yaw_rate_beta_limit_rad, BetaLimit,
    EclipseSeason, EclipseSeasonLimit, GnssTurnLimits, GnssTurnSeasons, SatelliteSeasons,
    SeasonError, SeasonGeometry, SeasonOptions, SeasonSpan, ShadowPass, TurnLimit, YawTurnSeason,
};

mod atoms {
    rustler::atoms! {
        ok,
        error,
        // Limit tags
        penumbra,
        umbra,
        beta,
        // Earth shadow models
        spherical,
        wgs84_oblate,
        // BetaLimit tags
        fixed,
        yaw_rate,
        hysteresis,
        enter_rad,
        exit_rad,
        // SeasonError kinds
        invalid_input,
        trajectory_unavailable,
        degenerate_geometry,
        open_orbit,
        shadow,
        law,
        finder,
        // Detail keys
        field,
        reason,
        t_s,
        eccentricity,
        source,
        message,
        // Non-finite markers
        infinity,
        neg_infinity,
        nan,
    }
}

fn encode_float_or_atom<'a>(env: Env<'a>, value: f64) -> Term<'a> {
    if value.is_finite() {
        value.encode(env)
    } else if value.is_nan() {
        atoms::nan().encode(env)
    } else if value.is_sign_positive() {
        atoms::infinity().encode(env)
    } else {
        atoms::neg_infinity().encode(env)
    }
}

fn decode_limit(term: Term<'_>) -> NifResult<EclipseSeasonLimit> {
    if let Ok(tag) = term.decode::<Atom>() {
        if tag == atoms::penumbra() {
            return Ok(EclipseSeasonLimit::Penumbra);
        }
        if tag == atoms::umbra() {
            return Ok(EclipseSeasonLimit::Umbra);
        }
        return Err(rustler::Error::BadArg);
    }
    let (tag, limit_rad): (Atom, f64) = term.decode()?;
    if tag == atoms::beta() {
        Ok(EclipseSeasonLimit::Beta { limit_rad })
    } else {
        Err(rustler::Error::BadArg)
    }
}

fn encode_limit<'a>(env: Env<'a>, limit: EclipseSeasonLimit) -> Term<'a> {
    match limit {
        EclipseSeasonLimit::Penumbra => atoms::penumbra().encode(env),
        EclipseSeasonLimit::Umbra => atoms::umbra().encode(env),
        EclipseSeasonLimit::Beta { limit_rad } => (atoms::beta(), limit_rad).encode(env),
        _ => unreachable!("unhandled EclipseSeasonLimit variant"),
    }
}

fn encode_earth(model: EarthShadowModel) -> Atom {
    match model {
        EarthShadowModel::Spherical => atoms::spherical(),
        EarthShadowModel::Wgs84Oblate => atoms::wgs84_oblate(),
    }
}

fn decode_earth(term: Term<'_>) -> NifResult<EarthShadowModel> {
    let name = term
        .atom_to_string()
        .or_else(|_| term.decode::<String>())
        .map_err(|_| rustler::Error::BadArg)?;
    model_from_string(name)
}

#[derive(NifMap)]
struct SeasonOptionsTerm<'a> {
    limit: Term<'a>,
    earth: Term<'a>,
    scan_step_s: Option<f64>,
    time_tolerance_s: f64,
    shadow_passes: bool,
    gm_m3_s2: f64,
}

fn decode_options(term: SeasonOptionsTerm<'_>) -> NifResult<SeasonOptions> {
    let mut opts = SeasonOptions::default()
        .with_limit(decode_limit(term.limit)?)
        .with_earth(decode_earth(term.earth)?)
        .with_time_tolerance_s(term.time_tolerance_s)
        .with_shadow_passes(term.shadow_passes)
        .with_gm_m3_s2(term.gm_m3_s2);
    if let Some(step) = term.scan_step_s {
        opts = opts.with_scan_step_s(step);
    }
    Ok(opts)
}

#[derive(NifMap)]
struct SeasonSpanTerm {
    entry_s: f64,
    exit_s: f64,
    entry_in_window: bool,
    exit_in_window: bool,
    entry_beta_rad: f64,
    exit_beta_rad: f64,
    min_abs_beta_rad: f64,
    min_abs_beta_epoch_s: f64,
}

impl From<SeasonSpan> for SeasonSpanTerm {
    fn from(span: SeasonSpan) -> Self {
        Self {
            entry_s: span.entry_s,
            exit_s: span.exit_s,
            entry_in_window: span.entry_in_window,
            exit_in_window: span.exit_in_window,
            entry_beta_rad: span.entry_beta_rad,
            exit_beta_rad: span.exit_beta_rad,
            min_abs_beta_rad: span.min_abs_beta_rad,
            min_abs_beta_epoch_s: span.min_abs_beta_epoch_s,
        }
    }
}

#[derive(NifMap)]
struct ShadowPassTerm {
    penumbra_entry_s: f64,
    penumbra_exit_s: f64,
    umbra_entry_s: Option<f64>,
    umbra_exit_s: Option<f64>,
    deepest_s: f64,
    beta_rad: f64,
    duration_s: f64,
    umbra_duration_s: f64,
}

impl From<ShadowPass> for ShadowPassTerm {
    fn from(pass: ShadowPass) -> Self {
        Self {
            penumbra_entry_s: pass.penumbra_entry_s,
            penumbra_exit_s: pass.penumbra_exit_s,
            umbra_entry_s: pass.umbra_entry_s,
            umbra_exit_s: pass.umbra_exit_s,
            deepest_s: pass.deepest_s,
            beta_rad: pass.beta_rad,
            duration_s: pass.duration_s,
            umbra_duration_s: pass.umbra_duration_s,
        }
    }
}

#[derive(NifMap)]
struct EclipseSeasonTerm {
    span: SeasonSpanTerm,
    passes: Vec<ShadowPassTerm>,
}

impl From<EclipseSeason> for EclipseSeasonTerm {
    fn from(season: EclipseSeason) -> Self {
        Self {
            span: season.span.into(),
            passes: season
                .passes
                .into_iter()
                .map(ShadowPassTerm::from)
                .collect(),
        }
    }
}

#[derive(NifMap)]
struct SeasonGeometryTerm {
    beta_rad: f64,
    penumbra_function_rad: f64,
    umbra_function_rad: f64,
    penumbra_clearance_rad: f64,
    umbra_clearance_rad: f64,
    eccentricity: f64,
    period_s: f64,
    noon_rate_rad_s: Option<f64>,
    midnight_rate_rad_s: Option<f64>,
}

impl From<SeasonGeometry> for SeasonGeometryTerm {
    fn from(g: SeasonGeometry) -> Self {
        Self {
            beta_rad: g.beta_rad,
            penumbra_function_rad: g.penumbra_function_rad,
            umbra_function_rad: g.umbra_function_rad,
            penumbra_clearance_rad: g.penumbra_clearance_rad,
            umbra_clearance_rad: g.umbra_clearance_rad,
            eccentricity: g.eccentricity,
            period_s: g.period_s,
            noon_rate_rad_s: g.noon_rate_rad_s,
            midnight_rate_rad_s: g.midnight_rate_rad_s,
        }
    }
}

fn encode_beta_limit<'a>(env: Env<'a>, limit: BetaLimit) -> Term<'a> {
    match limit {
        BetaLimit::Fixed { limit_rad } => (atoms::fixed(), limit_rad).encode(env),
        BetaLimit::YawRate { yaw_rate_rad_s } => (atoms::yaw_rate(), yaw_rate_rad_s).encode(env),
        BetaLimit::Hysteresis {
            enter_rad,
            exit_rad,
        } => (
            atoms::hysteresis(),
            detail_map(
                env,
                &[
                    (atoms::enter_rad(), enter_rad.encode(env)),
                    (atoms::exit_rad(), exit_rad.encode(env)),
                ],
            ),
        )
            .encode(env),
        _ => unreachable!("unhandled BetaLimit variant"),
    }
}

#[derive(NifMap)]
struct TurnLimitTerm<'a> {
    mode: Atom,
    limit: Term<'a>,
}

fn encode_turn_limit<'a>(env: Env<'a>, limit: TurnLimit) -> TurnLimitTerm<'a> {
    TurnLimitTerm {
        mode: attitude_mode_atom(limit.mode),
        limit: encode_beta_limit(env, limit.limit),
    }
}

#[derive(NifMap)]
struct GnssTurnLimitsTerm<'a> {
    noon: Option<TurnLimitTerm<'a>>,
    midnight: Option<TurnLimitTerm<'a>>,
    low_beta: Option<TurnLimitTerm<'a>>,
}

fn encode_turn_limits<'a>(env: Env<'a>, limits: GnssTurnLimits) -> GnssTurnLimitsTerm<'a> {
    GnssTurnLimitsTerm {
        noon: limits.noon.map(|l| encode_turn_limit(env, l)),
        midnight: limits.midnight.map(|l| encode_turn_limit(env, l)),
        low_beta: limits.low_beta.map(|l| encode_turn_limit(env, l)),
    }
}

#[derive(NifMap)]
struct YawTurnSeasonTerm<'a> {
    mode: Atom,
    limit: Term<'a>,
    span: SeasonSpanTerm,
}

fn encode_yaw_turn_season<'a>(env: Env<'a>, turn: YawTurnSeason) -> YawTurnSeasonTerm<'a> {
    YawTurnSeasonTerm {
        mode: attitude_mode_atom(turn.mode),
        limit: encode_beta_limit(env, turn.limit),
        span: turn.span.into(),
    }
}

#[derive(NifMap)]
struct GnssTurnSeasonsTerm<'a> {
    noon: Vec<YawTurnSeasonTerm<'a>>,
    midnight: Vec<YawTurnSeasonTerm<'a>>,
    low_beta: Vec<YawTurnSeasonTerm<'a>>,
}

fn encode_turn_seasons<'a>(env: Env<'a>, turns: GnssTurnSeasons) -> GnssTurnSeasonsTerm<'a> {
    GnssTurnSeasonsTerm {
        noon: turns
            .noon
            .into_iter()
            .map(|t| encode_yaw_turn_season(env, t))
            .collect(),
        midnight: turns
            .midnight
            .into_iter()
            .map(|t| encode_yaw_turn_season(env, t))
            .collect(),
        low_beta: turns
            .low_beta
            .into_iter()
            .map(|t| encode_yaw_turn_season(env, t))
            .collect(),
    }
}

#[derive(NifMap)]
struct SatelliteSeasonsTerm<'a> {
    eclipse: Vec<EclipseSeasonTerm>,
    turns: GnssTurnSeasonsTerm<'a>,
}

fn encode_satellite_seasons<'a>(
    env: Env<'a>,
    seasons: SatelliteSeasons,
) -> SatelliteSeasonsTerm<'a> {
    SatelliteSeasonsTerm {
        eclipse: seasons
            .eclipse
            .into_iter()
            .map(EclipseSeasonTerm::from)
            .collect(),
        turns: encode_turn_seasons(env, seasons.turns),
    }
}

fn encode_season_error<'a>(env: Env<'a>, error: SeasonError) -> Refusal<'a> {
    let message = error.to_string();
    let (kind, detail) = match error {
        SeasonError::InvalidInput { field, reason } => (
            atoms::invalid_input(),
            detail_map(
                env,
                &[
                    (atoms::field(), field.encode(env)),
                    (atoms::reason(), reason.encode(env)),
                ],
            ),
        ),
        SeasonError::TrajectoryUnavailable { t_s } => (
            atoms::trajectory_unavailable(),
            detail_map(env, &[(atoms::t_s(), encode_float_or_atom(env, t_s))]),
        ),
        SeasonError::DegenerateGeometry { t_s, reason } => (
            atoms::degenerate_geometry(),
            detail_map(
                env,
                &[
                    (
                        atoms::t_s(),
                        t_s.map(|v| encode_float_or_atom(env, v)).encode(env),
                    ),
                    (atoms::reason(), reason.encode(env)),
                ],
            ),
        ),
        SeasonError::OpenOrbit { t_s, eccentricity } => (
            atoms::open_orbit(),
            detail_map(
                env,
                &[
                    (
                        atoms::t_s(),
                        t_s.map(|v| encode_float_or_atom(env, v)).encode(env),
                    ),
                    (
                        atoms::eccentricity(),
                        encode_float_or_atom(env, eccentricity),
                    ),
                ],
            ),
        ),
        SeasonError::Shadow { t_s, source } => {
            let EclipseError::InvalidInput { field, reason } = source;
            (
                atoms::shadow(),
                detail_map(
                    env,
                    &[
                        (
                            atoms::t_s(),
                            t_s.map(|v| encode_float_or_atom(env, v)).encode(env),
                        ),
                        (atoms::field(), field.encode(env)),
                        (atoms::reason(), reason.encode(env)),
                        (atoms::message(), source.to_string().encode(env)),
                    ],
                ),
            )
        }
        SeasonError::Law(err) => (
            atoms::law(),
            detail_map(
                env,
                &[(atoms::error(), gnss_attitude_error(env, err).encode(env))],
            ),
        ),
        SeasonError::Finder(err) => (
            atoms::finder(),
            detail_map(env, &[(atoms::error(), err.to_string().encode(env))]),
        ),
        _ => unreachable!("unhandled SeasonError variant"),
    };
    Refusal {
        kind,
        detail,
        message,
    }
}

struct SharedTrajectory<'a> {
    trajectory: &'a Trajectory,
}

impl AttitudeTrajectory for SharedTrajectory<'_> {
    fn sample(&self, t_s: f64) -> Option<AttitudeSample> {
        self.trajectory
            .with_trajectory(|t| t.sample(t_s))
            .ok()
            .and_then(Result::ok)
            .flatten()
    }
}

#[rustler::nif]
fn eclipse_season_options_default<'a>(env: Env<'a>) -> SeasonOptionsTerm<'a> {
    let opts = SeasonOptions::default();
    SeasonOptionsTerm {
        limit: encode_limit(env, opts.limit),
        earth: encode_earth(opts.earth).encode(env),
        scan_step_s: opts.scan_step_s,
        time_tolerance_s: opts.time_tolerance_s,
        shadow_passes: opts.shadow_passes,
        gm_m3_s2: opts.gm_m3_s2,
    }
}

#[rustler::nif]
fn eclipse_season_yaw_rate_beta_limit_rad<'a>(
    env: Env<'a>,
    orbital_rate_rad_s: f64,
    yaw_rate_rad_s: f64,
) -> Term<'a> {
    encode_result(
        env,
        yaw_rate_beta_limit_rad(orbital_rate_rad_s, yaw_rate_rad_s)
            .map_err(|err| encode_season_error(env, err)),
    )
}

#[rustler::nif]
fn eclipse_season_gnss_turn_limits<'a>(env: Env<'a>, law: Term<'a>) -> NifResult<Term<'a>> {
    let law = decode_law(law)?;
    let result = gnss_turn_limits(&law)
        .map(|limits| encode_turn_limits(env, limits))
        .map_err(|err| encode_season_error(env, err));
    Ok(encode_result(env, result))
}

#[rustler::nif]
fn eclipse_season_geometry<'a>(
    env: Env<'a>,
    position_m: Vec3,
    velocity_m_s: Vec3,
    sun_position_m: Vec3,
    options: SeasonOptionsTerm<'a>,
) -> NifResult<Term<'a>> {
    let options = decode_options(options)?;
    let sample = AttitudeSample {
        position_m: position_m.into(),
        velocity_m_s: velocity_m_s.into(),
        sun_position_m: sun_position_m.into(),
    };
    let result = season_geometry(&sample, &options)
        .map(SeasonGeometryTerm::from)
        .map_err(|err| encode_season_error(env, err));
    Ok(encode_result(env, result))
}

#[rustler::nif(schedule = "DirtyCpu")]
fn eclipse_season_eclipse_seasons<'a>(
    env: Env<'a>,
    trajectory: Trajectory,
    start_s: f64,
    end_s: f64,
    options: SeasonOptionsTerm<'a>,
) -> NifResult<Term<'a>> {
    let options = decode_options(options)?;
    let result = trajectory
        .with_trajectory(|traj| eclipse_seasons(traj, start_s, end_s, &options))?
        .map_err(|err| orbit_score_error(env, err))
        .and_then(|seasons| {
            seasons
                .map(|list| {
                    list.into_iter()
                        .map(EclipseSeasonTerm::from)
                        .collect::<Vec<_>>()
                })
                .map_err(|err| encode_season_error(env, err))
        });
    Ok(encode_result(env, result))
}

#[rustler::nif(schedule = "DirtyCpu")]
fn eclipse_season_gnss_turn_seasons<'a>(
    env: Env<'a>,
    law: Term<'a>,
    trajectory: Trajectory,
    start_s: f64,
    end_s: f64,
    options: SeasonOptionsTerm<'a>,
) -> NifResult<Term<'a>> {
    let law = decode_law(law)?;
    let options = decode_options(options)?;
    let result = trajectory
        .with_trajectory(|traj| gnss_turn_seasons(&law, traj, start_s, end_s, &options))?
        .map_err(|err| orbit_score_error(env, err))
        .and_then(|turns| {
            turns
                .map(|t| encode_turn_seasons(env, t))
                .map_err(|err| encode_season_error(env, err))
        });
    Ok(encode_result(env, result))
}

#[allow(clippy::type_complexity)]
fn run_constellation_seasons<'a>(
    env: Env<'a>,
    entries: Vec<(Option<Term<'a>>, Trajectory)>,
    start_s: f64,
    end_s: f64,
    options: SeasonOptionsTerm<'a>,
    parallel: bool,
) -> NifResult<Term<'a>> {
    let options = decode_options(options)?;
    // The searches give each satellite its own error; the window is the same for all.
    if end_s < start_s {
        let error = SeasonError::InvalidInput {
            field: "end_s",
            reason: "before start_s",
        };
        return Ok(encode_result(
            env,
            Err::<(), _>(encode_season_error(env, error)),
        ));
    }
    let mut laws = Vec::with_capacity(entries.len());
    let mut trajectories = Vec::with_capacity(entries.len());
    for (law_term, traj) in entries {
        // Validate every trajectory configuration upfront so invalid velocity_half_step_s
        // reports a clear refusal rather than silently returning TrajectoryUnavailable.
        if let Err(err) = traj.with_trajectory(|_| ())? {
            return Ok(encode_result(
                env,
                Err::<(), _>(orbit_score_error(env, err)),
            ));
        }
        // `Option<Term>` decodes the atom `nil` as a stated term.
        let law = law_term
            .filter(|term| *term != rustler::types::atom::nil().to_term(env))
            .map(decode_law)
            .transpose()?;
        laws.push(law);
        trajectories.push(traj);
    }
    let results = if parallel {
        constellation_seasons_parallel(
            &laws,
            |i| SharedTrajectory {
                trajectory: &trajectories[i],
            },
            start_s,
            end_s,
            &options,
        )
    } else {
        constellation_seasons_serial(
            &laws,
            |i| SharedTrajectory {
                trajectory: &trajectories[i],
            },
            start_s,
            end_s,
            &options,
        )
    };
    let encoded: Vec<Term<'a>> = results
        .into_iter()
        .map(|res| {
            encode_result(
                env,
                res.map(|s| encode_satellite_seasons(env, s))
                    .map_err(|err| encode_season_error(env, err)),
            )
        })
        .collect();
    Ok((atoms::ok(), encoded).encode(env))
}

#[rustler::nif(schedule = "DirtyCpu")]
fn eclipse_season_constellation_serial<'a>(
    env: Env<'a>,
    entries: Vec<(Option<Term<'a>>, Trajectory)>,
    start_s: f64,
    end_s: f64,
    options: SeasonOptionsTerm<'a>,
) -> NifResult<Term<'a>> {
    run_constellation_seasons(env, entries, start_s, end_s, options, false)
}

#[rustler::nif(schedule = "DirtyCpu")]
fn eclipse_season_constellation_parallel<'a>(
    env: Env<'a>,
    entries: Vec<(Option<Term<'a>>, Trajectory)>,
    start_s: f64,
    end_s: f64,
    options: SeasonOptionsTerm<'a>,
) -> NifResult<Term<'a>> {
    run_constellation_seasons(env, entries, start_s, end_s, options, true)
}

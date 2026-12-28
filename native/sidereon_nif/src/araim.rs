//! Rustler boundary for ARAIM snapshot integrity.
//!
//! This is tuple decoding and result encoding around `sidereon_core::araim`.
//! The core owns geometry validation, ISM validation, fault-mode enumeration,
//! and protection-level numerics.

use crate::callback::nif_with_functions;
use crate::ephemeris_source::with_ephemeris_source;
use rustler::{Encoder, Env, Error, NifResult, Term};
use sidereon_core::araim::{
    araim, araim_detailed, araim_with_algorithm, enumerate_fault_modes, AraimAlgorithm, AraimError,
    AraimGeometry, AraimRow, ConstellationIsm, FaultModeStatus, IntegrityAllocation, Ism,
    SatelliteIsm, SatelliteIsmModel,
};
use sidereon_core::astro::frames::transforms::geodetic_from_ecef_proj;
use sidereon_core::dop::ecef_to_enu_rotation;
use sidereon_core::geometry::line_of_sight_from_az_el_deg;
use sidereon_core::positioning::{EphemerisSource, LineOfSight};
use sidereon_core::{GnssSatelliteId, GnssSystem, Wgs84Geodetic};

pub(crate) type Vec3 = (f64, f64, f64);
pub(crate) type RowTerm = (String, Vec3, String, f64);
pub(crate) type ReceiverTerm = (f64, f64, f64);
pub(crate) type SatModelTerm = (f64, f64, Option<f64>, Option<f64>, f64, f64);
pub(crate) type ConstellationTerm = (String, f64, SatModelTerm);
pub(crate) type SatelliteTerm = (String, f64, f64, Option<f64>, Option<f64>, f64, f64);
type AllocationTerm = (f64, f64, f64, f64, f64, f64, (f64, usize));

mod atoms {
    rustler::atoms! {
        unsupported_constellation,
        ok,
        error,
        insufficient_geometry,
        unmonitorable_fault_mass,
        numerical_failure,
        invalid_ism,
        invalid_allocation,
        invalid_algorithm,
        infinity,
        conservative,
        maast_automatic,
        add_first_pass,
        monitored,
        unmonitorable,
        removed_in_allocation
    }
}

#[derive(Debug, Clone, rustler::NifMap)]
#[rustler(encode)]
struct AraimDetailedResultTerm {
    result: AraimResultTerm,
    mode_statuses: Vec<rustler::Atom>,
}

fn decode_algorithm(term: Term<'_>) -> Result<AraimAlgorithm, rustler::Atom> {
    let atom = term
        .decode::<rustler::Atom>()
        .map_err(|_| atoms::invalid_algorithm())?;
    if atom == atoms::conservative() {
        Ok(AraimAlgorithm::Conservative)
    } else if atom == atoms::maast_automatic() {
        Ok(AraimAlgorithm::MaastAutomatic)
    } else if atom == atoms::add_first_pass() {
        Ok(AraimAlgorithm::AddFirstPass)
    } else {
        Err(atoms::invalid_algorithm())
    }
}

fn encode_algorithm(algorithm: AraimAlgorithm) -> rustler::Atom {
    match algorithm {
        AraimAlgorithm::Conservative => atoms::conservative(),
        AraimAlgorithm::MaastAutomatic => atoms::maast_automatic(),
        AraimAlgorithm::AddFirstPass => atoms::add_first_pass(),
        _ => atoms::invalid_algorithm(),
    }
}

fn encode_mode_status(status: FaultModeStatus) -> rustler::Atom {
    match status {
        FaultModeStatus::Monitored => atoms::monitored(),
        FaultModeStatus::Unmonitorable => atoms::unmonitorable(),
        FaultModeStatus::RemovedInAllocation => atoms::removed_in_allocation(),
        _ => atoms::unmonitorable(),
    }
}

#[derive(Debug, Clone, rustler::NifMap)]
struct FaultModeTerm {
    excluded: Vec<String>,
    excluded_constellation: Option<String>,
    prior: f64,
    sigma_int_enu_m: Vec3,
    bias_enu_m: Vec3,
    threshold_enu_m: Vec3,
    monitorable: bool,
}

#[derive(Debug, Clone, rustler::NifMap)]
#[rustler(encode)]
struct AraimResultTerm {
    available: bool,
    hpl_m: ProtectionLevelTerm,
    vpl_m: ProtectionLevelTerm,
    sigma_acc_h_m: f64,
    sigma_acc_v_m: f64,
    emt_m: f64,
    fault_modes: Vec<FaultModeTerm>,
    p_unmonitored: f64,
    availability: bool,
}

#[derive(Debug, Clone)]
enum ProtectionLevelTerm {
    Finite(f64),
    Infinity,
}

impl Encoder for ProtectionLevelTerm {
    fn encode<'a>(&self, env: Env<'a>) -> Term<'a> {
        match self {
            Self::Finite(value) => value.encode(env),
            Self::Infinity => atoms::infinity().encode(env),
        }
    }
}

pub(crate) fn sat_id(token: &str) -> NifResult<GnssSatelliteId> {
    if token.len() < 2 {
        return Err(Error::Term(Box::new("invalid satellite id")));
    }
    let (system, prn) = token.split_at(1);
    let system = crate::sp3::system_from_letter(system)?;
    let prn: u8 = prn
        .parse()
        .map_err(|_| Error::Term(Box::new("invalid satellite prn")))?;
    GnssSatelliteId::new(system, prn).map_err(crate::errors::invalid_input)
}

pub(crate) fn system_from_term(system: &str) -> NifResult<GnssSystem> {
    crate::sp3::system_from_letter(system)
}

fn system_term(system: GnssSystem) -> String {
    system.letter().to_string()
}

pub(crate) fn decode_row(
    (id, (e_x, e_y, e_z), system, elevation_rad): RowTerm,
) -> NifResult<AraimRow> {
    Ok(AraimRow {
        id: sat_id(&id)?,
        line_of_sight: LineOfSight::new(e_x, e_y, e_z),
        system: system_from_term(&system)?,
        elevation_rad,
    })
}

pub(crate) fn decode_receiver(
    (lat_rad, lon_rad, height_m): ReceiverTerm,
) -> NifResult<Wgs84Geodetic> {
    Wgs84Geodetic::new(lat_rad, lon_rad, height_m).map_err(crate::errors::invalid_input)
}

#[rustler::nif]
fn araim_add_v3_0<'a>(
    env: Env<'a>,
    system: String,
    elevation: f64,
    ura: f64,
    ure: f64,
    bias: f64,
    p_sat: f64,
) -> NifResult<Term<'a>> {
    let system = system_from_term(&system)?;
    Ok(
        match SatelliteIsmModel::add_v3_0(system, elevation, ura, ure, bias, p_sat) {
            // The square of a large sigma overflows; the terms are unusable then.
            Ok(m)
                if [m.effective_sigma_int_m, m.effective_sigma_acc_m]
                    .into_iter()
                    .flatten()
                    .any(|sigma| !sigma.is_finite()) =>
            {
                (
                    atoms::error(),
                    error_term(env, AraimError::NumericalFailure),
                )
                    .encode(env)
            }
            Ok(m) => (
                atoms::ok(),
                (
                    m.sigma_ura_m,
                    m.sigma_ure_m,
                    m.effective_sigma_int_m,
                    m.effective_sigma_acc_m,
                    m.b_nom_m,
                    m.p_sat,
                ),
            )
                .encode(env),
            Err(e) => (atoms::error(), error_term(env, e)).encode(env),
        },
    )
}

fn decode_model(
    (
        sigma_ura_m,
        sigma_ure_m,
        effective_sigma_int_m,
        effective_sigma_acc_m,
        b_nom_m,
        p_sat,
    ): SatModelTerm,
) -> NifResult<SatelliteIsmModel> {
    match (effective_sigma_int_m, effective_sigma_acc_m) {
        (Some(sigma_int), Some(sigma_acc)) => Ok(SatelliteIsmModel::new_with_effective_sigmas(
            sigma_ura_m,
            sigma_ure_m,
            b_nom_m,
            p_sat,
            sigma_int,
            sigma_acc,
        )),
        (None, None) => Ok(SatelliteIsmModel::new(
            sigma_ura_m,
            sigma_ure_m,
            b_nom_m,
            p_sat,
        )),
        _ => Err(Error::Term(Box::new(
            "effective ARAIM sigmas must be supplied as a pair",
        ))),
    }
}

pub(crate) fn decode_constellation(
    (system, p_const, default_sat): ConstellationTerm,
) -> NifResult<ConstellationIsm> {
    Ok(ConstellationIsm::new(
        system_from_term(&system)?,
        p_const,
        decode_model(default_sat)?,
    ))
}

pub(crate) fn decode_satellite(
    (
        id,
        sigma_ura_m,
        sigma_ure_m,
        effective_sigma_int_m,
        effective_sigma_acc_m,
        b_nom_m,
        p_sat,
    ): SatelliteTerm,
) -> NifResult<SatelliteIsm> {
    let id = sat_id(&id)?;
    match (effective_sigma_int_m, effective_sigma_acc_m) {
        (Some(sigma_int), Some(sigma_acc)) => Ok(SatelliteIsm::new_with_effective_sigmas(
            id,
            sigma_ura_m,
            sigma_ure_m,
            b_nom_m,
            p_sat,
            sigma_int,
            sigma_acc,
        )),
        (None, None) => Ok(SatelliteIsm::new(
            id,
            sigma_ura_m,
            sigma_ure_m,
            b_nom_m,
            p_sat,
        )),
        _ => Err(Error::Term(Box::new(
            "effective ARAIM sigmas must be supplied as a pair",
        ))),
    }
}

fn decode_allocation(
    (
        phmi_total,
        phmi_vert,
        phmi_hor,
        pfa_vert,
        pfa_hor,
        p_threshold_unmonitored,
        (p_emt, max_fault_order),
    ): AllocationTerm,
) -> IntegrityAllocation {
    IntegrityAllocation {
        phmi_total,
        phmi_vert,
        phmi_hor,
        pfa_vert,
        pfa_hor,
        p_threshold_unmonitored,
        p_emt,
        max_fault_order,
    }
}

fn allocation_term(allocation: IntegrityAllocation) -> AllocationTerm {
    (
        allocation.phmi_total,
        allocation.phmi_vert,
        allocation.phmi_hor,
        allocation.pfa_vert,
        allocation.pfa_hor,
        allocation.p_threshold_unmonitored,
        (allocation.p_emt, allocation.max_fault_order),
    )
}

fn error_term<'a>(env: Env<'a>, err: AraimError) -> Term<'a> {
    let atom = match err {
        AraimError::UnsupportedConstellation(system) => {
            return (
                atoms::unsupported_constellation(),
                system.letter().to_string(),
            )
                .encode(env)
        }
        AraimError::InsufficientGeometry => atoms::insufficient_geometry(),
        AraimError::UnmonitorableFaultMass => atoms::unmonitorable_fault_mass(),
        AraimError::NumericalFailure => atoms::numerical_failure(),
        AraimError::InvalidIsm => atoms::invalid_ism(),
        AraimError::InvalidAllocation => atoms::invalid_allocation(),
        AraimError::Ut1OutsideCoverage(reason) => {
            return crate::errors::ut1_outside_coverage_term(env, reason);
        }
    };
    atom.encode(env)
}

fn vec3(values: [f64; 3]) -> Vec3 {
    (
        nif_float(values[0]),
        nif_float(values[1]),
        nif_float(values[2]),
    )
}

fn nif_float(value: f64) -> f64 {
    if value.is_finite() {
        value
    } else {
        f64::MAX
    }
}

fn protection_level_term(value: f64) -> ProtectionLevelTerm {
    if value == f64::INFINITY {
        ProtectionLevelTerm::Infinity
    } else {
        ProtectionLevelTerm::Finite(value)
    }
}

fn result_term(result: sidereon_core::araim::AraimResult) -> AraimResultTerm {
    AraimResultTerm {
        available: result.available,
        hpl_m: protection_level_term(result.hpl_m),
        vpl_m: protection_level_term(result.vpl_m),
        sigma_acc_h_m: nif_float(result.sigma_acc_h_m),
        sigma_acc_v_m: nif_float(result.sigma_acc_v_m),
        emt_m: nif_float(result.emt_m),
        fault_modes: result
            .fault_modes
            .into_iter()
            .map(|mode| FaultModeTerm {
                excluded: mode.excluded.into_iter().map(|id| id.to_string()).collect(),
                excluded_constellation: mode.excluded_constellation.map(system_term),
                prior: mode.prior,
                sigma_int_enu_m: vec3(mode.sigma_int_enu_m),
                bias_enu_m: vec3(mode.bias_enu_m),
                threshold_enu_m: vec3(mode.threshold_enu_m),
                monitorable: mode.monitorable,
            })
            .collect(),
        p_unmonitored: result.p_unmonitored,
        availability: result.available,
    }
}

/// Return the core LPV-200 integrity allocation fields.
#[rustler::nif]
fn araim_lpv_200_allocation() -> AllocationTerm {
    allocation_term(IntegrityAllocation::lpv_200())
}

/// Convert receiver-relative azimuth and elevation to an ECEF LOS vector.
#[rustler::nif]
fn araim_line_of_sight_from_az_el_deg(
    azimuth_deg: f64,
    elevation_deg: f64,
    receiver: ReceiverTerm,
) -> NifResult<Vec3> {
    let los = line_of_sight_from_az_el_deg(azimuth_deg, elevation_deg, decode_receiver(receiver)?)
        .map_err(crate::errors::invalid_input)?;
    Ok((los.e_x, los.e_y, los.e_z))
}

fn decode_snapshot(
    rows: Vec<RowTerm>,
    receiver: ReceiverTerm,
    clock_systems: Vec<String>,
    constellations: Vec<ConstellationTerm>,
    satellites: Vec<SatelliteTerm>,
) -> NifResult<(AraimGeometry, Ism)> {
    let geometry = AraimGeometry {
        rows: rows.into_iter().map(decode_row).collect::<NifResult<_>>()?,
        receiver: decode_receiver(receiver)?,
        clock_systems: clock_systems
            .iter()
            .map(|system| system_from_term(system))
            .collect::<NifResult<_>>()?,
        // A geometry the caller supplies was formed without reading UT1.
        ut1_degraded: None,
    };
    let ism = Ism::new(
        constellations
            .into_iter()
            .map(decode_constellation)
            .collect::<NifResult<_>>()?,
        satellites
            .into_iter()
            .map(decode_satellite)
            .collect::<NifResult<_>>()?,
    );
    Ok((geometry, ism))
}

/// Run ARAIM for a caller-supplied snapshot geometry and ISM.
#[rustler::nif(schedule = "DirtyCpu")]
fn araim_solve<'a>(
    env: Env<'a>,
    rows: Vec<RowTerm>,
    receiver: ReceiverTerm,
    clock_systems: Vec<String>,
    constellations: Vec<ConstellationTerm>,
    satellites: Vec<SatelliteTerm>,
    allocation: AllocationTerm,
) -> NifResult<Term<'a>> {
    let (geometry, ism) =
        decode_snapshot(rows, receiver, clock_systems, constellations, satellites)?;
    Ok(
        match araim(&geometry, &ism, &decode_allocation(allocation)) {
            Ok(result) => (atoms::ok(), result_term(result)).encode(env),
            Err(err) => (atoms::error(), error_term(env, err)).encode(env),
        },
    )
}

/// The satellites that a position solve used, seen from its position: the rows that
/// `AraimGeometry::from_receiver_solution` forms, from the parts of a solution that a
/// caller holds.
pub(crate) fn geometry_of_solution(
    source: &(impl EphemerisSource + ?Sized),
    position_m: [f64; 3],
    receiver: Option<Wgs84Geodetic>,
    clock_systems: Vec<GnssSystem>,
    used_sats: &[GnssSatelliteId],
    t_j2000_s: f64,
) -> Result<AraimGeometry, AraimError> {
    let insufficient = AraimError::InsufficientGeometry;
    let receiver = match receiver {
        Some(receiver) => receiver,
        None => {
            let [lon_deg, lat_deg, height_m] =
                geodetic_from_ecef_proj(position_m[0], position_m[1], position_m[2])
                    .map_err(|_| insufficient)?;
            Wgs84Geodetic::new(lat_deg.to_radians(), lon_deg.to_radians(), height_m)
                .map_err(|_| insufficient)?
        }
    };
    let repeated = clock_systems
        .iter()
        .enumerate()
        .any(|(index, system)| clock_systems[..index].contains(system));
    if !t_j2000_s.is_finite()
        || clock_systems.is_empty()
        || repeated
        || used_sats.len() < 3 + clock_systems.len()
    {
        return Err(insufficient);
    }
    let up = ecef_to_enu_rotation(receiver.lat_rad, receiver.lon_rad)[2];
    let mut ut1_degraded = None;
    let rows = used_sats
        .iter()
        .map(|&id| {
            let state = match source.try_position_clock_at_j2000_s(id, t_j2000_s) {
                Ok(Some(state)) => state,
                Err(sidereon_core::Error::Ut1OutsideCoverage(reason)) => {
                    return Err(AraimError::Ut1OutsideCoverage(reason))
                }
                Ok(None) | Err(_) => return Err(insufficient),
            };
            ut1_degraded = ut1_degraded.or(state.degraded);
            let (satellite_m, _) = state.value;
            let [dx, dy, dz] = std::array::from_fn(|axis| satellite_m[axis] - position_m[axis]);
            let range_m = (dx * dx + dy * dy + dz * dz).sqrt();
            if !range_m.is_finite() || range_m <= 0.0 {
                return Err(insufficient);
            }
            let line_of_sight = LineOfSight::new(dx / range_m, dy / range_m, dz / range_m);
            let sine =
                up[0] * line_of_sight.e_x + up[1] * line_of_sight.e_y + up[2] * line_of_sight.e_z;
            let elevation_rad = libm::asin(sine.clamp(-1.0, 1.0));
            if !elevation_rad.is_finite() {
                return Err(insufficient);
            }
            Ok(AraimRow {
                id,
                line_of_sight,
                system: id.system,
                elevation_rad,
            })
        })
        .collect::<Result<Vec<_>, _>>()?;
    Ok(AraimGeometry {
        rows,
        receiver,
        clock_systems,
        ut1_degraded,
    })
}

fn araim_geometry_from_solution<'a>(
    env: Env<'a>,
    source: Term<'a>,
    position_m: Vec3,
    receiver: Option<ReceiverTerm>,
    clock_systems: Vec<String>,
    used_sats: Vec<String>,
    t_j2000_s: f64,
) -> NifResult<Term<'a>> {
    let receiver = receiver.map(decode_receiver).transpose()?;
    let clock_systems = clock_systems
        .iter()
        .map(|system| system_from_term(system))
        .collect::<NifResult<_>>()?;
    let used_sats = used_sats
        .iter()
        .map(|id| sat_id(id))
        .collect::<NifResult<Vec<_>>>()?;
    let geometry = with_ephemeris_source(source, |source| {
        Ok(geometry_of_solution(
            source,
            [position_m.0, position_m.1, position_m.2],
            receiver,
            clock_systems,
            &used_sats,
            t_j2000_s,
        ))
    })?;
    Ok(match geometry {
        Ok(geometry) => {
            let rows: Vec<RowTerm> = geometry
                .rows
                .iter()
                .map(|row| {
                    let los = row.line_of_sight;
                    let id = row.id.to_string();
                    (
                        id,
                        (los.e_x, los.e_y, los.e_z),
                        system_term(row.system),
                        row.elevation_rad,
                    )
                })
                .collect();
            let receiver = geometry.receiver;
            (
                atoms::ok(),
                (
                    rows,
                    (receiver.lat_rad, receiver.lon_rad, receiver.height_m),
                ),
            )
                .encode(env)
        }
        Err(error) => (atoms::error(), error_term(env, error)).encode(env),
    })
}

nif_with_functions!(araim_geometry_from_solution(
    source,
    position_m,
    receiver,
    clock_systems,
    used_sats,
    t_j2000_s
));

/// The fault hypotheses of a geometry with their priors, without a solve.
#[rustler::nif(schedule = "DirtyCpu")]
fn araim_fault_modes<'a>(
    env: Env<'a>,
    rows: Vec<RowTerm>,
    receiver: ReceiverTerm,
    clock_systems: Vec<String>,
    constellations: Vec<ConstellationTerm>,
    satellites: Vec<SatelliteTerm>,
    allocation: AllocationTerm,
) -> NifResult<Term<'a>> {
    let (geometry, ism) =
        decode_snapshot(rows, receiver, clock_systems, constellations, satellites)?;
    Ok(
        match enumerate_fault_modes(&geometry, &ism, &decode_allocation(allocation)) {
            Ok(modes) => {
                let modes: Vec<(Vec<String>, Option<String>, f64)> = modes
                    .into_iter()
                    .map(|mode| {
                        (
                            mode.excluded.iter().map(ToString::to_string).collect(),
                            mode.excluded_constellation.map(system_term),
                            mode.prior,
                        )
                    })
                    .collect();
                (atoms::ok(), modes).encode(env)
            }
            Err(err) => (atoms::error(), error_term(env, err)).encode(env),
        },
    )
}

#[rustler::nif]
fn araim_algorithm_default() -> rustler::Atom {
    encode_algorithm(AraimAlgorithm::default())
}

#[rustler::nif(schedule = "DirtyCpu")]
#[allow(clippy::too_many_arguments)]
fn araim_solve_with_algorithm<'a>(
    env: Env<'a>,
    rows: Vec<RowTerm>,
    receiver: ReceiverTerm,
    clock_systems: Vec<String>,
    constellations: Vec<ConstellationTerm>,
    satellites: Vec<SatelliteTerm>,
    allocation: AllocationTerm,
    algorithm: Term<'a>,
) -> NifResult<Term<'a>> {
    let algorithm = match decode_algorithm(algorithm) {
        Ok(value) => value,
        Err(err) => return Ok((atoms::error(), err).encode(env)),
    };
    let (geometry, ism) =
        decode_snapshot(rows, receiver, clock_systems, constellations, satellites)?;
    Ok(
        match araim_with_algorithm(&geometry, &ism, &decode_allocation(allocation), algorithm) {
            Ok(result) => (atoms::ok(), result_term(result)).encode(env),
            Err(err) => (atoms::error(), error_term(env, err)).encode(env),
        },
    )
}

#[rustler::nif(schedule = "DirtyCpu")]
#[allow(clippy::too_many_arguments)]
fn araim_solve_detailed<'a>(
    env: Env<'a>,
    rows: Vec<RowTerm>,
    receiver: ReceiverTerm,
    clock_systems: Vec<String>,
    constellations: Vec<ConstellationTerm>,
    satellites: Vec<SatelliteTerm>,
    allocation: AllocationTerm,
    algorithm: Term<'a>,
) -> NifResult<Term<'a>> {
    let algorithm = match decode_algorithm(algorithm) {
        Ok(value) => value,
        Err(err) => return Ok((atoms::error(), err).encode(env)),
    };
    let (geometry, ism) =
        decode_snapshot(rows, receiver, clock_systems, constellations, satellites)?;
    Ok(
        match araim_detailed(&geometry, &ism, &decode_allocation(allocation), algorithm) {
            Ok(detailed) => (
                atoms::ok(),
                AraimDetailedResultTerm {
                    result: result_term(detailed.result),
                    mode_statuses: detailed
                        .mode_statuses
                        .into_iter()
                        .map(encode_mode_status)
                        .collect(),
                },
            )
                .encode(env),
            Err(err) => (atoms::error(), error_term(env, err)).encode(env),
        },
    )
}

#[cfg(test)]
mod tests {
    use super::*;
    use sidereon_core::ephemeris::BroadcastEphemeris;
    use sidereon_core::positioning::{
        solve, spp_inputs_from_rinex_obs, Corrections, RinexSppOptions,
    };
    use sidereon_core::rinex::observations::{ObservationFile, SignalPolicy};

    fn bits(geometry: &AraimGeometry) -> Vec<(GnssSatelliteId, GnssSystem, [u64; 4])> {
        geometry
            .rows
            .iter()
            .map(|row| {
                let los = row.line_of_sight;
                (
                    row.id,
                    row.system,
                    [los.e_x, los.e_y, los.e_z, row.elevation_rad].map(f64::to_bits),
                )
            })
            .collect()
    }

    /// The parts of a solution give the bits that the solution itself gives.
    #[test]
    fn the_rows_of_a_solution_are_those_of_the_engine() {
        let obs = ObservationFile::parse(include_str!(
            "../../../test/fixtures/obs/ESBC00DNK_R_20201770000_01D_30S_MO_trim.rnx"
        ))
        .unwrap();
        let source = BroadcastEphemeris::from_nav(include_str!(
            "../../../test/fixtures/nav/ESBC00DNK_R_20201770000_01D_MN.rnx"
        ))
        .unwrap();
        let policy = SignalPolicy::default_for(obs.header().version).unwrap();
        let options = RinexSppOptions::new(policy).with_corrections(Corrections::IONO_TROPO);
        let epochs = spp_inputs_from_rinex_obs(&obs, &source, &options).unwrap();
        let mut compared = 0;
        for epoch in &epochs {
            for with_geodetic in [true, false] {
                let solution = solve(&source, &epoch.inputs, with_geodetic).unwrap();
                let t_j2000_s = epoch.inputs.t_rx_j2000_s;
                let engine =
                    AraimGeometry::from_receiver_solution(&solution, &source, t_j2000_s).unwrap();
                let own = geometry_of_solution(
                    &source,
                    solution.position.as_array(),
                    solution.geodetic,
                    engine.clock_systems.clone(),
                    &solution.used_sats,
                    t_j2000_s,
                )
                .unwrap();
                assert_eq!(bits(&own), bits(&engine));
                assert_eq!(own.receiver, engine.receiver);
                assert_eq!(own.clock_systems, engine.clock_systems);
                compared += own.rows.len();
            }
        }
        assert!(compared > 0);
    }
}

use crate::narrow::Int;
use crate::time::RtklibEpochResource;
use rustler::{Encoder, Env, Error, NifMap, NifResult, NifUnitEnum, ResourceArc, Term};
use sidereon_core::rtk_filter::{
    self, RelposAmbiguityMode, RelposEpoch, RelposError, RelposGlonassAmbiguityMode, RelposMode,
    RelposObservation, RelposOptions, RelposReceiver, RelposRoverFix, RelposStatus, RtklibRelpos,
};
use sidereon_core::GnssSystem;

type Vec3 = (f64, f64, f64);
type Antenna = (Vec3, Vec3, Vec3);

rustler::atoms! {
    ok, error, invalid_options, unknown_satellite, observation_order,
    rover_angles, non_finite_observation, non_finite_rover_fix, non_finite_state,
    relpos_error, invalid_epoch
}

macro_rules! selector {
    ($name:ident, $source:ident, $($variant:ident),+) => {
        #[derive(NifUnitEnum)]
        enum $name { $($variant),+ }

        impl From<$name> for $source {
            fn from(value: $name) -> Self {
                match value { $($name::$variant => Self::$variant),+ }
            }
        }

        impl From<$source> for $name {
            fn from(value: $source) -> Self {
                match value {
                    $($source::$variant => Self::$variant,)+
                    _ => unreachable!("unsupported relative positioning selector"),
                }
            }
        }
    };
}

selector!(Mode, RelposMode, Kinematic, Static);
selector!(
    AmbiguityMode,
    RelposAmbiguityMode,
    Off,
    Continuous,
    Instantaneous,
    FixAndHold
);
selector!(
    GlonassMode,
    RelposGlonassAmbiguityMode,
    Off,
    On,
    Autocal,
    FixAndHold
);
selector!(Receiver, RelposReceiver, Rover, Base);
selector!(
    Status,
    RelposStatus,
    None,
    Fixed,
    Float,
    Differential,
    Single
);

fn system(letter: &str) -> Option<GnssSystem> {
    match letter.as_bytes() {
        [byte] => GnssSystem::from_letter(char::from(*byte)),
        _ => None,
    }
}

#[rustler::nif]
fn rtklib_maxsat() -> usize {
    rtk_filter::RTKLIB_MAXSAT
}

#[rustler::nif]
fn rtklib_satellite_number(letter: String, Int(prn): Int<u16>) -> Option<usize> {
    rtk_filter::rtklib_satellite_number(system(&letter)?, prn)
}

#[rustler::nif]
fn rtklib_satellite_system(sat: usize) -> Option<(String, u16)> {
    let (system, prn) = rtk_filter::rtklib_satellite_system(sat)?;
    Some((system.letter().to_string(), prn))
}

#[rustler::nif]
fn relpos_status_code(status: Status) -> u8 {
    RelposStatus::from(status).rtklib_code()
}

#[rustler::nif]
fn relpos_status_from_code(Int(code): Int<u8>) -> Option<Status> {
    RelposStatus::from_rtklib_code(code).map(Into::into)
}

#[derive(NifMap)]
struct Options {
    dynamics: bool,
    frequencies: usize,
    elevation_mask_rad: f64,
    beidou_ambiguities: bool,
    ambiguity_filter: bool,
    max_outage: u32,
    min_lock: i32,
    min_fix_satellites: i32,
    min_hold_satellites: i32,
    min_drop_satellites: i32,
    min_fix: i32,
    phase_error_m: f64,
    phase_error_elevation_m: f64,
    phase_error_baseline_m: f64,
    satellite_clock_stability: f64,
    initial_bias_std_cycles: f64,
    bias_process_noise: f64,
    ratio_threshold: f64,
    max_position_variance_m2: f64,
    min_ratio_threshold: f64,
    max_ratio_threshold: f64,
    ambiguity_elevation_mask_rad: f64,
    hold_elevation_mask_rad: f64,
    slip_threshold_m: f64,
    hold_variance_cycles2: f64,
    max_age_s: f64,
    iterations: usize,
    solid_earth_tide: bool,
    hydrostatic_troposphere: bool,
    mode: Mode,
    ambiguity_mode: AmbiguityMode,
    glonass_ambiguity_mode: GlonassMode,
    systems: Vec<String>,
    code_phase_ratio: Vec3,
    max_innovation_m: (f64, f64),
    base_ecef_m: Vec3,
    antenna_offset_enu_m: (Antenna, Antenna),
    antenna_delta_enu_m: (Vec3, Vec3),
}

impl From<RelposOptions> for Options {
    fn from(o: RelposOptions) -> Self {
        Self {
            dynamics: o.dynamics,
            frequencies: o.frequencies,
            elevation_mask_rad: o.elevation_mask_rad,
            beidou_ambiguities: o.beidou_ambiguities,
            ambiguity_filter: o.ambiguity_filter,
            max_outage: o.max_outage,
            min_lock: o.min_lock,
            min_fix_satellites: o.min_fix_satellites,
            min_hold_satellites: o.min_hold_satellites,
            min_drop_satellites: o.min_drop_satellites,
            min_fix: o.min_fix,
            phase_error_m: o.phase_error_m,
            phase_error_elevation_m: o.phase_error_elevation_m,
            phase_error_baseline_m: o.phase_error_baseline_m,
            satellite_clock_stability: o.satellite_clock_stability,
            initial_bias_std_cycles: o.initial_bias_std_cycles,
            bias_process_noise: o.bias_process_noise,
            ratio_threshold: o.ratio_threshold,
            max_position_variance_m2: o.max_position_variance_m2,
            min_ratio_threshold: o.min_ratio_threshold,
            max_ratio_threshold: o.max_ratio_threshold,
            ambiguity_elevation_mask_rad: o.ambiguity_elevation_mask_rad,
            hold_elevation_mask_rad: o.hold_elevation_mask_rad,
            slip_threshold_m: o.slip_threshold_m,
            hold_variance_cycles2: o.hold_variance_cycles2,
            max_age_s: o.max_age_s,
            iterations: o.iterations,
            solid_earth_tide: o.solid_earth_tide,
            hydrostatic_troposphere: o.hydrostatic_troposphere,
            mode: o.mode.into(),
            ambiguity_mode: o.ambiguity_mode.into(),
            glonass_ambiguity_mode: o.glonass_ambiguity_mode.into(),
            systems: o.systems.iter().map(|s| s.letter().to_string()).collect(),
            code_phase_ratio: o.code_phase_ratio.into(),
            max_innovation_m: o.max_innovation_m.into(),
            base_ecef_m: o.base_ecef_m.into(),
            antenna_offset_enu_m: o
                .antenna_offset_enu_m
                .map(|a| Antenna::from(a.map(Vec3::from)))
                .into(),
            antenna_delta_enu_m: o.antenna_delta_enu_m.map(Vec3::from).into(),
        }
    }
}

impl TryFrom<Options> for RelposOptions {
    type Error = RelposError;

    fn try_from(o: Options) -> Result<Self, Self::Error> {
        let mut result = Self::default()
            .with_dynamics(o.dynamics)
            .with_frequencies(o.frequencies)
            .with_elevation_mask_rad(o.elevation_mask_rad)
            .with_beidou_ambiguities(o.beidou_ambiguities)
            .with_ambiguity_filter(o.ambiguity_filter)
            .with_max_outage(o.max_outage)
            .with_min_lock(o.min_lock)
            .with_min_fix_satellites(o.min_fix_satellites)
            .with_min_hold_satellites(o.min_hold_satellites)
            .with_min_drop_satellites(o.min_drop_satellites)
            .with_min_fix(o.min_fix)
            .with_phase_error_m(o.phase_error_m)
            .with_phase_error_elevation_m(o.phase_error_elevation_m)
            .with_phase_error_baseline_m(o.phase_error_baseline_m)
            .with_satellite_clock_stability(o.satellite_clock_stability)
            .with_initial_bias_std_cycles(o.initial_bias_std_cycles)
            .with_bias_process_noise(o.bias_process_noise)
            .with_ratio_threshold(o.ratio_threshold)
            .with_max_position_variance_m2(o.max_position_variance_m2)
            .with_min_ratio_threshold(o.min_ratio_threshold)
            .with_max_ratio_threshold(o.max_ratio_threshold)
            .with_ambiguity_elevation_mask_rad(o.ambiguity_elevation_mask_rad)
            .with_hold_elevation_mask_rad(o.hold_elevation_mask_rad)
            .with_slip_threshold_m(o.slip_threshold_m)
            .with_hold_variance_cycles2(o.hold_variance_cycles2)
            .with_max_age_s(o.max_age_s)
            .with_iterations(o.iterations)
            .with_solid_earth_tide(o.solid_earth_tide)
            .with_hydrostatic_troposphere(o.hydrostatic_troposphere)
            .with_mode(o.mode.into())
            .with_ambiguity_mode(o.ambiguity_mode.into())
            .with_glonass_ambiguity_mode(o.glonass_ambiguity_mode.into())
            .with_systems(
                o.systems
                    .iter()
                    .map(|s| system(s).ok_or(RelposError::InvalidOptions("systems")))
                    .collect::<Result<_, _>>()?,
            )
            .with_code_phase_ratio(o.code_phase_ratio.into())
            .with_max_innovation_m(o.max_innovation_m.into())
            .with_base_ecef_m(o.base_ecef_m.into());
        let (rover, base) = o.antenna_offset_enu_m;
        result.antenna_offset_enu_m = [rover, base].map(|(a, b, c)| [a.into(), b.into(), c.into()]);
        let (rover, base) = o.antenna_delta_enu_m;
        result.antenna_delta_enu_m = [rover.into(), base.into()];
        Ok(result)
    }
}

#[derive(NifMap)]
#[rustler(decode)]
struct Observation {
    system: String,
    prn: u32,
    receiver: Receiver,
    time: ResourceArc<RtklibEpochResource>,
    codes: (u32, u32, u32),
    lli: (u32, u32, u32),
    frequency_hz: Vec3,
    carrier_phase_cycles: Vec3,
    pseudorange_m: Vec3,
    satellite_position_m: Vec3,
    satellite_clock_s: f64,
    ephemeris_variance_m2: f64,
    satellite_health: i32,
}

// Decode to full unsigned words before narrowing. A truncated PRN can
// identify another satellite and a truncated LLI can hide a cycle slip.
fn carrier_bytes((a, b, c): (u32, u32, u32)) -> NifResult<[u8; 3]> {
    let byte = |value| u8::try_from(value).map_err(|_| Error::BadArg);
    Ok([byte(a)?, byte(b)?, byte(c)?])
}

impl TryFrom<Observation> for RelposObservation {
    type Error = Error;

    fn try_from(o: Observation) -> NifResult<Self> {
        let mut obs = Self::new(
            system(&o.system).ok_or(Error::BadArg)?,
            o.prn.try_into().map_err(|_| Error::BadArg)?,
            o.receiver.into(),
            o.time.epoch,
        );
        obs.codes = carrier_bytes(o.codes)?;
        obs.lli = carrier_bytes(o.lli)?;
        obs.frequency_hz = o.frequency_hz.into();
        obs.carrier_phase_cycles = o.carrier_phase_cycles.into();
        obs.pseudorange_m = o.pseudorange_m.into();
        obs.satellite_position_m = o.satellite_position_m.into();
        obs.satellite_clock_s = o.satellite_clock_s;
        obs.ephemeris_variance_m2 = o.ephemeris_variance_m2;
        obs.satellite_health = o.satellite_health;
        Ok(obs)
    }
}

#[derive(NifMap)]
#[rustler(decode)]
struct RoverFix {
    solved: bool,
    time: ResourceArc<RtklibEpochResource>,
    ecef_m: Vec3,
    status: Status,
    satellites: u32,
    ratio: f64,
    azimuth_elevation_rad: Vec<(f64, f64)>,
}

impl TryFrom<RoverFix> for RelposRoverFix {
    type Error = Error;

    fn try_from(f: RoverFix) -> NifResult<Self> {
        let mut fix = Self::new(f.solved, f.time.epoch, f.ecef_m.into());
        fix.status = f.status.into();
        fix.satellites = f.satellites.try_into().map_err(|_| Error::BadArg)?;
        fix.ratio = f.ratio as f32;
        fix.azimuth_elevation_rad = f
            .azimuth_elevation_rad
            .into_iter()
            .map(Into::into)
            .collect();
        Ok(fix)
    }
}

struct Filter(RtklibRelpos);

#[rustler::resource_impl]
impl rustler::Resource for Filter {}

fn failure(env: Env<'_>, err: RelposError) -> Term<'_> {
    let reason = match err {
        RelposError::InvalidOptions(field) => (invalid_options(), field).encode(env),
        RelposError::UnknownSatellite { system, prn } => {
            (unknown_satellite(), system.letter().to_string(), prn).encode(env)
        }
        RelposError::ObservationOrder => observation_order().encode(env),
        RelposError::RoverAngles { expected, found } => {
            (rover_angles(), expected, found).encode(env)
        }
        RelposError::NonFiniteObservation {
            system,
            prn,
            receiver,
        } => (
            non_finite_observation(),
            system.letter().to_string(),
            prn,
            Receiver::from(receiver),
        )
            .encode(env),
        RelposError::NonFiniteRoverFix => non_finite_rover_fix().encode(env),
        RelposError::NonFiniteState => non_finite_state().encode(env),
        _ => (relpos_error(), err.to_string()).encode(env),
    };
    (error(), reason).encode(env)
}

#[rustler::nif]
fn relpos_defaults() -> Options {
    RelposOptions::default().into()
}

#[rustler::nif(schedule = "DirtyCpu")]
fn relpos_new<'a>(env: Env<'a>, options: Term<'a>) -> Term<'a> {
    let Ok(options) = options.decode::<Options>() else {
        return failure(env, RelposError::InvalidOptions("options"));
    };
    match RelposOptions::try_from(options).and_then(RtklibRelpos::new) {
        Ok(filter) => (ok(), ResourceArc::new(Filter(filter))).encode(env),
        Err(err) => failure(env, err),
    }
}

fn decode_epoch(observations: Term<'_>, fix: Term<'_>) -> NifResult<RelposEpoch> {
    let rows = observations
        .decode::<Vec<Observation>>()?
        .into_iter()
        .map(RelposObservation::try_from)
        .collect::<NifResult<_>>()?;
    Ok(RelposEpoch::new(
        rows,
        fix.decode::<RoverFix>()?.try_into()?,
    ))
}

#[rustler::nif(schedule = "DirtyCpu")]
fn relpos_update<'a>(
    env: Env<'a>,
    filter: ResourceArc<Filter>,
    observations: Term<'a>,
    fix: Term<'a>,
) -> Term<'a> {
    let Ok(epoch) = decode_epoch(observations, fix) else {
        return (error(), invalid_epoch()).encode(env);
    };
    let mut next = filter.0.clone();
    match next.update(&epoch) {
        Ok(solved) => (ok(), ResourceArc::new(Filter(next)), solved).encode(env),
        Err(err) => failure(env, err),
    }
}

#[rustler::nif]
fn relpos_valid_satellite(filter: ResourceArc<Filter>, satellite: usize, frequency: usize) -> bool {
    filter.0.valid_satellite(satellite, frequency)
}

#[rustler::nif(schedule = "DirtyCpu")]
fn relpos_state(filter: ResourceArc<Filter>) -> Vec<f64> {
    filter.0.state().to_vec()
}

#[rustler::nif(schedule = "DirtyCpu")]
fn relpos_covariance(filter: ResourceArc<Filter>) -> Vec<f64> {
    filter.0.covariance().to_vec()
}

#[rustler::nif(schedule = "DirtyCpu")]
fn relpos_fixed_state(filter: ResourceArc<Filter>) -> Vec<f64> {
    filter.0.fixed_state().to_vec()
}

#[rustler::nif(schedule = "DirtyCpu")]
fn relpos_fixed_covariance(filter: ResourceArc<Filter>) -> Vec<f64> {
    filter.0.fixed_covariance().to_vec()
}

#[rustler::nif]
fn relpos_position_ecef_m(filter: ResourceArc<Filter>) -> Vec3 {
    filter.0.position_ecef_m().into()
}

#[rustler::nif]
fn relpos_base_ecef_m(filter: ResourceArc<Filter>) -> Vec3 {
    filter.0.base_ecef_m().into()
}

#[rustler::nif]
fn relpos_status(filter: ResourceArc<Filter>) -> Status {
    filter.0.status().into()
}

#[rustler::nif]
fn relpos_satellites(filter: ResourceArc<Filter>) -> u8 {
    filter.0.satellites()
}

#[rustler::nif]
fn relpos_ratio(filter: ResourceArc<Filter>) -> f64 {
    filter.0.ratio().into()
}

#[rustler::nif]
fn relpos_fix_count(filter: ResourceArc<Filter>) -> i32 {
    filter.0.fix_count()
}

#[rustler::nif]
fn relpos_relative_epochs(filter: ResourceArc<Filter>) -> u64 {
    filter.0.relative_epochs()
}

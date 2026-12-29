//! Rustler boundary for what an SP3 product states beside its positions: the header, the
//! comments, the records with a clock alone and the epochs of each satellite.

use crate::narrow::Int;
use rustler::{Encoder, Env, NifMap, NifUnitEnum, ResourceArc, Term};
use sidereon_core::ephemeris::{
    sp3_ecef_state_to_eci, Sp3ChannelCoverage, Sp3ClockRecord, Sp3DataType, Sp3Version,
};
use sidereon_core::GnssSatelliteId;

use crate::earth_orientation::{frame_error, EarthOrientationResource};
use crate::errors::encode_result;
use crate::precise_samples::{decode_state_sample, epoch_fields, EpochTerm, StateSampleTerm};
use crate::sp3::{encode_sp3_error, system_from_letter, Sp3Resource};
use crate::{vector_tuple, Vec3};

rustler::atoms! { ok }

#[derive(NifUnitEnum)]
enum VersionTerm {
    A,
    B,
    C,
    D,
}

#[derive(NifUnitEnum)]
enum DataTypeTerm {
    Position,
    Velocity,
}

#[derive(NifMap)]
#[rustler(encode)]
struct HeaderTerm {
    version: VersionTerm,
    data_type: DataTypeTerm,
    num_epochs: u64,
    data_used: Option<String>,
    coordinate_system: String,
    orbit_type: String,
    agency: String,
    gnss_week: u32,
    seconds_of_week: f64,
    epoch_interval_s: f64,
    mjd: u32,
    mjd_fraction: f64,
    file_type: Option<String>,
    time_system: &'static str,
    time_scale: &'static str,
    pos_vel_base: Option<f64>,
    clock_rate_base: Option<f64>,
    satellites: Vec<String>,
    satellite_accuracy_codes: Vec<u16>,
}

/// The header of a product.
#[rustler::nif]
fn sp3_header(handle: ResourceArc<Sp3Resource>) -> HeaderTerm {
    let header = &handle.sp3.header;
    HeaderTerm {
        version: match header.version {
            Sp3Version::A => VersionTerm::A,
            Sp3Version::B => VersionTerm::B,
            Sp3Version::C => VersionTerm::C,
            Sp3Version::D => VersionTerm::D,
        },
        data_type: match header.data_type {
            Sp3DataType::Position => DataTypeTerm::Position,
            Sp3DataType::Velocity => DataTypeTerm::Velocity,
        },
        num_epochs: header.num_epochs,
        data_used: header.data_used.clone(),
        coordinate_system: header.coordinate_system.clone(),
        orbit_type: header.orbit_type.clone(),
        agency: header.agency.clone(),
        gnss_week: header.gnss_week,
        seconds_of_week: header.seconds_of_week,
        epoch_interval_s: header.epoch_interval_s,
        mjd: header.mjd,
        mjd_fraction: header.mjd_fraction,
        file_type: header.file_type.clone(),
        time_system: header.time_system.label(),
        time_scale: header.time_scale.abbrev(),
        pos_vel_base: header.pos_vel_base,
        clock_rate_base: header.clock_rate_base,
        satellites: header.satellites.iter().map(ToString::to_string).collect(),
        satellite_accuracy_codes: header.satellite_accuracy_codes.clone(),
    }
}

/// The comment lines of a product, in file order.
#[rustler::nif]
fn sp3_comments(handle: ResourceArc<Sp3Resource>) -> Vec<String> {
    handle.sp3.comments.clone()
}

/// The number of entries the reader left out because their satellite has no name here.
#[rustler::nif]
fn sp3_skipped_records(handle: ResourceArc<Sp3Resource>) -> usize {
    handle.sp3.skipped_records
}

#[derive(NifMap)]
#[rustler(encode)]
struct ClockRecordTerm {
    clock_s: f64,
    clock_us: f64,
    velocity_m_s: Option<Vec3>,
    clock_rate_s_s: Option<f64>,
    clock_rate_raw: Option<f64>,
    clock_event: bool,
    clock_predicted: bool,
    maneuver: bool,
    orbit_predicted: bool,
}

impl From<&Sp3ClockRecord> for ClockRecordTerm {
    fn from(record: &Sp3ClockRecord) -> Self {
        Self {
            clock_s: record.clock_s,
            clock_us: record.clock_us,
            velocity_m_s: record.velocity.map(|v| (v.vx_m_s, v.vy_m_s, v.vz_m_s)),
            clock_rate_s_s: record.clock_rate_s_s,
            clock_rate_raw: record.clock_rate_raw,
            clock_event: record.flags.clock_event,
            clock_predicted: record.flags.clock_predicted,
            maneuver: record.flags.maneuver,
            orbit_predicted: record.flags.orbit_predicted,
        }
    }
}

/// The record of a satellite with a clock and without a position at a parsed epoch.
#[rustler::nif]
fn sp3_clock_record<'a>(
    env: Env<'a>,
    handle: ResourceArc<Sp3Resource>,
    system_letter: String,
    Int(prn): Int<u8>,
    epoch_index: usize,
) -> rustler::NifResult<Term<'a>> {
    let system = system_from_letter(&system_letter)?;
    let sat = GnssSatelliteId::new(system, prn).map_err(crate::errors::invalid_input)?;
    Ok(match handle.sp3.clock_record(sat, epoch_index) {
        Ok(record) => (ok(), ClockRecordTerm::from(&record)).encode(env),
        Err(error) => encode_sp3_error(env, error),
    })
}

/// Every record with a clock and without a position at a parsed epoch, by satellite.
#[rustler::nif]
fn sp3_clock_records_at<'a>(
    env: Env<'a>,
    handle: ResourceArc<Sp3Resource>,
    epoch_index: usize,
) -> Term<'a> {
    match handle.sp3.clock_records_at(epoch_index) {
        Ok(records) => {
            let rows: Vec<(String, ClockRecordTerm)> = records
                .iter()
                .map(|(sat, record)| (sat.to_string(), record.into()))
                .collect();
            (ok(), rows).encode(env)
        }
        Err(error) => encode_sp3_error(env, error),
    }
}

#[derive(NifMap)]
#[rustler(encode)]
struct GridTerm {
    interval_s: Option<f64>,
    agrees_with_header: bool,
    out_of_order: Vec<usize>,
    unplaced: Vec<usize>,
}

#[derive(NifMap)]
#[rustler(encode)]
struct SpanTerm {
    first_index: usize,
    last_index: usize,
    first_epoch: EpochTerm,
    last_epoch: EpochTerm,
    epochs: usize,
}

#[derive(NifMap)]
#[rustler(encode)]
struct GapTerm {
    after_index: Option<usize>,
    before_index: Option<usize>,
    missing_epochs: usize,
}

#[derive(NifMap)]
#[rustler(encode)]
struct ChannelTerm {
    epochs: usize,
    complete: bool,
    first_epoch: Option<EpochTerm>,
    last_epoch: Option<EpochTerm>,
    spans: Vec<SpanTerm>,
    gaps: Vec<GapTerm>,
}

impl From<&Sp3ChannelCoverage> for ChannelTerm {
    fn from(channel: &Sp3ChannelCoverage) -> Self {
        Self {
            epochs: channel.epochs,
            complete: channel.is_complete(),
            first_epoch: channel.first_epoch().map(epoch_fields),
            last_epoch: channel.last_epoch().map(epoch_fields),
            spans: channel
                .spans
                .iter()
                .map(|span| SpanTerm {
                    first_index: span.first_index,
                    last_index: span.last_index,
                    first_epoch: epoch_fields(span.first_epoch),
                    last_epoch: epoch_fields(span.last_epoch),
                    epochs: span.epochs(),
                })
                .collect(),
            gaps: channel
                .gaps
                .iter()
                .map(|gap| GapTerm {
                    after_index: gap.after_index,
                    before_index: gap.before_index,
                    missing_epochs: gap.missing_epochs,
                })
                .collect(),
        }
    }
}

#[derive(NifMap)]
#[rustler(encode)]
struct SatelliteCoverageTerm {
    satellite: String,
    declared: bool,
    positions: ChannelTerm,
    clocks: ChannelTerm,
}

#[derive(NifMap)]
#[rustler(encode)]
struct CoverageTerm {
    grid: GridTerm,
    satellites: Vec<SatelliteCoverageTerm>,
}

/// The epochs with a position and with a clock of each satellite, and the grid of the epochs.
#[rustler::nif(schedule = "DirtyCpu")]
fn sp3_satellite_coverage(handle: ResourceArc<Sp3Resource>) -> CoverageTerm {
    let coverage = handle.sp3.satellite_coverage();
    CoverageTerm {
        grid: GridTerm {
            interval_s: coverage.grid.interval_s,
            agrees_with_header: coverage.grid.agrees_with_header,
            out_of_order: coverage.grid.out_of_order,
            unplaced: coverage.grid.unplaced,
        },
        satellites: coverage
            .satellites
            .iter()
            .map(|satellite| SatelliteCoverageTerm {
                satellite: satellite.satellite.to_string(),
                declared: satellite.declared,
                positions: (&satellite.positions).into(),
                clocks: (&satellite.clocks).into(),
            })
            .collect(),
    }
}

#[derive(NifMap)]
#[rustler(encode)]
struct InertialStateTerm {
    epoch_tdb_seconds: f64,
    position_km: Vec3,
    velocity_km_s: Vec3,
}

/// An Earth-fixed state sample in inertial axes, with an evaluated orientation.
#[rustler::nif]
fn sp3_state_sample_to_inertial<'a>(
    env: Env<'a>,
    sample: StateSampleTerm,
    orientation: ResourceArc<EarthOrientationResource>,
) -> rustler::NifResult<Term<'a>> {
    let sample = decode_state_sample(sample)?;
    Ok(encode_result(
        env,
        sp3_ecef_state_to_eci(&sample, &orientation.0)
            .map(|state| InertialStateTerm {
                epoch_tdb_seconds: state.epoch_tdb_seconds,
                position_km: vector_tuple(state.position_array()),
                velocity_km_s: vector_tuple(state.velocity_array()),
            })
            .map_err(|error| frame_error(env, error)),
    ))
}

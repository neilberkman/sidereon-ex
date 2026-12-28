//! JPL/NAIF SPK (DAF `.bsp`) ephemeris kernel reader.
//!
//! This module is a thin Rustler shim over `sidereon_core::astro::spk`, the
//! single validated SPK reader. It manages a parsed kernel as a Rustler resource
//! handle so the bytes are parsed exactly once (`spk_load/1`), exposes the parsed
//! segment descriptors (`spk_segments/1`), and answers a body-to-center state
//! query (`spk_state/4`) returning position and velocity. No SPK grammar or
//! evaluation numerics live here: the parse is [`Spk::from_bytes`] and the query
//! is [`Spk::spk_state`], so the numbers are exactly what `sidereon-core`
//! produces, including SPK segment types 1, 2, 3, 5, 8, 9, 12, 13, 14, 15, 17,
//! 18, 19, and 21.
//!
//! Bodies are addressed by raw NAIF integer code; the Elixir layer maps its body
//! atoms to codes and passes arbitrary integer codes straight through, which is
//! what lets spacecraft / minor-planet kernels (e.g. 433 Eros, code 20000433) be
//! queried in addition to the planetary bodies in DE-series kernels.

use rustler::{Atom, Encoder, Env, NifResult, ResourceArc, Term};
use sidereon_core::astro::spk::{
    self, DafByteOrder, DafFileRecord, Spk, SpkError, SpkKernels, SpkSegmentDescriptor, SpkState,
};

mod atoms {
    rustler::atoms! {
        ok,
        error,
        unknown_body,
        no_segment_path,
        non_inertial_frame_rotation,
        little_endian,
        big_endian,
        unsupported_segment_type
    }
}

/// Resource handle holding a parsed SPK kernel across NIF calls.
///
/// The parsed [`Spk`] is read-only after construction, so the handle is shared
/// (`ResourceArc`) and every query borrows it immutably. The BEAM GC drops it
/// when the last Elixir reference is collected; nothing re-reads the file.
pub struct SpkResource {
    pub spk: Spk,
}

#[rustler::resource_impl]
impl rustler::Resource for SpkResource {}

/// One SPK segment descriptor as recorded in the DAF summary, in summary order.
/// Encoded to Elixir as a map with these atom keys.
#[derive(Debug, Clone, rustler::NifMap)]
struct SpkSegmentFields {
    name: String,
    target: i32,
    center: i32,
    frame: i32,
    data_type: i32,
    start_et: f64,
    stop_et: f64,
    start_address: i32,
    end_address: i32,
}

impl SpkSegmentFields {
    fn into_descriptor(self) -> SpkSegmentDescriptor {
        SpkSegmentDescriptor {
            name: self.name,
            start_et: self.start_et,
            stop_et: self.stop_et,
            target: self.target,
            center: self.center,
            frame: self.frame,
            data_type: self.data_type,
            start_address: self.start_address,
            end_address: self.end_address,
        }
    }

    fn from_descriptor(descriptor: &SpkSegmentDescriptor) -> Self {
        Self {
            name: descriptor.name.clone(),
            target: descriptor.target,
            center: descriptor.center,
            frame: descriptor.frame,
            data_type: descriptor.data_type,
            start_et: descriptor.start_et,
            stop_et: descriptor.stop_et,
            start_address: descriptor.start_address,
            end_address: descriptor.end_address,
        }
    }
}

/// The state of one body relative to another, evaluated from the kernel.
/// Encoded to Elixir as a map. Every supported segment type yields velocity:
/// types 3 and 21 store it, and for type 2 it is the time derivative of the
/// position Chebyshev expansion.
#[derive(Debug, Clone, rustler::NifMap)]
struct SpkStateFields {
    target: i32,
    center: i32,
    position_km: (f64, f64, f64),
    velocity_km_s: (f64, f64, f64),
    frame: i32,
}

impl SpkStateFields {
    fn from_state(state: SpkState) -> Self {
        let [px, py, pz] = state.position_km;
        let [vx, vy, vz] = state.velocity_km_s;
        Self {
            target: state.target,
            center: state.center,
            position_km: (px, py, pz),
            velocity_km_s: (vx, vy, vz),
            frame: state.frame,
        }
    }
}

/// Parse an SPK/DAF byte buffer into a resource handle.
///
/// Dirty-CPU: parsing a full DE-series kernel is unbounded relative to the 1 ms
/// NIF budget. On success returns the [`SpkResource`] handle; on a malformed
/// buffer returns the crate's parse-error reason as an Erlang term.
#[rustler::nif(schedule = "DirtyCpu")]
fn spk_load(bytes: rustler::Binary) -> NifResult<ResourceArc<SpkResource>> {
    let spk = Spk::from_bytes(bytes.as_slice())
        .map_err(|e| rustler::Error::Term(Box::new(e.to_string())))?;
    Ok(ResourceArc::new(SpkResource { spk }))
}

/// The DAF internal file name recorded in the kernel header.
#[rustler::nif]
fn spk_internal_name(handle: ResourceArc<SpkResource>) -> String {
    handle.spk.file_record().internal_name.clone()
}

/// The kernel's parsed segment descriptors, in DAF summary order.
#[rustler::nif]
fn spk_segments(handle: ResourceArc<SpkResource>) -> Vec<SpkSegmentFields> {
    handle
        .spk
        .segments()
        .iter()
        .map(SpkSegmentFields::from_descriptor)
        .collect()
}

/// Map a state-query [`SpkError`] onto an Elixir error term, splitting bad input
/// (a body absent from the kernel, or two bodies with no connecting segment
/// chain) from a query the loaded kernel cannot satisfy, the same split the
/// Python and WASM bindings make.
fn encode_spk_error(env: Env<'_>, error: SpkError) -> Term<'_> {
    match error {
        SpkError::UnknownBody { body } => {
            (atoms::error(), (atoms::unknown_body(), body)).encode(env)
        }
        SpkError::NoSegmentPath { target, center } => {
            (atoms::error(), (atoms::no_segment_path(), target, center)).encode(env)
        }
        SpkError::NonInertialFrameRotation { from, to } => (
            atoms::error(),
            (atoms::non_inertial_frame_rotation(), from, to),
        )
            .encode(env),
        other => (atoms::error(), other.to_string()).encode(env),
    }
}

/// Query the state of `target` relative to `center` at ephemeris epoch `et`
/// (TDB seconds past J2000), resolving and chaining segments as needed.
///
/// Returns `{:ok, state}` where `state` is the [`SpkStateFields`] map, or
/// `{:error, reason}`. Operates only on the resource handle: no file I/O.
#[rustler::nif]
fn spk_state<'a>(
    env: Env<'a>,
    handle: ResourceArc<SpkResource>,
    target: i32,
    center: i32,
    et: f64,
) -> NifResult<Term<'a>> {
    Ok(match handle.spk.spk_state(target, center, et) {
        Ok(state) => (atoms::ok(), SpkStateFields::from_state(state)).encode(env),
        Err(error) => encode_spk_error(env, error),
    })
}

/// The record at the start of a DAF file.
#[derive(Debug, Clone, rustler::NifMap)]
#[rustler(encode)]
struct FileRecordFields {
    id_word: String,
    file_type: String,
    double_components: i32,
    integer_components: i32,
    internal_name: String,
    forward_record: i32,
    backward_record: i32,
    free_address: i32,
    byte_order: Atom,
    binary_format: String,
}

impl From<&DafFileRecord> for FileRecordFields {
    fn from(record: &DafFileRecord) -> Self {
        Self {
            id_word: record.id_word.clone(),
            file_type: record.file_type.clone(),
            double_components: record.double_components,
            integer_components: record.integer_components,
            internal_name: record.internal_name.clone(),
            forward_record: record.forward_record,
            backward_record: record.backward_record,
            free_address: record.free_address,
            byte_order: match record.byte_order {
                DafByteOrder::LittleEndian => atoms::little_endian(),
                DafByteOrder::BigEndian => atoms::big_endian(),
            },
            binary_format: record.binary_format.clone(),
        }
    }
}

#[rustler::nif]
fn spk_file_record(handle: ResourceArc<SpkResource>) -> FileRecordFields {
    handle.spk.file_record().into()
}

/// The record and the segments of a file whose bytes stay with the caller.
#[rustler::nif(schedule = "DirtyCpu")]
fn spk_directory<'a>(env: Env<'a>, bytes: rustler::Binary<'a>) -> Term<'a> {
    match spk::parse_daf_spk(bytes.as_slice()) {
        Ok(directory) => {
            let segments: Vec<SpkSegmentFields> = directory
                .segments
                .iter()
                .map(SpkSegmentFields::from_descriptor)
                .collect();
            let record = FileRecordFields::from(&directory.file_record);
            (atoms::ok(), (record, segments)).encode(env)
        }
        Err(error) => (atoms::error(), error.to_string()).encode(env),
    }
}

/// One segment of the bytes, evaluated by its data type.
#[rustler::nif]
fn spk_segment_state<'a>(
    env: Env<'a>,
    bytes: rustler::Binary<'a>,
    byte_order: Atom,
    segment: SpkSegmentFields,
    et: f64,
) -> Term<'a> {
    let order = if byte_order == atoms::big_endian() {
        DafByteOrder::BigEndian
    } else {
        DafByteOrder::LittleEndian
    };
    let evaluate = match segment.data_type {
        1 => spk::evaluate_type1_state,
        2 => spk::evaluate_type2_state,
        3 => spk::evaluate_type3_state,
        5 => spk::evaluate_type5_state,
        8 => spk::evaluate_type8_state,
        9 => spk::evaluate_type9_state,
        12 => spk::evaluate_type12_state,
        13 => spk::evaluate_type13_state,
        14 => spk::evaluate_type14_state,
        15 => spk::evaluate_type15_state,
        17 => spk::evaluate_type17_state,
        18 => spk::evaluate_type18_state,
        19 => spk::evaluate_type19_state,
        21 => spk::evaluate_type21_state,
        other => {
            return (atoms::error(), (atoms::unsupported_segment_type(), other)).encode(env);
        }
    };
    match evaluate(bytes.as_slice(), order, &segment.into_descriptor(), et) {
        Ok(state) => {
            let ([px, py, pz], [vx, vy, vz]) = (state.position_km, state.velocity_km_s);
            (atoms::ok(), ((px, py, pz), (vx, vy, vz))).encode(env)
        }
        Err(error) => encode_spk_error(env, error),
    }
}

#[rustler::nif]
fn spk_state_in_frame(
    env: Env<'_>,
    handle: ResourceArc<SpkResource>,
    target: i32,
    center: i32,
    et: f64,
    frame: i32,
) -> Term<'_> {
    encode_state(
        env,
        handle.spk.spk_state_in_frame(target, center, et, frame),
    )
}

fn encode_state(env: Env<'_>, state: Result<SpkState, SpkError>) -> Term<'_> {
    match state {
        Ok(state) => (atoms::ok(), SpkStateFields::from_state(state)).encode(env),
        Err(error) => encode_spk_error(env, error),
    }
}

/// Kernels in their load order. The set holds a copy of each of them.
pub struct SpkKernelsResource {
    kernels: SpkKernels,
}

#[rustler::resource_impl]
impl rustler::Resource for SpkKernelsResource {}

#[rustler::nif(schedule = "DirtyCpu")]
fn spk_kernels_new(handles: Vec<ResourceArc<SpkResource>>) -> ResourceArc<SpkKernelsResource> {
    let mut kernels = SpkKernels::new();
    for handle in handles {
        kernels.push(handle.spk.clone());
    }
    ResourceArc::new(SpkKernelsResource { kernels })
}

#[rustler::nif]
fn spk_kernels_state(
    env: Env<'_>,
    handle: ResourceArc<SpkKernelsResource>,
    target: i32,
    center: i32,
    et: f64,
    frame: Option<i32>,
) -> Term<'_> {
    encode_state(
        env,
        match frame {
            Some(frame) => handle.kernels.spk_state_in_frame(target, center, et, frame),
            None => handle.kernels.spk_state(target, center, et),
        },
    )
}

#[rustler::nif]
fn spk_inertial_frame_name(frame: i32) -> Option<&'static str> {
    spk::inertial_frame_name(frame)
}

#[rustler::nif]
fn spk_inertial_frame_rotation(env: Env<'_>, from: i32, to: i32) -> Term<'_> {
    match spk::inertial_frame_rotation(from, to) {
        Ok(matrix) => (atoms::ok(), matrix.map(crate::vector_tuple).to_vec()).encode(env),
        Err(error) => encode_spk_error(env, error),
    }
}

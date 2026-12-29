//! Rustler boundary for `sidereon_core::has` (Galileo HAS MT1 codec).

use crate::narrow::{ints, values, Int};
use rustler::{Binary, Encoder, Env, Error, NifMap, NifResult, OwnedBinary, ResourceArc, Term};
use sidereon_core::astro::time::model::{GnssWeekTow, TimeScale};
use sidereon_core::has::{
    dcm_multiplier, HasClockBlock, HasClockCorrection, HasClockSystem, HasCodeBias,
    HasCodeBiasBlock, HasGnssMask, HasMaskBlock, HasMt1Context, HasMt1Header, HasMt1Message,
    HasOrbitBlock, HasOrbitCorrection, HasPhaseBias, HasPhaseBiasBlock, HasPhaseBiasConversion,
    HAS_CLOCK_DO_NOT_USE, HAS_CLOCK_INVALID, HAS_CODE_BIAS_INVALID, HAS_ORBIT_ALONG_CROSS_INVALID,
    HAS_ORBIT_RADIAL_INVALID, HAS_PHASE_BIAS_INVALID,
};
use sidereon_core::{GnssSatelliteId, GnssSystem};

mod atoms {
    rustler::atoms! {
        ok,
        error,
        available,
        transmitted_unavailable,
        unknown_signal,
        invalid_input,
        bias_m,
        frequency_hz,
        infinity,
        neg_infinity,
        nan,
    }
}

#[derive(Debug, Clone, Copy)]
pub(crate) struct MaybeNonFiniteOpt(pub Option<f64>);

impl<'a> rustler::Decoder<'a> for MaybeNonFiniteOpt {
    fn decode(term: Term<'a>) -> NifResult<Self> {
        decode_optional_float(term).map(Self)
    }
}

impl Encoder for MaybeNonFiniteOpt {
    fn encode<'a>(&self, env: Env<'a>) -> Term<'a> {
        match self.0 {
            None => rustler::types::atom::nil().encode(env),
            Some(v) if v.is_finite() => v.encode(env),
            Some(v) if v.is_nan() => atoms::nan().encode(env),
            Some(v) if v.is_sign_positive() => atoms::infinity().encode(env),
            Some(_) => atoms::neg_infinity().encode(env),
        }
    }
}

pub(crate) struct HasMt1ContextResource(pub HasMt1Context);

#[rustler::resource_impl]
impl rustler::Resource for HasMt1ContextResource {}

#[derive(Debug, Clone, NifMap)]
#[rustler(encode)]
struct HasConstantsTerm {
    orbit_radial_invalid: i16,
    orbit_along_cross_invalid: i16,
    clock_invalid: i16,
    clock_do_not_use: i16,
    code_bias_invalid: i16,
    phase_bias_invalid: i16,
}

#[derive(Debug, Clone, NifMap)]
pub(crate) struct HasMt1HeaderTerm {
    pub(crate) toh_s: Int<u16>,
    pub(crate) mask: bool,
    pub(crate) orbit: bool,
    pub(crate) clock_full_set: bool,
    pub(crate) clock_subset: bool,
    pub(crate) code_bias: bool,
    pub(crate) phase_bias: bool,
    pub(crate) reserved: Int<u8>,
    pub(crate) mask_id: Int<u8>,
    pub(crate) iod_set_id: Int<u8>,
}

#[derive(Debug, Clone, NifMap)]
pub(crate) struct HasGnssMaskTerm {
    pub(crate) system: String,
    pub(crate) satellites: Vec<Int<u8>>,
    pub(crate) signals: Vec<Int<u8>>,
    pub(crate) cell_mask: Option<Vec<bool>>,
    pub(crate) nav_message: Int<u8>,
}

#[derive(Debug, Clone, NifMap)]
pub(crate) struct HasMaskBlockTerm {
    pub(crate) systems: Vec<HasGnssMaskTerm>,
    pub(crate) reserved: Int<u8>,
}

#[derive(Debug, Clone, NifMap)]
pub(crate) struct HasOrbitCorrectionTerm {
    pub(crate) sat: String,
    pub(crate) nav_message: Int<u8>,
    pub(crate) iode: u32,
    pub(crate) radial_m: MaybeNonFiniteOpt,
    pub(crate) along_m: MaybeNonFiniteOpt,
    pub(crate) cross_m: MaybeNonFiniteOpt,
}

#[derive(Debug, Clone, NifMap)]
pub(crate) struct HasOrbitBlockTerm {
    pub(crate) validity_interval: Int<u8>,
    pub(crate) records: Vec<HasOrbitCorrectionTerm>,
}

#[derive(Debug, Clone, NifMap)]
pub(crate) struct HasClockSystemTerm {
    pub(crate) system: String,
    pub(crate) multiplier_index: Int<u8>,
}

#[derive(Debug, Clone, NifMap)]
pub(crate) struct HasClockCorrectionTerm {
    pub(crate) sat: String,
    pub(crate) nav_message: Int<u8>,
    pub(crate) correction_m: MaybeNonFiniteOpt,
    pub(crate) do_not_use: bool,
}

#[derive(Debug, Clone, NifMap)]
pub(crate) struct HasClockBlockTerm {
    pub(crate) validity_interval: Int<u8>,
    pub(crate) systems: Vec<HasClockSystemTerm>,
    pub(crate) records: Vec<HasClockCorrectionTerm>,
}

#[derive(Debug, Clone, NifMap)]
pub(crate) struct HasCodeBiasTerm {
    pub(crate) sat: String,
    pub(crate) signal_id: Int<u8>,
    pub(crate) bias_m: MaybeNonFiniteOpt,
}

#[derive(Debug, Clone, NifMap)]
pub(crate) struct HasCodeBiasBlockTerm {
    pub(crate) validity_interval: Int<u8>,
    pub(crate) records: Vec<HasCodeBiasTerm>,
}

#[derive(Debug, Clone, NifMap)]
pub(crate) struct HasPhaseBiasTerm {
    pub(crate) sat: String,
    pub(crate) signal_id: Int<u8>,
    pub(crate) bias_cycles: MaybeNonFiniteOpt,
    pub(crate) discontinuity_indicator: Int<u8>,
}

#[derive(Debug, Clone, NifMap)]
pub(crate) struct HasPhaseBiasBlockTerm {
    pub(crate) validity_interval: Int<u8>,
    pub(crate) records: Vec<HasPhaseBiasTerm>,
}

#[derive(Debug, Clone, NifMap)]
pub(crate) struct HasMt1MessageTerm {
    pub(crate) header: HasMt1HeaderTerm,
    pub(crate) mask: Option<HasMaskBlockTerm>,
    pub(crate) orbit: Option<HasOrbitBlockTerm>,
    pub(crate) clock_full_set: Option<HasClockBlockTerm>,
    pub(crate) clock_subset: Option<HasClockBlockTerm>,
    pub(crate) code_bias: Option<HasCodeBiasBlockTerm>,
    pub(crate) phase_bias: Option<HasPhaseBiasBlockTerm>,
    pub(crate) padding_bits: Vec<bool>,
}

#[derive(Debug, Clone, NifMap)]
#[rustler(encode)]
struct HasContextInfoTerm {
    mask_id: u8,
    iod_set_id: u8,
    mask: HasMaskBlockTerm,
}

fn system_to_str(system: GnssSystem) -> &'static str {
    match system {
        GnssSystem::Gps => "gps",
        GnssSystem::Glonass => "glonass",
        GnssSystem::Galileo => "galileo",
        GnssSystem::BeiDou => "beidou",
        GnssSystem::Qzss => "qzss",
        GnssSystem::Sbas => "sbas",
        GnssSystem::Navic => "navic",
    }
}

fn parse_system(s: &str) -> NifResult<GnssSystem> {
    match s {
        "gps" | "G" => Ok(GnssSystem::Gps),
        "glonass" | "R" => Ok(GnssSystem::Glonass),
        "galileo" | "E" => Ok(GnssSystem::Galileo),
        "beidou" | "bds" | "C" => Ok(GnssSystem::BeiDou),
        "qzss" | "J" => Ok(GnssSystem::Qzss),
        "sbas" | "S" => Ok(GnssSystem::Sbas),
        "navic" | "irnss" | "I" => Ok(GnssSystem::Navic),
        _ => Err(Error::Term(Box::new(format!("unknown GNSS system: {s}")))),
    }
}

fn parse_sat(token: &str) -> NifResult<GnssSatelliteId> {
    token
        .parse::<GnssSatelliteId>()
        .map_err(|err| Error::Term(Box::new(err.to_string())))
}

fn parse_time_scale(value: &str) -> NifResult<TimeScale> {
    match value {
        "GPST" | "gpst" => Ok(TimeScale::Gpst),
        "GST" | "gst" => Ok(TimeScale::Gst),
        "BDT" | "bdt" => Ok(TimeScale::Bdt),
        "UTC" | "utc" => Ok(TimeScale::Utc),
        "TAI" | "tai" => Ok(TimeScale::Tai),
        "TT" | "tt" => Ok(TimeScale::Tt),
        "TDB" | "tdb" => Ok(TimeScale::Tdb),
        "GLONASST" | "glonasst" => Ok(TimeScale::Glonasst),
        _ => Err(Error::Term(Box::new(format!(
            "unknown time scale: {value}"
        )))),
    }
}

fn encode_mask_block(mask: &HasMaskBlock) -> HasMaskBlockTerm {
    HasMaskBlockTerm {
        systems: mask
            .systems
            .iter()
            .map(|sys| HasGnssMaskTerm {
                system: system_to_str(sys.system).to_string(),
                satellites: ints(sys.satellites.clone()),
                signals: ints(sys.signals.clone()),
                cell_mask: sys.cell_mask.clone(),
                nav_message: Int(sys.nav_message),
            })
            .collect(),
        reserved: Int(mask.reserved),
    }
}

fn decode_mask_block(term: HasMaskBlockTerm) -> NifResult<HasMaskBlock> {
    let systems = term
        .systems
        .into_iter()
        .map(|sys| {
            Ok(HasGnssMask {
                system: parse_system(&sys.system)?,
                satellites: values(sys.satellites),
                signals: values(sys.signals),
                cell_mask: sys.cell_mask,
                nav_message: sys.nav_message.0,
            })
        })
        .collect::<NifResult<Vec<_>>>()?;
    Ok(HasMaskBlock {
        systems,
        reserved: term.reserved.0,
    })
}

fn encode_clock_block(block: &HasClockBlock) -> HasClockBlockTerm {
    HasClockBlockTerm {
        validity_interval: Int(block.validity_interval),
        systems: block
            .systems
            .iter()
            .map(|sys| HasClockSystemTerm {
                system: system_to_str(sys.system).to_string(),
                multiplier_index: Int(sys.multiplier_index),
            })
            .collect(),
        records: block
            .records
            .iter()
            .map(|rec| HasClockCorrectionTerm {
                sat: rec.sat.to_string(),
                nav_message: Int(rec.nav_message),
                correction_m: MaybeNonFiniteOpt(rec.correction_m),
                do_not_use: rec.do_not_use,
            })
            .collect(),
    }
}

fn decode_clock_block(term: HasClockBlockTerm) -> NifResult<HasClockBlock> {
    let systems = term
        .systems
        .into_iter()
        .map(|sys| {
            Ok(HasClockSystem {
                system: parse_system(&sys.system)?,
                multiplier_index: sys.multiplier_index.0,
            })
        })
        .collect::<NifResult<Vec<_>>>()?;
    let records = term
        .records
        .into_iter()
        .map(|rec| {
            Ok(HasClockCorrection {
                sat: parse_sat(&rec.sat)?,
                nav_message: rec.nav_message.0,
                correction_m: rec.correction_m.0,
                do_not_use: rec.do_not_use,
            })
        })
        .collect::<NifResult<Vec<_>>>()?;
    Ok(HasClockBlock {
        validity_interval: term.validity_interval.0,
        systems,
        records,
    })
}

fn encode_message(msg: &HasMt1Message) -> HasMt1MessageTerm {
    HasMt1MessageTerm {
        header: HasMt1HeaderTerm {
            toh_s: Int(msg.header.toh_s),
            mask: msg.header.mask,
            orbit: msg.header.orbit,
            clock_full_set: msg.header.clock_full_set,
            clock_subset: msg.header.clock_subset,
            code_bias: msg.header.code_bias,
            phase_bias: msg.header.phase_bias,
            reserved: Int(msg.header.reserved),
            mask_id: Int(msg.header.mask_id),
            iod_set_id: Int(msg.header.iod_set_id),
        },
        mask: msg.mask.as_ref().map(encode_mask_block),
        orbit: msg.orbit.as_ref().map(|o| HasOrbitBlockTerm {
            validity_interval: Int(o.validity_interval),
            records: o
                .records
                .iter()
                .map(|r| HasOrbitCorrectionTerm {
                    sat: r.sat.to_string(),
                    nav_message: Int(r.nav_message),
                    iode: r.iode,
                    radial_m: MaybeNonFiniteOpt(r.radial_m),
                    along_m: MaybeNonFiniteOpt(r.along_m),
                    cross_m: MaybeNonFiniteOpt(r.cross_m),
                })
                .collect(),
        }),
        clock_full_set: msg.clock_full_set.as_ref().map(encode_clock_block),
        clock_subset: msg.clock_subset.as_ref().map(encode_clock_block),
        code_bias: msg.code_bias.as_ref().map(|cb| HasCodeBiasBlockTerm {
            validity_interval: Int(cb.validity_interval),
            records: cb
                .records
                .iter()
                .map(|r| HasCodeBiasTerm {
                    sat: r.sat.to_string(),
                    signal_id: Int(r.signal_id),
                    bias_m: MaybeNonFiniteOpt(r.bias_m),
                })
                .collect(),
        }),
        phase_bias: msg.phase_bias.as_ref().map(|pb| HasPhaseBiasBlockTerm {
            validity_interval: Int(pb.validity_interval),
            records: pb
                .records
                .iter()
                .map(|r| HasPhaseBiasTerm {
                    sat: r.sat.to_string(),
                    signal_id: Int(r.signal_id),
                    bias_cycles: MaybeNonFiniteOpt(r.bias_cycles),
                    discontinuity_indicator: Int(r.discontinuity_indicator),
                })
                .collect(),
        }),
        padding_bits: msg.padding_bits.clone(),
    }
}

pub(crate) fn decode_has_mt1_message(term: HasMt1MessageTerm) -> NifResult<HasMt1Message> {
    let header = HasMt1Header {
        toh_s: term.header.toh_s.0,
        mask: term.header.mask,
        orbit: term.header.orbit,
        clock_full_set: term.header.clock_full_set,
        clock_subset: term.header.clock_subset,
        code_bias: term.header.code_bias,
        phase_bias: term.header.phase_bias,
        reserved: term.header.reserved.0,
        mask_id: term.header.mask_id.0,
        iod_set_id: term.header.iod_set_id.0,
    };
    let mask = term.mask.map(decode_mask_block).transpose()?;
    let orbit = term
        .orbit
        .map(|o| {
            let records = o
                .records
                .into_iter()
                .map(|r| {
                    Ok(HasOrbitCorrection {
                        sat: parse_sat(&r.sat)?,
                        nav_message: r.nav_message.0,
                        iode: r.iode,
                        radial_m: r.radial_m.0,
                        along_m: r.along_m.0,
                        cross_m: r.cross_m.0,
                    })
                })
                .collect::<NifResult<Vec<_>>>()?;
            Ok::<_, Error>(HasOrbitBlock {
                validity_interval: o.validity_interval.0,
                records,
            })
        })
        .transpose()?;
    let clock_full_set = term.clock_full_set.map(decode_clock_block).transpose()?;
    let clock_subset = term.clock_subset.map(decode_clock_block).transpose()?;
    let code_bias = term
        .code_bias
        .map(|cb| {
            let records = cb
                .records
                .into_iter()
                .map(|r| {
                    Ok(HasCodeBias {
                        sat: parse_sat(&r.sat)?,
                        signal_id: r.signal_id.0,
                        bias_m: r.bias_m.0,
                    })
                })
                .collect::<NifResult<Vec<_>>>()?;
            Ok::<_, Error>(HasCodeBiasBlock {
                validity_interval: cb.validity_interval.0,
                records,
            })
        })
        .transpose()?;
    let phase_bias = term
        .phase_bias
        .map(|pb| {
            let records = pb
                .records
                .into_iter()
                .map(|r| {
                    Ok(HasPhaseBias {
                        sat: parse_sat(&r.sat)?,
                        signal_id: r.signal_id.0,
                        bias_cycles: r.bias_cycles.0,
                        discontinuity_indicator: r.discontinuity_indicator.0,
                    })
                })
                .collect::<NifResult<Vec<_>>>()?;
            Ok::<_, Error>(HasPhaseBiasBlock {
                validity_interval: pb.validity_interval.0,
                records,
            })
        })
        .transpose()?;
    Ok(HasMt1Message {
        header,
        mask,
        orbit,
        clock_full_set,
        clock_subset,
        code_bias,
        phase_bias,
        padding_bits: term.padding_bits,
    })
}

fn encode_bytes<'a>(env: Env<'a>, bytes: Vec<u8>) -> NifResult<Term<'a>> {
    let mut bin = OwnedBinary::new(bytes.len())
        .ok_or_else(|| Error::Term(Box::new("failed to allocate binary")))?;
    bin.as_mut_slice().copy_from_slice(&bytes);
    Ok((atoms::ok(), Binary::from_owned(bin, env)).encode(env))
}

#[rustler::nif]
fn has_constants() -> HasConstantsTerm {
    HasConstantsTerm {
        orbit_radial_invalid: HAS_ORBIT_RADIAL_INVALID,
        orbit_along_cross_invalid: HAS_ORBIT_ALONG_CROSS_INVALID,
        clock_invalid: HAS_CLOCK_INVALID,
        clock_do_not_use: HAS_CLOCK_DO_NOT_USE,
        code_bias_invalid: HAS_CODE_BIAS_INVALID,
        phase_bias_invalid: HAS_PHASE_BIAS_INVALID,
    }
}

#[rustler::nif]
fn has_mt1_decode<'a>(env: Env<'a>, body: Binary<'a>) -> Term<'a> {
    match HasMt1Message::decode(body.as_slice()) {
        Ok(msg) => (atoms::ok(), encode_message(&msg)).encode(env),
        Err(err) => (atoms::error(), err.to_string()).encode(env),
    }
}

#[rustler::nif]
fn has_mt1_decode_with_context<'a>(
    env: Env<'a>,
    body: Binary<'a>,
    context: Option<ResourceArc<HasMt1ContextResource>>,
) -> Term<'a> {
    let ctx_ref = context.as_deref().map(|r| &r.0);
    match HasMt1Message::decode_with_context(body.as_slice(), ctx_ref) {
        Ok((msg, new_ctx)) => (
            atoms::ok(),
            (
                encode_message(&msg),
                new_ctx.map(|c| ResourceArc::new(HasMt1ContextResource(c))),
            ),
        )
            .encode(env),
        Err(err) => (atoms::error(), err.to_string()).encode(env),
    }
}

#[rustler::nif]
fn has_mt1_encode<'a>(env: Env<'a>, msg: HasMt1MessageTerm) -> NifResult<Term<'a>> {
    let core_msg = decode_has_mt1_message(msg)?;
    match core_msg.encode() {
        Ok(bytes) => encode_bytes(env, bytes),
        Err(err) => Ok((atoms::error(), err.to_string()).encode(env)),
    }
}

#[rustler::nif]
fn has_mt1_encode_with_context<'a>(
    env: Env<'a>,
    msg: HasMt1MessageTerm,
    context: Option<ResourceArc<HasMt1ContextResource>>,
) -> NifResult<Term<'a>> {
    let core_msg = decode_has_mt1_message(msg)?;
    let ctx_ref = context.as_deref().map(|r| &r.0);
    match core_msg.encode_with_context(ctx_ref) {
        Ok(bytes) => encode_bytes(env, bytes),
        Err(err) => Ok((atoms::error(), err.to_string()).encode(env)),
    }
}

#[rustler::nif]
fn has_mt1_context_info(context: ResourceArc<HasMt1ContextResource>) -> HasContextInfoTerm {
    HasContextInfoTerm {
        mask_id: context.0.mask_id(),
        iod_set_id: context.0.iod_set_id(),
        mask: encode_mask_block(context.0.mask()),
    }
}

fn decode_optional_float(term: Term<'_>) -> NifResult<Option<f64>> {
    if let Ok(v) = term.decode::<f64>() {
        return Ok(Some(v));
    }
    if let Ok(v) = term.decode::<i64>() {
        return Ok(Some(v as f64));
    }
    if term.is_atom() {
        match term.atom_to_string().as_deref() {
            Ok("nil") => return Ok(None),
            Ok("infinity") => return Ok(Some(f64::INFINITY)),
            Ok("neg_infinity") => return Ok(Some(f64::NEG_INFINITY)),
            Ok("nan") => return Ok(Some(f64::NAN)),
            _ => {}
        }
    }
    Err(Error::Term(Box::new("invalid float value")))
}

#[rustler::nif]
fn has_phase_bias_conversion<'a>(
    env: Env<'a>,
    sat: String,
    Int(signal_id): Int<u8>,
    bias_cycles: Term<'a>,
    Int(discontinuity_indicator): Int<u8>,
) -> NifResult<Term<'a>> {
    let parsed_sat = parse_sat(&sat).map_err(|_| Error::BadArg)?;
    let cycles = decode_optional_float(bias_cycles).map_err(|_| Error::BadArg)?;
    let pb = HasPhaseBias {
        sat: parsed_sat,
        signal_id,
        bias_cycles: cycles,
        discontinuity_indicator,
    };
    Ok(match pb.conversion() {
        HasPhaseBiasConversion::Available {
            bias_m,
            frequency_hz,
        } => {
            let map = crate::errors::detail_map(
                env,
                &[
                    (atoms::bias_m(), bias_m.encode(env)),
                    (atoms::frequency_hz(), frequency_hz.encode(env)),
                ],
            );
            (atoms::available(), map).encode(env)
        }
        HasPhaseBiasConversion::TransmittedUnavailable => {
            atoms::transmitted_unavailable().encode(env)
        }
        HasPhaseBiasConversion::UnknownSignal => atoms::unknown_signal().encode(env),
        HasPhaseBiasConversion::InvalidInput => atoms::invalid_input().encode(env),
    })
}

#[rustler::nif]
fn has_phase_bias_m<'a>(
    sat: String,
    Int(signal_id): Int<u8>,
    bias_cycles: Term<'a>,
    Int(discontinuity_indicator): Int<u8>,
) -> NifResult<Option<f64>> {
    let pb = HasPhaseBias {
        sat: parse_sat(&sat).map_err(|_| Error::BadArg)?,
        signal_id,
        bias_cycles: decode_optional_float(bias_cycles).map_err(|_| Error::BadArg)?,
        discontinuity_indicator,
    };
    Ok(pb.bias_m())
}

#[rustler::nif]
fn has_mt1_reference_j2000_s<'a>(
    env: Env<'a>,
    scale: String,
    week: u32,
    tow_s: f64,
    Int(toh_s): Int<u16>,
) -> NifResult<Term<'a>> {
    let time_scale = parse_time_scale(&scale)?;
    let reception = GnssWeekTow {
        system: time_scale,
        week,
        tow_s,
    };
    Ok(
        match sidereon_core::has::has_mt1_reference_j2000_s(reception, toh_s) {
            Ok(value) => (atoms::ok(), value).encode(env),
            Err(err) => (atoms::error(), err.to_string()).encode(env),
        },
    )
}

#[rustler::nif]
fn has_validity_interval_s(Int(index): Int<u8>) -> Option<f64> {
    sidereon_core::has::has_validity_interval_s(index)
}

#[rustler::nif]
fn has_dcm_multiplier(Int(value): Int<u8>) -> f64 {
    dcm_multiplier(value)
}

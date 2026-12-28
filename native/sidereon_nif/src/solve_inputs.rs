//! The inputs of a position solve, in the one form in which every solve gets them.
//!
//! `Sidereon.GNSS.Positioning.Inputs` builds the map from the options of the caller.
//! [`SolveInputsTerm::over`] makes the core's inputs of it for a source: which ionosphere
//! coefficients hold can depend on the products behind the source.

use std::collections::BTreeMap;
use std::str::FromStr;

use rustler::{Encoder, Env, Error, NifResult, ResourceArc, Term};
use sidereon_core::astro::time::ExactEpoch;
use sidereon_core::atmosphere::ionosphere::{GalileoNequickCoeffs, NequickGArithmetic};
use sidereon_core::positioning::{
    Corrections, EphemerisSource, KlobucharCoeffs, NequickGArithmeticSource, Observation,
    PseudorangeCode, QzssClock, RobustConfig, SolveInputs, SurfaceMet, TroposphereModel,
};
use sidereon_core::{GnssSatelliteId, GnssSystem};

use crate::ephemeris_source::Source;
use crate::sbas::SbasIonoGridResource;
use crate::time::ExactEpochResource;

mod atoms {
    rustler::atoms! {
        error,
        invalid_option,
        missing_galileo_nequick_coefficients,
        nequick_g_arithmetic,
        sbas_iono_variance_model,
    }
}

type Tuple4 = (f64, f64, f64, f64);
pub(crate) type KlobucharPair = (Tuple4, Tuple4);

#[derive(Debug, Clone, Copy, PartialEq, Eq, rustler::NifUnitEnum)]
pub(crate) enum PseudorangeCodeTerm {
    SingleFrequency,
    IonosphereFree,
}

impl From<PseudorangeCodeTerm> for PseudorangeCode {
    fn from(term: PseudorangeCodeTerm) -> Self {
        match term {
            PseudorangeCodeTerm::SingleFrequency => Self::SingleFrequency,
            PseudorangeCodeTerm::IonosphereFree => Self::IonosphereFree,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, rustler::NifUnitEnum)]
pub(crate) enum QzssClockTerm {
    Gps,
    Separate,
}

impl From<QzssClockTerm> for QzssClock {
    fn from(term: QzssClockTerm) -> Self {
        match term {
            QzssClockTerm::Gps => Self::Gps,
            QzssClockTerm::Separate => Self::Separate,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, rustler::NifUnitEnum)]
pub(crate) enum TroposphereModelTerm {
    Rtklib,
    SaastamoinenNiell,
}

impl From<TroposphereModelTerm> for TroposphereModel {
    fn from(term: TroposphereModelTerm) -> Self {
        match term {
            TroposphereModelTerm::Rtklib => Self::Rtklib,
            TroposphereModelTerm::SaastamoinenNiell => Self::SaastamoinenNiell,
        }
    }
}

/// The `:nequick_g_arithmetic` option.
#[derive(Debug, Clone, Copy, PartialEq, Eq, rustler::NifUnitEnum)]
pub(crate) enum NequickArithmeticTerm {
    Exact,
    Fast,
}

impl From<NequickArithmeticTerm> for NequickGArithmetic {
    fn from(term: NequickArithmeticTerm) -> Self {
        match term {
            NequickArithmeticTerm::Exact => Self::Exact,
            NequickArithmeticTerm::Fast => Self::Fast,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, rustler::NifUnitEnum)]
pub(crate) enum GalileoModelTerm {
    /// NeQuick-G where the source states coefficients for the epoch, the GPS set elsewhere.
    Broadcast,
    GpsKlobuchar,
    /// NeQuick-G, and a refusal where Galileo is observed without coefficients.
    NequickG,
}

/// The ionosphere of Galileo: a model, or the coefficients of NeQuick-G.
#[derive(Debug, Clone, Copy, rustler::NifUntaggedEnum)]
enum GalileoTerm {
    Model(GalileoModelTerm),
    Coefficients((f64, f64, f64)),
}

/// The tuning of the Huber reweighting: `{k, scale_floor_m, max_outer, outer_tol_m}`.
pub(crate) type RobustTerm = (f64, f64, usize, f64);

pub(crate) fn robust_config(
    (k, scale_floor_m, max_outer, outer_tol_m): RobustTerm,
) -> RobustConfig {
    RobustConfig::default()
        .with_huber_k(k)
        .with_scale_floor_m(scale_floor_m)
        .with_max_outer(max_outer)
        .with_outer_tol_m(outer_tol_m)
}

pub(crate) fn klobuchar_coeffs(
    ((a0, a1, a2, a3), (b0, b1, b2, b3)): KlobucharPair,
) -> KlobucharCoeffs {
    KlobucharCoeffs {
        alpha: [a0, a1, a2, a3],
        beta: [b0, b1, b2, b3],
    }
}

pub(crate) fn parse_observations(rows: Vec<(String, f64)>) -> NifResult<Vec<Observation>> {
    rows.into_iter()
        .map(|(token, pseudorange_m)| {
            Ok(Observation {
                satellite_id: GnssSatelliteId::from_str(&token)
                    .map_err(|_| Error::Term(Box::new(format!("bad satellite token {token:?}"))))?,
                pseudorange_m,
            })
        })
        .collect()
}

/// The inputs of one epoch.
#[derive(rustler::NifMap)]
#[rustler(decode)]
pub(crate) struct SolveInputsTerm<'a> {
    /// The place of the epoch in the call, for the refusals that name one.
    epoch_index: usize,
    observations: Vec<(String, f64)>,
    t_rx_j2000_s: f64,
    t_rx_second_of_day_s: f64,
    day_of_year: f64,
    /// The exact receive epoch. It replaces `t_rx_j2000_s`.
    receive_epoch: Term<'a>,
    initial_guess: Tuple4,
    ionosphere: bool,
    troposphere: bool,
    /// The GPS coefficients, `nil` for those of the source.
    klobuchar: Term<'a>,
    /// The BeiDou coefficients, `nil` for those of the source.
    beidou_klobuchar: Term<'a>,
    galileo: GalileoTerm,
    nequick_g_arithmetic: NequickArithmeticTerm,
    sbas_iono_grid: Term<'a>,
    sbas_iono_variance_model: Term<'a>,
    /// Pressure, temperature and humidity. Three zeros state no weather.
    met: (f64, f64, f64),
    glonass_channels: Vec<(u8, i8)>,
    pseudorange_code: PseudorangeCodeTerm,
    qzss_clock: QzssClockTerm,
    troposphere_model: TroposphereModelTerm,
    robust: Term<'a>,
}

/// A term that is `nil`, or a value whose failure to decode is an error of its own.
fn optional<'a, T: rustler::Decoder<'a>>(term: Term<'a>) -> NifResult<Option<T>> {
    if crate::spp::is_nil(term) {
        return Ok(None);
    }
    term.decode().map(Some)
}

/// The inputs of a solve over a source.
pub(crate) struct Prepared {
    pub(crate) inputs: SolveInputs,
    pub(crate) arithmetic: NequickGArithmetic,
    pub(crate) receive_epoch: Option<ExactEpoch>,
    /// Whether an arithmetic of NeQuick-G is stated that no signal of the epoch evaluates.
    pub(crate) unused_arithmetic: bool,
}

/// An option that the solve could not use, which only the products behind the source tell.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum InputsRefusal {
    MissingGalileoCoefficients { epoch_index: usize },
    UnusedArithmetic,
    UnusedVarianceModel,
}

impl InputsRefusal {
    /// The reason as Elixir gets it.
    fn reason<'a>(self, env: Env<'a>) -> Term<'a> {
        match self {
            Self::MissingGalileoCoefficients { epoch_index } => {
                (atoms::missing_galileo_nequick_coefficients(), epoch_index).encode(env)
            }
            Self::UnusedArithmetic => {
                (atoms::invalid_option(), atoms::nequick_g_arithmetic()).encode(env)
            }
            Self::UnusedVarianceModel => {
                (atoms::invalid_option(), atoms::sbas_iono_variance_model()).encode(env)
            }
        }
    }

    pub(crate) fn result<'a>(self, env: Env<'a>) -> Term<'a> {
        (atoms::error(), self.reason(env)).encode(env)
    }
}

impl SolveInputsTerm<'_> {
    /// The inputs of this epoch for a solve over `source`, with a refusal of an arithmetic
    /// that it would not use.
    pub(crate) fn over(self, source: &Source<'_>) -> NifResult<Result<Prepared, InputsRefusal>> {
        Ok(self.of_several(source)?.and_then(|prepared| {
            if prepared.unused_arithmetic {
                Err(InputsRefusal::UnusedArithmetic)
            } else {
                Ok(prepared)
            }
        }))
    }

    /// The inputs of this epoch for a solve of several epochs with one arithmetic, which
    /// [`Prepared::unused_arithmetic`] of every epoch refuses.
    pub(crate) fn of_several(
        self,
        source: &Source<'_>,
    ) -> NifResult<Result<Prepared, InputsRefusal>> {
        let receive_epoch = optional::<ResourceArc<ExactEpochResource>>(self.receive_epoch)?
            .map(|resource| resource.epoch);
        let klobuchar = optional(self.klobuchar)?.map(klobuchar_coeffs);
        let beidou_klobuchar = optional(self.beidou_klobuchar)?.map(klobuchar_coeffs);
        let grid = optional::<ResourceArc<SbasIonoGridResource>>(self.sbas_iono_grid)?
            .map(|resource| resource.grid.clone());
        let variance_model =
            crate::sbas::decode_optional_iono_variance_model(self.sbas_iono_variance_model)?;
        let (x, y, z, b) = self.initial_guess;
        let states_model = grid.is_some()
            || klobuchar.is_some()
            || beidou_klobuchar.is_some()
            || !matches!(
                self.galileo,
                GalileoTerm::Model(GalileoModelTerm::Broadcast)
            );

        let mut inputs = SolveInputs {
            observations: parse_observations(self.observations)?,
            t_rx_j2000_s: receive_epoch.map_or(self.t_rx_j2000_s, ExactEpoch::j2000_seconds),
            t_rx_second_of_day_s: self.t_rx_second_of_day_s,
            day_of_year: self.day_of_year,
            initial_guess: [x, y, z, b],
            corrections: Corrections {
                ionosphere: self.ionosphere,
                troposphere: self.troposphere,
            },
            klobuchar: klobuchar.unwrap_or(KlobucharCoeffs::UNSTATED),
            beidou_klobuchar,
            galileo_nequick: match self.galileo {
                GalileoTerm::Coefficients((ai0, ai1, ai2)) => {
                    Some(GalileoNequickCoeffs { ai0, ai1, ai2 })
                }
                GalileoTerm::Model(GalileoModelTerm::GpsKlobuchar) => {
                    Some(GalileoNequickCoeffs::USE_GPS_KLOBUCHAR)
                }
                GalileoTerm::Model(_) => None,
            },
            sbas_iono: grid,
            glonass_channels: self
                .glonass_channels
                .into_iter()
                .collect::<BTreeMap<_, _>>(),
            met: SurfaceMet {
                pressure_hpa: self.met.0,
                temperature_k: self.met.1,
                relative_humidity: self.met.2,
            },
            troposphere_model: self.troposphere_model.into(),
            robust: optional(self.robust)?.map(robust_config),
            pseudorange_code: self.pseudorange_code.into(),
            qzss_clock: self.qzss_clock.into(),
        };
        // The grid of the GEO is part of its corrections, unless the caller states another
        // ionosphere.
        if let (Some(sbas), false) = (source.sbas, states_model) {
            sbas.apply_ionosphere(&mut inputs, Some(self.ionosphere));
        }
        if let Some(model) = variance_model {
            match inputs.sbas_iono.take() {
                Some(grid) => inputs.sbas_iono = Some(grid.with_variance_model(model)),
                None if self.ionosphere => return Ok(Err(InputsRefusal::UnusedVarianceModel)),
                None => {}
            }
        }
        let unused_arithmetic = match check_galileo(
            &inputs,
            source,
            self.galileo,
            self.nequick_g_arithmetic,
            self.epoch_index,
        ) {
            Ok(()) => false,
            Err(InputsRefusal::UnusedArithmetic) => true,
            Err(refusal) => return Ok(Err(refusal)),
        };
        Ok(Ok(Prepared {
            unused_arithmetic,
            inputs,
            arithmetic: self.nequick_g_arithmetic.into(),
            receive_epoch,
        }))
    }
}

/// Refuse NeQuick-G without coefficients, and an arithmetic of it that nothing evaluates.
fn check_galileo(
    inputs: &SolveInputs,
    source: &Source<'_>,
    galileo: GalileoTerm,
    arithmetic: NequickArithmeticTerm,
    epoch_index: usize,
) -> Result<(), InputsRefusal> {
    let required = matches!(galileo, GalileoTerm::Model(GalileoModelTerm::NequickG));
    let fast = arithmetic == NequickArithmeticTerm::Fast;
    if !inputs.corrections.ionosphere || !(required || fast) {
        return Ok(());
    }
    let has_coefficients = inputs.sbas_iono.is_none()
        && match inputs.galileo_nequick {
            Some(coefficients) => coefficients != GalileoNequickCoeffs::USE_GPS_KLOBUCHAR,
            None => source
                .states
                .broadcast_ionosphere_at_gpst_j2000_s(inputs.t_rx_j2000_s)
                .galileo
                .is_some(),
        };
    let observed = inputs
        .observations
        .iter()
        .any(|observation| observation.satellite_id.system == GnssSystem::Galileo);
    if required && observed && !has_coefficients {
        return Err(InputsRefusal::MissingGalileoCoefficients { epoch_index });
    }
    if fast && !has_coefficients && !(required && !observed) {
        return Err(InputsRefusal::UnusedArithmetic);
    }
    Ok(())
}

/// `source` with the NeQuick-G arithmetic of the caller.
pub(crate) fn with_nequick_arithmetic<S: EphemerisSource + ?Sized>(
    source: &S,
    arithmetic: NequickGArithmetic,
) -> NequickGArithmeticSource<'_, S> {
    NequickGArithmeticSource::new(source, arithmetic)
}

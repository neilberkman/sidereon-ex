//! Named estimation strategies, the operation order they solve with and the policy of their
//! integers.

use rustler::{Error, NifMap, NifResult, NifUnitEnum};
use sidereon_core::estimation::{
    AmbiguityIdPolicy, DifferencingMode, EstimateOptions, FrameRecipe, NormalRecipe,
    PartialResolution, RangeRecipe, ResidualNormRecipe, ResolvedStrategy, SagnacRecipe, ScreenKind,
    SolverRecipe, StrategyId, Technique,
};

mod atoms {
    rustler::atoms! { invalid_option, strategy }
}

/// An enum of atoms for an enum of the core with the same variants.
macro_rules! named {
    ($($term:ident = $core:ident { $($variant:ident),+ $(,)? })+) => {$(
        #[derive(Clone, Copy, NifUnitEnum)]
        pub(crate) enum $term {
            $($variant,)+
        }

        impl From<$core> for $term {
            fn from(value: $core) -> Self {
                match value {
                    $($core::$variant => Self::$variant,)+
                }
            }
        }

        impl From<$term> for $core {
            fn from(value: $term) -> Self {
                match value {
                    $($term::$variant => Self::$variant,)+
                }
            }
        }
    )+};
}

named! {
    TechniqueTerm = Technique { Spp, Rtk, Ppp }
    RangeTerm = RangeRecipe {
        RtklibSatpossPseudorange,
        SppMeasuredPseudorangeFixedIter,
        ObservableRoundedMicrosecondFixedIter,
        RtkProvidedTxFirstOrderSagnac,
        CanonicalLightTimeClosedFormSagnac,
    }
    SagnacTerm = SagnacRecipe { ClosedFormZRotation, RtklibFirstOrderScalar, Off }
    FrameTerm = FrameRecipe { SppSkyfieldAuThreeIter, DopEnuRotation, CanonicalWgs84 }
    NormalTerm = NormalRecipe {
        SppWeightedResidualFiniteDifference,
        RtkDoubleDifferenceBlockFirstTie,
        PppDenseLastTie,
        CanonicalSquareRoot,
    }
    SolverTerm = SolverRecipe {
        NalgebraTrfLegacy,
        FlatGaussianFirstTie,
        DenseGaussianLastTie,
        ScipyHostLapackReference,
        OwnedDeterministicCholesky,
        OwnedDeterministicTrf,
    }
    ScreenTerm = ScreenKind { RaimChiSquare, RtkFixedResidualValidation, PppFloatLeaveOneOut }
    ResidualNormTerm = ResidualNormRecipe { RtkInverseSigmaResidual, PppInverseSigmaMagnitude }
    DifferencingTerm = DifferencingMode { DoubleDifferencePerSystemReference, Undifferenced }
}

/// The `:strategy` of a solve.
#[derive(Clone, Copy, NifUnitEnum)]
pub(crate) enum StrategyTerm {
    Reference,
    Canonical,
    OwnedDeterministic,
}

impl StrategyTerm {
    fn id(self, technique: Technique) -> NifResult<StrategyId> {
        match (self, technique) {
            (Self::Reference, Technique::Spp) => Ok(StrategyId::spp_reference()),
            (Self::Reference, Technique::Rtk) => Ok(StrategyId::rtk_reference()),
            (Self::Reference, Technique::Ppp) => Ok(StrategyId::ppp_reference()),
            (Self::Canonical, technique) => Ok(StrategyId::Canonical { technique }),
            (Self::OwnedDeterministic, Technique::Spp) => Ok(StrategyId::spp_owned_deterministic()),
            (Self::OwnedDeterministic, _) => Err(no_such_strategy()),
        }
    }

    pub(crate) fn options(self, technique: Technique) -> NifResult<EstimateOptions> {
        self.id(technique).map(EstimateOptions::new)
    }
}

/// The refusal of a strategy that the technique of the solve does not have.
pub(crate) fn no_such_strategy() -> Error {
    Error::Term(Box::new((atoms::invalid_option(), atoms::strategy())))
}

/// An estimation returned the result or the error of another technique than its input.
pub(crate) fn foreign_result() -> Error {
    Error::RaiseTerm(Box::new("estimation result of another technique"))
}

#[derive(NifMap)]
pub(crate) struct RecipeTerm {
    range: RangeTerm,
    sagnac: SagnacTerm,
    frame: FrameTerm,
    normal: NormalTerm,
    solver: SolverTerm,
}

#[derive(NifMap)]
pub(crate) struct ScreenDescription {
    kind: ScreenTerm,
    residual_norm: Option<ResidualNormTerm>,
}

#[derive(NifMap)]
pub(crate) struct StrategyDescription {
    technique: TechniqueTerm,
    strategy: StrategyTerm,
    recipe: RecipeTerm,
    screens: Vec<ScreenDescription>,
}

#[rustler::nif]
fn estimation_strategy_describe(
    technique: TechniqueTerm,
    strategy: StrategyTerm,
) -> NifResult<StrategyDescription> {
    let resolved = ResolvedStrategy::resolve(strategy.id(technique.into())?)
        .map_err(|_| no_such_strategy())?;
    let recipe = resolved.recipe;
    Ok(StrategyDescription {
        technique,
        strategy,
        recipe: RecipeTerm {
            range: recipe.range.into(),
            sagnac: recipe.sagnac.into(),
            frame: recipe.frame.into(),
            normal: recipe.normal.into(),
            solver: recipe.solver.into(),
        },
        screens: resolved
            .screens
            .iter()
            .map(|&kind| ScreenDescription {
                kind: kind.into(),
                residual_norm: kind.residual_norm().map(Into::into),
            })
            .collect(),
    })
}

/// The solve whose integers a policy describes.
#[derive(Clone, Copy, NifUnitEnum)]
enum FixedSolveTerm {
    RtkStatic,
    RtkSequential,
    Ppp,
}

#[derive(NifMap)]
struct AmbiguityPolicyTerm {
    differencing: DifferencingTerm,
    float_only_gating: bool,
    partial_min_ambiguities: Option<usize>,
    ratio_threshold: f64,
}

#[rustler::nif]
fn estimation_ambiguity_policy(
    solve: FixedSolveTerm,
    ratio_threshold: f64,
    partial_min_ambiguities: usize,
) -> AmbiguityPolicyTerm {
    let policy = match solve {
        FixedSolveTerm::RtkStatic => {
            AmbiguityIdPolicy::rtk_static(ratio_threshold, partial_min_ambiguities)
        }
        FixedSolveTerm::RtkSequential => AmbiguityIdPolicy::rtk_sequential(ratio_threshold),
        FixedSolveTerm::Ppp => AmbiguityIdPolicy::ppp(ratio_threshold),
    };
    AmbiguityPolicyTerm {
        differencing: policy.differencing.into(),
        float_only_gating: policy.float_only_gating,
        partial_min_ambiguities: match policy.partial {
            PartialResolution::Disabled => None,
            PartialResolution::Exhaustive { min_ambiguities } => Some(min_ambiguities),
        },
        ratio_threshold: policy.ratio_threshold,
    }
}

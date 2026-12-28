//! The state derivative of a force and the difference quotients of a force of the caller.

use std::sync::{Mutex, PoisonError};

use crate::analytic::{decode_state, encode_state, StateTerm};
use crate::callback::{nif_with_functions, Function};
use crate::earth_orientation::{propagation_context, ContextResource};
use crate::force_models::{encode_vector, force_result, ForceInput, Partials};
use crate::Vec3;
use nalgebra::Vector3;
use rustler::{Encoder, Env, NifResult, ResourceArc, Term};
use sidereon_core::astro::error::PropagationError;
use sidereon_core::astro::forces::{difference_quotient_partials, ForceModel};
use sidereon_core::astro::integrators::DynamicsModel;
use sidereon_core::astro::propagator::{OrbitalDynamics, PropagationContext};
use sidereon_core::astro::state::CartesianState;

#[rustler::nif(schedule = "DirtyCpu")]
fn force_state_derivative(
    env: Env<'_>,
    model: ForceInput,
    state: StateTerm,
    context: Option<ResourceArc<ContextResource>>,
) -> Term<'_> {
    let force = model.into_force();
    let dynamics = OrbitalDynamics {
        force_model: force.as_ref(),
    };
    force_result(
        env,
        dynamics
            .derivative(&decode_state(state), &propagation_context(context))
            .map(|rates| {
                (
                    encode_vector(rates.dpos_km_s),
                    encode_vector(rates.dvel_km_s2),
                )
            }),
    )
}

/// A force that the caller evaluates at the states that it is asked for.
///
/// A force model belongs to every thread, and a function of the caller stays on the thread
/// of its calculation. So the model knows the accelerations given so far, and an unknown
/// state ends the calculation, which [`with_answers`] starts again with its acceleration.
#[derive(Default)]
struct Answers(Mutex<Known>);

#[derive(Default)]
struct Known {
    accelerations: Vec<([u64; 7], Vector3<f64>)>,
    unknown: Option<CartesianState>,
}

fn bits(state: &CartesianState) -> [u64; 7] {
    let ([x, y, z], [vx, vy, vz]) = (state.position_array(), state.velocity_array());
    [state.epoch_tdb_seconds, x, y, z, vx, vy, vz].map(f64::to_bits)
}

impl ForceModel for Answers {
    fn acceleration(
        &self,
        state: &CartesianState,
        _context: &PropagationContext,
    ) -> Result<Vector3<f64>, PropagationError> {
        let mut known = self.0.lock().unwrap_or_else(PoisonError::into_inner);
        let wanted = bits(state);
        if let Some((_, value)) = known.accelerations.iter().find(|(at, _)| *at == wanted) {
            return Ok(*value);
        }
        known.unknown = Some(*state);
        Err(PropagationError::ForceModelFailure(
            "the acceleration at this state is not known yet".to_owned(),
        ))
    }
}

/// The result of `calculate` with the accelerations of `function`.
fn with_answers<T>(
    function: &Function,
    calculate: impl Fn(&Answers) -> Result<T, PropagationError>,
) -> Result<T, PropagationError> {
    let mut answers = Answers::default();
    loop {
        let result = calculate(&answers);
        let known = answers.0.get_mut().unwrap_or_else(PoisonError::into_inner);
        let Some(state) = known.unknown.take() else {
            return result;
        };
        let (x, y, z): Vec3 = function.ask((encode_state(state),));
        known
            .accelerations
            .push((bits(&state), Vector3::new(x, y, z)));
    }
}

/// The partials of a force model, or of a function of the state.
fn force_difference_quotients<'a>(
    env: Env<'a>,
    model: Term<'a>,
    parameters: Vec<f64>,
    state: StateTerm,
    context: Option<ResourceArc<ContextResource>>,
) -> NifResult<Term<'a>> {
    let state = decode_state(state);
    let context = propagation_context(context);
    let partials = match model.decode::<ForceInput>() {
        Ok(model) => {
            difference_quotient_partials(model.into_force().as_ref(), &parameters, &state, &context)
        }
        Err(_) => with_answers(&Function::decode(model)?, |answers| {
            difference_quotient_partials(answers, &[], &state, &context)
        }),
    };
    Ok(force_result(env, partials.map(Partials::from)).encode(env))
}

nif_with_functions!(force_difference_quotients(
    model, parameters, state, context
));

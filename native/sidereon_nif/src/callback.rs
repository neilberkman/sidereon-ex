//! Functions of the caller inside a native calculation.
//!
//! A NIF cannot call Elixir. `Sidereon.NifCallback` therefore starts a calculation with
//! functions of the caller here, on a thread of its own, and waits for its messages. The
//! thread asks the calling process for each value ([`Function::ask`]) and blocks; no
//! scheduler waits for it. When a function fails or the calling process ends, the thread
//! unwinds, and the calculation leaves no result.

use std::cell::RefCell;
use std::panic::{catch_unwind, resume_unwind, AssertUnwindSafe};
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{Condvar, Mutex, MutexGuard, PoisonError};

use rustler::codegen_runtime::inventory;
use rustler::env::SavedTerm;
use rustler::{
    Atom, Encoder, Env, Error, LocalPid, Monitor, NifResult, OwnedEnv, Resource, ResourceArc, Term,
};

mod atoms {
    rustler::atoms! {
        ok,
        ask,
        returned,
        raised,
        badarg,
        nif_panicked,
        no_caller,
        thread_not_started,
        error,
        poisoned_resource,
        resource_in_use
    }
}

/// A NIF that also runs on a thread of its own. [`nif_with_functions`] registers it.
pub(crate) struct NifWithFunctions {
    pub(crate) name: &'static str,
    pub(crate) arity: usize,
    pub(crate) call: for<'a> fn(Env<'a>, &[Term<'a>]) -> NifResult<Term<'a>>,
}

inventory::collect!(NifWithFunctions);

/// What a NIF returns, as a result of terms.
pub(crate) trait Returned<'a> {
    fn returned(self, env: Env<'a>) -> NifResult<Term<'a>>;
}

impl<'a> Returned<'a> for Term<'a> {
    fn returned(self, _env: Env<'a>) -> NifResult<Term<'a>> {
        Ok(self)
    }
}

impl<'a, T: Encoder> Returned<'a> for NifResult<T> {
    fn returned(self, env: Env<'a>) -> NifResult<Term<'a>> {
        self.map(|value| value.encode(env))
    }
}

/// Make a function of this module a NIF on a dirty scheduler that also takes functions of
/// the caller: `nif_with_functions!(name(first, second))` names it and its arguments
/// without the environment. `nif_with_functions!(short name(..))` leaves a call without
/// functions on its scheduler.
macro_rules! nif_with_functions {
    (short $name:ident($($arg:ident),* $(,)?)) => {
        crate::callback::nif_with_functions!(@ "Normal", $name($($arg),*));
    };
    ($name:ident($($arg:ident),* $(,)?)) => {
        crate::callback::nif_with_functions!(@ "DirtyCpu", $name($($arg),*));
    };
    (@ $schedule:literal, $name:ident($($arg:ident),*)) => {
        const _: () = {
            fn call<'a>(
                env: rustler::Env<'a>,
                args: &[rustler::Term<'a>],
            ) -> rustler::NifResult<rustler::Term<'a>> {
                let [$($arg),*] = args else {
                    return Err(rustler::Error::BadArg);
                };
                crate::callback::Returned::returned($name(env, $($arg.decode()?),*), env)
            }

            #[rustler::nif(schedule = $schedule)]
            #[allow(clippy::too_many_arguments)]
            fn $name<'a>(
                env: rustler::Env<'a>,
                $($arg: rustler::Term<'a>),*
            ) -> rustler::NifResult<rustler::Term<'a>> {
                call(env, &[$($arg),*])
            }

            rustler::codegen_runtime::inventory::submit!(crate::callback::NifWithFunctions {
                name: stringify!($name),
                arity: [$(stringify!($arg)),*].len(),
                call,
            });
        };
    };
}
pub(crate) use nif_with_functions;

/// A calculation on its thread, as the calling process holds it.
pub(crate) struct Calculation {
    state: Mutex<State>,
    changed: Condvar,
}

#[derive(Default)]
struct State {
    answer: Option<Kept>,
    /// The reference of the message that the calling process waits for.
    reply: Option<Kept>,
    ended: bool,
}

/// A term outside of an environment of the runtime.
struct Kept {
    env: OwnedEnv,
    term: SavedTerm,
}

impl Kept {
    fn new(term: Term<'_>) -> Self {
        let env = OwnedEnv::new();
        let term = env.save(term);
        Self { env, term }
    }

    fn with<R>(&self, f: impl FnOnce(Term<'_>) -> R) -> R {
        self.env.run(|env| f(self.term.load(env)))
    }
}

impl Calculation {
    fn state(&self) -> MutexGuard<'_, State> {
        self.state.lock().unwrap_or_else(PoisonError::into_inner)
    }

    fn end(&self) {
        self.state().ended = true;
        self.changed.notify_all();
    }

    /// The reference that the next message to the calling process starts with.
    fn reply<'a>(&self, env: Env<'a>) -> Option<Term<'a>> {
        self.state()
            .reply
            .as_ref()
            .map(|reply| reply.with(|term| term.in_env(env)))
    }

    /// The next answer, or `None` once the calculation has ended.
    fn answer(&self) -> Option<Kept> {
        let mut state = self.state();
        loop {
            if state.ended {
                return None;
            }
            if let Some(answer) = state.answer.take() {
                return Some(answer);
            }
            state = self
                .changed
                .wait(state)
                .unwrap_or_else(PoisonError::into_inner);
        }
    }
}

#[rustler::resource_impl]
impl Resource for Calculation {
    fn down<'a>(&'a self, _env: Env<'a>, _pid: LocalPid, _monitor: Monitor) {
        self.end();
    }
}

/// The unwinding of a calculation that gets no more answers.
struct Ended;

/// The calling process of the calculation on this thread.
#[derive(Clone)]
struct Caller {
    calculation: ResourceArc<Calculation>,
    pid: LocalPid,
}

thread_local! {
    static CALLER: RefCell<Option<Caller>> = const { RefCell::new(None) };
}

/// A function of the caller, by its place among those of the call. It stays on the thread
/// of the calculation: another thread that waited for the calling process could hold what a
/// function of the caller needs.
pub(crate) struct Function {
    caller: Caller,
    index: usize,
    one_thread: std::marker::PhantomData<*const ()>,
}

impl Function {
    /// The function that `Sidereon.NifCallback` numbered.
    pub(crate) fn decode(term: Term<'_>) -> NifResult<Self> {
        let index = term.decode()?;
        let caller = CALLER
            .with_borrow(Clone::clone)
            .ok_or_else(|| Error::RaiseTerm(Box::new(atoms::no_caller())))?;
        Ok(Self {
            caller,
            index,
            one_thread: std::marker::PhantomData,
        })
    }

    /// Call the function in the calling process. `args` is a tuple of its arguments. The
    /// Elixir side returns only values that `T` decodes.
    pub(crate) fn ask<T: for<'a> rustler::Decoder<'a>>(&self, args: impl Encoder) -> T {
        let Caller { calculation, pid } = &self.caller;
        let question = OwnedEnv::new().send_and_clear(pid, |env| {
            (calculation.reply(env), atoms::ask(), (self.index, args)).encode(env)
        });
        let answer = question.ok().and_then(|()| calculation.answer());
        let Some(answer) = answer else {
            resume_unwind(Box::new(Ended));
        };
        answer
            .with(|term| term.decode())
            .unwrap_or_else(|_| resume_unwind(Box::new("a value of another type")))
    }
}

/// Whether this thread runs a calculation with functions of the caller.
pub(crate) fn asks_caller() -> bool {
    CALLER.with_borrow(Option::is_some)
}

/// The value of a resource that calls read and change.
///
/// A calculation with functions of the caller does not hold the lock, since one of them
/// could ask for the same value: it changes a copy, which takes the place of the value when
/// the calculation returns. Until then other changes are refused, and a read gives the value
/// of before. A function that fails leaves the value as it was.
pub(crate) struct Shared<T> {
    held: Mutex<Held<T>>,
}

struct Held<T> {
    value: T,
    in_use: bool,
}

/// Why a [`Shared`] value is not at hand.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum NotShared {
    /// A change of the value ended in the middle.
    Poisoned,
    /// A calculation with functions of the caller changes the value.
    InUse,
}

impl NotShared {
    /// `{:error, reason}`.
    pub(crate) fn term(self, env: Env<'_>) -> Term<'_> {
        let reason = match self {
            Self::Poisoned => atoms::poisoned_resource(),
            Self::InUse => atoms::resource_in_use(),
        };
        (atoms::error(), reason).encode(env)
    }
}

impl<T: Clone> Shared<T> {
    pub(crate) const fn new(value: T) -> Self {
        Self {
            held: Mutex::new(Held {
                value,
                in_use: false,
            }),
        }
    }

    pub(crate) fn read<R>(&self, f: impl FnOnce(&T) -> R) -> Result<R, NotShared> {
        let held = self.held.lock().map_err(|_| NotShared::Poisoned)?;
        Ok(f(&held.value))
    }

    pub(crate) fn change<R>(&self, f: impl FnOnce(&mut T) -> R) -> Result<R, NotShared> {
        let mut held = self.held.lock().map_err(|_| NotShared::Poisoned)?;
        if held.in_use {
            return Err(NotShared::InUse);
        }
        if !asks_caller() {
            return Ok(f(&mut held.value));
        }
        held.in_use = true;
        let mut copy = held.value.clone();
        drop(held);
        let use_of = InUse(self);
        let result = f(&mut copy);
        self.held
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .value = copy;
        drop(use_of);
        Ok(result)
    }
}

/// The use of a [`Shared`] value by one calculation, which ends with it in any case.
struct InUse<'a, T>(&'a Shared<T>);

impl<T> Drop for InUse<'_, T> {
    fn drop(&mut self) {
        self.0
            .held
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .in_use = false;
    }
}

/// Start the NIF `name` on a thread of its own. Its messages to the calling process are
/// `{reply, :ask, {index, args}}`, and one last `{reply, :returned, term}` or
/// `{reply, :raised, reason}`. `reply` is the reference that the calling process has
/// handed over last, here or with an answer.
///
/// The copy of the arguments can take longer than a scheduler may be held.
#[rustler::nif(schedule = "DirtyCpu")]
fn callback_start<'a>(
    env: Env<'a>,
    reply: Term<'a>,
    name: Atom,
    args: Vec<Term<'a>>,
) -> NifResult<ResourceArc<Calculation>> {
    let name = name.to_term(env).atom_to_string()?;
    let nif = inventory::iter::<NifWithFunctions>
        .into_iter()
        .find(|nif| nif.name == name && nif.arity == args.len())
        .ok_or(Error::BadArg)?;
    let calculation = ResourceArc::new(Calculation {
        state: Mutex::new(State {
            reply: Some(Kept::new(reply)),
            ..State::default()
        }),
        changed: Condvar::new(),
    });
    let caller = Caller {
        calculation: calculation.clone(),
        pid: env.pid(),
    };
    // A process that has ended since is not there to answer.
    if calculation.monitor(Some(env), &caller.pid).is_none() {
        calculation.end();
    }
    let call = OwnedEnv::new();
    let args = call.save(args);
    std::thread::Builder::new()
        .name("sidereon-callback".to_owned())
        // The stack of a dirty scheduler is as large.
        .stack_size(8 << 20)
        .spawn(move || {
            RUNNING.fetch_add(1, Ordering::SeqCst);
            calculate(nif, &call, &args, &caller);
            RUNNING.fetch_sub(1, Ordering::SeqCst);
        })
        .map_err(|_| Error::RaiseTerm(Box::new(atoms::thread_not_started())))?;
    Ok(calculation)
}

/// The calculations that are on a thread of their own now.
static RUNNING: AtomicUsize = AtomicUsize::new(0);

#[rustler::nif]
fn callback_running() -> usize {
    RUNNING.load(Ordering::SeqCst)
}

fn calculate(nif: &NifWithFunctions, call: &OwnedEnv, args: &SavedTerm, caller: &Caller) {
    CALLER.set(Some(caller.clone()));
    call.run(|env| {
        let result = catch_unwind(AssertUnwindSafe(|| {
            let args: Vec<Term<'_>> = args.load(env).decode()?;
            (nif.call)(env, &args)
        }));
        let (kind, value) = match result {
            Ok(Ok(term)) => (atoms::returned(), term),
            Ok(Err(error)) => failure(env, error),
            Err(_) => (atoms::raised(), atoms::nif_panicked().encode(env)),
        };
        // The calling process may have ended.
        let _ = env.send(&caller.pid, (caller.calculation.reply(env), kind, value));
    });
}

/// What the error of a NIF gives in the calling process.
fn failure(env: Env<'_>, error: Error) -> (Atom, Term<'_>) {
    let named = |name: &str| {
        Atom::from_str(env, name).map_or_else(|_| name.encode(env), |atom| atom.encode(env))
    };
    match error {
        Error::BadArg => (atoms::raised(), atoms::badarg().encode(env)),
        Error::Atom(name) => (atoms::returned(), named(name)),
        Error::RaiseAtom(name) => (atoms::raised(), named(name)),
        Error::RaiseTerm(term) => (atoms::raised(), term.encode(env)),
        Error::Term(term) => (atoms::returned(), env.error_tuple(term.encode(env))),
    }
}

/// The value of the function that the calculation asked for, and the reference of the next
/// message.
#[rustler::nif]
fn callback_answer(
    calculation: ResourceArc<Calculation>,
    reply: Term<'_>,
    value: Term<'_>,
) -> Atom {
    let (reply, value) = (Kept::new(reply), Kept::new(value));
    let mut state = calculation.state();
    state.reply = Some(reply);
    state.answer = Some(value);
    drop(state);
    calculation.changed.notify_all();
    atoms::ok()
}

/// End a calculation whose function gave no value. Its last message starts with `reply`.
#[rustler::nif]
fn callback_end(calculation: ResourceArc<Calculation>, reply: Term<'_>) -> Atom {
    calculation.state().reply = Some(Kept::new(reply));
    calculation.end();
    atoms::ok()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_change_that_panics_poisons_the_value_without_functions_of_the_caller() {
        let shared = Shared::new(1);
        assert_eq!(shared.change(|value| std::mem::replace(value, 2)), Ok(1));
        assert_eq!(shared.read(|value| *value), Ok(2));
        let panicked = catch_unwind(AssertUnwindSafe(|| {
            let _ = shared.change(|_| panic!("ends in the middle"));
        }));
        assert!(panicked.is_err());
        assert_eq!(shared.read(|value| *value), Err(NotShared::Poisoned));
    }
}

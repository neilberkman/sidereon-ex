//! Finiteness of result terms.
//!
//! A BEAM float cannot hold an infinity or NaN, and encoding one fails the call
//! without naming the reason. Arithmetic on finite arguments can overflow, so a
//! result that can do so is checked before it is encoded.

use rustler::{Decoder, Encoder, Env, Error, NifResult, Resource, ResourceArc, Term};

mod atoms {
    rustler::atoms! { nil, infinity, neg_infinity }
}

/// A float whose infinity or NaN is an answer of the core and no failure: an
/// infinity crosses as `:infinity` or `:neg_infinity`, and NaN, a value that is
/// not defined, as `nil`.
#[derive(Debug, Clone, Copy, PartialEq)]
pub(crate) struct Extended(pub f64);

impl Encoder for Extended {
    fn encode<'a>(&self, env: Env<'a>) -> Term<'a> {
        if self.0.is_nan() {
            atoms::nil().encode(env)
        } else if self.0 == f64::INFINITY {
            atoms::infinity().encode(env)
        } else if self.0 == f64::NEG_INFINITY {
            atoms::neg_infinity().encode(env)
        } else {
            self.0.encode(env)
        }
    }
}

impl<'a> Decoder<'a> for Extended {
    fn decode(term: Term<'a>) -> NifResult<Self> {
        if let Ok(value) = term.decode::<f64>() {
            return Ok(Self(value));
        }
        let atom: rustler::Atom = term.decode()?;
        if atom == atoms::infinity() {
            Ok(Self(f64::INFINITY))
        } else if atom == atoms::neg_infinity() {
            Ok(Self(f64::NEG_INFINITY))
        } else {
            Err(Error::BadArg)
        }
    }
}

pub(crate) trait Finite {
    /// Whether every float of the value is finite.
    fn all_finite(&self) -> bool;
}

/// The value if every float of it is finite, else the error.
pub(crate) fn finite_or<T: Finite, E>(value: T, error: E) -> Result<T, E> {
    if value.all_finite() {
        Ok(value)
    } else {
        Err(error)
    }
}

impl Finite for f64 {
    fn all_finite(&self) -> bool {
        self.is_finite()
    }
}

macro_rules! always_finite {
    ($($type:ty),*) => {
        $(impl Finite for $type {
            fn all_finite(&self) -> bool {
                true
            }
        })*
    };
}

always_finite!(bool, i32, u64, usize, String);

impl<T: Resource> Finite for ResourceArc<T> {
    fn all_finite(&self) -> bool {
        true
    }
}

/// A term is encoded already.
impl Finite for Term<'_> {
    fn all_finite(&self) -> bool {
        true
    }
}

impl<T: Finite> Finite for Option<T> {
    fn all_finite(&self) -> bool {
        self.iter().all(Finite::all_finite)
    }
}

impl<T: Finite> Finite for Vec<T> {
    fn all_finite(&self) -> bool {
        self.iter().all(Finite::all_finite)
    }
}

macro_rules! finite_tuple {
    ($(($($name:ident: $index:tt),*)),* $(,)?) => {
        $(impl<$($name: Finite),*> Finite for ($($name,)*) {
            fn all_finite(&self) -> bool {
                $(self.$index.all_finite())&&*
            }
        })*
    };
}

finite_tuple!(
    (A: 0, B: 1),
    (A: 0, B: 1, C: 2),
    (A: 0, B: 1, C: 2, D: 3),
    (A: 0, B: 1, C: 2, D: 3, E: 4),
    (A: 0, B: 1, C: 2, D: 3, E: 4, F: 5),
    (A: 0, B: 1, C: 2, D: 3, E: 4, F: 5, G: 6),
);

//! Integers of 8 and 16 bits as arguments and fields of the native functions.
//!
//! The decoder of rustler for `u8`, `u16`, `i8` and `i16` reads 32 bits and drops
//! the upper ones, so that 256 arrives as 0. `Int` reads the whole number and
//! refuses one that the type cannot hold.

use rustler::{Decoder, Encoder, Env, Error, NifResult, Term};

/// A number that arrives as it was stated or not at all.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord, Hash, Default)]
pub struct Int<T>(pub T);

impl<'a, T: TryFrom<i64> + 'a> Decoder<'a> for Int<T> {
    fn decode(term: Term<'a>) -> NifResult<Self> {
        let value: i64 = term.decode()?;
        T::try_from(value).map(Self).map_err(|_| Error::BadArg)
    }
}

impl<T: Encoder> Encoder for Int<T> {
    fn encode<'a>(&self, env: Env<'a>) -> Term<'a> {
        self.0.encode(env)
    }
}

/// A bit of a message: the integer 0 or 1 and no other.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) struct Bit(pub u8);

impl<'a> Decoder<'a> for Bit {
    fn decode(term: Term<'a>) -> NifResult<Self> {
        match term.decode::<i64>()? {
            0 => Ok(Self(0)),
            1 => Ok(Self(1)),
            _ => Err(Error::BadArg),
        }
    }
}

/// The bits of a list.
pub(crate) fn bits(list: Vec<Bit>) -> Vec<u8> {
    list.into_iter().map(|Bit(bit)| bit).collect()
}

/// The numbers of a list.
pub(crate) fn values<T>(list: Vec<Int<T>>) -> Vec<T> {
    list.into_iter().map(|Int(value)| value).collect()
}

/// A list as it goes back.
pub(crate) fn ints<T>(list: Vec<T>) -> Vec<Int<T>> {
    list.into_iter().map(Int).collect()
}

/// A number that may be absent.
pub(crate) fn optional<T>(value: Option<Int<T>>) -> Option<T> {
    value.map(|Int(value)| value)
}

#[cfg(test)]
mod tests;

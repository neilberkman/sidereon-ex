//! Rustler boundary for ocean loading coefficients in BLQ files.
//!
//! Reading and writing are `sidereon_core::tides`; these entry points convert the blocks.

use rustler::{Atom, Encoder, Env, NifMap, NifResult, Term};
use sidereon_core::tides::{
    parse_ocean_loading_blq_block, parse_ocean_loading_blq_blocks, write_ocean_loading_blq_blocks,
    OceanLoadingBlq, OceanLoadingBlqBlock, OceanLoadingBlqComment, OceanLoadingBlqCommentPlacement,
    TideError,
};

use crate::tides::TideErrorFields;

mod atoms {
    rustler::atoms! { ok, error, before_station, before_row, after_rows }
}

/// A station block: rows are up, west and south, columns the eleven constituents.
#[derive(NifMap)]
struct BlockTerm<'a> {
    station: String,
    amplitude_m: Vec<Vec<f64>>,
    phase_deg: Vec<Vec<f64>>,
    comments: Vec<(Term<'a>, String)>,
}

fn block_term<'a>(env: Env<'a>, block: &OceanLoadingBlqBlock) -> BlockTerm<'a> {
    let rows = |matrix: &[[f64; 11]; 3]| matrix.iter().map(|row| row.to_vec()).collect();
    BlockTerm {
        station: block.station.clone(),
        amplitude_m: rows(&block.coefficients.amplitude_m),
        phase_deg: rows(&block.coefficients.phase_deg),
        comments: block
            .comments
            .iter()
            .map(|comment| (placement_term(env, comment.placement), comment.line.clone()))
            .collect(),
    }
}

fn placement_term<'a>(env: Env<'a>, placement: OceanLoadingBlqCommentPlacement) -> Term<'a> {
    match placement {
        OceanLoadingBlqCommentPlacement::BeforeStation => atoms::before_station().encode(env),
        OceanLoadingBlqCommentPlacement::BeforeRow(row) => (atoms::before_row(), row).encode(env),
        OceanLoadingBlqCommentPlacement::AfterRows => atoms::after_rows().encode(env),
    }
}

fn placement(term: Term<'_>) -> NifResult<OceanLoadingBlqCommentPlacement> {
    if let Ok((tag, row)) = term.decode::<(Atom, usize)>() {
        if tag == atoms::before_row() {
            return Ok(OceanLoadingBlqCommentPlacement::BeforeRow(row));
        }
    } else if let Ok(tag) = term.decode::<Atom>() {
        if tag == atoms::before_station() {
            return Ok(OceanLoadingBlqCommentPlacement::BeforeStation);
        }
        if tag == atoms::after_rows() {
            return Ok(OceanLoadingBlqCommentPlacement::AfterRows);
        }
    }
    Err(rustler::Error::BadArg)
}

fn rows(matrix: Vec<Vec<f64>>) -> NifResult<[[f64; 11]; 3]> {
    let rows = matrix
        .into_iter()
        .map(|row| row.try_into().map_err(|_| rustler::Error::BadArg))
        .collect::<NifResult<Vec<[f64; 11]>>>()?;
    rows.try_into().map_err(|_| rustler::Error::BadArg)
}

fn block(term: BlockTerm<'_>) -> NifResult<OceanLoadingBlqBlock> {
    Ok(OceanLoadingBlqBlock {
        station: term.station,
        coefficients: OceanLoadingBlq {
            amplitude_m: rows(term.amplitude_m)?,
            phase_deg: rows(term.phase_deg)?,
        },
        comments: term
            .comments
            .into_iter()
            .map(|(place, line)| {
                Ok(OceanLoadingBlqComment {
                    placement: placement(place)?,
                    line,
                })
            })
            .collect::<NifResult<_>>()?,
    })
}

fn result<'a, T: Encoder>(env: Env<'a>, result: Result<T, TideError>) -> Term<'a> {
    match result {
        Ok(value) => (atoms::ok(), value).encode(env),
        Err(error) => (atoms::error(), TideErrorFields::from(error)).encode(env),
    }
}

/// The station blocks of a BLQ text.
#[rustler::nif(schedule = "DirtyCpu")]
fn ocean_loading_blq_blocks<'a>(env: Env<'a>, text: &str) -> Term<'a> {
    let blocks = parse_ocean_loading_blq_blocks(text);
    let terms = blocks.map(|blocks| {
        blocks
            .iter()
            .map(|block| block_term(env, block))
            .collect::<Vec<_>>()
    });
    result(env, terms)
}

/// The one station block of a BLQ text.
#[rustler::nif(schedule = "DirtyCpu")]
fn ocean_loading_blq_block<'a>(env: Env<'a>, text: &str) -> Term<'a> {
    let block = parse_ocean_loading_blq_block(text);
    result(env, block.map(|block| block_term(env, &block)))
}

/// The BLQ text of station blocks.
#[rustler::nif(schedule = "DirtyCpu")]
fn ocean_loading_blq_write<'a>(env: Env<'a>, blocks: Vec<BlockTerm<'a>>) -> NifResult<Term<'a>> {
    let blocks = blocks
        .into_iter()
        .map(block)
        .collect::<NifResult<Vec<_>>>()?;
    Ok(result(env, write_ocean_loading_blq_blocks(&blocks)))
}

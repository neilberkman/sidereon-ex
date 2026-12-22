//! Rustler boundary for the memory-mappable terrain store.
//!
//! The core owns DTED conversion, store parsing, datum conversion, and lookup
//! numerics. This module keeps parsed stores and optional 15-minute EGM96 grids
//! behind read-only resource handles. Terrain coordinates cross the boundary as
//! `(longitude_deg, latitude_deg)` pairs, matching the core terrain API.

use std::sync::{RwLock, RwLockReadGuard, RwLockWriteGuard};

use rustler::{Binary, Encoder, Env, Error, NifResult, OwnedBinary, ResourceArc, Term};
use sidereon_core::geoid::GeoidError;
use sidereon_core::terrain::{DtedHorizontalDatum, DtedInterpolation, DtedLookupOptions};
use sidereon_core::terrain_store::{
    dted_tile_list_to_mmap_store, dted_tree_to_mmap_store, terrain_store_checksum64,
    write_dted_tile_list_to_mmap_store, write_dted_tree_to_mmap_store, DtedTileListEntry,
    Egm96FifteenMinuteGeoid, EllipsoidalHeightM, MmapTerrain, OrthometricHeightM,
    TerrainDatumError, TerrainGeoidModel, TerrainStoreError, TerrainStoreTileIndex, TerrainTileId,
    VerticalDatum,
};
use sidereon_core::DigestProvenance;

mod atoms {
    rustler::atoms! {
        ok,
        error,
        invalid_input,
        egm96_msl_orthometric,
        io,
        parse,
        unsupported_version,
        unsupported_datum,
        duplicate_tile,
        tile_id_mismatch,
        checksum,
        attested_checksum_mismatch,
        verified,
        attested,
        terrain,
        geoid,
        missing_egm96_dac,
        tile_id_out_of_range,
        tile_bounds_mismatch,
        non_wgs84_tile,
        unhandled,
        unknown_terrain_elevation,
        non_wgs84_terrain_tile,
        missing_terrain_tile,
        terrain_tile,
        tile,
        terrain_tile_origin,
        geoid_invalid_dimensions,
        geoid_invalid_spacing,
        geoid_non_finite_value,
        geoid_parse,
        wgs84,
        wgs72,
        unstated,
        other
    }
}

/// The horizontal datum a DTED tile's DSI record states: `:wgs84`, `:wgs72`,
/// `:unstated` (blank or zero-filled), or `{:other, text}` as read.
pub(crate) fn horizontal_datum_term<'a>(env: Env<'a>, datum: &DtedHorizontalDatum) -> Term<'a> {
    match datum {
        DtedHorizontalDatum::Wgs84 => atoms::wgs84().encode(env),
        DtedHorizontalDatum::Wgs72 => atoms::wgs72().encode(env),
        DtedHorizontalDatum::Unstated => atoms::unstated().encode(env),
        DtedHorizontalDatum::Other(text) => (atoms::other(), text.as_str()).encode(env),
        other => (atoms::other(), other.to_string()).encode(env),
    }
}

/// The typed reason for a terrain lookup the core refuses because of the
/// product rather than the query: a posting holding the DTED null value
/// (`{:unknown_terrain_elevation, lat_index, lon_index, latitude_posting,
/// longitude_posting}`), a tile on a horizontal datum other than WGS84
/// (`{:non_wgs84_terrain_tile, lat_index, lon_index, datum}`), a missing tile
/// (`{:missing_terrain_tile, lat_index, lon_index}`), a nested DTED tile error,
/// a file/index origin mismatch, or a query refusal with its core message.
/// `None` for any other error, which each caller reports as it did before.
pub(crate) fn terrain_lookup_error_term<'a>(
    env: Env<'a>,
    error: &sidereon_core::Error,
) -> Option<Term<'a>> {
    match error {
        sidereon_core::Error::UnknownTerrainElevation {
            lat_index,
            lon_index,
            latitude_posting,
            longitude_posting,
        } => Some(
            (
                atoms::unknown_terrain_elevation(),
                *lat_index,
                *lon_index,
                *latitude_posting,
                *longitude_posting,
            )
                .encode(env),
        ),
        sidereon_core::Error::NonWgs84TerrainTile {
            lat_index,
            lon_index,
            datum,
        } => Some(
            (
                atoms::non_wgs84_terrain_tile(),
                *lat_index,
                *lon_index,
                horizontal_datum_term(env, datum),
            )
                .encode(env),
        ),
        sidereon_core::Error::MissingTerrainTile {
            lat_index,
            lon_index,
        } => Some((atoms::missing_terrain_tile(), *lat_index, *lon_index).encode(env)),
        sidereon_core::Error::TerrainTile {
            lat_index,
            lon_index,
            error,
        } => Some(
            (
                atoms::terrain_tile(),
                *lat_index,
                *lon_index,
                crate::astro_phase_b::dted_tile_error_term(env, error),
            )
                .encode(env),
        ),
        sidereon_core::Error::TerrainTileOrigin {
            path,
            lat_index,
            lon_index,
            origin_latitude,
            origin_longitude,
        } => Some(
            (
                atoms::terrain_tile_origin(),
                path.display().to_string(),
                *lat_index,
                *lon_index,
                *origin_latitude,
                *origin_longitude,
            )
                .encode(env),
        ),
        sidereon_core::Error::InvalidInput(message) => {
            Some((atoms::invalid_input(), message.as_str()).encode(env))
        }
        sidereon_core::Error::Parse(message) => {
            Some((atoms::parse(), message.as_str()).encode(env))
        }
        _ => None,
    }
}

/// A terrain lookup error as the store lookups report it: the typed reason
/// where there is one, the error text otherwise.
fn store_lookup_error_term<'a>(env: Env<'a>, error: &sidereon_core::Error) -> Term<'a> {
    terrain_lookup_error_term(env, error).unwrap_or_else(|| error.to_string().encode(env))
}

/// Parsed memory-mappable terrain store held across calls.
pub struct MmapTerrainResource {
    terrain: RwLock<MmapTerrain<'static>>,
}

impl MmapTerrainResource {
    fn new(terrain: MmapTerrain<'static>) -> Self {
        Self {
            terrain: RwLock::new(terrain),
        }
    }

    pub(crate) fn read(&self) -> RwLockReadGuard<'_, MmapTerrain<'static>> {
        self.terrain.read().expect("terrain resource lock poisoned")
    }

    fn write(&self) -> RwLockWriteGuard<'_, MmapTerrain<'static>> {
        self.terrain
            .write()
            .expect("terrain resource lock poisoned")
    }
}

/// Loaded EGM96 15-minute geoid grid for explicit datum conversion.
pub struct Egm96FifteenMinuteGeoidResource {
    pub(crate) geoid: Egm96FifteenMinuteGeoid,
}

#[rustler::resource_impl]
impl rustler::Resource for MmapTerrainResource {}

#[rustler::resource_impl]
impl rustler::Resource for Egm96FifteenMinuteGeoidResource {}

#[derive(Debug, Clone, rustler::NifMap)]
struct TerrainStoreTileIndexTerm {
    lat_index: i32,
    lon_index: i32,
    min_longitude_deg: f64,
    min_latitude_deg: f64,
    max_longitude_deg: f64,
    max_latitude_deg: f64,
    lon_count: u32,
    lat_count: u32,
    data_offset: u64,
    data_len: u64,
    checksum64: u64,
    vertical_datum: String,
}

#[derive(Debug, Clone, rustler::NifMap)]
struct DtedTileListEntryTerm {
    tile_id: (i32, i32),
    path: String,
}

fn bytes_to_binary<'a>(env: Env<'a>, bytes: &[u8]) -> Term<'a> {
    let mut binary = OwnedBinary::new(bytes.len()).expect("allocate terrain store binary");
    binary.as_mut_slice().copy_from_slice(bytes);
    binary.release(env).encode(env)
}

fn interpolation_from_str(interpolation: &str) -> NifResult<DtedInterpolation> {
    match interpolation {
        "nearest_posting" => Ok(DtedInterpolation::NearestPosting),
        "bilinear" => Ok(DtedInterpolation::Bilinear),
        _ => Err(Error::Term(Box::new("unknown terrain interpolation"))),
    }
}

fn lookup_options(interpolation: String) -> NifResult<DtedLookupOptions> {
    let mut options = DtedLookupOptions::default();
    options.interpolation = interpolation_from_str(&interpolation)?;
    Ok(options)
}

fn vertical_datum_name(datum: VerticalDatum) -> &'static str {
    match datum {
        VerticalDatum::Egm96MslOrthometric => "egm96_msl_orthometric",
    }
}

fn vertical_datum_atom(datum: VerticalDatum) -> rustler::Atom {
    match datum {
        VerticalDatum::Egm96MslOrthometric => atoms::egm96_msl_orthometric(),
    }
}

fn tile_index_term(index: TerrainStoreTileIndex) -> TerrainStoreTileIndexTerm {
    TerrainStoreTileIndexTerm {
        lat_index: index.lat_index,
        lon_index: index.lon_index,
        min_longitude_deg: index.min_longitude_deg,
        min_latitude_deg: index.min_latitude_deg,
        max_longitude_deg: index.max_longitude_deg,
        max_latitude_deg: index.max_latitude_deg,
        lon_count: index.lon_count,
        lat_count: index.lat_count,
        data_offset: index.data_offset,
        data_len: index.data_len,
        checksum64: index.checksum64,
        vertical_datum: vertical_datum_name(index.vertical_datum).to_string(),
    }
}

fn mmap_from_bytes_term<'a>(env: Env<'a>, bytes: &[u8]) -> Term<'a> {
    match MmapTerrain::from_vec(bytes.to_vec()) {
        Ok(terrain) => (
            atoms::ok(),
            ResourceArc::new(MmapTerrainResource::new(terrain)),
        )
            .encode(env),
        Err(error) => (atoms::error(), store_error_term(env, error)).encode(env),
    }
}

fn store_error_term<'a>(env: Env<'a>, error: TerrainStoreError) -> Term<'a> {
    match error {
        TerrainStoreError::Io { path, message } => {
            (atoms::io(), path.display().to_string(), message).encode(env)
        }
        TerrainStoreError::Parse { reason } => (atoms::parse(), reason).encode(env),
        TerrainStoreError::UnsupportedVersion { version } => {
            (atoms::unsupported_version(), version).encode(env)
        }
        TerrainStoreError::UnsupportedDatum { tag } => {
            (atoms::unsupported_datum(), tag).encode(env)
        }
        TerrainStoreError::TileIdMismatch {
            ref path,
            ref expected,
            ref found,
        } => (
            atoms::tile_id_mismatch(),
            path.display().to_string(),
            (expected.lat_index, expected.lon_index),
            (found.lat_index, found.lon_index),
        )
            .encode(env),
        TerrainStoreError::DuplicateTile {
            lat_index,
            lon_index,
        } => (atoms::duplicate_tile(), lat_index, lon_index).encode(env),
        TerrainStoreError::Checksum {
            lat_index,
            lon_index,
            expected,
            found,
        } => (atoms::checksum(), lat_index, lon_index, expected, found).encode(env),
        TerrainStoreError::AttestedChecksumMismatch { expected, found } => {
            (atoms::attested_checksum_mismatch(), expected, found).encode(env)
        }
        TerrainStoreError::TileIdOutOfRange {
            lat_index,
            lon_index,
        } => (atoms::tile_id_out_of_range(), lat_index, lon_index).encode(env),
        TerrainStoreError::TileBoundsMismatch {
            lat_index,
            lon_index,
            field,
        } => (atoms::tile_bounds_mismatch(), lat_index, lon_index, field).encode(env),
        TerrainStoreError::NonWgs84Tile { path, datum } => (
            atoms::non_wgs84_tile(),
            path.display().to_string(),
            horizontal_datum_term(env, &datum),
        )
            .encode(env),
        TerrainStoreError::Tile { path, error } => (
            atoms::tile(),
            path.display().to_string(),
            error.to_string(),
            crate::astro_phase_b::dted_tile_error_term(env, &error),
        )
            .encode(env),
        other => (atoms::unhandled(), other.to_string()).encode(env),
    }
}

fn digest_provenance_atom(provenance: DigestProvenance) -> rustler::Atom {
    match provenance {
        DigestProvenance::Verified => atoms::verified(),
        DigestProvenance::Attested => atoms::attested(),
    }
}

fn datum_error_term<'a>(env: Env<'a>, error: TerrainDatumError) -> Term<'a> {
    match error {
        TerrainDatumError::Terrain(error) => {
            (atoms::terrain(), store_lookup_error_term(env, &error)).encode(env)
        }
        TerrainDatumError::Geoid(error) => {
            (atoms::geoid(), geoid_error_term(env, error)).encode(env)
        }
        TerrainDatumError::Io { path, message } => {
            (atoms::io(), path.display().to_string(), message).encode(env)
        }
        TerrainDatumError::MissingEgm96Dac { path, remediation } => (
            atoms::missing_egm96_dac(),
            path.display().to_string(),
            remediation,
        )
            .encode(env),
    }
}

fn geoid_error_term<'a>(env: Env<'a>, error: GeoidError) -> Term<'a> {
    match error {
        GeoidError::InvalidDimensions { expected, found } => {
            (atoms::geoid_invalid_dimensions(), expected, found).encode(env)
        }
        GeoidError::InvalidSpacing { field } => (atoms::geoid_invalid_spacing(), field).encode(env),
        GeoidError::NonFiniteValue { index } => {
            (atoms::geoid_non_finite_value(), index).encode(env)
        }
        GeoidError::Parse { reason } => (atoms::geoid_parse(), reason).encode(env),
    }
}

fn terrain_result_term<'a>(env: Env<'a>, result: sidereon_core::Result<f64>) -> Term<'a> {
    match result {
        Ok(height) => (atoms::ok(), height).encode(env),
        Err(error) => (atoms::error(), store_lookup_error_term(env, &error)).encode(env),
    }
}

fn orthometric_result_term<'a>(
    env: Env<'a>,
    result: sidereon_core::Result<OrthometricHeightM>,
) -> Term<'a> {
    match result {
        Ok(height) => (atoms::ok(), height.metres()).encode(env),
        Err(error) => (atoms::error(), store_lookup_error_term(env, &error)).encode(env),
    }
}

fn ellipsoidal_result_term<'a>(
    env: Env<'a>,
    result: Result<EllipsoidalHeightM, TerrainDatumError>,
) -> Term<'a> {
    match result {
        Ok(height) => (atoms::ok(), height.metres()).encode(env),
        Err(error) => (atoms::error(), datum_error_term(env, error)).encode(env),
    }
}

fn ellipsoidal_with_model<'a>(
    env: Env<'a>,
    handle: ResourceArc<MmapTerrainResource>,
    longitude_deg: f64,
    latitude_deg: f64,
    options: DtedLookupOptions,
    model: String,
    geoid: Option<ResourceArc<Egm96FifteenMinuteGeoidResource>>,
) -> Term<'a> {
    let result = match model.as_str() {
        "egm96_one_degree" => handle.read().ellipsoidal_height_m_with_model(
            longitude_deg,
            latitude_deg,
            options,
            TerrainGeoidModel::Egm96OneDegree,
        ),
        "egm96_fifteen_minute" => match geoid {
            Some(geoid) => handle.read().ellipsoidal_height_m_with_model(
                longitude_deg,
                latitude_deg,
                options,
                TerrainGeoidModel::Egm96FifteenMinute(&geoid.geoid),
            ),
            None => {
                return (atoms::error(), atoms::invalid_input()).encode(env);
            }
        },
        _ => {
            return (atoms::error(), atoms::invalid_input()).encode(env);
        }
    };
    ellipsoidal_result_term(env, result)
}

fn orthometric_to_ellipsoidal_with_model<'a>(
    env: Env<'a>,
    height: OrthometricHeightM,
    latitude: f64,
    longitude: f64,
    model: String,
    geoid: Option<ResourceArc<Egm96FifteenMinuteGeoidResource>>,
    radians: bool,
) -> Term<'a> {
    let result = match model.as_str() {
        "egm96_one_degree" if radians => {
            height.to_ellipsoidal_height_rad(latitude, longitude, TerrainGeoidModel::Egm96OneDegree)
        }
        "egm96_one_degree" => {
            height.to_ellipsoidal_height_deg(latitude, longitude, TerrainGeoidModel::Egm96OneDegree)
        }
        "egm96_fifteen_minute" => match geoid {
            Some(geoid) if radians => height.to_ellipsoidal_height_rad(
                latitude,
                longitude,
                TerrainGeoidModel::Egm96FifteenMinute(&geoid.geoid),
            ),
            Some(geoid) => height.to_ellipsoidal_height_deg(
                latitude,
                longitude,
                TerrainGeoidModel::Egm96FifteenMinute(&geoid.geoid),
            ),
            None => {
                return (atoms::error(), atoms::invalid_input()).encode(env);
            }
        },
        _ => {
            return (atoms::error(), atoms::invalid_input()).encode(env);
        }
    };
    ellipsoidal_result_term(env, result)
}

/// Convert a DTED tile tree into canonical terrain store bytes.
#[rustler::nif(schedule = "DirtyCpu")]
fn terrain_store_dted_tree_to_mmap_store<'a>(env: Env<'a>, root: String) -> Term<'a> {
    match dted_tree_to_mmap_store(root) {
        Ok(bytes) => (atoms::ok(), bytes_to_binary(env, &bytes)).encode(env),
        Err(error) => (atoms::error(), store_error_term(env, error)).encode(env),
    }
}

/// Convert a DTED tile tree and write canonical terrain store bytes to disk.
#[rustler::nif(schedule = "DirtyCpu")]
fn terrain_store_write_dted_tree_to_mmap_store<'a>(
    env: Env<'a>,
    root: String,
    out_path: String,
) -> Term<'a> {
    match write_dted_tree_to_mmap_store(root, out_path) {
        Ok(()) => atoms::ok().encode(env),
        Err(error) => (atoms::error(), store_error_term(env, error)).encode(env),
    }
}

/// Convert an explicit DTED tile list into canonical terrain store bytes.
///
/// The list entry ids and paths are decoded here; DTED parsing, id validation,
/// ordering, alignment, and checksums remain owned by the public core builder.
#[rustler::nif(schedule = "DirtyCpu")]
fn terrain_store_dted_tile_list_to_mmap_store<'a>(
    env: Env<'a>,
    entries: Vec<DtedTileListEntryTerm>,
) -> Term<'a> {
    let entries = entries
        .into_iter()
        .map(|entry| {
            let (lat_index, lon_index) = entry.tile_id;
            DtedTileListEntry::new(TerrainTileId::new(lat_index, lon_index), entry.path)
        })
        .collect::<Vec<_>>();

    match dted_tile_list_to_mmap_store(&entries) {
        Ok(bytes) => (atoms::ok(), bytes_to_binary(env, &bytes)).encode(env),
        Err(error) => (atoms::error(), store_error_term(env, error)).encode(env),
    }
}

/// Convert an explicit DTED tile list and write canonical terrain store bytes.
#[rustler::nif(schedule = "DirtyCpu")]
fn terrain_store_write_dted_tile_list_to_mmap_store<'a>(
    env: Env<'a>,
    entries: Vec<DtedTileListEntryTerm>,
    out_path: String,
) -> Term<'a> {
    let entries = entries
        .into_iter()
        .map(|entry| {
            let (lat_index, lon_index) = entry.tile_id;
            DtedTileListEntry::new(TerrainTileId::new(lat_index, lon_index), entry.path)
        })
        .collect::<Vec<_>>();

    match write_dted_tile_list_to_mmap_store(&entries, out_path) {
        Ok(()) => atoms::ok().encode(env),
        Err(error) => (atoms::error(), store_error_term(env, error)).encode(env),
    }
}

/// Return the store-byte FNV-1a checksum.
#[rustler::nif(schedule = "DirtyCpu")]
fn terrain_store_checksum64_bytes(bytes: Binary<'_>) -> u64 {
    terrain_store_checksum64(bytes.as_slice())
}

/// Parse an in-memory terrain store byte span into a read-only handle.
#[rustler::nif(schedule = "DirtyCpu")]
fn terrain_store_mmap_from_bytes<'a>(env: Env<'a>, bytes: Binary<'a>) -> Term<'a> {
    mmap_from_bytes_term(env, bytes.as_slice())
}

/// Parse an owned terrain store byte vector into a read-only handle.
#[rustler::nif(schedule = "DirtyCpu")]
fn terrain_store_mmap_from_vec<'a>(env: Env<'a>, bytes: Binary<'a>) -> Term<'a> {
    mmap_from_bytes_term(env, bytes.as_slice())
}

/// Read and parse a terrain store file into a read-only handle.
#[rustler::nif(schedule = "DirtyCpu")]
fn terrain_store_mmap_from_path<'a>(env: Env<'a>, path: String) -> Term<'a> {
    match MmapTerrain::from_path(path) {
        Ok(terrain) => (
            atoms::ok(),
            ResourceArc::new(MmapTerrainResource::new(terrain)),
        )
            .encode(env),
        Err(error) => (atoms::error(), store_error_term(env, error)).encode(env),
    }
}

/// Open a terrain store using a caller-attested full-store checksum.
#[rustler::nif(schedule = "DirtyCpu")]
fn terrain_store_mmap_from_path_attested<'a>(
    env: Env<'a>,
    path: String,
    claimed_checksum64: u64,
) -> Term<'a> {
    match MmapTerrain::from_path_attested(path, claimed_checksum64) {
        Ok(terrain) => (
            atoms::ok(),
            ResourceArc::new(MmapTerrainResource::new(terrain)),
        )
            .encode(env),
        Err(error) => (atoms::error(), store_error_term(env, error)).encode(env),
    }
}

/// Build a canonical terrain store from a DTED tile tree and open it directly.
#[rustler::nif(schedule = "DirtyCpu")]
fn terrain_store_mmap_from_dted_tree<'a>(env: Env<'a>, root: String) -> Term<'a> {
    match MmapTerrain::from_dted_tree(root) {
        Ok(terrain) => (
            atoms::ok(),
            ResourceArc::new(MmapTerrainResource::new(terrain)),
        )
            .encode(env),
        Err(error) => (atoms::error(), store_error_term(env, error)).encode(env),
    }
}

/// Build a canonical terrain store from an explicit DTED tile list and open it directly.
#[rustler::nif(schedule = "DirtyCpu")]
fn terrain_store_mmap_from_dted_tile_list<'a>(
    env: Env<'a>,
    entries: Vec<DtedTileListEntryTerm>,
) -> Term<'a> {
    let entries = entries
        .into_iter()
        .map(|entry| {
            let (lat_index, lon_index) = entry.tile_id;
            DtedTileListEntry::new(TerrainTileId::new(lat_index, lon_index), entry.path)
        })
        .collect::<Vec<_>>();
    match MmapTerrain::from_dted_tile_list(&entries) {
        Ok(terrain) => (
            atoms::ok(),
            ResourceArc::new(MmapTerrainResource::new(terrain)),
        )
            .encode(env),
        Err(error) => (atoms::error(), store_error_term(env, error)).encode(env),
    }
}

/// Return bilinear orthometric terrain height as metres.
#[rustler::nif]
fn terrain_store_height_m<'a>(
    env: Env<'a>,
    handle: ResourceArc<MmapTerrainResource>,
    longitude_deg: f64,
    latitude_deg: f64,
) -> Term<'a> {
    let mut options = DtedLookupOptions::default();
    options.interpolation = DtedInterpolation::Bilinear;
    terrain_result_term(
        env,
        handle
            .read()
            .orthometric_height_m_with_options(longitude_deg, latitude_deg, options)
            .map(OrthometricHeightM::metres),
    )
}

/// Return orthometric terrain height as metres with explicit lookup options.
#[rustler::nif]
fn terrain_store_height_m_with_options<'a>(
    env: Env<'a>,
    handle: ResourceArc<MmapTerrainResource>,
    longitude_deg: f64,
    latitude_deg: f64,
    interpolation: String,
) -> Term<'a> {
    match lookup_options(interpolation) {
        Ok(options) => terrain_result_term(
            env,
            handle
                .read()
                .orthometric_height_m_with_options(longitude_deg, latitude_deg, options)
                .map(OrthometricHeightM::metres),
        ),
        Err(_) => (atoms::error(), atoms::invalid_input()).encode(env),
    }
}

/// Return bilinear typed orthometric terrain height as metres.
#[rustler::nif]
fn terrain_store_orthometric_height_m<'a>(
    env: Env<'a>,
    handle: ResourceArc<MmapTerrainResource>,
    longitude_deg: f64,
    latitude_deg: f64,
) -> Term<'a> {
    let mut options = DtedLookupOptions::default();
    options.interpolation = DtedInterpolation::Bilinear;
    orthometric_result_term(
        env,
        handle
            .read()
            .orthometric_height_m_with_options(longitude_deg, latitude_deg, options),
    )
}

/// Return typed orthometric terrain height as metres with explicit options.
#[rustler::nif]
fn terrain_store_orthometric_height_m_with_options<'a>(
    env: Env<'a>,
    handle: ResourceArc<MmapTerrainResource>,
    longitude_deg: f64,
    latitude_deg: f64,
    interpolation: String,
) -> Term<'a> {
    match lookup_options(interpolation) {
        Ok(options) => orthometric_result_term(
            env,
            handle
                .read()
                .orthometric_height_m_with_options(longitude_deg, latitude_deg, options),
        ),
        Err(_) => (atoms::error(), atoms::invalid_input()).encode(env),
    }
}

/// Return per-point orthometric heights as metres.
#[rustler::nif(schedule = "DirtyCpu")]
fn terrain_store_height_batch<'a>(
    env: Env<'a>,
    handle: ResourceArc<MmapTerrainResource>,
    points: Vec<(f64, f64)>,
    interpolation: String,
) -> Vec<Term<'a>> {
    match lookup_options(interpolation) {
        Ok(options) => handle
            .read()
            .orthometric_height_batch(&points, options)
            .into_iter()
            .map(|result| terrain_result_term(env, result.map(OrthometricHeightM::metres)))
            .collect(),
        Err(_) => points
            .iter()
            .map(|_| (atoms::error(), atoms::invalid_input()).encode(env))
            .collect(),
    }
}

/// Return per-point typed orthometric heights as metres.
#[rustler::nif(schedule = "DirtyCpu")]
fn terrain_store_orthometric_height_batch<'a>(
    env: Env<'a>,
    handle: ResourceArc<MmapTerrainResource>,
    points: Vec<(f64, f64)>,
    interpolation: String,
) -> Vec<Term<'a>> {
    match lookup_options(interpolation) {
        Ok(options) => handle
            .read()
            .orthometric_height_batch(&points, options)
            .into_iter()
            .map(|result| orthometric_result_term(env, result))
            .collect(),
        Err(_) => points
            .iter()
            .map(|_| (atoms::error(), atoms::invalid_input()).encode(env))
            .collect(),
    }
}

/// Return ellipsoidal terrain height using the embedded EGM96 1-degree grid.
#[rustler::nif]
fn terrain_store_ellipsoidal_height_m<'a>(
    env: Env<'a>,
    handle: ResourceArc<MmapTerrainResource>,
    longitude_deg: f64,
    latitude_deg: f64,
) -> Term<'a> {
    let mut options = DtedLookupOptions::default();
    options.interpolation = DtedInterpolation::Bilinear;
    ellipsoidal_result_term(
        env,
        handle
            .read()
            .ellipsoidal_height_m_with_options(longitude_deg, latitude_deg, options),
    )
}

/// Return ellipsoidal terrain height with explicit lookup options.
#[rustler::nif]
fn terrain_store_ellipsoidal_height_m_with_options<'a>(
    env: Env<'a>,
    handle: ResourceArc<MmapTerrainResource>,
    longitude_deg: f64,
    latitude_deg: f64,
    interpolation: String,
) -> Term<'a> {
    match lookup_options(interpolation) {
        Ok(options) => ellipsoidal_result_term(
            env,
            handle
                .read()
                .ellipsoidal_height_m_with_options(longitude_deg, latitude_deg, options),
        ),
        Err(_) => (atoms::error(), atoms::invalid_input()).encode(env),
    }
}

/// Return ellipsoidal terrain height with an explicit geoid tier.
#[rustler::nif]
fn terrain_store_ellipsoidal_height_m_with_model<'a>(
    env: Env<'a>,
    handle: ResourceArc<MmapTerrainResource>,
    longitude_deg: f64,
    latitude_deg: f64,
    interpolation: String,
    model: String,
    geoid: Option<ResourceArc<Egm96FifteenMinuteGeoidResource>>,
) -> Term<'a> {
    match lookup_options(interpolation) {
        Ok(options) => ellipsoidal_with_model(
            env,
            handle,
            longitude_deg,
            latitude_deg,
            options,
            model,
            geoid,
        ),
        Err(_) => (atoms::error(), atoms::invalid_input()).encode(env),
    }
}

/// Borrow the parsed tile index records.
#[rustler::nif(schedule = "DirtyCpu")]
fn terrain_store_tile_index(
    handle: ResourceArc<MmapTerrainResource>,
) -> Vec<TerrainStoreTileIndexTerm> {
    handle
        .read()
        .tile_index()
        .iter()
        .copied()
        .map(tile_index_term)
        .collect()
}

/// Return the store's file-level vertical datum.
#[rustler::nif]
fn terrain_store_vertical_datum(handle: ResourceArc<MmapTerrainResource>) -> rustler::Atom {
    vertical_datum_atom(handle.read().vertical_datum())
}

/// Return who computed the checksum carried by this terrain handle.
#[rustler::nif]
fn terrain_store_digest_provenance(handle: ResourceArc<MmapTerrainResource>) -> rustler::Atom {
    digest_provenance_atom(handle.read().digest_provenance())
}

/// Return the parsed store byte checksum.
#[rustler::nif(schedule = "DirtyCpu")]
fn terrain_store_mmap_checksum64(handle: ResourceArc<MmapTerrainResource>) -> u64 {
    handle.read().checksum64()
}

/// Verify tile payloads and any caller-attested full-store checksum.
#[rustler::nif(schedule = "DirtyCpu")]
fn terrain_store_mmap_verify<'a>(
    env: Env<'a>,
    handle: ResourceArc<MmapTerrainResource>,
) -> Term<'a> {
    match handle.write().verify() {
        Ok(()) => atoms::ok().encode(env),
        Err(error) => (atoms::error(), store_error_term(env, error)).encode(env),
    }
}

/// Re-serialize the parsed terrain store into canonical bytes.
#[rustler::nif(schedule = "DirtyCpu")]
fn terrain_store_to_bytes<'a>(env: Env<'a>, handle: ResourceArc<MmapTerrainResource>) -> Term<'a> {
    bytes_to_binary(env, &handle.read().to_bytes())
}

/// Load an EGM96 15-minute geoid grid from bytes.
#[rustler::nif(schedule = "DirtyCpu")]
fn terrain_store_egm96_fifteen_minute_geoid_from_bytes<'a>(
    env: Env<'a>,
    bytes: Binary<'a>,
) -> Term<'a> {
    match Egm96FifteenMinuteGeoid::from_ww15mgh_dac_bytes(bytes.as_slice()) {
        Ok(geoid) => (
            atoms::ok(),
            ResourceArc::new(Egm96FifteenMinuteGeoidResource { geoid }),
        )
            .encode(env),
        Err(error) => (atoms::error(), datum_error_term(env, error)).encode(env),
    }
}

/// Load an EGM96 15-minute geoid grid from a WW15MGH.DAC path.
#[rustler::nif(schedule = "DirtyCpu")]
fn terrain_store_egm96_fifteen_minute_geoid_from_path<'a>(env: Env<'a>, path: String) -> Term<'a> {
    match Egm96FifteenMinuteGeoid::from_ww15mgh_dac_path(path) {
        Ok(geoid) => (
            atoms::ok(),
            ResourceArc::new(Egm96FifteenMinuteGeoidResource { geoid }),
        )
            .encode(env),
        Err(error) => (atoms::error(), datum_error_term(env, error)).encode(env),
    }
}

/// Convert orthometric height to ellipsoidal height with degree coordinates.
#[rustler::nif]
fn terrain_store_orthometric_to_ellipsoidal_height_deg<'a>(
    env: Env<'a>,
    orthometric_height_m: f64,
    latitude_deg: f64,
    longitude_deg: f64,
    model: String,
    geoid: Option<ResourceArc<Egm96FifteenMinuteGeoidResource>>,
) -> Term<'a> {
    orthometric_to_ellipsoidal_with_model(
        env,
        OrthometricHeightM::new(orthometric_height_m),
        latitude_deg,
        longitude_deg,
        model,
        geoid,
        false,
    )
}

/// Convert orthometric height to ellipsoidal height with radian coordinates.
#[rustler::nif]
fn terrain_store_orthometric_to_ellipsoidal_height_rad<'a>(
    env: Env<'a>,
    orthometric_height_m: f64,
    latitude_rad: f64,
    longitude_rad: f64,
    model: String,
    geoid: Option<ResourceArc<Egm96FifteenMinuteGeoidResource>>,
) -> Term<'a> {
    orthometric_to_ellipsoidal_with_model(
        env,
        OrthometricHeightM::new(orthometric_height_m),
        latitude_rad,
        longitude_rad,
        model,
        geoid,
        true,
    )
}

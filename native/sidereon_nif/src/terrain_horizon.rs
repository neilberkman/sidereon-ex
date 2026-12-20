//! Rustler boundary for `sidereon_core::terrain_horizon`.
//!
//! Pure glue: decodes station, earth-model, and mask options, delegates horizon
//! computation to `HorizonMask::compute` on a dirty CPU scheduler, holds the
//! computed `HorizonMask` as an immutable resource handle, and forwards all
//! sector and verdict queries directly to the core.

use rustler::{Atom, Encoder, Env, NifMap, ResourceArc, Term};
use sidereon_core::frame::{ItrfPositionM, Wgs84Geodetic};
use sidereon_core::terrain::DtedInterpolation;
use sidereon_core::terrain_horizon::{
    horizon_mask, HorizonCoveragePolicy, HorizonEarthModel, HorizonLimitingPoint, HorizonMask,
    HorizonMaskError, HorizonMaskOptions, HorizonSector, HorizonSectorStatus, HorizonStation,
    HorizonVerdict, UnknownHorizonReason,
};
use sidereon_core::FrameValueError;

use crate::astro_phase_b::DtedTerrainResource;
use crate::errors::{detail_map, encode_result, Refusal};
use crate::geoid::GeoidGridResource;
use crate::terrain_store::{
    terrain_lookup_error_term, Egm96FifteenMinuteGeoidResource, MmapTerrainResource,
};

mod atoms {
    rustler::atoms! {
        // Non-finite floats
        infinity,
        neg_infinity,
        nan,

        // Station variants
        itrf,
        geodetic,
        terrain_surface,
        terrain_surface_deg,

        // Earth model variants
        wgs84_egm96_one_degree,
        wgs84_egm96_fifteen_minute,
        wgs84_geoid_grid,

        // Interpolation
        bilinear,
        nearest_posting,

        // Coverage policy
        require_complete,
        allow_partial,

        // Sector status / unknown reason
        known,
        unknown,
        all_samples_void,
        missing_tile,
        geoid_no_data,

        // Verdict
        blocked,
        clear,

        // Error kinds
        invalid_input,
        undefined_local_frame,
        terrain,
        station_elevation_unavailable,
        station_geoid_no_data,
        sample_count_overflow,
        coincident_sample,
        non_finite_sample,
        other,

        // Detail keys
        field,
        reason,
        lat_index,
        lon_index,
        azimuth_deg,
        horizontal_range_m,
        lat_deg,
        lon_deg,
        sector_count,
        range_count,
        error,
    }
}

pub struct HorizonMaskResource {
    pub mask: HorizonMask,
}

#[rustler::resource_impl]
impl rustler::Resource for HorizonMaskResource {}

fn decode_f64(term: Term<'_>) -> Result<f64, HorizonMaskError> {
    if let Ok(value) = term.decode::<f64>() {
        return Ok(value);
    }
    if let Ok(value) = term.decode::<i64>() {
        return Ok(value as f64);
    }
    if let Ok(atom) = term.decode::<Atom>() {
        if atom == atoms::infinity() {
            return Ok(f64::INFINITY);
        }
        if atom == atoms::neg_infinity() {
            return Ok(f64::NEG_INFINITY);
        }
        if atom == atoms::nan() {
            return Ok(f64::NAN);
        }
    }
    Err(HorizonMaskError::InvalidInput {
        field: "numeric",
        reason: "expected finite float, integer, or non-finite atom",
    })
}

fn decode_f64_field(term: Term<'_>, field: &'static str) -> Result<f64, HorizonMaskError> {
    decode_f64(term).map_err(|_| HorizonMaskError::InvalidInput {
        field,
        reason: "must be a number",
    })
}

fn frame_err_to_horizon(err: FrameValueError) -> HorizonMaskError {
    let FrameValueError::InvalidInput { field, reason } = err;
    HorizonMaskError::InvalidInput { field, reason }
}

fn decode_station(term: Term<'_>) -> Result<HorizonStation, HorizonMaskError> {
    if let Ok((tag, (x, y, z))) = term.decode::<(Atom, (Term, Term, Term))>() {
        if tag == atoms::itrf() {
            let x = decode_f64_field(x, "x_m")?;
            let y = decode_f64_field(y, "y_m")?;
            let z = decode_f64_field(z, "z_m")?;
            let pos = ItrfPositionM::new(x, y, z).map_err(frame_err_to_horizon)?;
            return Ok(HorizonStation::from(pos));
        }
        if tag == atoms::geodetic() {
            let lat_rad = decode_f64_field(x, "lat_rad")?;
            let lon_rad = decode_f64_field(y, "lon_rad")?;
            let height_m = decode_f64_field(z, "height_m")?;
            let geo =
                Wgs84Geodetic::new(lat_rad, lon_rad, height_m).map_err(frame_err_to_horizon)?;
            return Ok(HorizonStation::from(geo));
        }
    }
    if let Ok((tag, lat, lon)) = term.decode::<(Atom, Term, Term)>() {
        if tag == atoms::terrain_surface() {
            let lat_rad = decode_f64_field(lat, "lat_rad")?;
            let lon_rad = decode_f64_field(lon, "lon_rad")?;
            return HorizonStation::terrain_surface_rad(lat_rad, lon_rad);
        }
        if tag == atoms::terrain_surface_deg() {
            let lat_deg = decode_f64_field(lat, "lat_deg")?;
            let lon_deg = decode_f64_field(lon, "lon_deg")?;
            return HorizonStation::terrain_surface_deg(lat_deg, lon_deg);
        }
    }
    Err(HorizonMaskError::InvalidInput {
        field: "station",
        reason: "unsupported station representation",
    })
}

enum DecodedEarthModel {
    OneDegree,
    FifteenMinute(ResourceArc<Egm96FifteenMinuteGeoidResource>),
    GeoidGrid(ResourceArc<GeoidGridResource>),
}

impl DecodedEarthModel {
    fn as_core(&self) -> HorizonEarthModel<'_> {
        match self {
            Self::OneDegree => HorizonEarthModel::Wgs84Egm96OneDegree,
            Self::FifteenMinute(res) => HorizonEarthModel::Wgs84Egm96FifteenMinute(&res.geoid),
            Self::GeoidGrid(res) => HorizonEarthModel::Wgs84GeoidGrid(&res.grid),
        }
    }
}

fn decode_earth_model(term: Term<'_>) -> Result<DecodedEarthModel, HorizonMaskError> {
    if let Ok(atom) = term.decode::<Atom>() {
        if atom == atoms::wgs84_egm96_one_degree() {
            return Ok(DecodedEarthModel::OneDegree);
        }
    }
    if let Ok((tag, handle)) = term.decode::<(Atom, Term)>() {
        if tag == atoms::wgs84_egm96_fifteen_minute() {
            let res = handle
                .decode::<ResourceArc<Egm96FifteenMinuteGeoidResource>>()
                .map_err(|_| HorizonMaskError::InvalidInput {
                    field: "earth_model",
                    reason: "invalid EGM96 15-minute geoid handle",
                })?;
            return Ok(DecodedEarthModel::FifteenMinute(res));
        }
        if tag == atoms::wgs84_geoid_grid() {
            let res = handle
                .decode::<ResourceArc<GeoidGridResource>>()
                .map_err(|_| HorizonMaskError::InvalidInput {
                    field: "earth_model",
                    reason: "invalid GeoidGrid handle",
                })?;
            return Ok(DecodedEarthModel::GeoidGrid(res));
        }
    }
    Err(HorizonMaskError::InvalidInput {
        field: "earth_model",
        reason: "unsupported earth model",
    })
}

fn decode_interpolation(atom: Atom) -> Result<DtedInterpolation, HorizonMaskError> {
    if atom == atoms::bilinear() {
        Ok(DtedInterpolation::Bilinear)
    } else if atom == atoms::nearest_posting() {
        Ok(DtedInterpolation::NearestPosting)
    } else {
        Err(HorizonMaskError::InvalidInput {
            field: "interpolation",
            reason: "must be :bilinear or :nearest_posting",
        })
    }
}

fn decode_coverage(atom: Atom) -> Result<HorizonCoveragePolicy, HorizonMaskError> {
    if atom == atoms::require_complete() {
        Ok(HorizonCoveragePolicy::RequireComplete)
    } else if atom == atoms::allow_partial() {
        Ok(HorizonCoveragePolicy::AllowPartial)
    } else {
        Err(HorizonMaskError::InvalidInput {
            field: "coverage",
            reason: "must be :require_complete or :allow_partial",
        })
    }
}

#[derive(NifMap)]
struct OptionsInput<'a> {
    azimuth_step_deg: Term<'a>,
    min_range_m: Term<'a>,
    max_range_m: Term<'a>,
    range_step_m: Term<'a>,
    antenna_height_m: Term<'a>,
    earth_model: Term<'a>,
    interpolation: Atom,
    coverage: Atom,
}

#[derive(NifMap)]
#[rustler(encode)]
struct DefaultOptionsTerm {
    azimuth_step_deg: f64,
    min_range_m: f64,
    max_range_m: f64,
    range_step_m: f64,
    antenna_height_m: f64,
    earth_model: Atom,
    interpolation: Atom,
    coverage: Atom,
}

#[derive(NifMap)]
#[rustler(encode)]
struct MetadataTerm {
    azimuth_step_deg: f64,
    min_range_m: f64,
    max_range_m: f64,
    range_step_m: f64,
    antenna_height_m: f64,
}

#[derive(NifMap)]
#[rustler(encode)]
struct LimitingPointTerm {
    elevation_rad: f64,
    elevation_deg: f64,
    range_m: f64,
    horizontal_range_m: f64,
}

fn limiting_point_term(point: HorizonLimitingPoint) -> LimitingPointTerm {
    LimitingPointTerm {
        elevation_rad: point.elevation_rad,
        elevation_deg: point.elevation_deg(),
        range_m: point.range_m,
        horizontal_range_m: point.horizontal_range_m,
    }
}

fn unknown_reason_term<'a>(env: Env<'a>, reason: UnknownHorizonReason) -> Term<'a> {
    match reason {
        UnknownHorizonReason::AllSamplesVoid => atoms::all_samples_void().encode(env),
        UnknownHorizonReason::MissingTile {
            lat_index,
            lon_index,
        } => (
            atoms::missing_tile(),
            detail_map(
                env,
                &[
                    (atoms::lat_index(), lat_index.encode(env)),
                    (atoms::lon_index(), lon_index.encode(env)),
                ],
            ),
        )
            .encode(env),
        UnknownHorizonReason::GeoidNoData => atoms::geoid_no_data().encode(env),
        other => (atoms::other(), format!("{other:?}")).encode(env),
    }
}

fn sector_status_term<'a>(env: Env<'a>, status: HorizonSectorStatus) -> Term<'a> {
    match status {
        HorizonSectorStatus::Known(point) => {
            (atoms::known(), limiting_point_term(point)).encode(env)
        }
        HorizonSectorStatus::Unknown(reason) => {
            (atoms::unknown(), unknown_reason_term(env, reason)).encode(env)
        }
        other => (atoms::other(), format!("{other:?}")).encode(env),
    }
}

#[derive(NifMap)]
#[rustler(encode)]
struct SectorTerm<'a> {
    azimuth_rad: f64,
    azimuth_deg: f64,
    status: Term<'a>,
}

fn sector_term<'a>(env: Env<'a>, sector: &HorizonSector) -> SectorTerm<'a> {
    SectorTerm {
        azimuth_rad: sector.azimuth_rad,
        azimuth_deg: sector.azimuth_deg,
        status: sector_status_term(env, sector.status),
    }
}

fn verdict_atom(verdict: HorizonVerdict) -> Atom {
    match verdict {
        HorizonVerdict::Blocked => atoms::blocked(),
        HorizonVerdict::Clear => atoms::clear(),
        HorizonVerdict::Unknown => atoms::unknown(),
        _ => atoms::other(),
    }
}

fn horizon_error<'a>(env: Env<'a>, err: HorizonMaskError) -> Refusal<'a> {
    let message = err.to_string();
    let (kind, detail) = match err {
        HorizonMaskError::InvalidInput { field, reason } => (
            atoms::invalid_input(),
            detail_map(
                env,
                &[
                    (atoms::field(), field.encode(env)),
                    (atoms::reason(), reason.encode(env)),
                ],
            ),
        ),
        HorizonMaskError::UndefinedLocalFrame => {
            (atoms::undefined_local_frame(), detail_map(env, &[]))
        }
        HorizonMaskError::MissingTile {
            lat_index,
            lon_index,
            azimuth_deg,
            horizontal_range_m,
        } => (
            atoms::missing_tile(),
            detail_map(
                env,
                &[
                    (atoms::lat_index(), lat_index.encode(env)),
                    (atoms::lon_index(), lon_index.encode(env)),
                    (atoms::azimuth_deg(), azimuth_deg.encode(env)),
                    (atoms::horizontal_range_m(), horizontal_range_m.encode(env)),
                ],
            ),
        ),
        HorizonMaskError::Terrain(ref inner) => {
            let inner_term = terrain_lookup_error_term(env, inner)
                .unwrap_or_else(|| inner.to_string().encode(env));
            (
                atoms::terrain(),
                detail_map(env, &[(atoms::error(), inner_term)]),
            )
        }
        HorizonMaskError::StationElevationUnavailable(ref inner) => {
            let inner_term = terrain_lookup_error_term(env, inner)
                .unwrap_or_else(|| inner.to_string().encode(env));
            (
                atoms::station_elevation_unavailable(),
                detail_map(env, &[(atoms::error(), inner_term)]),
            )
        }
        HorizonMaskError::GeoidNoData {
            lat_deg,
            lon_deg,
            azimuth_deg,
            horizontal_range_m,
        } => (
            atoms::geoid_no_data(),
            detail_map(
                env,
                &[
                    (atoms::lat_deg(), lat_deg.encode(env)),
                    (atoms::lon_deg(), lon_deg.encode(env)),
                    (atoms::azimuth_deg(), azimuth_deg.encode(env)),
                    (atoms::horizontal_range_m(), horizontal_range_m.encode(env)),
                ],
            ),
        ),
        HorizonMaskError::StationGeoidNoData { lat_deg, lon_deg } => (
            atoms::station_geoid_no_data(),
            detail_map(
                env,
                &[
                    (atoms::lat_deg(), lat_deg.encode(env)),
                    (atoms::lon_deg(), lon_deg.encode(env)),
                ],
            ),
        ),
        HorizonMaskError::SampleCountOverflow {
            sector_count,
            range_count,
        } => (
            atoms::sample_count_overflow(),
            detail_map(
                env,
                &[
                    (atoms::sector_count(), sector_count.encode(env)),
                    (atoms::range_count(), range_count.encode(env)),
                ],
            ),
        ),
        HorizonMaskError::CoincidentSample {
            azimuth_deg,
            horizontal_range_m,
        } => (
            atoms::coincident_sample(),
            detail_map(
                env,
                &[
                    (atoms::azimuth_deg(), azimuth_deg.encode(env)),
                    (atoms::horizontal_range_m(), horizontal_range_m.encode(env)),
                ],
            ),
        ),
        HorizonMaskError::NonFiniteSample {
            azimuth_deg,
            horizontal_range_m,
            reason,
        } => (
            atoms::non_finite_sample(),
            detail_map(
                env,
                &[
                    (atoms::azimuth_deg(), azimuth_deg.encode(env)),
                    (atoms::horizontal_range_m(), horizontal_range_m.encode(env)),
                    (atoms::reason(), reason.encode(env)),
                ],
            ),
        ),
        _ => (atoms::other(), detail_map(env, &[])),
    };
    Refusal {
        kind,
        detail,
        message,
    }
}

struct PreparedOptions {
    azimuth_step_deg: f64,
    min_range_m: f64,
    max_range_m: f64,
    range_step_m: f64,
    antenna_height_m: f64,
    earth_model: DecodedEarthModel,
    interpolation: DtedInterpolation,
    coverage: HorizonCoveragePolicy,
}

impl PreparedOptions {
    fn from_input(input: OptionsInput<'_>) -> Result<Self, HorizonMaskError> {
        Ok(Self {
            azimuth_step_deg: decode_f64_field(input.azimuth_step_deg, "azimuth_step_deg")?,
            min_range_m: decode_f64_field(input.min_range_m, "min_range_m")?,
            max_range_m: decode_f64_field(input.max_range_m, "max_range_m")?,
            range_step_m: decode_f64_field(input.range_step_m, "range_step_m")?,
            antenna_height_m: decode_f64_field(input.antenna_height_m, "antenna_height_m")?,
            earth_model: decode_earth_model(input.earth_model)?,
            interpolation: decode_interpolation(input.interpolation)?,
            coverage: decode_coverage(input.coverage)?,
        })
    }

    fn as_core(&self) -> HorizonMaskOptions<'_> {
        let mut opts = HorizonMaskOptions::default();
        opts.azimuth_step_deg = self.azimuth_step_deg;
        opts.min_range_m = self.min_range_m;
        opts.max_range_m = self.max_range_m;
        opts.range_step_m = self.range_step_m;
        opts.antenna_height_m = self.antenna_height_m;
        opts.earth_model = self.earth_model.as_core();
        opts.interpolation = self.interpolation;
        opts.coverage = self.coverage;
        opts
    }
}

#[rustler::nif]
fn terrain_horizon_default_options() -> DefaultOptionsTerm {
    let d = HorizonMaskOptions::default();
    DefaultOptionsTerm {
        azimuth_step_deg: d.azimuth_step_deg,
        min_range_m: d.min_range_m,
        max_range_m: d.max_range_m,
        range_step_m: d.range_step_m,
        antenna_height_m: d.antenna_height_m,
        earth_model: atoms::wgs84_egm96_one_degree(),
        interpolation: match d.interpolation {
            DtedInterpolation::Bilinear => atoms::bilinear(),
            DtedInterpolation::NearestPosting => atoms::nearest_posting(),
        },
        coverage: match d.coverage {
            HorizonCoveragePolicy::RequireComplete => atoms::require_complete(),
            HorizonCoveragePolicy::AllowPartial => atoms::allow_partial(),
            _ => atoms::require_complete(),
        },
    }
}

#[rustler::nif(schedule = "DirtyCpu")]
fn terrain_horizon_compute_mmap<'a>(
    env: Env<'a>,
    terrain: Term<'a>,
    station: Term<'a>,
    options: OptionsInput<'a>,
) -> Term<'a> {
    let result = (|| -> Result<ResourceArc<HorizonMaskResource>, HorizonMaskError> {
        let terrain = terrain
            .decode::<ResourceArc<MmapTerrainResource>>()
            .map_err(|_| HorizonMaskError::InvalidInput {
                field: "terrain",
                reason: "invalid MmapTerrain handle",
            })?;
        let station = decode_station(station)?;
        let prepared = PreparedOptions::from_input(options)?;
        let core_opts = prepared.as_core();
        let guard = terrain.read();
        let mask = horizon_mask(&*guard, station, &core_opts)?;
        Ok(ResourceArc::new(HorizonMaskResource { mask }))
    })();
    encode_result(env, result.map_err(|err| horizon_error(env, err)))
}

#[rustler::nif(schedule = "DirtyCpu")]
fn terrain_horizon_compute_dted<'a>(
    env: Env<'a>,
    terrain: Term<'a>,
    station: Term<'a>,
    options: OptionsInput<'a>,
) -> Term<'a> {
    let result = (|| -> Result<ResourceArc<HorizonMaskResource>, HorizonMaskError> {
        let terrain = terrain
            .decode::<ResourceArc<DtedTerrainResource>>()
            .map_err(|_| HorizonMaskError::InvalidInput {
                field: "terrain",
                reason: "invalid DtedTerrain handle",
            })?;
        let station = decode_station(station)?;
        let prepared = PreparedOptions::from_input(options)?;
        let core_opts = prepared.as_core();
        let mut guard = terrain
            .terrain
            .lock()
            .expect("dted terrain resource lock poisoned");
        let mask = horizon_mask(&mut *guard, station, &core_opts)?;
        Ok(ResourceArc::new(HorizonMaskResource { mask }))
    })();
    encode_result(env, result.map_err(|err| horizon_error(env, err)))
}

#[rustler::nif]
fn terrain_horizon_sectors<'a>(env: Env<'a>, handle: ResourceArc<HorizonMaskResource>) -> Term<'a> {
    let sectors: Vec<SectorTerm<'a>> = handle
        .mask
        .sectors()
        .iter()
        .map(|s| sector_term(env, s))
        .collect();
    sectors.encode(env)
}

#[rustler::nif]
fn terrain_horizon_len(handle: ResourceArc<HorizonMaskResource>) -> usize {
    handle.mask.len()
}

#[rustler::nif]
fn terrain_horizon_is_empty(handle: ResourceArc<HorizonMaskResource>) -> bool {
    handle.mask.is_empty()
}

#[rustler::nif]
fn terrain_horizon_observer_ecef_m(handle: ResourceArc<HorizonMaskResource>) -> (f64, f64, f64) {
    let p = handle.mask.observer_ecef_m();
    (p.x_m, p.y_m, p.z_m)
}

#[rustler::nif]
fn terrain_horizon_observer_geodetic(handle: ResourceArc<HorizonMaskResource>) -> (f64, f64, f64) {
    let g = handle.mask.observer_geodetic();
    (g.lat_rad, g.lon_rad, g.height_m)
}

#[rustler::nif]
fn terrain_horizon_metadata(handle: ResourceArc<HorizonMaskResource>) -> MetadataTerm {
    MetadataTerm {
        azimuth_step_deg: handle.mask.azimuth_step_deg(),
        min_range_m: handle.mask.min_range_m(),
        max_range_m: handle.mask.max_range_m(),
        range_step_m: handle.mask.range_step_m(),
        antenna_height_m: handle.mask.antenna_height_m(),
    }
}

fn decode_mask_handle(term: Term<'_>) -> Result<ResourceArc<HorizonMaskResource>, HorizonMaskError> {
    term.decode::<ResourceArc<HorizonMaskResource>>()
        .map_err(|_| HorizonMaskError::InvalidInput {
            field: "mask",
            reason: "invalid HorizonMask handle",
        })
}

#[rustler::nif]
fn terrain_horizon_sector_at_azimuth_deg<'a>(
    env: Env<'a>,
    handle: Term<'a>,
    azimuth_deg: Term<'a>,
) -> Term<'a> {
    let result = decode_mask_handle(handle)
        .and_then(|mask| {
            let az = decode_f64_field(azimuth_deg, "azimuth_deg")?;
            Ok(sector_term(env, mask.mask.sector_at_azimuth_deg(az)?))
        });
    encode_result(env, result.map_err(|err| horizon_error(env, err)))
}

#[rustler::nif]
fn terrain_horizon_sector_at_azimuth_rad<'a>(
    env: Env<'a>,
    handle: Term<'a>,
    azimuth_rad: Term<'a>,
) -> Term<'a> {
    let result = decode_mask_handle(handle)
        .and_then(|mask| {
            let az = decode_f64_field(azimuth_rad, "azimuth_rad")?;
            Ok(sector_term(env, mask.mask.sector_at_azimuth_rad(az)?))
        });
    encode_result(env, result.map_err(|err| horizon_error(env, err)))
}

#[rustler::nif]
fn terrain_horizon_verdict_rad<'a>(
    env: Env<'a>,
    handle: Term<'a>,
    azimuth_rad: Term<'a>,
    elevation_rad: Term<'a>,
) -> Term<'a> {
    let result = (|| -> Result<Atom, HorizonMaskError> {
        let mask = decode_mask_handle(handle)?;
        let az = decode_f64_field(azimuth_rad, "azimuth_rad")?;
        let el = decode_f64_field(elevation_rad, "elevation_rad")?;
        Ok(verdict_atom(mask.mask.verdict_rad(az, el)?))
    })();
    encode_result(env, result.map_err(|err| horizon_error(env, err)))
}

#[rustler::nif]
fn terrain_horizon_verdict_deg<'a>(
    env: Env<'a>,
    handle: Term<'a>,
    azimuth_deg: Term<'a>,
    elevation_deg: Term<'a>,
) -> Term<'a> {
    let result = (|| -> Result<Atom, HorizonMaskError> {
        let mask = decode_mask_handle(handle)?;
        let az = decode_f64_field(azimuth_deg, "azimuth_deg")?;
        let el = decode_f64_field(elevation_deg, "elevation_deg")?;
        Ok(verdict_atom(mask.mask.verdict_deg(az, el)?))
    })();
    encode_result(env, result.map_err(|err| horizon_error(env, err)))
}

#[rustler::nif]
fn terrain_horizon_verdict_for_target<'a>(
    env: Env<'a>,
    handle: Term<'a>,
    x_m: Term<'a>,
    y_m: Term<'a>,
    z_m: Term<'a>,
) -> Term<'a> {
    let result = (|| -> Result<Atom, HorizonMaskError> {
        let mask = decode_mask_handle(handle)?;
        let x = decode_f64_field(x_m, "target")?;
        let y = decode_f64_field(y_m, "target")?;
        let z = decode_f64_field(z_m, "target")?;
        let target = ItrfPositionM::new(x, y, z).map_err(|_| HorizonMaskError::InvalidInput {
            field: "target",
            reason: "must be finite",
        })?;
        Ok(verdict_atom(mask.mask.verdict_for_target(target)?))
    })();
    encode_result(env, result.map_err(|err| horizon_error(env, err)))
}

//! Rustler boundary for the terrestrial Helmert frame catalog and published
//! tectonic plate motion models (ITRF2014-PMM and ITRF2020-PMM).
//!
//! All catalog and plate-motion math lives in `sidereon_core::frame_catalog`.
//! This module only maps frame/plate/model labels, tuple triples, and catalog
//! structs across the NIF boundary.

use rustler::{Atom, Encoder, Env, NifMap, Term};
use sidereon_core::frame_catalog::{
    plate_displacement as core_plate_displacement,
    plate_motion_origin_rate_bias as core_plate_motion_origin_rate_bias,
    plate_motion_poles as core_plate_motion_poles, plate_rotation_pole as core_plate_rotation_pole,
    plate_velocity as core_plate_velocity, plate_velocity_enu as core_plate_velocity_enu,
    propagate_position_on_plate as core_propagate_position_on_plate,
    transform_between_epochs as core_transform_between_epochs, OriginRateBias, PlateMotionModel,
    PlateRotationPole, PlateVelocityEnu, TectonicPlate, TerrestrialDisplacementM,
};
use sidereon_core::{
    catalog as core_catalog, catalog_entry as core_catalog_entry,
    propagate_position as core_propagate_position, transform as core_transform,
    transform_from_epoch as core_transform_from_epoch, FrameCatalogError, HelmertParameters,
    HelmertRates, HelmertTransform, TerrestrialFrame, TerrestrialPositionM, TerrestrialState,
    TerrestrialVelocityMPerYear,
};

mod atoms {
    rustler::atoms! {
        ok,
        error,
        infinity,
        neg_infinity,
        nan,
        invalid_frame,
        invalid_input,
        no_catalog_path,
        singular_transform,

        // TectonicPlate variants
        amuria,
        antarctica,
        arabia,
        australia,
        caribbean,
        eurasia,
        india,
        nazca,
        north_america,
        nubia,
        pacific,
        south_america,
        somalia,

        // PlateMotionModel variants
        itrf2014_pmm,
        itrf2020_pmm,
        itrf2020_pmm_rotation_only,
    }
}

type Vec3 = (f64, f64, f64);

#[derive(Debug, Clone, NifMap)]
struct HelmertParametersTerm {
    translation_mm: Vec3,
    scale_ppb: f64,
    rotation_mas: Vec3,
}

#[derive(Debug, Clone, NifMap)]
struct HelmertRatesTerm {
    translation_mm_per_year: Vec3,
    scale_ppb_per_year: f64,
    rotation_mas_per_year: Vec3,
}

#[derive(Debug, Clone, NifMap)]
struct HelmertTransformTerm {
    from_frame: String,
    to_frame: String,
    reference_epoch_year: f64,
    parameters: HelmertParametersTerm,
    rates: HelmertRatesTerm,
    provenance: String,
}

#[derive(Debug, Clone, NifMap)]
struct TerrestrialStateTerm {
    position_m: Vec3,
    velocity_m_per_year: Option<Vec3>,
}

#[derive(Debug, Clone, NifMap)]
pub(crate) struct FrameCatalogErrorTerm {
    kind: String,
    field: Option<String>,
    reason: Option<String>,
    from_frame: Option<String>,
    to_frame: Option<String>,
    epoch_year: Option<f64>,
}

#[derive(Debug, Clone, NifMap)]
struct OriginRateBiasTerm {
    translation_mm_per_year: Vec3,
    translation_sigma_mm_per_year: Vec3,
    translation_m_per_year: Vec3,
    provenance: String,
}

#[derive(Debug, Clone, NifMap)]
struct PlateRotationPoleTerm {
    plate: Atom,
    model: Atom,
    site_count: usize,
    omega_mas_per_year: Vec3,
    omega_sigma_mas_per_year: Vec3,
    omega_rad_per_year: Vec3,
    angular_rate_deg_per_myr: f64,
    angular_rate_sigma_deg_per_myr: f64,
    residual_wrms_en_mm_per_year: (f64, f64),
    helmert_rates: HelmertRatesTerm,
    provenance: String,
}

#[derive(Debug, Clone, NifMap)]
struct TerrestrialDisplacementTerm {
    dx_m: f64,
    dy_m: f64,
    dz_m: f64,
}

#[derive(Debug, Clone, NifMap)]
struct PlateVelocityEnuTerm {
    east_m_per_year: f64,
    north_m_per_year: f64,
    up_m_per_year: f64,
}

fn tuple3(values: [f64; 3]) -> Vec3 {
    (values[0], values[1], values[2])
}

fn array3((x, y, z): Vec3) -> [f64; 3] {
    [x, y, z]
}

fn frame_label(frame: TerrestrialFrame) -> String {
    frame.to_string()
}

fn frame_from_label(value: &str) -> Option<TerrestrialFrame> {
    match value.trim().to_ascii_uppercase().replace('_', "").as_str() {
        "ITRF2020" => Some(TerrestrialFrame::Itrf2020),
        "ITRF2014" => Some(TerrestrialFrame::Itrf2014),
        "ITRF2008" => Some(TerrestrialFrame::Itrf2008),
        "ETRF2020" => Some(TerrestrialFrame::Etrf2020),
        _ => None,
    }
}

fn plate_atom(plate: TectonicPlate) -> Atom {
    match plate {
        TectonicPlate::Amuria => atoms::amuria(),
        TectonicPlate::Antarctica => atoms::antarctica(),
        TectonicPlate::Arabia => atoms::arabia(),
        TectonicPlate::Australia => atoms::australia(),
        TectonicPlate::Caribbean => atoms::caribbean(),
        TectonicPlate::Eurasia => atoms::eurasia(),
        TectonicPlate::India => atoms::india(),
        TectonicPlate::Nazca => atoms::nazca(),
        TectonicPlate::NorthAmerica => atoms::north_america(),
        TectonicPlate::Nubia => atoms::nubia(),
        TectonicPlate::Pacific => atoms::pacific(),
        TectonicPlate::SouthAmerica => atoms::south_america(),
        TectonicPlate::Somalia => atoms::somalia(),
        _ => unreachable!("unsupported tectonic plate"),
    }
}

fn decode_plate(term: Term<'_>) -> Result<TectonicPlate, Box<FrameCatalogErrorTerm>> {
    if let Ok(atom) = term.decode::<Atom>() {
        if atom == atoms::amuria() {
            return Ok(TectonicPlate::Amuria);
        }
        if atom == atoms::antarctica() {
            return Ok(TectonicPlate::Antarctica);
        }
        if atom == atoms::arabia() {
            return Ok(TectonicPlate::Arabia);
        }
        if atom == atoms::australia() {
            return Ok(TectonicPlate::Australia);
        }
        if atom == atoms::caribbean() {
            return Ok(TectonicPlate::Caribbean);
        }
        if atom == atoms::eurasia() {
            return Ok(TectonicPlate::Eurasia);
        }
        if atom == atoms::india() {
            return Ok(TectonicPlate::India);
        }
        if atom == atoms::nazca() {
            return Ok(TectonicPlate::Nazca);
        }
        if atom == atoms::north_america() {
            return Ok(TectonicPlate::NorthAmerica);
        }
        if atom == atoms::nubia() {
            return Ok(TectonicPlate::Nubia);
        }
        if atom == atoms::pacific() {
            return Ok(TectonicPlate::Pacific);
        }
        if atom == atoms::south_america() {
            return Ok(TectonicPlate::SouthAmerica);
        }
        if atom == atoms::somalia() {
            return Ok(TectonicPlate::Somalia);
        }
    }
    if let Ok(name) = term.decode::<String>() {
        if let Some(plate) = TectonicPlate::from_name(&name) {
            return Ok(plate);
        }
    }
    Err(Box::new(FrameCatalogErrorTerm {
        kind: "invalid_input".to_string(),
        field: Some("plate".to_string()),
        reason: Some("unknown tectonic plate name or code".to_string()),
        from_frame: None,
        to_frame: None,
        epoch_year: None,
    }))
}

fn model_atom(model: PlateMotionModel) -> Atom {
    match model {
        PlateMotionModel::Itrf2014Pmm => atoms::itrf2014_pmm(),
        PlateMotionModel::Itrf2020Pmm => atoms::itrf2020_pmm(),
        PlateMotionModel::Itrf2020PmmRotationOnly => atoms::itrf2020_pmm_rotation_only(),
        _ => unreachable!("unsupported plate motion model"),
    }
}

fn decode_model(term: Term<'_>) -> Result<PlateMotionModel, Box<FrameCatalogErrorTerm>> {
    if let Ok(atom) = term.decode::<Atom>() {
        if atom == atoms::itrf2014_pmm() {
            return Ok(PlateMotionModel::Itrf2014Pmm);
        }
        if atom == atoms::itrf2020_pmm() {
            return Ok(PlateMotionModel::Itrf2020Pmm);
        }
        if atom == atoms::itrf2020_pmm_rotation_only() {
            return Ok(PlateMotionModel::Itrf2020PmmRotationOnly);
        }
    }
    Err(Box::new(FrameCatalogErrorTerm {
        kind: "invalid_input".to_string(),
        field: Some("model".to_string()),
        reason: Some("unknown plate motion model".to_string()),
        from_frame: None,
        to_frame: None,
        epoch_year: None,
    }))
}

fn decode_f64(term: Term<'_>, field: &'static str) -> Result<f64, Box<FrameCatalogErrorTerm>> {
    if let Ok(v) = term.decode::<f64>() {
        return Ok(v);
    }
    if let Ok(v) = term.decode::<i64>() {
        return Ok(v as f64);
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
    Err(Box::new(FrameCatalogErrorTerm {
        kind: "invalid_input".to_string(),
        field: Some(field.to_string()),
        reason: Some("must be a number".to_string()),
        from_frame: None,
        to_frame: None,
        epoch_year: None,
    }))
}

fn decode_vec3(term: Term<'_>, field: &'static str) -> Result<Vec3, Box<FrameCatalogErrorTerm>> {
    let (x, y, z): (Term<'_>, Term<'_>, Term<'_>) = term.decode().map_err(|_| {
        Box::new(FrameCatalogErrorTerm {
            kind: "invalid_input".to_string(),
            field: Some(field.to_string()),
            reason: Some("expected 3-tuple of numbers".to_string()),
            from_frame: None,
            to_frame: None,
            epoch_year: None,
        })
    })?;
    Ok((
        decode_f64(x, "x_m")?,
        decode_f64(y, "y_m")?,
        decode_f64(z, "z_m")?,
    ))
}

fn position(value: Vec3) -> Result<TerrestrialPositionM, FrameCatalogError> {
    TerrestrialPositionM::from_array(array3(value))
}

fn velocity(value: Vec3) -> Result<TerrestrialVelocityMPerYear, FrameCatalogError> {
    TerrestrialVelocityMPerYear::from_array(array3(value))
}

fn parameters(value: HelmertParameters) -> HelmertParametersTerm {
    HelmertParametersTerm {
        translation_mm: tuple3(value.translation_mm),
        scale_ppb: value.scale_ppb,
        rotation_mas: tuple3(value.rotation_mas),
    }
}

fn rates(value: HelmertRates) -> HelmertRatesTerm {
    HelmertRatesTerm {
        translation_mm_per_year: tuple3(value.translation_mm_per_year),
        scale_ppb_per_year: value.scale_ppb_per_year,
        rotation_mas_per_year: tuple3(value.rotation_mas_per_year),
    }
}

fn transform_term(value: &HelmertTransform) -> HelmertTransformTerm {
    HelmertTransformTerm {
        from_frame: frame_label(value.from),
        to_frame: frame_label(value.to),
        reference_epoch_year: value.reference_epoch_year,
        parameters: parameters(value.parameters),
        rates: rates(value.rates),
        provenance: value.provenance.to_string(),
    }
}

fn state_term(value: TerrestrialState) -> TerrestrialStateTerm {
    TerrestrialStateTerm {
        position_m: tuple3(value.position.as_array()),
        velocity_m_per_year: value.velocity.map(|velocity| tuple3(velocity.as_array())),
    }
}

fn origin_rate_bias_term(orb: OriginRateBias) -> OriginRateBiasTerm {
    OriginRateBiasTerm {
        translation_mm_per_year: tuple3(orb.translation_mm_per_year),
        translation_sigma_mm_per_year: tuple3(orb.translation_sigma_mm_per_year),
        translation_m_per_year: tuple3(orb.translation_m_per_year()),
        provenance: orb.provenance.to_string(),
    }
}

fn pole_term(pole: &PlateRotationPole) -> PlateRotationPoleTerm {
    PlateRotationPoleTerm {
        plate: plate_atom(pole.plate),
        model: model_atom(pole.model),
        site_count: pole.site_count,
        omega_mas_per_year: tuple3(pole.omega_mas_per_year),
        omega_sigma_mas_per_year: tuple3(pole.omega_sigma_mas_per_year),
        omega_rad_per_year: tuple3(pole.omega_rad_per_year()),
        angular_rate_deg_per_myr: pole.angular_rate_deg_per_myr,
        angular_rate_sigma_deg_per_myr: pole.angular_rate_sigma_deg_per_myr,
        residual_wrms_en_mm_per_year: (
            pole.residual_wrms_en_mm_per_year[0],
            pole.residual_wrms_en_mm_per_year[1],
        ),
        helmert_rates: rates(pole.helmert_rates()),
        provenance: pole.provenance.to_string(),
    }
}

fn displacement_term(d: TerrestrialDisplacementM) -> TerrestrialDisplacementTerm {
    TerrestrialDisplacementTerm {
        dx_m: d.dx_m,
        dy_m: d.dy_m,
        dz_m: d.dz_m,
    }
}

fn enu_term(v: PlateVelocityEnu) -> PlateVelocityEnuTerm {
    PlateVelocityEnuTerm {
        east_m_per_year: v.east_m_per_year,
        north_m_per_year: v.north_m_per_year,
        up_m_per_year: v.up_m_per_year,
    }
}

pub(crate) fn error_term(error: FrameCatalogError) -> FrameCatalogErrorTerm {
    match error {
        FrameCatalogError::InvalidInput { field, reason } => FrameCatalogErrorTerm {
            kind: "invalid_input".to_string(),
            field: Some(field.to_string()),
            reason: Some(reason.to_string()),
            from_frame: None,
            to_frame: None,
            epoch_year: None,
        },
        FrameCatalogError::NoCatalogPath { from, to } => FrameCatalogErrorTerm {
            kind: "no_catalog_path".to_string(),
            field: None,
            reason: None,
            from_frame: Some(frame_label(from)),
            to_frame: Some(frame_label(to)),
            epoch_year: None,
        },
        FrameCatalogError::SingularTransform {
            from,
            to,
            epoch_year,
        } => FrameCatalogErrorTerm {
            kind: "singular_transform".to_string(),
            field: None,
            reason: None,
            from_frame: Some(frame_label(from)),
            to_frame: Some(frame_label(to)),
            epoch_year: Some(epoch_year),
        },
    }
}

fn decode_frame(value: String) -> Result<TerrestrialFrame, rustler::Atom> {
    frame_from_label(&value).ok_or_else(atoms::invalid_frame)
}

fn vec3_is_finite((x, y, z): Vec3) -> bool {
    x.is_finite() && y.is_finite() && z.is_finite()
}

fn non_finite_result_error() -> FrameCatalogErrorTerm {
    FrameCatalogErrorTerm {
        kind: "invalid_input".to_string(),
        field: Some("result".to_string()),
        reason: Some("computation produced a non-finite value".to_string()),
        from_frame: None,
        to_frame: None,
        epoch_year: None,
    }
}

fn encode_state_result<'a>(
    env: Env<'a>,
    result: Result<TerrestrialState, FrameCatalogError>,
) -> Term<'a> {
    match result {
        Ok(state) => {
            let term = state_term(state);
            let vel_ok = term.velocity_m_per_year.is_none_or(vec3_is_finite);
            if vec3_is_finite(term.position_m) && vel_ok {
                (atoms::ok(), term).encode(env)
            } else {
                (atoms::error(), non_finite_result_error()).encode(env)
            }
        }
        Err(error) => (atoms::error(), error_term(error)).encode(env),
    }
}

fn encode_position_result<'a>(
    env: Env<'a>,
    result: Result<TerrestrialPositionM, FrameCatalogError>,
) -> Term<'a> {
    match result {
        Ok(position) => {
            let pos = tuple3(position.as_array());
            if vec3_is_finite(pos) {
                (atoms::ok(), pos).encode(env)
            } else {
                (atoms::error(), non_finite_result_error()).encode(env)
            }
        }
        Err(error) => (atoms::error(), error_term(error)).encode(env),
    }
}

// --- Existing Helmert NIFs ------------------------------------------------

#[rustler::nif]
fn frame_catalog() -> Vec<HelmertTransformTerm> {
    core_catalog().iter().map(transform_term).collect()
}

#[rustler::nif]
fn frame_catalog_entry<'a>(env: Env<'a>, from_frame: String, to_frame: String) -> Term<'a> {
    let from = match decode_frame(from_frame) {
        Ok(frame) => frame,
        Err(atom) => return (atoms::error(), atom).encode(env),
    };
    let to = match decode_frame(to_frame) {
        Ok(frame) => frame,
        Err(atom) => return (atoms::error(), atom).encode(env),
    };
    match core_catalog_entry(from, to) {
        Some(entry) => (atoms::ok(), transform_term(entry)).encode(env),
        None => (
            atoms::error(),
            FrameCatalogErrorTerm {
                kind: "no_catalog_path".to_string(),
                field: None,
                reason: None,
                from_frame: Some(frame_label(from)),
                to_frame: Some(frame_label(to)),
                epoch_year: None,
            },
        )
            .encode(env),
    }
}

#[rustler::nif]
fn frame_catalog_parameters_at(
    env: Env<'_>,
    from_frame: String,
    to_frame: String,
    epoch_year: f64,
) -> Term<'_> {
    let (from, to) = match (decode_frame(from_frame), decode_frame(to_frame)) {
        (Ok(from), Ok(to)) => (from, to),
        (Err(atom), _) | (_, Err(atom)) => return (atoms::error(), atom).encode(env),
    };
    let parameters = core_catalog_entry(from, to)
        .ok_or(FrameCatalogError::NoCatalogPath { from, to })
        .and_then(|entry| entry.parameters_at(epoch_year));
    match parameters {
        Ok(parameters) => (atoms::ok(), self::parameters(parameters)).encode(env),
        Err(error) => (atoms::error(), error_term(error)).encode(env),
    }
}

#[rustler::nif]
fn frame_catalog_propagate_position<'a>(
    env: Env<'a>,
    position_m: Vec3,
    velocity_m_per_year: Vec3,
    from_epoch_year: f64,
    to_epoch_year: f64,
) -> Term<'a> {
    let result = position(position_m).and_then(|position| {
        velocity(velocity_m_per_year).and_then(|velocity| {
            core_propagate_position(position, velocity, from_epoch_year, to_epoch_year)
        })
    });
    encode_position_result(env, result)
}

#[rustler::nif]
fn frame_catalog_transform<'a>(
    env: Env<'a>,
    position_m: Vec3,
    velocity_m_per_year: Option<Vec3>,
    from_frame: String,
    to_frame: String,
    epoch_year: f64,
) -> Term<'a> {
    let from = match decode_frame(from_frame) {
        Ok(frame) => frame,
        Err(atom) => return (atoms::error(), atom).encode(env),
    };
    let to = match decode_frame(to_frame) {
        Ok(frame) => frame,
        Err(atom) => return (atoms::error(), atom).encode(env),
    };
    let result = position(position_m).and_then(|position| {
        velocity_m_per_year
            .map(velocity)
            .transpose()
            .and_then(|velocity| core_transform(position, velocity, from, to, epoch_year))
    });
    encode_state_result(env, result)
}

#[rustler::nif]
fn frame_catalog_transform_from_epoch<'a>(
    env: Env<'a>,
    position_m: Vec3,
    velocity_m_per_year: Vec3,
    position_epoch_year: f64,
    from_frame: String,
    to_frame: String,
    transform_epoch_year: f64,
) -> Term<'a> {
    let from = match decode_frame(from_frame) {
        Ok(frame) => frame,
        Err(atom) => return (atoms::error(), atom).encode(env),
    };
    let to = match decode_frame(to_frame) {
        Ok(frame) => frame,
        Err(atom) => return (atoms::error(), atom).encode(env),
    };
    let result = position(position_m).and_then(|position| {
        velocity(velocity_m_per_year).and_then(|velocity| {
            core_transform_from_epoch(
                position,
                velocity,
                position_epoch_year,
                from,
                to,
                transform_epoch_year,
            )
        })
    });
    encode_state_result(env, result)
}

// --- New 4.7 Plate Motion NIFs --------------------------------------------

#[rustler::nif]
fn frame_catalog_plate_code<'a>(env: Env<'a>, plate: Term<'a>) -> Term<'a> {
    match decode_plate(plate) {
        Ok(p) => (atoms::ok(), p.code()).encode(env),
        Err(e) => (atoms::error(), e).encode(env),
    }
}

#[rustler::nif]
fn frame_catalog_plate_name<'a>(env: Env<'a>, plate: Term<'a>) -> Term<'a> {
    match decode_plate(plate) {
        Ok(p) => (atoms::ok(), p.name()).encode(env),
        Err(e) => (atoms::error(), e).encode(env),
    }
}

#[rustler::nif]
fn frame_catalog_plate_from_name(name: String) -> Option<Atom> {
    TectonicPlate::from_name(&name).map(plate_atom)
}

#[rustler::nif]
fn frame_catalog_plate_model_reference_frame<'a>(env: Env<'a>, model: Term<'a>) -> Term<'a> {
    match decode_model(model) {
        Ok(m) => (atoms::ok(), frame_label(m.reference_frame())).encode(env),
        Err(e) => (atoms::error(), e).encode(env),
    }
}

#[rustler::nif]
fn frame_catalog_plate_model_provenance<'a>(env: Env<'a>, model: Term<'a>) -> Term<'a> {
    match decode_model(model) {
        Ok(m) => (atoms::ok(), m.provenance()).encode(env),
        Err(e) => (atoms::error(), *e).encode(env),
    }
}

#[rustler::nif]
fn frame_catalog_plate_motion_poles<'a>(env: Env<'a>, model: Term<'a>) -> Term<'a> {
    match decode_model(model) {
        Ok(m) => {
            let poles: Vec<PlateRotationPoleTerm> =
                core_plate_motion_poles(m).iter().map(pole_term).collect();
            (atoms::ok(), poles).encode(env)
        }
        Err(e) => (atoms::error(), *e).encode(env),
    }
}

#[rustler::nif]
fn frame_catalog_plate_rotation_pole<'a>(
    env: Env<'a>,
    plate: Term<'a>,
    model: Term<'a>,
) -> Term<'a> {
    match (decode_plate(plate), decode_model(model)) {
        (Ok(p), Ok(m)) => (atoms::ok(), core_plate_rotation_pole(p, m).map(pole_term)).encode(env),
        (Err(e), _) | (_, Err(e)) => (atoms::error(), *e).encode(env),
    }
}

#[rustler::nif]
fn frame_catalog_plate_motion_origin_rate_bias<'a>(env: Env<'a>, model: Term<'a>) -> Term<'a> {
    match decode_model(model) {
        Ok(m) => (
            atoms::ok(),
            core_plate_motion_origin_rate_bias(m).map(origin_rate_bias_term),
        )
            .encode(env),
        Err(e) => (atoms::error(), *e).encode(env),
    }
}

#[rustler::nif]
fn frame_catalog_plate_velocity<'a>(
    env: Env<'a>,
    position_m: Term<'a>,
    plate: Term<'a>,
    model: Term<'a>,
) -> Term<'a> {
    let parsed: Result<_, Box<FrameCatalogErrorTerm>> = (|| {
        Ok((
            decode_vec3(position_m, "position")?,
            decode_plate(plate)?,
            decode_model(model)?,
        ))
    })();
    match parsed {
        Ok((pos, p, m)) => match position(pos).and_then(|pos| core_plate_velocity(pos, p, m)) {
            Ok(v) => {
                let vel = tuple3(v.as_array());
                if vec3_is_finite(vel) {
                    (atoms::ok(), vel).encode(env)
                } else {
                    (atoms::error(), non_finite_result_error()).encode(env)
                }
            }
            Err(e) => (atoms::error(), error_term(e)).encode(env),
        },
        Err(e) => (atoms::error(), *e).encode(env),
    }
}

#[rustler::nif]
fn frame_catalog_plate_velocity_enu<'a>(
    env: Env<'a>,
    position_m: Term<'a>,
    plate: Term<'a>,
    model: Term<'a>,
) -> Term<'a> {
    let parsed: Result<_, Box<FrameCatalogErrorTerm>> = (|| {
        Ok((
            decode_vec3(position_m, "position")?,
            decode_plate(plate)?,
            decode_model(model)?,
        ))
    })();
    match parsed {
        Ok((pos, p, m)) => match position(pos).and_then(|pos| core_plate_velocity_enu(pos, p, m)) {
            Ok(enu) => {
                let term = enu_term(enu);
                if term.east_m_per_year.is_finite()
                    && term.north_m_per_year.is_finite()
                    && term.up_m_per_year.is_finite()
                {
                    (atoms::ok(), term).encode(env)
                } else {
                    (atoms::error(), non_finite_result_error()).encode(env)
                }
            }
            Err(e) => (atoms::error(), error_term(e)).encode(env),
        },
        Err(e) => (atoms::error(), *e).encode(env),
    }
}

#[rustler::nif]
fn frame_catalog_plate_displacement<'a>(
    env: Env<'a>,
    position_m: Term<'a>,
    plate: Term<'a>,
    model: Term<'a>,
    from_epoch_year: Term<'a>,
    to_epoch_year: Term<'a>,
) -> Term<'a> {
    let parsed: Result<_, Box<FrameCatalogErrorTerm>> = (|| {
        Ok((
            decode_vec3(position_m, "position")?,
            decode_plate(plate)?,
            decode_model(model)?,
            decode_f64(from_epoch_year, "epoch_year")?,
            decode_f64(to_epoch_year, "epoch_year")?,
        ))
    })();
    match parsed {
        Ok((pos, p, m, from_ep, to_ep)) => {
            match position(pos).and_then(|pos| core_plate_displacement(pos, p, m, from_ep, to_ep)) {
                Ok(d) => {
                    let term = displacement_term(d);
                    if term.dx_m.is_finite() && term.dy_m.is_finite() && term.dz_m.is_finite() {
                        (atoms::ok(), term).encode(env)
                    } else {
                        (atoms::error(), non_finite_result_error()).encode(env)
                    }
                }
                Err(e) => (atoms::error(), error_term(e)).encode(env),
            }
        }
        Err(e) => (atoms::error(), *e).encode(env),
    }
}

#[rustler::nif]
fn frame_catalog_propagate_position_on_plate<'a>(
    env: Env<'a>,
    position_m: Term<'a>,
    plate: Term<'a>,
    model: Term<'a>,
    from_epoch_year: Term<'a>,
    to_epoch_year: Term<'a>,
) -> Term<'a> {
    let parsed: Result<_, Box<FrameCatalogErrorTerm>> = (|| {
        Ok((
            decode_vec3(position_m, "position")?,
            decode_plate(plate)?,
            decode_model(model)?,
            decode_f64(from_epoch_year, "epoch_year")?,
            decode_f64(to_epoch_year, "epoch_year")?,
        ))
    })();
    match parsed {
        Ok((pos, p, m, from_ep, to_ep)) => encode_position_result(
            env,
            position(pos)
                .and_then(|pos| core_propagate_position_on_plate(pos, p, m, from_ep, to_ep)),
        ),
        Err(e) => (atoms::error(), *e).encode(env),
    }
}

#[rustler::nif]
#[allow(clippy::too_many_arguments)]
fn frame_catalog_transform_between_epochs<'a>(
    env: Env<'a>,
    position_m: Term<'a>,
    from_frame: String,
    source_epoch_year: Term<'a>,
    to_frame: String,
    target_epoch_year: Term<'a>,
    plate: Term<'a>,
    model: Term<'a>,
) -> Term<'a> {
    let from = match decode_frame(from_frame) {
        Ok(frame) => frame,
        Err(atom) => return (atoms::error(), atom).encode(env),
    };
    let to = match decode_frame(to_frame) {
        Ok(frame) => frame,
        Err(atom) => return (atoms::error(), atom).encode(env),
    };
    let parsed: Result<_, Box<FrameCatalogErrorTerm>> = (|| {
        Ok((
            decode_vec3(position_m, "position")?,
            decode_f64(source_epoch_year, "epoch_year")?,
            decode_f64(target_epoch_year, "epoch_year")?,
            decode_plate(plate)?,
            decode_model(model)?,
        ))
    })();
    match parsed {
        Ok((pos, src_ep, dst_ep, p, m)) => encode_state_result(
            env,
            position(pos)
                .and_then(|pos| core_transform_between_epochs(pos, from, src_ep, to, dst_ep, p, m)),
        ),
        Err(e) => (atoms::error(), *e).encode(env),
    }
}

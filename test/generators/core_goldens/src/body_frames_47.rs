//! Core-reference goldens for 4.7 body-fixed planetary frames:
//! IAU WGCCRE 2015, binary PCK (Types 2, 3, 20), lunar PA/ME (DE421/DE440),
//! triaxial ellipsoids, planetocentric/planetographic coordinates,
//! sub-observer point, illumination angles, and body-surface observations.

use serde_json::{json, Value};
use sidereon_core::astro::body_frames::pck::{parse_daf_pck, PckTransform};
use sidereon_core::astro::body_frames::{
    body_fixed_to_planetocentric, body_fixed_to_planetographic, iau_orientation,
    iau_orientation_angles, moon_me_orientation_from_kernels, moon_me_orientation_from_pck,
    moon_me_to_pa_matrix, moon_me_to_pa_orientation, moon_me_to_pa_position, moon_me_to_pa_state,
    moon_pa_orientation_from_kernels, moon_pa_orientation_from_pck, moon_pa_to_me_matrix,
    moon_pa_to_me_orientation, moon_pa_to_me_position, moon_pa_to_me_state,
    observe_from_body_surface, planetocentric_surface_to_body_fixed, planetocentric_to_body_fixed,
    planetographic_to_body_fixed, sub_observer_point_on_body, surface_illumination_angles,
    BinaryPck, BinaryPckKernels, BodyEllipsoid, BodyFixedPositionKm, BodyFixedStateKm,
    BodyInertialPositionKm, BodyInertialStateKm, BodyObserveError, BodyObserveOptions,
    BodyOrientation, BodySurfaceObservation, BodySurfaceObserver, BodyTarget, IauBody,
    MoonFrameSeries, PlanetocentricPosition, PlanetographicPosition, PositiveLongitudeSense,
    SubPointMethod,
};
use sidereon_core::astro::spk::{Spk, SpkKernels};
use sidereon_core::astro::time::{civil, TimeScales};

use super::{goldens_dir, h, hm3, hv, source, write, Context};

fn hm6(matrix: [[f64; 6]; 6]) -> Vec<Vec<String>> {
    matrix.iter().map(|row| hv(row)).collect()
}

fn orientation_json(orient: &BodyOrientation) -> Value {
    json!({
        "center_body_id": orient.frame.center_body_id(),
        "et_tdb_s": h(orient.et_tdb_s),
        "rotation_icrf_to_fixed": hm3(orient.rotation_icrf_to_fixed),
        "rotation_rate_icrf_to_fixed": hm3(orient.rotation_rate_icrf_to_fixed),
        "state_transform_6x6": hm6(orient.state_transform_6x6()),
        "angular_velocity_icrf_rad_s": hv(&orient.angular_velocity_icrf_rad_s()),
        "angular_velocity_fixed_rad_s": hv(&orient.angular_velocity_fixed_rad_s()),
    })
}

fn pck_transform_json(tf: &PckTransform) -> Value {
    json!({
        "frame_id": tf.frame_id,
        "base_frame_id": tf.base_frame_id,
        "et_tdb_s": h(tf.et_tdb_s),
        "rotation": hm3(tf.rotation),
        "rotation_rate": hm3(tf.rotation_rate),
        "state_transform_6x6": hm6(tf.state_transform_6x6()),
        "angular_velocity_base_rad_s": hv(&tf.angular_velocity_base_rad_s()),
    })
}

fn observation_json(obs: &BodySurfaceObservation) -> Value {
    json!({
        "look_angle": {
            "range_km": h(obs.look_angle.range_km),
            "azimuth_rad": h(obs.look_angle.azimuth_rad),
            "elevation_rad": h(obs.look_angle.elevation_rad),
            "azimuth_deg": h(obs.look_angle.azimuth_deg),
            "elevation_deg": h(obs.look_angle.elevation_deg),
            "topocentric_enu_km": hv(&obs.look_angle.topocentric_enu_km),
        },
        "light_time_s": h(obs.light_time_s),
        "astrometric_icrf_km": hv(&obs.astrometric_icrf_km),
        "apparent_icrf_km": hv(&obs.apparent_icrf_km),
        "apparent_body_fixed_km": hv(&obs.apparent_body_fixed_km),
    })
}

fn ellipsoid_json(ell: BodyEllipsoid) -> Value {
    json!({
        "a_km": h(ell.a_km),
        "b_km": h(ell.b_km),
        "c_km": h(ell.c_km),
        "flattening": h(ell.flattening()),
        "is_biaxial": ell.is_biaxial(),
    })
}

fn sense_str(sense: PositiveLongitudeSense) -> &'static str {
    match sense {
        PositiveLongitudeSense::East => "east",
        PositiveLongitudeSense::West => "west",
        _ => "east",
    }
}

pub(crate) fn write_goldens(ctx: &Context) {
    let bf_dir = ctx.fixtures.join("body_frames");
    let read_bf = |name: &str| std::fs::read(bf_dir.join(name)).expect("read body_frames fixture");

    let moon_440_bytes = read_bf("moon_pa_de440_excerpt.bpc");
    let moon_421_bytes = read_bf("moon_pa_de421_excerpt.bpc");
    let earth_itrf_bytes = read_bf("earth_itrf93_excerpt.bpc");
    let synth_t3_bytes = read_bf("synthetic_type3.bpc");
    let synth_t20_bytes = read_bf("synthetic_type20.bpc");
    let spk_bytes = read_bf("moon_mars_de440s_excerpt.bsp");

    // 1. IAU WGCCRE 2015 catalog, angles, orientations, and frame transforms.
    let et = 755_000_000.5;
    let sample_bodies: [(&str, IauBody); 9] = [
        ("sun", IauBody::Sun),
        ("venus", IauBody::Venus),
        ("earth", IauBody::Earth),
        ("moon", IauBody::Moon),
        ("mars", IauBody::Mars),
        ("phobos", IauBody::Phobos),
        ("jupiter", IauBody::Jupiter),
        ("saturn", IauBody::Saturn),
        ("pluto", IauBody::Pluto),
    ];

    let mut iau_cases = Vec::new();
    let sample_icrf_pos = [12_345.678, -9_876.543, 4_321.123];
    let sample_icrf_vel = [-1.2345, 2.3456, -0.4567];
    for &(label, body) in &sample_bodies {
        let angles = iau_orientation_angles(body, et).expect("iau angles");
        let orient = iau_orientation(body, et).expect("iau orient");
        let ell = BodyEllipsoid::from_iau_body(body);
        let icrf_pos = BodyInertialPositionKm::new(body.naif_id(), sample_icrf_pos).unwrap();
        let fixed_pos = orient.icrf_to_body_fixed_position(icrf_pos).unwrap();
        let back_pos = orient.body_fixed_to_icrf_position(fixed_pos).unwrap();

        let icrf_state =
            BodyInertialStateKm::new(body.naif_id(), sample_icrf_pos, sample_icrf_vel).unwrap();
        let fixed_state = orient.icrf_to_body_fixed_state(icrf_state).unwrap();
        let back_state = orient.body_fixed_to_icrf_state(fixed_state).unwrap();

        iau_cases.push(json!({
            "body": label,
            "naif_id": body.naif_id(),
            "name": body.name(),
            "iau_frame_name": body.iau_frame_name(),
            "is_retrograde": body.is_retrograde(),
            "sense": sense_str(PositiveLongitudeSense::for_iau_body(body)),
            "ellipsoid": ellipsoid_json(ell),
            "angles": {
                "pole_ra_rad": h(angles.pole_ra_rad),
                "pole_dec_rad": h(angles.pole_dec_rad),
                "prime_meridian_rad": h(angles.prime_meridian_rad),
                "pole_ra_rate_rad_s": h(angles.pole_ra_rate_rad_s),
                "pole_dec_rate_rad_s": h(angles.pole_dec_rate_rad_s),
                "prime_meridian_rate_rad_s": h(angles.prime_meridian_rate_rad_s),
                "pole_ra_0_2pi_rad": h(angles.pole_ra_0_2pi_rad()),
                "prime_meridian_0_2pi_rad": h(angles.prime_meridian_0_2pi_rad()),
            },
            "orientation": orientation_json(&orient),
            "fixed_pos_km": hv(&fixed_pos.position_km),
            "back_icrf_pos_km": hv(&back_pos.position_km),
            "fixed_state_pos_km": hv(&fixed_state.position_km),
            "fixed_state_vel_km_s": hv(&fixed_state.velocity_km_s),
            "back_icrf_state_pos_km": hv(&back_state.position_km),
            "back_icrf_state_vel_km_s": hv(&back_state.velocity_km_s),
        }));
    }

    // UTC epoch conversion check for IAU Mars at 2024-06-15T12:34:56.5Z
    let ts_utc = TimeScales::from_utc(2024, 6, 15, 12, 34, 56.5).expect("utc time scales");
    let et_utc = civil::j2000_seconds_from_split(ts_utc.jd_whole, ts_utc.tdb_fraction);
    let mars_utc_orient = iau_orientation(IauBody::Mars, et_utc).expect("mars utc orient");

    // 2. Binary PCK (Types 2, 3, 20, non-J2000 ECLIPJ2000 base frame, pool).
    let daf_moon = parse_daf_pck(&moon_440_bytes).expect("parse daf moon");
    let pck_moon_440 = BinaryPck::from_bytes(&moon_440_bytes).expect("moon 440 pck");
    let pck_moon_421 = BinaryPck::from_bytes(&moon_421_bytes).expect("moon 421 pck");
    let pck_earth = BinaryPck::from_bytes(&earth_itrf_bytes).expect("earth itrf93 pck");
    let pck_t3 = BinaryPck::from_bytes(&synth_t3_bytes).expect("type3 pck");
    let pck_t20 = BinaryPck::from_bytes(&synth_t20_bytes).expect("type20 pck");

    let mut pck_pool = BinaryPckKernels::new();
    pck_pool.push(pck_moon_421.clone());
    pck_pool.push(pck_moon_440.clone());
    pck_pool.push(pck_earth.clone());

    let pck_section = json!({
        "daf_moon_440": {
            "id_word": daf_moon.file_record.id_word,
            "double_components": daf_moon.file_record.double_components,
            "integer_components": daf_moon.file_record.integer_components,
            "segment_count": daf_moon.segments.len(),
            "first_segment": {
                "name": daf_moon.segments[0].name,
                "frame_id": daf_moon.segments[0].frame_id,
                "base_frame_id": daf_moon.segments[0].base_frame_id,
                "data_type": daf_moon.segments[0].data_type,
                "start_et": h(daf_moon.segments[0].start_et),
                "stop_et": h(daf_moon.segments[0].stop_et),
            },
        },
        "moon_440_orient_717768000": orientation_json(
            &pck_moon_440.orientation(31008, 301, 717_768_000.0).unwrap()
        ),
        "moon_440_orient_755000000_5": orientation_json(
            &pck_moon_440.orientation(31008, 301, et).unwrap()
        ),
        "earth_itrf93_orient": orientation_json(
            &pck_earth.orientation(3000, 399, et).unwrap()
        ),
        "earth_itrf93_raw_transform": pck_transform_json(
            &pck_earth.raw_transform(3000, et).unwrap()
        ),
        "earth_itrf93_eclipj2000_transform": pck_transform_json(
            &pck_earth.transform_from_inertial_frame(3000, 17, et).unwrap()
        ),
        "earth_itrf93_j2000_transform": pck_transform_json(
            &pck_earth.transform_from_inertial_frame(3000, 1, et).unwrap()
        ),
        "type3_orient_250_25": orientation_json(
            &pck_t3.orientation(31099, 301, 250.25).unwrap()
        ),
        "type20_orient_21600_5": orientation_json(
            &pck_t20.orientation(31098, 301, 21_600.5).unwrap()
        ),
        "pool_moon_orient": orientation_json(
            &pck_pool.orientation(31008, 301, et).unwrap()
        ),
        "pool_earth_raw_transform": pck_transform_json(
            &pck_pool.raw_transform(3000, et).unwrap()
        ),
        "pool_earth_j2000_transform": pck_transform_json(
            &pck_pool.transform_from_inertial_frame(3000, 1, et).unwrap()
        ),
    });

    // 3. Lunar PA / ME frames (DE421 and DE440).
    let pa_421 = moon_pa_orientation_from_pck(&pck_moon_421, MoonFrameSeries::De421, et).unwrap();
    let me_421 = moon_me_orientation_from_pck(&pck_moon_421, MoonFrameSeries::De421, et).unwrap();
    let pa_440 = moon_pa_orientation_from_pck(&pck_moon_440, MoonFrameSeries::De440, et).unwrap();
    let me_440 = moon_me_orientation_from_pck(&pck_moon_440, MoonFrameSeries::De440, et).unwrap();

    assert_eq!(
        pa_421,
        moon_pa_orientation_from_kernels(&pck_pool, MoonFrameSeries::De421, et).unwrap()
    );
    assert_eq!(
        me_421,
        moon_me_orientation_from_kernels(&pck_pool, MoonFrameSeries::De421, et).unwrap()
    );
    assert_eq!(
        pa_440,
        moon_pa_orientation_from_kernels(&pck_pool, MoonFrameSeries::De440, et).unwrap()
    );
    assert_eq!(
        me_440,
        moon_me_orientation_from_kernels(&pck_pool, MoonFrameSeries::De440, et).unwrap()
    );

    let me_440_from_pa = moon_pa_to_me_orientation(&pa_440).unwrap();
    let pa_440_from_me = moon_me_to_pa_orientation(&me_440).unwrap();

    let moon_me_state_in = BodyFixedStateKm::new(
        MoonFrameSeries::De440.me_frame(),
        [374_008.654, -23_435.970, 10_141.334],
        [-0.026_381_34, 0.045_327_57, 0.118_941_64],
    )
    .unwrap();
    let moon_pa_state = moon_me_to_pa_state(moon_me_state_in).unwrap();
    let moon_me_state_back = moon_pa_to_me_state(moon_pa_state).unwrap();
    let moon_me_pos_in =
        BodyFixedPositionKm::new(moon_me_state_in.frame, moon_me_state_in.position_km).unwrap();
    let moon_pa_pos = moon_me_to_pa_position(moon_me_pos_in).unwrap();
    let moon_me_pos_back = moon_pa_to_me_position(moon_pa_pos).unwrap();

    let moon_section = json!({
        "de421_pa_to_me_matrix": hm3(moon_pa_to_me_matrix(MoonFrameSeries::De421)),
        "de421_me_to_pa_matrix": hm3(moon_me_to_pa_matrix(MoonFrameSeries::De421)),
        "de440_pa_to_me_matrix": hm3(moon_pa_to_me_matrix(MoonFrameSeries::De440)),
        "de440_me_to_pa_matrix": hm3(moon_me_to_pa_matrix(MoonFrameSeries::De440)),
        "de421_pa_orient": orientation_json(&pa_421),
        "de421_me_orient": orientation_json(&me_421),
        "de440_pa_orient": orientation_json(&pa_440),
        "de440_me_orient": orientation_json(&me_440),
        "de440_me_from_pa_orient": orientation_json(&me_440_from_pa),
        "de440_pa_from_me_orient": orientation_json(&pa_440_from_me),
        "de440_me_to_pa_pos_km": hv(&moon_pa_pos.position_km),
        "de440_pa_to_me_pos_km": hv(&moon_me_pos_back.position_km),
        "de440_me_to_pa_state_pos_km": hv(&moon_pa_state.position_km),
        "de440_me_to_pa_state_vel_km_s": hv(&moon_pa_state.velocity_km_s),
        "de440_pa_to_me_state_pos_km": hv(&moon_me_state_back.position_km),
        "de440_pa_to_me_state_vel_km_s": hv(&moon_me_state_back.velocity_km_s),
    });

    // 4. Ellipsoids, planetocentric, planetographic, sub-observer point, illumination.
    let phobos_ell = BodyEllipsoid::from_iau_body(IauBody::Phobos);
    let phobos_pt = [15.2, -8.4, 7.1];
    let (phobos_np, phobos_alt) = phobos_ell.nearest_point(phobos_pt).unwrap();
    let phobos_nm = phobos_ell.surface_normal(phobos_np).unwrap();
    let phobos_ed = phobos_ell.surface_point_at_direction(phobos_pt).unwrap();
    let phobos_hit = phobos_ell
        .surface_intercept([30.0, 2.0, -1.5], [-1.0, -0.05, 0.04])
        .unwrap()
        .expect("intercept hits");
    let phobos_miss = phobos_ell
        .surface_intercept([30.0, 2.0, -1.5], [1.0, 0.0, 0.0])
        .unwrap();
    assert!(phobos_miss.is_none());

    let mars_ell = BodyEllipsoid::from_iau_body(IauBody::Mars);
    let earth_wgs84 = BodyEllipsoid::from_flattening(6378.137, 1.0 / 298.257_223_563).unwrap();
    let sphere_ell = BodyEllipsoid::sphere(1737.4).unwrap();
    let oblate_ell = BodyEllipsoid::oblate(3396.19, 3376.20).unwrap();

    // Planetocentric
    let pc_in = PlanetocentricPosition::from_degrees(135.25, -24.5, 3410.0).unwrap();
    let pc_rect = planetocentric_to_body_fixed(IauBody::Mars.frame(), pc_in).unwrap();
    let pc_back = body_fixed_to_planetocentric(pc_rect).unwrap();
    let pc_srf =
        planetocentric_surface_to_body_fixed(IauBody::Phobos.frame(), phobos_ell, 0.75, -0.35)
            .unwrap();

    // Planetographic: Mars (West, oblate), Earth (East, WGS84), Phobos (West, triaxial)
    let pgr_mars_in =
        PlanetographicPosition::from_degrees(220.5, 18.65, -2.5, PositiveLongitudeSense::West)
            .unwrap();
    let pgr_mars_rect =
        planetographic_to_body_fixed(IauBody::Mars.frame(), mars_ell, pgr_mars_in).unwrap();
    let pgr_mars_back =
        body_fixed_to_planetographic(pgr_mars_rect, mars_ell, PositiveLongitudeSense::West)
            .unwrap();

    let pgr_earth_in = PlanetographicPosition::from_degrees(
        -105.2705,
        40.015,
        1.655,
        PositiveLongitudeSense::East,
    )
    .unwrap();
    let pgr_earth_rect =
        planetographic_to_body_fixed(IauBody::Earth.frame(), earth_wgs84, pgr_earth_in).unwrap();
    let pgr_earth_back =
        body_fixed_to_planetographic(pgr_earth_rect, earth_wgs84, PositiveLongitudeSense::East)
            .unwrap();

    let pgr_phobos_in =
        PlanetographicPosition::from_radians(1.1, -0.4, 2.5, PositiveLongitudeSense::West).unwrap();
    let pgr_phobos_rect =
        planetographic_to_body_fixed(IauBody::Phobos.frame(), phobos_ell, pgr_phobos_in).unwrap();
    let pgr_phobos_back =
        body_fixed_to_planetographic(pgr_phobos_rect, phobos_ell, PositiveLongitudeSense::West)
            .unwrap();

    // Sub-observer point (near_point & intercept) and illumination angles
    let mars_obs_pos =
        BodyFixedPositionKm::new(IauBody::Mars.frame(), [10_500.0, -6_200.0, 4_800.0]).unwrap();
    let sub_near =
        sub_observer_point_on_body(mars_ell, mars_obs_pos, SubPointMethod::NearPoint).unwrap();
    let sub_intercept =
        sub_observer_point_on_body(mars_ell, mars_obs_pos, SubPointMethod::Intercept).unwrap();
    let mars_sun_pos =
        BodyFixedPositionKm::new(IauBody::Mars.frame(), [1.8e8, 1.2e8, 0.5e8]).unwrap();
    let illum =
        surface_illumination_angles(mars_ell, sub_near.surface_point, mars_sun_pos, mars_obs_pos)
            .unwrap();

    let geometry_section = json!({
        "ellipsoids": {
            "sphere": ellipsoid_json(sphere_ell),
            "oblate": ellipsoid_json(oblate_ell),
            "wgs84": ellipsoid_json(earth_wgs84),
            "phobos": ellipsoid_json(phobos_ell),
            "phobos_nearest_point_km": hv(&phobos_np),
            "phobos_nearest_alt_km": h(phobos_alt),
            "phobos_surface_normal": hv(&phobos_nm),
            "phobos_edpnt_km": hv(&phobos_ed),
            "phobos_intercept_hit_km": hv(&phobos_hit),
        },
        "planetocentric": {
            "in_lon_rad": h(pc_in.longitude_east_rad),
            "in_lat_rad": h(pc_in.latitude_rad),
            "in_lon_deg": h(pc_in.longitude_east_deg()),
            "in_lat_deg": h(pc_in.latitude_deg()),
            "rect_km": hv(&pc_rect.position_km),
            "back_lon_rad": h(pc_back.longitude_east_rad),
            "back_lat_rad": h(pc_back.latitude_rad),
            "back_radius_km": h(pc_back.radius_km),
            "phobos_surface_km": hv(&pc_srf.position_km),
        },
        "planetographic": {
            "mars_rect_km": hv(&pgr_mars_rect.position_km),
            "mars_back": {
                "lon_rad": h(pgr_mars_back.longitude_rad),
                "lat_rad": h(pgr_mars_back.latitude_rad),
                "alt_km": h(pgr_mars_back.altitude_km),
                "lon_deg": h(pgr_mars_back.longitude_deg()),
                "lat_deg": h(pgr_mars_back.latitude_deg()),
            },
            "earth_rect_km": hv(&pgr_earth_rect.position_km),
            "earth_back": {
                "lon_rad": h(pgr_earth_back.longitude_rad),
                "lat_rad": h(pgr_earth_back.latitude_rad),
                "alt_km": h(pgr_earth_back.altitude_km),
                "lon_deg": h(pgr_earth_back.longitude_deg()),
                "lat_deg": h(pgr_earth_back.latitude_deg()),
            },
            "phobos_rect_km": hv(&pgr_phobos_rect.position_km),
            "phobos_back": {
                "lon_rad": h(pgr_phobos_back.longitude_rad),
                "lat_rad": h(pgr_phobos_back.latitude_rad),
                "alt_km": h(pgr_phobos_back.altitude_km),
                "lon_deg": h(pgr_phobos_back.longitude_deg()),
                "lat_deg": h(pgr_phobos_back.latitude_deg()),
            },
        },
        "sub_observer": {
            "near_point": {
                "surface_point_km": hv(&sub_near.surface_point.position_km),
                "observer_to_surface_km": hv(&sub_near.observer_to_surface_km),
                "range_km": h(sub_near.range_km),
                "altitude_km": h(sub_near.altitude_km),
                "surface_normal": hv(&sub_near.surface_normal),
            },
            "intercept": {
                "surface_point_km": hv(&sub_intercept.surface_point.position_km),
                "observer_to_surface_km": hv(&sub_intercept.observer_to_surface_km),
                "range_km": h(sub_intercept.range_km),
                "altitude_km": h(sub_intercept.altitude_km),
                "surface_normal": hv(&sub_intercept.surface_normal),
            },
        },
        "illumination": {
            "phase_rad": h(illum.phase_rad),
            "incidence_rad": h(illum.incidence_rad),
            "emission_rad": h(illum.emission_rad),
            "phase_deg": h(illum.phase_deg()),
            "incidence_deg": h(illum.incidence_deg()),
            "emission_deg": h(illum.emission_deg()),
            "illuminator_elevation_deg": h(illum.illuminator_elevation_deg()),
        },
    });

    // 5. Surface observers and observe_from_body_surface (all 4 BodyTarget variants & option modes).
    let spk = Spk::from_bytes(&spk_bytes).expect("parse SPK excerpt");
    let mut spk_pool = SpkKernels::new();
    spk_pool.push(spk.clone());

    let moon_ell = BodyEllipsoid::from_iau_body(IauBody::Moon);
    let apollo11_pgr =
        PlanetographicPosition::from_degrees(23.47297, 0.67408, 0.0, PositiveLongitudeSense::East)
            .unwrap();
    let apollo11_obs = BodySurfaceObserver::from_planetographic(
        MoonFrameSeries::De440.me_frame(),
        moon_ell,
        apollo11_pgr,
    )
    .unwrap();
    let apollo11_pc_obs = BodySurfaceObserver::from_planetocentric(
        MoonFrameSeries::De440.me_frame(),
        moon_ell,
        PlanetocentricPosition::from_degrees(23.47297, 0.67408, 1737.4).unwrap(),
    )
    .unwrap();
    let apollo11_normal = apollo11_obs.surface_normal().unwrap();
    let apollo11_enu = apollo11_obs.local_enu_basis().unwrap();
    let geom_target =
        BodyFixedPositionKm::new(MoonFrameSeries::De440.me_frame(), [2500.0, 1200.0, 500.0])
            .unwrap();
    let geom_look = apollo11_obs
        .look_angle_from_body_fixed(geom_target)
        .unwrap();

    let obs_spk_default = observe_from_body_surface(
        &apollo11_obs,
        &me_440,
        BodyTarget::Spk {
            kernel: &spk,
            naif_id: 10,
        },
        BodyObserveOptions::default(),
    )
    .unwrap();
    let obs_spk_geom = observe_from_body_surface(
        &apollo11_obs,
        &me_440,
        BodyTarget::Spk {
            kernel: &spk,
            naif_id: 10,
        },
        BodyObserveOptions::geometric(),
    )
    .unwrap();
    let obs_spk_astro = observe_from_body_surface(
        &apollo11_obs,
        &me_440,
        BodyTarget::Spk {
            kernel: &spk,
            naif_id: 10,
        },
        BodyObserveOptions::astrometric(),
    )
    .unwrap();
    let obs_spk_no_deflect = observe_from_body_surface(
        &apollo11_obs,
        &me_440,
        BodyTarget::Spk {
            kernel: &spk,
            naif_id: 10,
        },
        BodyObserveOptions::default().with_deflection(false),
    )
    .unwrap();
    let obs_spk_kernels = observe_from_body_surface(
        &apollo11_obs,
        &me_440,
        BodyTarget::SpkKernels {
            kernels: &spk_pool,
            naif_id: 10,
        },
        BodyObserveOptions::default(),
    )
    .unwrap();
    assert_eq!(obs_spk_default, obs_spk_kernels);

    let moon_ssb = spk.spk_state_in_frame(301, 0, et, 1).unwrap();
    let sun_ssb = spk.spk_state_in_frame(10, 0, et, 1).unwrap();
    let obs_bary = observe_from_body_surface(
        &apollo11_obs,
        &me_440,
        BodyTarget::BarycentricState {
            kernel: &spk,
            position_km: sun_ssb.position_km,
            velocity_km_s: sun_ssb.velocity_km_s,
        },
        BodyObserveOptions::default(),
    )
    .unwrap();
    let obs_direct = observe_from_body_surface(
        &apollo11_obs,
        &me_440,
        BodyTarget::DirectBarycentricStates {
            observer_body_position_km: moon_ssb.position_km,
            observer_body_velocity_km_s: moon_ssb.velocity_km_s,
            target_position_km: sun_ssb.position_km,
            target_velocity_km_s: sun_ssb.velocity_km_s,
            sun_position_km: Some(sun_ssb.position_km),
        },
        BodyObserveOptions::default(),
    )
    .unwrap();
    let obs_direct_no_sun = observe_from_body_surface(
        &apollo11_obs,
        &me_440,
        BodyTarget::DirectBarycentricStates {
            observer_body_position_km: moon_ssb.position_km,
            observer_body_velocity_km_s: moon_ssb.velocity_km_s,
            target_position_km: sun_ssb.position_km,
            target_velocity_km_s: sun_ssb.velocity_km_s,
            sun_position_km: None,
        },
        BodyObserveOptions::default().with_deflection(false),
    )
    .unwrap();

    // ObserverSpeedExceedsLimit exact boundary bits (exceeds c/2 even after surface rotation)
    let c_half = 299_792.458 / 2.0;
    let speed_err = observe_from_body_surface(
        &apollo11_obs,
        &me_440,
        BodyTarget::DirectBarycentricStates {
            observer_body_position_km: moon_ssb.position_km,
            observer_body_velocity_km_s: [c_half + 1.0, 0.0, 0.0],
            target_position_km: sun_ssb.position_km,
            target_velocity_km_s: [0.0; 3],
            sun_position_km: Some(sun_ssb.position_km),
        },
        BodyObserveOptions::default(),
    )
    .unwrap_err();
    let (speed_err_speed_km_s, speed_err_limit_km_s) = match speed_err {
        BodyObserveError::ObserverSpeedExceedsLimit {
            speed_km_s,
            limit_km_s,
        } => (speed_km_s, limit_km_s),
        other => panic!("expected ObserverSpeedExceedsLimit, got {other:?}"),
    };

    let surface_section = json!({
        "apollo11_position_km": hv(&apollo11_obs.position_km),
        "apollo11_pc_position_km": hv(&apollo11_pc_obs.position_km),
        "apollo11_normal": hv(&apollo11_normal),
        "apollo11_enu": {
            "east": hv(&apollo11_enu.east),
            "north": hv(&apollo11_enu.north),
            "up": hv(&apollo11_enu.up),
        },
        "geom_look_angle": {
            "range_km": h(geom_look.range_km),
            "azimuth_rad": h(geom_look.azimuth_rad),
            "elevation_rad": h(geom_look.elevation_rad),
            "azimuth_deg": h(geom_look.azimuth_deg),
            "elevation_deg": h(geom_look.elevation_deg),
            "topocentric_enu_km": hv(&geom_look.topocentric_enu_km),
        },
        "moon_ssb_pos_km": hv(&moon_ssb.position_km),
        "moon_ssb_vel_km_s": hv(&moon_ssb.velocity_km_s),
        "sun_ssb_pos_km": hv(&sun_ssb.position_km),
        "sun_ssb_vel_km_s": hv(&sun_ssb.velocity_km_s),
        "obs_spk_default": observation_json(&obs_spk_default),
        "obs_spk_geometric": observation_json(&obs_spk_geom),
        "obs_spk_astrometric": observation_json(&obs_spk_astro),
        "obs_spk_no_deflection": observation_json(&obs_spk_no_deflect),
        "obs_spk_kernels": observation_json(&obs_spk_kernels),
        "obs_barycentric_state": observation_json(&obs_bary),
        "obs_direct": observation_json(&obs_direct),
        "obs_direct_no_sun": observation_json(&obs_direct_no_sun),
        "observer_speed_exceeds_limit": {
            "speed_km_s": h(speed_err_speed_km_s),
            "limit_km_s": h(speed_err_limit_km_s),
        },
    });

    write(
        &goldens_dir(ctx),
        "body_frames_47.json",
        &json!({
            "source": source(ctx, "astro::body_frames (IAU, PCK, Moon PA/ME, ellipsoids, surface observe)"),
            "et_tdb_s": h(et),
            "iau_body_count": IauBody::ALL.len(),
            "iau_cases": iau_cases,
            "mars_utc_2024_06_15": orientation_json(&mars_utc_orient),
            "pck": pck_section,
            "moon": moon_section,
            "geometry": geometry_section,
            "surface": surface_section,
        }),
    );
}

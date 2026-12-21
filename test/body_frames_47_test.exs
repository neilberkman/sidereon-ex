defmodule Sidereon.BodyFrames47Test do
  use ExUnit.Case, async: true

  alias Sidereon.Astro.BodyFrames

  alias Sidereon.Astro.BodyFrames.{
    BinaryPck,
    BinaryPckKernels,
    BodyEllipsoid,
    BodyFixedFrame,
    BodyFixedPositionKm,
    BodyFixedStateKm,
    BodyFrameError,
    BodyInertialPositionKm,
    BodyInertialStateKm,
    BodyObserveError,
    BodyObserveOptions,
    BodyOrientation,
    BodySurfaceLookAngle,
    BodySurfaceObservation,
    BodySurfaceObserver,
    DafPck,
    IauOrientationAngles,
    IlluminationAngles,
    LocalEnuBasis,
    PckError,
    PckTransform,
    PlanetocentricPosition,
    PlanetographicPosition,
    SubPointResult
  }

  alias Sidereon.Ephemeris
  alias Sidereon.Test.CoreGolden

  @bf_fixtures Path.expand("fixtures/body_frames", __DIR__)

  setup_all do
    golden = CoreGolden.load("body_frames_47.json")
    moon_440_path = Path.join(@bf_fixtures, "moon_pa_de440_excerpt.bpc")
    moon_421_path = Path.join(@bf_fixtures, "moon_pa_de421_excerpt.bpc")
    earth_itrf_path = Path.join(@bf_fixtures, "earth_itrf93_excerpt.bpc")
    synth_t3_path = Path.join(@bf_fixtures, "synthetic_type3.bpc")
    synth_t20_path = Path.join(@bf_fixtures, "synthetic_type20.bpc")
    spk_path = Path.join(@bf_fixtures, "moon_mars_de440s_excerpt.bsp")

    {:ok, pck_moon_440} = BinaryPck.load(moon_440_path)
    {:ok, pck_moon_421} = BinaryPck.load(moon_421_path)
    {:ok, pck_earth} = BinaryPck.load(earth_itrf_path)
    {:ok, pck_t3} = BinaryPck.load(synth_t3_path)
    {:ok, pck_t20} = BinaryPck.load(synth_t20_path)
    {:ok, spk} = Ephemeris.load(spk_path)

    {:ok,
     golden: golden,
     moon_440_bytes: File.read!(moon_440_path),
     pck_moon_440: pck_moon_440,
     pck_moon_421: pck_moon_421,
     pck_earth: pck_earth,
     pck_t3: pck_t3,
     pck_t20: pck_t20,
     spk: spk}
  end

  defp assert_f64_bits(actual, expected_hex) do
    assert is_float(actual)
    assert CoreGolden.bits(actual) == CoreGolden.bits(expected_hex)
  end

  defp assert_vec3_bits({x, y, z}, [ex, ey, ez]) do
    assert_f64_bits(x, ex)
    assert_f64_bits(y, ey)
    assert_f64_bits(z, ez)
  end

  defp assert_mat_bits(actual_rows, expected_rows) do
    rows = if is_tuple(actual_rows), do: Tuple.to_list(actual_rows), else: actual_rows
    assert length(rows) == length(expected_rows)

    Enum.zip(rows, expected_rows)
    |> Enum.each(fn {row, exp_row} ->
      cols = if is_tuple(row), do: Tuple.to_list(row), else: row
      assert length(cols) == length(exp_row)

      Enum.zip(cols, exp_row)
      |> Enum.each(fn {a, e} -> assert_f64_bits(a, e) end)
    end)
  end

  defp assert_orientation_matches(%BodyOrientation{} = orient, exp) do
    assert {:ok, orient.frame.center_body_id} == BodyFixedFrame.center_body_id(orient.frame)
    assert orient.frame.center_body_id == exp["center_body_id"]
    assert_f64_bits(orient.et_tdb_s, exp["et_tdb_s"])
    assert_mat_bits(orient.rotation_icrf_to_fixed, exp["rotation_icrf_to_fixed"])
    assert_mat_bits(orient.rotation_rate_icrf_to_fixed, exp["rotation_rate_icrf_to_fixed"])

    {:ok, m6} = BodyOrientation.state_transform_6x6(orient)
    assert_mat_bits(m6, exp["state_transform_6x6"])

    {:ok, av_icrf} = BodyOrientation.angular_velocity_icrf_rad_s(orient)
    assert_vec3_bits(av_icrf, exp["angular_velocity_icrf_rad_s"])

    {:ok, av_fixed} = BodyOrientation.angular_velocity_fixed_rad_s(orient)
    assert_vec3_bits(av_fixed, exp["angular_velocity_fixed_rad_s"])
  end

  defp assert_pck_transform_matches(%PckTransform{} = tf, exp) do
    assert tf.frame_id == exp["frame_id"]
    assert tf.base_frame_id == exp["base_frame_id"]
    assert_f64_bits(tf.et_tdb_s, exp["et_tdb_s"])
    assert_mat_bits(tf.rotation, exp["rotation"])
    assert_mat_bits(tf.rotation_rate, exp["rotation_rate"])

    {:ok, m6} = PckTransform.state_transform_6x6(tf)
    assert_mat_bits(m6, exp["state_transform_6x6"])

    {:ok, av} = PckTransform.angular_velocity_base_rad_s(tf)
    assert_vec3_bits(av, exp["angular_velocity_base_rad_s"])
  end

  defp assert_observation_matches(%BodySurfaceObservation{} = obs, exp) do
    assert %BodySurfaceLookAngle{} = la = obs.look_angle
    exp_la = exp["look_angle"]
    assert_f64_bits(la.range_km, exp_la["range_km"])
    assert_f64_bits(la.azimuth_rad, exp_la["azimuth_rad"])
    assert_f64_bits(la.elevation_rad, exp_la["elevation_rad"])
    assert_f64_bits(la.azimuth_deg, exp_la["azimuth_deg"])
    assert_f64_bits(la.elevation_deg, exp_la["elevation_deg"])
    assert_vec3_bits(la.topocentric_enu_km, exp_la["topocentric_enu_km"])
    assert_f64_bits(obs.light_time_s, exp["light_time_s"])
    assert_vec3_bits(obs.astrometric_icrf_km, exp["astrometric_icrf_km"])
    assert_vec3_bits(obs.apparent_icrf_km, exp["apparent_icrf_km"])
    assert_vec3_bits(obs.apparent_body_fixed_km, exp["apparent_body_fixed_km"])
  end

  defp assert_ellipsoid_matches(%BodyEllipsoid{} = ell, exp) do
    assert_f64_bits(ell.a_km, exp["a_km"])
    assert_f64_bits(ell.b_km, exp["b_km"])
    assert_f64_bits(ell.c_km, exp["c_km"])
    {:ok, f} = BodyEllipsoid.flattening(ell)
    assert_f64_bits(f, exp["flattening"])
    {:ok, biaxial?} = BodyEllipsoid.biaxial?(ell)
    assert biaxial? == exp["is_biaxial"]
  end

  test "IAU WGCCRE 2015 catalog, orientation angles, orientations, and state transforms match bit for bit",
       %{golden: g} do
    bodies = BodyFrames.iau_bodies()
    assert length(bodies) == g["iau_body_count"]
    assert :mars in bodies
    assert :moon in bodies
    assert :phobos in bodies

    et = CoreGolden.f(g["et_tdb_s"])
    sample_pos = {12_345.678, -9_876.543, 4_321.123}
    sample_vel = {-1.2345, 2.3456, -0.4567}

    for entry <- g["iau_cases"] do
      body = String.to_existing_atom(entry["body"])
      {:ok, ^body} = BodyFrames.iau_body_from_naif_id(entry["naif_id"])
      {:ok, info} = BodyFrames.iau_body_info(body)
      assert info.naif_id == entry["naif_id"]
      assert info.name == entry["name"]
      assert info.iau_frame_name == entry["iau_frame_name"]
      assert info.retrograde == entry["is_retrograde"]

      expected_sense = String.to_existing_atom(entry["sense"])
      assert {:ok, ^expected_sense} = BodyFrames.positive_longitude_sense_for_iau_body(body)
      assert {:ok, sign} = BodyFrames.positive_longitude_sense_sign(expected_sense)
      assert sign === if(expected_sense == :east, do: 1.0, else: -1.0)

      {:ok, ell} = BodyEllipsoid.from_iau_body(body)
      assert_ellipsoid_matches(ell, entry["ellipsoid"])

      {:ok, %IauOrientationAngles{} = angles} = BodyFrames.iau_orientation_angles(body, et)
      exp_a = entry["angles"]
      assert_f64_bits(angles.pole_ra_rad, exp_a["pole_ra_rad"])
      assert_f64_bits(angles.pole_dec_rad, exp_a["pole_dec_rad"])
      assert_f64_bits(angles.prime_meridian_rad, exp_a["prime_meridian_rad"])
      assert_f64_bits(angles.pole_ra_rate_rad_s, exp_a["pole_ra_rate_rad_s"])
      assert_f64_bits(angles.pole_dec_rate_rad_s, exp_a["pole_dec_rate_rad_s"])
      assert_f64_bits(angles.prime_meridian_rate_rad_s, exp_a["prime_meridian_rate_rad_s"])

      {:ok, ra_wrapped} = IauOrientationAngles.pole_ra_0_2pi_rad(angles)
      assert_f64_bits(ra_wrapped, exp_a["pole_ra_0_2pi_rad"])
      {:ok, pm_wrapped} = IauOrientationAngles.prime_meridian_0_2pi_rad(angles)
      assert_f64_bits(pm_wrapped, exp_a["prime_meridian_0_2pi_rad"])

      {:ok, orient} = BodyFrames.iau_orientation(body, et)
      {:ok, orient_from_angles} = IauOrientationAngles.to_orientation(angles)
      {:ok, orient_by_id} = BodyFrames.iau_orientation_by_naif_id(entry["naif_id"], et)
      assert orient == orient_from_angles
      assert orient == orient_by_id
      assert_orientation_matches(orient, entry["orientation"])

      {:ok, icrf_pos} = BodyInertialPositionKm.new(entry["naif_id"], sample_pos)
      {:ok, fixed_pos} = BodyOrientation.icrf_to_body_fixed_position(orient, icrf_pos)
      assert fixed_pos.frame == orient.frame
      assert_vec3_bits(fixed_pos.position_km, entry["fixed_pos_km"])

      {:ok, back_pos} = BodyOrientation.body_fixed_to_icrf_position(orient, fixed_pos)
      assert back_pos.center_body_id == entry["naif_id"]
      assert_vec3_bits(back_pos.position_km, entry["back_icrf_pos_km"])

      {:ok, icrf_state} = BodyInertialStateKm.new(entry["naif_id"], sample_pos, sample_vel)
      {:ok, fixed_state} = BodyOrientation.icrf_to_body_fixed_state(orient, icrf_state)
      assert fixed_state.frame == orient.frame
      assert_vec3_bits(fixed_state.position_km, entry["fixed_state_pos_km"])
      assert_vec3_bits(fixed_state.velocity_km_s, entry["fixed_state_vel_km_s"])

      {:ok, back_state} = BodyOrientation.body_fixed_to_icrf_state(orient, fixed_state)
      assert back_state.center_body_id == entry["naif_id"]
      assert_vec3_bits(back_state.position_km, entry["back_icrf_state_pos_km"])
      assert_vec3_bits(back_state.velocity_km_s, entry["back_icrf_state_vel_km_s"])
    end

    # UTC DateTime, non-UTC DateTime with offset, and ISO-8601 string with offset agree bit-for-bit.
    utc_dt = ~U[2024-06-15 12:34:56.500000Z]
    offset_dt = %{utc_dt | hour: 14, utc_offset: 7200, std_offset: 0, time_zone: "Etc/GMT-2", zone_abbr: "+02"}
    iso_with_offset = "2024-06-15T14:34:56.5+02:00"

    {:ok, orient_utc} = BodyFrames.iau_orientation(:mars, utc_dt)
    {:ok, orient_offset_dt} = BodyFrames.iau_orientation(:mars, offset_dt)
    {:ok, orient_iso} = BodyFrames.iau_orientation(:mars, iso_with_offset)

    assert_orientation_matches(orient_utc, g["mars_utc_2024_06_15"])
    assert orient_offset_dt == orient_utc
    assert orient_iso == orient_utc
  end

  test "binary PCK (Types 2, 3, 20), non-J2000 base frames, and BinaryPckKernels match bit for bit", ctx do
    p = ctx.golden["pck"]
    et = CoreGolden.f(ctx.golden["et_tdb_s"])

    {:ok, %DafPck{} = daf} = BodyFrames.parse_daf_pck(ctx.moon_440_bytes)
    assert daf.file_record.id_word == p["daf_moon_440"]["id_word"]
    assert daf.file_record.double_components == p["daf_moon_440"]["double_components"]
    assert daf.file_record.integer_components == p["daf_moon_440"]["integer_components"]
    assert length(daf.segments) == p["daf_moon_440"]["segment_count"]
    seg0 = hd(daf.segments)
    exp_seg0 = p["daf_moon_440"]["first_segment"]
    assert seg0.name == exp_seg0["name"]
    assert seg0.frame_id == exp_seg0["frame_id"]
    assert seg0.base_frame_id == exp_seg0["base_frame_id"]
    assert seg0.data_type == exp_seg0["data_type"]
    assert_f64_bits(seg0.start_et, exp_seg0["start_et"])
    assert_f64_bits(seg0.stop_et, exp_seg0["stop_et"])

    {:ok, fr} = BinaryPck.file_record(ctx.pck_moon_440)
    assert fr.id_word == "DAF/PCK"
    {:ok, segs} = BinaryPck.segments(ctx.pck_moon_440)
    assert length(segs) == p["daf_moon_440"]["segment_count"]

    {:ok, m1} = BinaryPck.orientation(ctx.pck_moon_440, 31_008, 301, 717_768_000.0)
    assert_orientation_matches(m1, p["moon_440_orient_717768000"])
    {:ok, m2} = BinaryPck.orientation(ctx.pck_moon_440, 31_008, 301, et)
    assert_orientation_matches(m2, p["moon_440_orient_755000000_5"])

    {:ok, e_orient} = BinaryPck.orientation(ctx.pck_earth, 3000, 399, et)
    assert_orientation_matches(e_orient, p["earth_itrf93_orient"])

    {:ok, e_raw} = BinaryPck.raw_transform(ctx.pck_earth, 3000, et)
    assert_pck_transform_matches(e_raw, p["earth_itrf93_raw_transform"])

    {:ok, e_eclip} = BinaryPck.transform_from_inertial_frame(ctx.pck_earth, 3000, 17, et)
    assert_pck_transform_matches(e_eclip, p["earth_itrf93_eclipj2000_transform"])

    {:ok, e_j2000} = BinaryPck.transform_from_inertial_frame(ctx.pck_earth, 3000, 1, et)
    assert_pck_transform_matches(e_j2000, p["earth_itrf93_j2000_transform"])

    {:ok, t3_orient} = BinaryPck.orientation(ctx.pck_t3, 31_099, 301, 250.25)
    assert_orientation_matches(t3_orient, p["type3_orient_250_25"])

    {:ok, t20_orient} = BinaryPck.orientation(ctx.pck_t20, 31_098, 301, 21_600.5)
    assert_orientation_matches(t20_orient, p["type20_orient_21600_5"])

    pool = BinaryPckKernels.new()
    assert {:ok, true} == BinaryPckKernels.empty?(pool)
    assert {:ok, 0} == BinaryPckKernels.len(pool)
    {:ok, pool} = BinaryPckKernels.push(pool, ctx.pck_moon_421)
    {:ok, pool} = BinaryPckKernels.push(pool, ctx.pck_moon_440)
    {:ok, pool} = BinaryPckKernels.push(pool, ctx.pck_earth)
    assert {:ok, false} == BinaryPckKernels.empty?(pool)
    assert {:ok, 3} == BinaryPckKernels.len(pool)
    {:ok, kernel_list} = BinaryPckKernels.kernels(pool)
    assert length(kernel_list) == 3

    {:ok, pool_from_bytes} = BinaryPckKernels.push_bytes(BinaryPckKernels.new(), ctx.moon_440_bytes)
    assert {:ok, 1} == BinaryPckKernels.len(pool_from_bytes)

    {:ok, pool_from_file} =
      BinaryPckKernels.load(BinaryPckKernels.new(), Path.join(@bf_fixtures, "earth_itrf93_excerpt.bpc"))

    assert {:ok, 1} == BinaryPckKernels.len(pool_from_file)

    {:ok, pool_moon} = BinaryPckKernels.orientation(pool, 31_008, 301, et)
    assert_orientation_matches(pool_moon, p["pool_moon_orient"])

    {:ok, pool_earth_raw} = BinaryPckKernels.raw_transform(pool, 3000, et)
    assert_pck_transform_matches(pool_earth_raw, p["pool_earth_raw_transform"])

    {:ok, pool_earth_j2000} = BinaryPckKernels.transform_from_inertial_frame(pool, 3000, 1, et)
    assert_pck_transform_matches(pool_earth_j2000, p["pool_earth_j2000_transform"])
  end

  test "lunar PA and ME frames (DE421 and DE440) match bit for bit", ctx do
    m = ctx.golden["moon"]
    et = CoreGolden.f(ctx.golden["et_tdb_s"])

    assert BodyFrames.naif_moon_id() == 301
    assert BodyFrames.moon_pa_de421_frame_id() == 31_006
    assert BodyFrames.moon_me_de421_frame_id() == 31_007
    assert BodyFrames.moon_pa_de440_frame_id() == 31_008
    assert BodyFrames.moon_me_de440_me421_frame_id() == 31_009
    assert BodyFrames.moon_mean_radius_km() === 1737.4

    {:ok, s421} = BodyFrames.moon_frame_series_info(:de421)
    assert s421.pa_frame_id == 31_006
    assert s421.me_frame_id == 31_007

    {:ok, s440} = BodyFrames.moon_frame_series_info(:de440)
    assert s440.pa_frame_id == 31_008
    assert s440.me_frame_id == 31_009

    {:ok, m421_pa_me} = BodyFrames.moon_pa_to_me_matrix(:de421)
    assert_mat_bits(m421_pa_me, m["de421_pa_to_me_matrix"])
    {:ok, m421_me_pa} = BodyFrames.moon_me_to_pa_matrix(:de421)
    assert_mat_bits(m421_me_pa, m["de421_me_to_pa_matrix"])
    {:ok, m440_pa_me} = BodyFrames.moon_pa_to_me_matrix(:de440)
    assert_mat_bits(m440_pa_me, m["de440_pa_to_me_matrix"])
    {:ok, m440_me_pa} = BodyFrames.moon_me_to_pa_matrix(:de440)
    assert_mat_bits(m440_me_pa, m["de440_me_to_pa_matrix"])

    pool = BinaryPckKernels.new()
    {:ok, pool} = BinaryPckKernels.push(pool, ctx.pck_moon_421)
    {:ok, pool} = BinaryPckKernels.push(pool, ctx.pck_moon_440)

    {:ok, pa_421} = BodyFrames.moon_pa_orientation_from_pck(ctx.pck_moon_421, :de421, et)
    {:ok, me_421} = BodyFrames.moon_me_orientation_from_pck(ctx.pck_moon_421, :de421, et)
    {:ok, pa_440} = BodyFrames.moon_pa_orientation_from_pck(ctx.pck_moon_440, :de440, et)
    {:ok, me_440} = BodyFrames.moon_me_orientation_from_pck(ctx.pck_moon_440, :de440, et)

    assert_orientation_matches(pa_421, m["de421_pa_orient"])
    assert_orientation_matches(me_421, m["de421_me_orient"])
    assert_orientation_matches(pa_440, m["de440_pa_orient"])
    assert_orientation_matches(me_440, m["de440_me_orient"])

    assert {:ok, pa_421} == BodyFrames.moon_pa_orientation_from_kernels(pool, :de421, et)
    assert {:ok, me_421} == BodyFrames.moon_me_orientation_from_kernels(pool, :de421, et)
    assert {:ok, pa_440} == BodyFrames.moon_pa_orientation_from_kernels(pool, :de440, et)
    assert {:ok, me_440} == BodyFrames.moon_me_orientation_from_kernels(pool, :de440, et)

    {:ok, me_from_pa} = BodyFrames.moon_pa_to_me_orientation(pa_440)
    assert_orientation_matches(me_from_pa, m["de440_me_from_pa_orient"])
    {:ok, pa_from_me} = BodyFrames.moon_me_to_pa_orientation(me_440)
    assert_orientation_matches(pa_from_me, m["de440_pa_from_me_orient"])

    {:ok, me_frame} = BodyFixedFrame.moon_me(:de440)

    {:ok, me_state} =
      BodyFixedStateKm.new(
        me_frame,
        {374_008.654, -23_435.970, 10_141.334},
        {-0.026_381_34, 0.045_327_57, 0.118_941_64}
      )

    {:ok, pa_state} = BodyFrames.moon_me_to_pa_state(me_state)
    assert_vec3_bits(pa_state.position_km, m["de440_me_to_pa_state_pos_km"])
    assert_vec3_bits(pa_state.velocity_km_s, m["de440_me_to_pa_state_vel_km_s"])

    {:ok, me_state_back} = BodyFrames.moon_pa_to_me_state(pa_state)
    assert_vec3_bits(me_state_back.position_km, m["de440_pa_to_me_state_pos_km"])
    assert_vec3_bits(me_state_back.velocity_km_s, m["de440_pa_to_me_state_vel_km_s"])

    {:ok, me_pos} = BodyFixedPositionKm.new(me_frame, {374_008.654, -23_435.970, 10_141.334})
    {:ok, pa_pos} = BodyFrames.moon_me_to_pa_position(me_pos)
    assert_vec3_bits(pa_pos.position_km, m["de440_me_to_pa_pos_km"])

    {:ok, me_pos_back} = BodyFrames.moon_pa_to_me_position(pa_pos)
    assert_vec3_bits(me_pos_back.position_km, m["de440_pa_to_me_pos_km"])
  end

  test "ellipsoids, planetocentric/planetographic coordinates, sub-observer point, and illumination match bit for bit",
       %{golden: g} do
    geom = g["geometry"]
    ells = geom["ellipsoids"]

    {:ok, sphere} = BodyEllipsoid.sphere(1737.4)
    assert_ellipsoid_matches(sphere, ells["sphere"])

    {:ok, oblate} = BodyEllipsoid.oblate(3396.19, 3376.20)
    assert_ellipsoid_matches(oblate, ells["oblate"])

    {:ok, wgs84} = BodyEllipsoid.from_flattening(6378.137, 1.0 / 298.257_223_563)
    assert_ellipsoid_matches(wgs84, ells["wgs84"])

    {:ok, phobos} = BodyEllipsoid.from_iau_body(:phobos)
    assert_ellipsoid_matches(phobos, ells["phobos"])

    phobos_pt = {15.2, -8.4, 7.1}
    {:ok, {np, alt}} = BodyEllipsoid.nearest_point(phobos, phobos_pt)
    assert_vec3_bits(np, ells["phobos_nearest_point_km"])
    assert_f64_bits(alt, ells["phobos_nearest_alt_km"])

    {:ok, nm} = BodyEllipsoid.surface_normal(phobos, np)
    assert_vec3_bits(nm, ells["phobos_surface_normal"])

    {:ok, ed} = BodyEllipsoid.surface_point_at_direction(phobos, phobos_pt)
    assert_vec3_bits(ed, ells["phobos_edpnt_km"])

    {:ok, hit} = BodyEllipsoid.surface_intercept(phobos, {30.0, 2.0, -1.5}, {-1.0, -0.05, 0.04})
    assert_vec3_bits(hit, ells["phobos_intercept_hit_km"])
    assert {:ok, nil} == BodyEllipsoid.surface_intercept(phobos, {30.0, 2.0, -1.5}, {1.0, 0.0, 0.0})

    # Planetocentric
    pc_g = geom["planetocentric"]
    {:ok, mars_frame} = BodyFixedFrame.iau(:mars)
    {:ok, phobos_frame} = BodyFixedFrame.iau(:phobos)
    {:ok, earth_frame} = BodyFixedFrame.iau(:earth)
    {:ok, mars_ell} = BodyEllipsoid.from_iau_body(:mars)

    {:ok, %PlanetocentricPosition{} = pc} = PlanetocentricPosition.from_degrees(135.25, -24.5, 3410.0)
    assert_f64_bits(pc.longitude_east_rad, pc_g["in_lon_rad"])
    assert_f64_bits(pc.latitude_rad, pc_g["in_lat_rad"])
    {:ok, lon_deg} = PlanetocentricPosition.longitude_east_deg(pc)
    assert_f64_bits(lon_deg, pc_g["in_lon_deg"])
    {:ok, lat_deg} = PlanetocentricPosition.latitude_deg(pc)
    assert_f64_bits(lat_deg, pc_g["in_lat_deg"])

    {:ok, pc_rect} = BodyFrames.planetocentric_to_body_fixed(mars_frame, pc)
    assert_vec3_bits(pc_rect.position_km, pc_g["rect_km"])

    {:ok, pc_back} = BodyFrames.body_fixed_to_planetocentric(pc_rect)
    assert_f64_bits(pc_back.longitude_east_rad, pc_g["back_lon_rad"])
    assert_f64_bits(pc_back.latitude_rad, pc_g["back_lat_rad"])
    assert_f64_bits(pc_back.radius_km, pc_g["back_radius_km"])

    {:ok, pc_srf} = BodyFrames.planetocentric_surface_to_body_fixed(phobos_frame, phobos, 0.75, -0.35)
    assert_vec3_bits(pc_srf.position_km, pc_g["phobos_surface_km"])

    # Planetographic: Mars (West), Earth (East), Phobos (West triaxial)
    pgr_g = geom["planetographic"]

    {:ok, pgr_mars} = PlanetographicPosition.from_degrees(220.5, 18.65, -2.5, :west)
    {:ok, pgr_mars_rect} = BodyFrames.planetographic_to_body_fixed(mars_frame, mars_ell, pgr_mars)
    assert_vec3_bits(pgr_mars_rect.position_km, pgr_g["mars_rect_km"])
    {:ok, pgr_mars_back} = BodyFrames.body_fixed_to_planetographic(pgr_mars_rect, mars_ell, :west)
    assert_pgr_matches(pgr_mars_back, pgr_g["mars_back"])

    {:ok, pgr_earth} = PlanetographicPosition.from_degrees(-105.2705, 40.015, 1.655, :east)
    {:ok, pgr_earth_rect} = BodyFrames.planetographic_to_body_fixed(earth_frame, wgs84, pgr_earth)
    assert_vec3_bits(pgr_earth_rect.position_km, pgr_g["earth_rect_km"])
    {:ok, pgr_earth_back} = BodyFrames.body_fixed_to_planetographic(pgr_earth_rect, wgs84, :east)
    assert_pgr_matches(pgr_earth_back, pgr_g["earth_back"])

    {:ok, pgr_phobos} = PlanetographicPosition.from_radians(1.1, -0.4, 2.5, :west)
    {:ok, pgr_phobos_rect} = BodyFrames.planetographic_to_body_fixed(phobos_frame, phobos, pgr_phobos)
    assert_vec3_bits(pgr_phobos_rect.position_km, pgr_g["phobos_rect_km"])
    {:ok, pgr_phobos_back} = BodyFrames.body_fixed_to_planetographic(pgr_phobos_rect, phobos, :west)
    assert_pgr_matches(pgr_phobos_back, pgr_g["phobos_back"])

    # Sub-observer point
    {:ok, mars_obs_pos} = BodyFixedPositionKm.new(mars_frame, {10_500.0, -6_200.0, 4_800.0})
    {:ok, %SubPointResult{} = sub_near} = BodyFrames.sub_observer_point_on_body(mars_ell, mars_obs_pos, :near_point)
    assert_sub_point_matches(sub_near, geom["sub_observer"]["near_point"])

    {:ok, %SubPointResult{} = sub_int} = BodyFrames.sub_observer_point_on_body(mars_ell, mars_obs_pos, :intercept)
    assert_sub_point_matches(sub_int, geom["sub_observer"]["intercept"])

    # Illumination angles
    {:ok, mars_sun_pos} = BodyFixedPositionKm.new(mars_frame, {1.8e8, 1.2e8, 0.5e8})

    {:ok, %IlluminationAngles{} = illum} =
      BodyFrames.surface_illumination_angles(mars_ell, sub_near.surface_point, mars_sun_pos, mars_obs_pos)

    il_g = geom["illumination"]
    assert_f64_bits(illum.phase_rad, il_g["phase_rad"])
    assert_f64_bits(illum.incidence_rad, il_g["incidence_rad"])
    assert_f64_bits(illum.emission_rad, il_g["emission_rad"])
    {:ok, phase_deg} = IlluminationAngles.phase_deg(illum)
    assert_f64_bits(phase_deg, il_g["phase_deg"])
    {:ok, inc_deg} = IlluminationAngles.incidence_deg(illum)
    assert_f64_bits(inc_deg, il_g["incidence_deg"])
    {:ok, em_deg} = IlluminationAngles.emission_deg(illum)
    assert_f64_bits(em_deg, il_g["emission_deg"])
    {:ok, el_deg} = IlluminationAngles.illuminator_elevation_deg(illum)
    assert_f64_bits(el_deg, il_g["illuminator_elevation_deg"])
  end

  test "surface observer and observe_from_body_surface match bit for bit across all targets and option modes", ctx do
    s = ctx.golden["surface"]
    et = CoreGolden.f(ctx.golden["et_tdb_s"])

    {:ok, moon_me_frame} = BodyFixedFrame.moon_me(:de440)
    {:ok, moon_ell} = BodyEllipsoid.from_iau_body(:moon)
    {:ok, me_440} = BodyFrames.moon_me_orientation_from_pck(ctx.pck_moon_440, :de440, et)

    {:ok, apollo11_pgr} = PlanetographicPosition.from_degrees(23.47297, 0.67408, 0.0, :east)
    {:ok, %BodySurfaceObserver{} = obs} = BodySurfaceObserver.from_planetographic(moon_me_frame, moon_ell, apollo11_pgr)
    assert_vec3_bits(obs.position_km, s["apollo11_position_km"])

    {:ok, obs_pos} = BodySurfaceObserver.position(obs)
    {:ok, obs_from_bf} = BodySurfaceObserver.from_body_fixed(obs_pos, moon_ell)
    assert obs_from_bf == obs

    {:ok, apollo11_pc} = PlanetocentricPosition.from_degrees(23.47297, 0.67408, 1737.4)
    {:ok, obs_pc} = BodySurfaceObserver.from_planetocentric(moon_me_frame, moon_ell, apollo11_pc)
    assert_vec3_bits(obs_pc.position_km, s["apollo11_pc_position_km"])

    {:ok, normal} = BodySurfaceObserver.surface_normal(obs)
    assert_vec3_bits(normal, s["apollo11_normal"])

    {:ok, %LocalEnuBasis{} = enu} = BodySurfaceObserver.local_enu_basis(obs)
    assert_vec3_bits(enu.east, s["apollo11_enu"]["east"])
    assert_vec3_bits(enu.north, s["apollo11_enu"]["north"])
    assert_vec3_bits(enu.up, s["apollo11_enu"]["up"])

    {:ok, geom_target} = BodyFixedPositionKm.new(moon_me_frame, {2500.0, 1200.0, 500.0})
    {:ok, geom_look} = BodySurfaceObserver.look_angle_from_body_fixed(obs, geom_target)
    exp_gl = s["geom_look_angle"]
    assert_f64_bits(geom_look.range_km, exp_gl["range_km"])
    assert_f64_bits(geom_look.azimuth_rad, exp_gl["azimuth_rad"])
    assert_f64_bits(geom_look.elevation_rad, exp_gl["elevation_rad"])
    assert_f64_bits(geom_look.azimuth_deg, exp_gl["azimuth_deg"])
    assert_f64_bits(geom_look.elevation_deg, exp_gl["elevation_deg"])
    assert_vec3_bits(geom_look.topocentric_enu_km, exp_gl["topocentric_enu_km"])

    # Target 1: :spk with default, geometric, astrometric, deflection: false
    {:ok, r_default} = BodyFrames.observe_from_body_surface(obs, me_440, {:spk, ctx.spk, 10})
    assert_observation_matches(r_default, s["obs_spk_default"])

    {:ok, r_geom} =
      BodyFrames.observe_from_body_surface(obs, me_440, {:spk, ctx.spk, 10}, BodyObserveOptions.geometric())

    assert_observation_matches(r_geom, s["obs_spk_geometric"])

    {:ok, r_astro} =
      BodyFrames.observe_from_body_surface(obs, me_440, {:spk, ctx.spk, 10}, BodyObserveOptions.astrometric())

    assert_observation_matches(r_astro, s["obs_spk_astrometric"])

    {:ok, r_no_deflect} = BodyFrames.observe_from_body_surface(obs, me_440, {:spk, ctx.spk, 10}, deflection: false)
    assert_observation_matches(r_no_deflect, s["obs_spk_no_deflection"])

    # Target 2: :spk_kernels
    {:ok, r_kernels} = BodyFrames.observe_from_body_surface(obs, me_440, {:spk_kernels, [ctx.spk], 10})
    assert_observation_matches(r_kernels, s["obs_spk_kernels"])

    # Target 3: :barycentric_state
    moon_ssb_pos = CoreGolden.tuple3(s["moon_ssb_pos_km"])
    moon_ssb_vel = CoreGolden.tuple3(s["moon_ssb_vel_km_s"])
    sun_ssb_pos = CoreGolden.tuple3(s["sun_ssb_pos_km"])
    sun_ssb_vel = CoreGolden.tuple3(s["sun_ssb_vel_km_s"])

    {:ok, r_bary} =
      BodyFrames.observe_from_body_surface(obs, me_440, {:barycentric_state, ctx.spk, sun_ssb_pos, sun_ssb_vel})

    assert_observation_matches(r_bary, s["obs_barycentric_state"])

    # Target 4: :direct_barycentric_states (with and without Sun)
    {:ok, r_direct} =
      BodyFrames.observe_from_body_surface(
        obs,
        me_440,
        {:direct_barycentric_states,
         %{
           observer_body_position_km: moon_ssb_pos,
           observer_body_velocity_km_s: moon_ssb_vel,
           target_position_km: sun_ssb_pos,
           target_velocity_km_s: sun_ssb_vel,
           sun_position_km: sun_ssb_pos
         }}
      )

    assert_observation_matches(r_direct, s["obs_direct"])

    {:ok, r_direct_no_sun} =
      BodyFrames.observe_from_body_surface(
        obs,
        me_440,
        {:direct_barycentric_states,
         %{
           observer_body_position_km: moon_ssb_pos,
           observer_body_velocity_km_s: moon_ssb_vel,
           target_position_km: sun_ssb_pos,
           target_velocity_km_s: sun_ssb_vel,
           sun_position_km: nil
         }},
        deflection: false
      )

    assert_observation_matches(r_direct_no_sun, s["obs_direct_no_sun"])
  end

  test "mixing frames, wrong body centers, Earth ITRF values, and error paths return typed errors", ctx do
    et = CoreGolden.f(ctx.golden["et_tdb_s"])
    s = ctx.golden["surface"]

    {:ok, mars_frame} = BodyFixedFrame.iau(:mars)
    {:ok, moon_frame} = BodyFixedFrame.iau(:moon)
    {:ok, moon_pa_frame} = BodyFixedFrame.moon_pa(:de440)
    {:ok, moon_me_frame} = BodyFixedFrame.moon_me(:de440)
    {:ok, mars_ell} = BodyEllipsoid.from_iau_body(:mars)
    {:ok, moon_ell} = BodyEllipsoid.from_iau_body(:moon)

    {:ok, mars_orient} = BodyFrames.iau_orientation(:mars, et)
    {:ok, me_440} = BodyFrames.moon_me_orientation_from_pck(ctx.pck_moon_440, :de440, et)

    {:ok, mars_pos} = BodyFixedPositionKm.new(mars_frame, {3396.19, 0.0, 0.0})
    {:ok, moon_pos} = BodyFixedPositionKm.new(moon_frame, {1737.4, 0.0, 0.0})
    {:ok, moon_pa_pos} = BodyFixedPositionKm.new(moon_pa_frame, {1737.4, 0.0, 0.0})
    {:ok, moon_me_pos} = BodyFixedPositionKm.new(moon_me_frame, {1737.4, 0.0, 0.0})

    # Frame mismatch in BodyOrientation position/state transforms
    assert {:error, %BodyFrameError{kind: :frame_mismatch, detail: %{expected: ^mars_frame, actual: ^moon_frame}}} =
             BodyOrientation.body_fixed_to_icrf_position(mars_orient, moon_pos)

    {:ok, moon_state} = BodyFixedStateKm.new(moon_frame, {1737.4, 0.0, 0.0}, {0.0, 1.0, 0.0})

    assert {:error, %BodyFrameError{kind: :frame_mismatch}} =
             BodyOrientation.body_fixed_to_icrf_state(mars_orient, moon_state)

    # Center body mismatch in ICRF transforms
    {:ok, moon_icrf} = BodyInertialPositionKm.new(301, {2000.0, 0.0, 0.0})

    assert {:error, %BodyFrameError{kind: :center_mismatch, detail: %{expected: 499, actual: 301}}} =
             BodyOrientation.icrf_to_body_fixed_position(mars_orient, moon_icrf)

    {:ok, moon_icrf_state} = BodyInertialStateKm.new(301, {2000.0, 0.0, 0.0}, {0.0, 1.0, 0.0})

    assert {:error, %BodyFrameError{kind: :center_mismatch, detail: %{expected: 499, actual: 301}}} =
             BodyOrientation.icrf_to_body_fixed_state(mars_orient, moon_icrf_state)

    # Mixing frames in Moon PA <-> ME helpers
    assert {:error, %BodyFrameError{kind: :frame_mismatch}} = BodyFrames.moon_pa_to_me_position(mars_pos)
    assert {:error, %BodyFrameError{kind: :frame_mismatch}} = BodyFrames.moon_me_to_pa_position(moon_pa_pos)
    assert {:error, %BodyFrameError{kind: :frame_mismatch}} = BodyFrames.moon_pa_to_me_position(moon_me_pos)
    assert {:error, %BodyFrameError{kind: :frame_mismatch}} = BodyFrames.moon_pa_to_me_orientation(me_440)
    assert {:error, %BodyFrameError{kind: :frame_mismatch}} = BodyFrames.moon_me_to_pa_orientation(mars_orient)

    # Mixing frames in illumination & observer look angles
    assert {:error, %BodyFrameError{kind: :frame_mismatch}} =
             BodyFrames.surface_illumination_angles(mars_ell, mars_pos, moon_pos, mars_pos)

    {:ok, moon_obs} = BodySurfaceObserver.from_body_fixed(moon_me_pos, moon_ell)

    assert {:error, %BodyFrameError{kind: :frame_mismatch}} =
             BodySurfaceObserver.look_angle_from_body_fixed(moon_obs, mars_pos)

    # Mixing observer frame and orientation frame in observe_from_body_surface
    assert {:error, %BodyObserveError{kind: :body_frame, detail: %{cause: %BodyFrameError{kind: :frame_mismatch}}}} =
             BodyFrames.observe_from_body_surface(moon_obs, mars_orient, {:spk, ctx.spk, 10})

    # Earth ITRF / plain tuple cannot be passed where BodyFixedPositionKm is expected
    earth_itrf_like = %{x_m: 6_378_137.0, y_m: 0.0, z_m: 0.0}

    assert {:error, %BodyFrameError{kind: :invalid_input}} =
             BodyOrientation.body_fixed_to_icrf_position(mars_orient, earth_itrf_like)

    assert {:error, %BodyFrameError{kind: :invalid_input}} =
             BodySurfaceObserver.from_body_fixed({3396.19, 0.0, 0.0}, mars_ell)

    # Unknown IAU NAIF body
    assert {:error, %BodyFrameError{kind: :unknown_body, detail: %{naif_id: 99_999}}} =
             BodyFrames.iau_orientation_by_naif_id(99_999, et)

    # PCK errors
    assert {:error, %PckError{kind: :truncated}} = BinaryPck.from_bytes(<<"not a daf">>)
    assert {:error, %PckError{kind: :unsupported_daf_id}} = BinaryPck.from_bytes(:binary.copy(<<0>>, 1024))
    assert {:error, %PckError{kind: :io}} = BinaryPck.load("/nonexistent/path/missing.bpc")

    assert {:error, %PckError{kind: :unknown_frame, detail: %{frame_id: 99_999}}} =
             BinaryPck.orientation(ctx.pck_moon_440, 99_999, 301, et)

    assert {:error, %PckError{kind: :coverage_gap}} =
             BinaryPck.orientation(ctx.pck_moon_440, 31_008, 301, -1.0e12)

    assert {:error, %PckError{kind: :invalid_double_field, detail: %{field: "et_tdb_s", value: :nan}}} =
             BinaryPck.orientation(ctx.pck_moon_440, 31_008, 301, :nan)

    # ObserverSpeedExceedsLimit: exact boundary bits and overflow -> :infinity
    moon_ssb_pos = CoreGolden.tuple3(s["moon_ssb_pos_km"])
    sun_ssb_pos = CoreGolden.tuple3(s["sun_ssb_pos_km"])
    c_half = 299_792.458 / 2.0

    {:ok, apollo11_pgr} = PlanetographicPosition.from_degrees(23.47297, 0.67408, 0.0, :east)
    {:ok, apollo11_obs} = BodySurfaceObserver.from_planetographic(moon_me_frame, moon_ell, apollo11_pgr)

    assert {:error,
            %BodyObserveError{
              kind: :observer_speed_exceeds_limit,
              detail: %{speed_km_s: speed_km_s, limit_km_s: limit_km_s}
            }} =
             BodyFrames.observe_from_body_surface(
               apollo11_obs,
               me_440,
               {:direct_barycentric_states,
                %{
                  observer_body_position_km: moon_ssb_pos,
                  observer_body_velocity_km_s: {c_half + 1.0, 0.0, 0.0},
                  target_position_km: sun_ssb_pos,
                  target_velocity_km_s: {0.0, 0.0, 0.0},
                  sun_position_km: sun_ssb_pos
                }}
             )

    assert_f64_bits(speed_km_s, s["observer_speed_exceeds_limit"]["speed_km_s"])
    assert_f64_bits(limit_km_s, s["observer_speed_exceeds_limit"]["limit_km_s"])

    assert {:error,
            %BodyObserveError{
              kind: :observer_speed_exceeds_limit,
              detail: %{speed_km_s: :infinity, limit_km_s: ^limit_km_s}
            }} =
             BodyFrames.observe_from_body_surface(
               apollo11_obs,
               me_440,
               {:direct_barycentric_states,
                %{
                  observer_body_position_km: moon_ssb_pos,
                  observer_body_velocity_km_s: {1.7e308, 1.7e308, 0.0},
                  target_position_km: sun_ssb_pos,
                  target_velocity_km_s: {0.0, 0.0, 0.0},
                  sun_position_km: sun_ssb_pos
                }}
             )

    # Superluminal constant-velocity target -> :non_finite
    assert {:error, %BodyObserveError{kind: :non_finite}} =
             BodyFrames.observe_from_body_surface(
               apollo11_obs,
               me_440,
               {:direct_barycentric_states,
                %{
                  observer_body_position_km: moon_ssb_pos,
                  observer_body_velocity_km_s: {0.0, 0.0, 0.0},
                  target_position_km: sun_ssb_pos,
                  target_velocity_km_s: {300_000.0, 0.0, 0.0},
                  sun_position_km: sun_ssb_pos
                }}
             )

    # Coincident target at observer position -> :degenerate_geometry
    {:ok, unit_obs} =
      BodySurfaceObserver.from_body_fixed(
        %BodyFixedPositionKm{frame: me_440.frame, position_km: {1737.4, 0.0, 0.0}},
        apollo11_obs.ellipsoid
      )

    identity_ori = %BodyOrientation{
      frame: me_440.frame,
      et_tdb_s: 0.0,
      rotation_icrf_to_fixed: [[1.0, 0.0, 0.0], [0.0, 1.0, 0.0], [0.0, 0.0, 1.0]],
      rotation_rate_icrf_to_fixed: [[0.0, 0.0, 0.0], [0.0, 0.0, 0.0], [0.0, 0.0, 0.0]]
    }

    assert {:error, %BodyObserveError{kind: :degenerate_geometry}} =
             BodyFrames.observe_from_body_surface(
               unit_obs,
               identity_ori,
               {:direct_barycentric_states,
                %{
                  observer_body_position_km: {0.0, 0.0, 0.0},
                  observer_body_velocity_km_s: {0.0, 0.0, 0.0},
                  target_position_km: {1737.4, 0.0, 0.0},
                  target_velocity_km_s: {0.0, 0.0, 0.0},
                  sun_position_km: nil
                }},
               BodyObserveOptions.geometric()
             )

    # Missing SPK body -> nested :spk error
    assert {:error, %BodyObserveError{kind: :spk}} =
             BodyFrames.observe_from_body_surface(apollo11_obs, me_440, {:spk, ctx.spk, 999})
  end

  test "independent accessors keep finite results when sibling quantities overflow", ctx do
    # IlluminationAngles: overflow in one degree conversion does not crash or reject finite siblings
    finite_ref = %IlluminationAngles{phase_rad: 0.25, incidence_rad: 0.5, emission_rad: 0.5}
    {:ok, ref_phase_deg} = IlluminationAngles.phase_deg(finite_ref)
    {:ok, ref_inc_deg} = IlluminationAngles.incidence_deg(finite_ref)
    {:ok, ref_em_deg} = IlluminationAngles.emission_deg(finite_ref)
    {:ok, ref_el_deg} = IlluminationAngles.illuminator_elevation_deg(finite_ref)

    phase_overflow = %IlluminationAngles{phase_rad: 1.0e308, incidence_rad: 0.0, emission_rad: 0.5}
    assert {:error, %BodyFrameError{kind: :non_finite}} = IlluminationAngles.phase_deg(phase_overflow)
    assert {:ok, 0.0} == IlluminationAngles.incidence_deg(phase_overflow)
    assert {:ok, ^ref_em_deg} = IlluminationAngles.emission_deg(phase_overflow)
    assert {:ok, 90.0} == IlluminationAngles.illuminator_elevation_deg(phase_overflow)

    inc_overflow = %IlluminationAngles{phase_rad: 0.25, incidence_rad: 1.0e308, emission_rad: 0.5}
    assert {:error, %BodyFrameError{kind: :non_finite}} = IlluminationAngles.incidence_deg(inc_overflow)
    assert {:error, %BodyFrameError{kind: :non_finite}} = IlluminationAngles.illuminator_elevation_deg(inc_overflow)
    assert {:ok, ^ref_phase_deg} = IlluminationAngles.phase_deg(inc_overflow)
    assert {:ok, ^ref_em_deg} = IlluminationAngles.emission_deg(inc_overflow)

    em_overflow = %IlluminationAngles{phase_rad: 0.25, incidence_rad: 0.5, emission_rad: 1.0e308}
    assert {:error, %BodyFrameError{kind: :non_finite}} = IlluminationAngles.emission_deg(em_overflow)
    assert {:ok, ^ref_phase_deg} = IlluminationAngles.phase_deg(em_overflow)
    assert {:ok, ^ref_inc_deg} = IlluminationAngles.incidence_deg(em_overflow)
    assert {:ok, ^ref_el_deg} = IlluminationAngles.illuminator_elevation_deg(em_overflow)

    # BodyEllipsoid: biaxial?/1 succeeds even when flattening/1 overflows
    {:ok, extreme_biaxial} = BodyEllipsoid.triaxial(1.0e-308, 1.0e-308, 1.0e308)
    assert {:ok, true} == BodyEllipsoid.biaxial?(extreme_biaxial)
    assert {:error, %BodyFrameError{kind: :non_finite}} = BodyEllipsoid.flattening(extreme_biaxial)

    {:ok, extreme_triaxial} = BodyEllipsoid.triaxial(1.0e-308, 2.0e-308, 1.0e308)
    assert {:ok, false} == BodyEllipsoid.biaxial?(extreme_triaxial)
    assert {:error, %BodyFrameError{kind: :non_finite}} = BodyEllipsoid.flattening(extreme_triaxial)

    # PlanetocentricPosition & PlanetographicPosition: latitude_deg/1 succeeds when longitude_deg overflows
    {:ok, pc_ref} = PlanetocentricPosition.from_radians(0.0, 0.5, 3400.0)
    {:ok, pc_lat_ref} = PlanetocentricPosition.latitude_deg(pc_ref)
    {:ok, pc_huge_lon} = PlanetocentricPosition.from_radians(1.0e308, 0.5, 3400.0)
    assert {:ok, ^pc_lat_ref} = PlanetocentricPosition.latitude_deg(pc_huge_lon)
    assert {:error, %BodyFrameError{kind: :non_finite}} = PlanetocentricPosition.longitude_east_deg(pc_huge_lon)

    {:ok, pgr_ref} = PlanetographicPosition.from_radians(0.0, 0.5, 0.0, :east)
    {:ok, pgr_lat_ref} = PlanetographicPosition.latitude_deg(pgr_ref)
    {:ok, pgr_huge_lon} = PlanetographicPosition.from_radians(1.0e308, 0.5, 0.0, :east)
    assert {:ok, ^pgr_lat_ref} = PlanetographicPosition.latitude_deg(pgr_huge_lon)
    assert {:error, %BodyFrameError{kind: :non_finite}} = PlanetographicPosition.longitude_deg(pgr_huge_lon)

    # PckTransform: state_transform_6x6/1 succeeds even when xf2rav angular velocity overflows
    rot_huge = [[1.0e200, 0.0, 0.0], [0.0, 1.0e200, 0.0], [0.0, 0.0, 1.0e200]]
    rate_huge = [[0.0, 1.0e200, 0.0], [-1.0e200, 0.0, 0.0], [0.0, 0.0, 0.0]]

    tf_huge = %PckTransform{
      frame_id: 31_008,
      base_frame_id: 1,
      et_tdb_s: 0.0,
      rotation: rot_huge,
      rotation_rate: rate_huge
    }

    expected_m6 = [
      [1.0e200, 0.0, 0.0, 0.0, 0.0, 0.0],
      [0.0, 1.0e200, 0.0, 0.0, 0.0, 0.0],
      [0.0, 0.0, 1.0e200, 0.0, 0.0, 0.0],
      [0.0, 1.0e200, 0.0, 1.0e200, 0.0, 0.0],
      [-1.0e200, 0.0, 0.0, 0.0, 1.0e200, 0.0],
      [0.0, 0.0, 0.0, 0.0, 0.0, 1.0e200]
    ]

    assert {:ok, ^expected_m6} = PckTransform.state_transform_6x6(tf_huge)
    assert {:error, %BodyFrameError{kind: :non_finite}} = PckTransform.angular_velocity_base_rad_s(tf_huge)

    # IauOrientationAngles: wrapped-angle accessors succeed even when to_orientation/1 rate matrix overflows
    {:ok, mars_angles} = BodyFrames.iau_orientation_angles(:mars, 0.0)
    {:ok, ref_pm} = IauOrientationAngles.prime_meridian_0_2pi_rad(mars_angles)
    {:ok, ref_ra} = IauOrientationAngles.pole_ra_0_2pi_rad(mars_angles)

    huge_rate_angles = %{
      mars_angles
      | pole_ra_rate_rad_s: 1.7e308,
        pole_dec_rate_rad_s: 1.7e308,
        prime_meridian_rate_rad_s: 1.7e308
    }

    assert {:ok, ^ref_pm} = IauOrientationAngles.prime_meridian_0_2pi_rad(huge_rate_angles)
    assert {:ok, ^ref_ra} = IauOrientationAngles.pole_ra_0_2pi_rad(huge_rate_angles)
    assert {:error, %BodyFrameError{kind: :non_finite}} = IauOrientationAngles.to_orientation(huge_rate_angles)

    # Invalid and wrong-resource PCK / pool handles return typed %PckError{} instead of raising
    pool = BinaryPckKernels.new()
    et = CoreGolden.f(ctx.golden["et_tdb_s"])

    for bad_pck <- [%BinaryPck{handle: :bad}, %BinaryPck{handle: pool.handle}] do
      assert {:error, %PckError{kind: :invalid_field}} = BinaryPck.file_record(bad_pck)
      assert {:error, %PckError{kind: :invalid_field}} = BinaryPck.segments(bad_pck)
      assert {:error, %PckError{kind: :invalid_field}} = BinaryPckKernels.push(pool, bad_pck)
      assert {:error, %PckError{kind: :invalid_field}} = BodyFrames.moon_pa_orientation_from_pck(bad_pck, :de440, et)
      assert {:error, %PckError{kind: :invalid_field}} = BodyFrames.moon_me_orientation_from_pck(bad_pck, :de440, et)
    end

    for bad_pool <- [%BinaryPckKernels{handle: :bad}, %BinaryPckKernels{handle: ctx.pck_moon_440.handle}] do
      assert {:error, %PckError{kind: :invalid_field}} = BinaryPckKernels.push(bad_pool, ctx.pck_moon_440)
      assert {:error, %PckError{kind: :invalid_field}} = BinaryPckKernels.len(bad_pool)
      assert {:error, %PckError{kind: :invalid_field}} = BinaryPckKernels.empty?(bad_pool)
      assert {:error, %PckError{kind: :invalid_field}} = BinaryPckKernels.kernels(bad_pool)

      assert {:error, %PckError{kind: :invalid_field}} =
               BodyFrames.moon_pa_orientation_from_kernels(bad_pool, :de440, et)

      assert {:error, %PckError{kind: :invalid_field}} =
               BodyFrames.moon_me_orientation_from_kernels(bad_pool, :de440, et)
    end
  end

  test "non-UTF-8 binaries return typed errors across BodyFrames entry points" do
    {:ok, mars_angles} = BodyFrames.iau_orientation_angles(:mars, 0.0)
    pool = BinaryPckKernels.new()

    # Valid UTF-8 case-insensitive body strings continue to succeed
    assert {:ok, %BodyFixedFrame{kind: :iau, body: :mars}} = BodyFixedFrame.iau("Mars")
    assert {:ok, %{body: :mars}} = BodyFrames.iau_body_info("MARS")
    assert {:ok, :west} = BodyFrames.positive_longitude_sense_for_iau_body("Mars")
    assert {:ok, %BodyEllipsoid{}} = BodyEllipsoid.from_iau_body("Mars")
    assert {:ok, %IauOrientationAngles{body: :mars}} = BodyFrames.iau_orientation_angles("Mars", 0.0)
    assert {:ok, %BodyOrientation{}} = BodyFrames.iau_orientation("Mars", 0.0)
    assert {:ok, _} = IauOrientationAngles.prime_meridian_0_2pi_rad(%{mars_angles | body: "Mars"})
    assert {:ok, _} = IauOrientationAngles.pole_ra_0_2pi_rad(%{mars_angles | body: "Mars"})
    assert {:ok, %BodyOrientation{}} = IauOrientationAngles.to_orientation(%{mars_angles | body: "Mars"})

    for bad_utf8 <- [<<255, 255>>, <<255>>, <<0xC0, 0xAF>>, <<0xED, 0xA0, 0x80>>] do
      bad_angles = %{mars_angles | body: bad_utf8}

      assert {:error, %BodyFrameError{kind: :invalid_input}} = BodyFixedFrame.iau(bad_utf8)
      assert {:error, %BodyFrameError{kind: :invalid_input}} = IauOrientationAngles.prime_meridian_0_2pi_rad(bad_angles)
      assert {:error, %BodyFrameError{kind: :invalid_input}} = IauOrientationAngles.pole_ra_0_2pi_rad(bad_angles)
      assert {:error, %BodyFrameError{kind: :invalid_input}} = IauOrientationAngles.to_orientation(bad_angles)
      assert {:error, %BodyFrameError{kind: :invalid_input}} = BodyEllipsoid.from_iau_body(bad_utf8)
      assert {:error, %BodyFrameError{kind: :invalid_input}} = BodyFrames.iau_body_info(bad_utf8)

      assert {:error, %BodyFrameError{kind: :invalid_input}} =
               BodyFrames.positive_longitude_sense_for_iau_body(bad_utf8)

      assert {:error, %BodyFrameError{kind: :invalid_input}} = BodyFrames.iau_orientation_angles(bad_utf8, 0.0)
      assert {:error, %BodyFrameError{kind: :invalid_input}} = BodyFrames.iau_orientation(bad_utf8, 0.0)

      # Non-UTF-8 epoch and PCK path inputs also return typed errors
      assert {:error, %BodyFrameError{kind: :invalid_input}} = BodyFrames.iau_orientation_angles(:mars, bad_utf8)
      assert {:error, %BodyFrameError{kind: :invalid_input}} = BodyFrames.iau_orientation(:mars, bad_utf8)
      assert {:error, %BodyFrameError{kind: :invalid_input}} = BodyFrames.iau_orientation_by_naif_id(499, bad_utf8)
      assert {:error, %PckError{kind: :invalid_field}} = BinaryPck.load(bad_utf8)
      assert {:error, %PckError{kind: :invalid_field}} = BinaryPckKernels.load(pool, bad_utf8)

      # Underlying NIFs decode body_label safely without raising :badarg
      assert {:error, %{kind: :invalid_input}} = Sidereon.NIF.body_frames_iau_body_info(bad_utf8)

      assert {:error, %{kind: :invalid_input}} =
               Sidereon.NIF.body_frames_iau_orientation_angles(bad_utf8, {:et_tdb_s, 0.0})

      assert {:error, %{kind: :invalid_input}} =
               Sidereon.NIF.body_frames_iau_angles_prime_meridian_0_2pi_rad(bad_utf8, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0)

      assert {:error, %{kind: :invalid_input}} =
               Sidereon.NIF.body_frames_iau_angles_pole_ra_0_2pi_rad(bad_utf8, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0)

      assert {:error, %{kind: :invalid_input}} =
               Sidereon.NIF.body_frames_iau_angles_to_orientation(bad_utf8, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0)

      assert {:error, %{kind: :invalid_input}} =
               Sidereon.NIF.body_frames_iau_orientation(bad_utf8, {:et_tdb_s, 0.0})

      assert {:error, %{kind: :invalid_input}} = Sidereon.NIF.body_frames_ellipsoid_from_iau_body(bad_utf8)
    end
  end

  test "non-finite PCK segment bounds return PckError.invalid_double_field", ctx do
    # Confirm segment 0 start_et/stop_et sit at DAF summary record 2 (offset 1048)
    {:ok, orig_segs} = BinaryPck.segments(ctx.pck_moon_440)
    [seg0 | _] = orig_segs

    <<prefix::binary-size(1048), orig_start::float-little-64, orig_stop::float-little-64, rest::binary>> =
      ctx.moon_440_bytes

    assert orig_start == seg0.start_et
    assert orig_stop == seg0.stop_et

    orig_start_bytes = <<orig_start::float-little-64>>
    orig_stop_bytes = <<orig_stop::float-little-64>>

    non_finite_doubles = [
      {:nan, <<0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0xF8, 0x7F>>},
      {:infinity, <<0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0xF0, 0x7F>>},
      {:neg_infinity, <<0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0xF0, 0xFF>>}
    ]

    for {expected_val, bad_bits} <- non_finite_doubles do
      patched_start = prefix <> bad_bits <> orig_stop_bytes <> rest
      patched_stop = prefix <> orig_start_bytes <> bad_bits <> rest

      assert {:error,
              %PckError{kind: :invalid_double_field, detail: %{field: "segment start ET", value: ^expected_val}}} =
               BodyFrames.parse_daf_pck(patched_start)

      assert {:error, %PckError{kind: :invalid_double_field, detail: %{field: "segment stop ET", value: ^expected_val}}} =
               BodyFrames.parse_daf_pck(patched_stop)

      assert {:ok, pck_start} = BinaryPck.from_bytes(patched_start)
      assert {:ok, %{file_type: "PCK"}} = BinaryPck.file_record(pck_start)

      assert {:error,
              %PckError{kind: :invalid_double_field, detail: %{field: "segment start ET", value: ^expected_val}}} =
               BinaryPck.segments(pck_start)

      assert {:ok, pck_stop} = BinaryPck.from_bytes(patched_stop)

      assert {:error, %PckError{kind: :invalid_double_field, detail: %{field: "segment stop ET", value: ^expected_val}}} =
               BinaryPck.segments(pck_stop)
    end
  end

  test "BodyEllipsoid.radii_km, BodySurfaceObserver.position, and BodyFixedFrame validate struct invariants", ctx do
    {:ok, mars_frame} = BodyFixedFrame.iau(:mars)
    {:ok, moon_pa_frame} = BodyFixedFrame.moon_pa(:de440)
    {:ok, moon_me_frame} = BodyFixedFrame.moon_me(:de440)
    {:ok, pck_frame} = BodyFixedFrame.pck_frame(31_008, 301)
    {:ok, mars_ell} = BodyEllipsoid.from_iau_body(:mars)
    {:ok, valid_pos} = BodyFixedPositionKm.new(mars_frame, {3396.19, 0.0, 0.0})
    {:ok, valid_obs} = BodySurfaceObserver.from_body_fixed(valid_pos, mars_ell)

    # Valid structs succeed
    assert {:ok, {3396.19, 3396.19, 3376.2}} == BodyEllipsoid.radii_km(mars_ell)
    assert {:ok, ^valid_pos} = BodySurfaceObserver.position(valid_obs)
    assert {:ok, 499} == BodyFixedFrame.center_body_id(mars_frame)
    assert {:ok, 301} == BodyFixedFrame.center_body_id(moon_pa_frame)
    assert {:ok, 301} == BodyFixedFrame.center_body_id(moon_me_frame)
    assert {:ok, 301} == BodyFixedFrame.center_body_id(pck_frame)

    # BodyEllipsoid.radii_km refuses non-finite, non-positive, and non-numeric fields
    for bad_ell <- [
          %BodyEllipsoid{a_km: :nan, b_km: -1.0, c_km: :bad},
          %BodyEllipsoid{a_km: :infinity, b_km: 1.0, c_km: 1.0},
          %BodyEllipsoid{a_km: 0.0, b_km: 1.0, c_km: 1.0},
          %BodyEllipsoid{a_km: 1.0, b_km: -2.0, c_km: 1.0},
          %BodyEllipsoid{a_km: 1.0, b_km: 1.0, c_km: :neg_infinity}
        ] do
      assert {:error, %BodyFrameError{kind: :invalid_input}} = BodyEllipsoid.radii_km(bad_ell)
    end

    # BodySurfaceObserver.position refuses invalid frame, ellipsoid, and position_km
    for bad_obs <- [
          %BodySurfaceObserver{frame: :bad, ellipsoid: :bad, position_km: {:nan, 0, 0}},
          %{valid_obs | frame: %BodyFixedFrame{kind: :invalid, center_body_id: 999}},
          %{valid_obs | frame: %{mars_frame | center_body_id: 999}},
          %{valid_obs | ellipsoid: :bad},
          %{valid_obs | ellipsoid: %BodyEllipsoid{a_km: :nan, b_km: 1.0, c_km: 1.0}},
          %{valid_obs | position_km: {:nan, 0.0, 0.0}},
          %{valid_obs | position_km: {:infinity, 0.0, 0.0}},
          %{valid_obs | position_km: :bad}
        ] do
      assert {:error, %BodyFrameError{kind: :invalid_input}} = BodySurfaceObserver.position(bad_obs)
    end

    # BodyFixedFrame.center_body_id and frame-tagged constructors refuse invalid/inconsistent frames
    for bad_frame <- [
          %BodyFixedFrame{kind: :invalid, center_body_id: 999},
          %BodyFixedFrame{kind: :pck_frame, frame_id: 31_008, center_body_id: 9_999_999_999_999},
          %BodyFixedFrame{kind: :pck_frame, frame_id: 9_999_999_999_999, center_body_id: 301},
          %BodyFixedFrame{kind: :pck_frame, frame_id: nil, center_body_id: 301},
          %BodyFixedFrame{kind: :iau, body: :mars, center_body_id: 999},
          %BodyFixedFrame{kind: :iau, body: :bogus, center_body_id: 499},
          %BodyFixedFrame{kind: :iau, body: :mars, series: :de440, center_body_id: 499},
          %BodyFixedFrame{kind: :moon_pa, series: :de440, center_body_id: 999},
          %BodyFixedFrame{kind: :moon_me, series: :de999, center_body_id: 301},
          %BodyFixedFrame{kind: :moon_me, body: :moon, series: :de440, center_body_id: 301}
        ] do
      assert {:error, %BodyFrameError{kind: :invalid_input}} = BodyFixedFrame.center_body_id(bad_frame)
      assert {:error, %BodyFrameError{kind: :invalid_input}} = BodyFixedPositionKm.new(bad_frame, {1.0, 0.0, 0.0})
    end

    # Improper SPK kernel list returns a clean kernels validation error (not an internal exception message)
    {:ok, mars_ori} = BodyFrames.iau_orientation(:mars, 0.0)

    assert {:error,
            %BodyObserveError{
              kind: :body_frame,
              detail: %{cause: %BodyFrameError{kind: :invalid_input, detail: %{field: "kernels", reason: reason}}}
            }} = BodyFrames.observe_from_body_surface(valid_obs, mars_ori, {:spk_kernels, [ctx.spk | :tail], 10})

    refute reason =~ "no function clause"
  end

  defp assert_pgr_matches(%PlanetographicPosition{} = actual, exp) do
    assert_f64_bits(actual.longitude_rad, exp["lon_rad"])
    assert_f64_bits(actual.latitude_rad, exp["lat_rad"])
    assert_f64_bits(actual.altitude_km, exp["alt_km"])
    {:ok, lon_deg} = PlanetographicPosition.longitude_deg(actual)
    assert_f64_bits(lon_deg, exp["lon_deg"])
    {:ok, lat_deg} = PlanetographicPosition.latitude_deg(actual)
    assert_f64_bits(lat_deg, exp["lat_deg"])
  end

  defp assert_sub_point_matches(%SubPointResult{} = actual, exp) do
    assert_vec3_bits(actual.surface_point.position_km, exp["surface_point_km"])
    assert_vec3_bits(actual.observer_to_surface_km, exp["observer_to_surface_km"])
    assert_f64_bits(actual.range_km, exp["range_km"])
    assert_f64_bits(actual.altitude_km, exp["altitude_km"])
    assert_vec3_bits(actual.surface_normal, exp["surface_normal"])
  end
end

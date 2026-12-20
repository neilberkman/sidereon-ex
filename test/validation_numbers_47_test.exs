defmodule Sidereon.ValidationNumbers47Test do
  use ExUnit.Case, async: true

  import Bitwise

  alias Sidereon.Astro.Almanac, as: AstroAlmanac
  alias Sidereon.{Conjunction, Coordinates, EOP, FrameCatalog, Geodesic, Geoid, Iau2006Rotation}
  alias Sidereon.EOP.{LeapSecondEntry, PolarMotionSample, Ut1Entry}
  alias Sidereon.Geodesic.{GeodesicEllipsoid, GeodesicError, GeodesicPolygon}
  alias Sidereon.Geoid.{GeoidGridSpec, GeoidLookupError, GeoidReference, GridError}
  alias Sidereon.GNSS.{Almanac, Broadcast, IgsErp, NMEA, Positioning}
  alias Sidereon.GNSS.Almanac.AlmanacError
  alias Sidereon.GNSS.Broadcast.GroupDelays
  alias Sidereon.GNSS.IgsErp.ErpError
  alias Sidereon.GNSS.Positioning.SppPlacementOptions
  alias Sidereon.GNSS.SBAS.IonoGrid
  alias Sidereon.GNSS.Time.RtklibEpoch
  alias Sidereon.{Iers2010EarthOrientationProvider, ILS, LeastSquares, PolarMotionSeriesEarthOrientationProvider}
  alias Sidereon.Iers2010EarthOrientationProvider.{FrameTransformError, Iers2010EopSample}
  alias Sidereon.Propagator.Analytic

  alias Sidereon.Propagator.Analytic.{
    AnalyticPropagationError,
    CircularElements,
    EcksteinHechlerPropagator,
    MeanConversionOptions,
    ZonalHarmonics
  }

  alias Sidereon.Terrain
  alias Sidereon.TerrainHorizon
  alias Sidereon.TerrainHorizon.{HorizonMaskError, HorizonStation}

  @fixtures Path.expand("fixtures", __DIR__)
  @big 1 <<< 100
  @probes [1 <<< 100, -1, :nan, :infinity]

  @iss_l1 "1 25544U 98067A   24001.50000000  .00016717  00000-0  10270-3 0  9009"
  @iss_l2 "2 25544  51.6416 247.4627 0006703 130.5360 325.0288 15.72125391563537"

  setup_all do
    nav = Broadcast.load!(Path.join(@fixtures, "nav/ESBC00DNK_R_20201770000_01D_MN.rnx"))
    {:ok, rtk_epoch} = RtklibEpoch.from_civil(2020, 6, 25, 0, 0, 0.0)
    {:ok, grid} = IonoGrid.new([{40.0, -100.0, 1.5, 0.25, 0.0}], 1)
    {:ok, finals} = EOP.parse_finals2000a(File.read!(Path.join(@fixtures, "eop/finals2000A_daily_excerpt.txt")))
    {:ok, c04} = EOP.parse_eop_20_c04(File.read!(Path.join(@fixtures, "eop/eopc04_20_excerpt.txt")))
    {:ok, leap_file} = EOP.parse_leap_seconds_list(File.read!(Path.join(@fixtures, "eop/iers_leap-seconds.list")))
    {:ok, leaps} = EOP.leap_second_to_entries(leap_file)
    {:ok, ut1s} = EOP.finals_to_ut1_entries(finals)
    {:ok, tables} = EOP.time_tables_new(leaps, ut1s)
    {:ok, pm_samples} = EOP.finals_to_polar_motion_samples(finals, leap_file)
    {:ok, pm_prov} = PolarMotionSeriesEarthOrientationProvider.new(pm_samples)
    {:ok, eop_samples} = EOP.finals_to_iers2010_samples(finals)
    sem_bytes = File.read!(Path.join(@fixtures, "gnss_almanac/navcen_2026_w402.al3"))
    yuma_bytes = File.read!(Path.join(@fixtures, "gnss_almanac/navcen_2026_w402.alm"))
    {:ok, almanac} = Almanac.parse_sem_with_reference_week(sem_bytes, 2402)
    rec = hd(almanac.records)
    {:ok, erp} = IgsErp.parse(File.read!(Path.join(@fixtures, "igs_erp/IGS0OPSFIN_20240350000_07D_01D_ERP.ERP")))
    {:ok, dted} = Terrain.dted(Path.join(@fixtures, "dted/tiles"))

    {:ok, mask} =
      TerrainHorizon.compute(dted, HorizonStation.terrain_surface_deg(36.5, -106.5),
        azimuth_step_deg: 90.0,
        min_range_m: 300.0,
        max_range_m: 600.0,
        range_step_m: 300.0,
        coverage: :allow_partial
      )

    {:ok, geoid_grid} =
      Geoid.from_samples(
        %{GeoidGridSpec.new(40.0, -105.0, 0.5, 0.5, 4, 4) | reference: GeoidReference.egm96()},
        List.duplicate(15.0, 16)
      )

    {:ok, tle} = Sidereon.parse_tle(@iss_l1, @iss_l2)

    %{
      nav: nav,
      rtk_epoch: rtk_epoch,
      grid: grid,
      finals: finals,
      c04: c04,
      leap_file: leap_file,
      leaps: leaps,
      ut1s: ut1s,
      tables: tables,
      pm_prov: pm_prov,
      eop_sample: hd(eop_samples),
      sem_bytes: sem_bytes,
      yuma_bytes: yuma_bytes,
      rec: rec,
      erp: erp,
      dted: dted,
      mask: mask,
      geoid_grid: geoid_grid,
      tle: tle
    }
  end

  defp assert_no_exception_and_typed(fun, check_error, label, val) do
    result = fun.(val)

    case result do
      {:ok, _} ->
        # Allowed only when val is a valid domain number (e.g. -1 latitude or finite 1<<<100 float);
        # non-finite atoms must NEVER succeed.
        refute val in [:nan, :infinity], "#{label} unexpectedly succeeded on #{inspect(val)}: #{inspect(result)}"

      {:error, reason} ->
        assert check_error.(reason),
               "#{label} returned unexpected error shape for #{inspect(val)}: #{inspect(reason)}"

      other ->
        flunk("#{label} returned unexpected term for #{inspect(val)}: #{inspect(other)}")
    end
  end

  test "every integer and float parameter handles 1<<<100, -1, :nan, and :infinity without raising", ctx do
    any_error = fn _ -> true end
    eop_err = &match?(%EOP.EopFileError{}, &1)
    frame_err = &match?(%FrameTransformError{}, &1)
    alm_err = &match?(%AlmanacError{}, &1)
    erp_err = &match?(%ErpError{}, &1)
    grid_err = &match?(%GridError{}, &1)
    lookup_err = &match?(%GeoidLookupError{}, &1)
    horizon_err = &match?(%HorizonMaskError{}, &1)
    geod_err = &match?(%GeodesicError{}, &1)
    analytic_err = &match?(%AnalyticPropagationError{}, &1)
    fc_err = &is_map/1

    eop_or_frame_err = &(match?(%EOP.EopFileError{}, &1) or match?(%FrameTransformError{}, &1))
    %Iers2010EopSample{} = eop_sample = ctx.eop_sample
    dt = ~U[2024-01-01 12:00:00Z]
    t0_jd = {2_460_310.0, 0.5}
    t1_jd = {2_460_310.0, 0.6}
    obs = [{"G01", 21_000_000.0}, {"G02", 22_000_000.0}, {"G03", 23_000_000.0}, {"G04", 24_000_000.0}]
    dops = [{"G01", 100.0}, {"G02", -50.0}, {"G03", 25.0}, {"G04", -10.0}]
    placement = SppPlacementOptions.new(obs)
    ellip = GeodesicEllipsoid.wgs84()
    {:ok, poly} = GeodesicPolygon.wgs84() |> GeodesicPolygon.add_point(0.0, 0.0)
    eh_state = {0.0, {7000.0, 0.0, 0.0}, {0.0, 7.5, 0.0}}

    eh_el = %CircularElements{
      a_km: 7000.0,
      ex: 0.001,
      ey: 0.0,
      i_rad: 0.9,
      raan_rad: 0.1,
      mean_latitude_argument_rad: 0.3
    }

    eh_grav = ZonalHarmonics.earth()
    eh_opts = MeanConversionOptions.eckstein_hechler_default()

    cases = [
      # Positioning & Broadcast & SBAS
      {"GroupDelays.beidou_code_delay_m", any_error,
       fn v -> GroupDelays.beidou_code_delay_m(%GroupDelays{beidou_tgd1_s: v}, :b1i) end},
      {"GroupDelays.beidou_ionosphere_free_delay_m", any_error,
       fn v ->
         GroupDelays.beidou_ionosphere_free_delay_m(%GroupDelays{beidou_tgd1_s: v, beidou_tgd2_s: 0.0}, :b1i, :b2i)
       end},
      {"GroupDelays.beidou_ionosphere_free_code_m", any_error,
       fn v -> GroupDelays.beidou_ionosphere_free_code_m(%GroupDelays{}, :b1i, :b2i, v, 2.0e7) end},
      {"Broadcast.beidou_ionosphere_free_code_at", any_error,
       fn v -> Broadcast.beidou_ionosphere_free_code_at(ctx.nav, "C06", ctx.rtk_epoch, v, 2.0e7) end},
      {"Positioning.solve_with_doppler (obs)", any_error,
       fn v -> Positioning.solve_with_doppler(ctx.nav, [{"G01", v}], dops, {{2020, 6, 25}, {0, 0, 0}}) end},
      {"Positioning.solve_with_doppler (doppler)", any_error,
       fn v -> Positioning.solve_with_doppler(ctx.nav, obs, [{"G01", v}], {{2020, 6, 25}, {0, 0, 0}}) end},
      {"Positioning.solve_with_placement (placement)", any_error,
       fn v ->
         Positioning.solve_with_placement_pseudoranges(ctx.nav, obs, [{"G01", v}], {{2020, 6, 25}, {0, 0, 0}})
       end},
      {"Positioning.solve_with_placement (pressure_hpa)", any_error,
       fn v ->
         Positioning.solve_with_placement_pseudoranges(ctx.nav, obs, placement, {{2020, 6, 25}, {0, 0, 0}},
           pressure_hpa: v
         )
       end},
      {"SBAS.IonoGrid.new (iodi)", any_error, fn v -> IonoGrid.new([{40.0, -100.0, 1.5, 0.25, 0.0}], v) end},
      {"SBAS.IonoGrid.new (lat)", any_error, fn v -> IonoGrid.new([{v, -100.0, 1.5, 0.25, 0.0}], 1) end},
      {"SBAS.IonoGrid.slant_delay_m", any_error,
       fn v -> IonoGrid.slant_delay_m(ctx.grid, {v, -100.0, 0.0}, 45.0, 90.0, 1.57542e9) end},
      {"SBAS.IonoGrid.slant_variance_m2", any_error,
       fn v -> IonoGrid.slant_variance_m2(ctx.grid, {40.0, -100.0, 0.0}, 45.0, 90.0, 1.57542e9, v) end},
      {"SBAS.IonoGrid.slant_variance_do229_m2", any_error,
       fn v -> IonoGrid.slant_variance_do229_m2(ctx.grid, {40.0, -100.0, 0.0}, v, 90.0, 1.57542e9) end},
      {"SBAS.IonoGrid.slant_variance_m2_with_model", any_error,
       fn v -> IonoGrid.slant_variance_m2_with_model(ctx.grid, {40.0, -100.0, 0.0}, 45.0, 90.0, v, 0.0, :do229) end},
      # LeastSquares & ILS & Conjunction & Astro.Almanac & Analytic
      {"LeastSquares.solve_lsq_trust_region_lmpar (n)", any_error,
       fn v -> LeastSquares.solve_lsq_trust_region_lmpar(v, 1, [1.0], [1.0], [[1.0]], 1.0) end},
      {"LeastSquares.solve_lsq_trust_region_lmpar (delta)", any_error,
       fn v -> LeastSquares.solve_lsq_trust_region_lmpar(1, 1, [1.0], [1.0], [[1.0]], v) end},
      {"LeastSquares.compute_absolute_step_2point (x0)", any_error,
       fn v -> LeastSquares.compute_absolute_step_2point([v], [1.0]) end},
      {"LeastSquares.compute_absolute_step_2point (f0)", any_error,
       fn v -> LeastSquares.compute_absolute_step_2point([1.0], [v]) end},
      {"LeastSquares.compute_absolute_step_2point (diff_step)", any_error,
       fn v -> LeastSquares.compute_absolute_step_2point([1.0], [1.0], diff_step: v) end},
      {"LeastSquares.lsq_linear_bvls (max_iter)", any_error,
       fn v -> LeastSquares.lsq_linear_bvls([[1.0]], [1.0], [0.0], [2.0], max_iter: v) end},
      {"LeastSquares.lsq_linear_bvls (a)", any_error,
       fn v -> LeastSquares.lsq_linear_bvls([[v]], [1.0], [0.0], [2.0]) end},
      {"LeastSquares.nnls (b)", any_error, fn v -> LeastSquares.nnls([[1.0]], [v]) end},
      {"LeastSquares.nnls_with_options (max_iter)", any_error,
       fn v -> LeastSquares.nnls_with_options([[1.0]], [1.0], max_iter: v) end},
      {"LeastSquares.nnls_with_options (n)", any_error, fn v -> LeastSquares.nnls_with_options([], [], n: v) end},
      {"LeastSquares.solve_dense_qp (max_steps)", any_error,
       fn v -> LeastSquares.solve_dense_qp([[2.0]], [-2.0], nil, nil, [0.0], [5.0], max_steps: v) end},
      {"LeastSquares.solve_dense_qp (tolerance)", any_error,
       fn v -> LeastSquares.solve_dense_qp([[2.0]], [-2.0], nil, nil, [0.0], [5.0], tolerance: v) end},
      {"LeastSquares.solve_dense_qp (c)", any_error,
       fn v -> LeastSquares.solve_dense_qp([[2.0]], [v], nil, nil, [0.0], [5.0]) end},
      {"ILS.lambda_ils_search (ratio_threshold)", any_error,
       fn v -> ILS.lambda_ils_search([1.1, 2.2], [[1.0, 0.0], [0.0, 1.0]], v) end},
      {"ILS.lambda_ils_search (a_hat)", any_error,
       fn v -> ILS.lambda_ils_search([v, 2.2], [[1.0, 0.0], [0.0, 1.0]], 2) end},
      {"ILS.lambda_ils_search_with_options (iteration_limit)", any_error,
       fn v -> ILS.lambda_ils_search_with_options([1.1, 2.2], [[1.0, 0.0], [0.0, 1.0]], 2, iteration_limit: v) end},
      {"Conjunction.screen_tca_catalog_serial (threshold)", any_error,
       fn v -> Conjunction.screen_tca_catalog_serial([ctx.tle], t0_jd, t1_jd, v) end},
      {"Conjunction.screen_tca_catalog_serial (max_grid_memory_bytes)", any_error,
       fn v -> Conjunction.screen_tca_catalog_serial([ctx.tle], t0_jd, t1_jd, 10.0, max_grid_memory_bytes: v) end},
      {"Conjunction.screen_tca_catalog_parallel (coarse_step_seconds)", any_error,
       fn v -> Conjunction.screen_tca_catalog_parallel([ctx.tle], t0_jd, t1_jd, 10.0, coarse_step_seconds: v) end},
      {"Astro.Almanac.seasons_jd", any_error, fn v -> AstroAlmanac.seasons_jd(:tt, {{v, 0.0}, {2_460_320.0, 0.0}}) end},
      {"Astro.Almanac.moon_phases_jd", any_error,
       fn v -> AstroAlmanac.moon_phases_jd(:tt, {{v, 0.0}, {2_460_320.0, 0.0}}) end},
      {"Astro.Almanac.moon_phase_deg_jd", any_error, fn v -> AstroAlmanac.moon_phase_deg_jd(:tt, {v, 0.0}) end},
      {"Astro.Almanac.lunar_solar_eclipses_jd", any_error,
       fn v -> AstroAlmanac.lunar_solar_eclipses_jd(:tt, {{v, 0.0}, {2_460_320.0, 0.0}}) end},
      {"Analytic.eckstein_hechler_mean_elements_with_terms (tol)", analytic_err,
       fn v ->
         Analytic.eckstein_hechler_mean_elements_with_terms(eh_state, eh_grav, %{eh_opts | tolerance: v}, :orekit)
       end},
      {"Analytic.eckstein_hechler_mean_elements_with_terms (max_iterations)", analytic_err,
       fn v ->
         Analytic.eckstein_hechler_mean_elements_with_terms(eh_state, eh_grav, %{eh_opts | max_iterations: v}, :orekit)
       end},
      {"Analytic.eckstein_hechler_osculating_elements_with_terms", analytic_err,
       fn v -> Analytic.eckstein_hechler_osculating_elements_with_terms(%{eh_el | a_km: v}, eh_grav, :orekit) end},
      {"EcksteinHechlerPropagator.new_with_terms", analytic_err,
       fn v ->
         EcksteinHechlerPropagator.new_with_terms({v, {7000.0, 0.0, 0.0}, {0.0, 7.5, 0.0}}, eh_grav, eh_opts, :orekit)
       end},
      {"EcksteinHechlerPropagator.from_mean_elements_with_terms", analytic_err,
       fn v -> EcksteinHechlerPropagator.from_mean_elements_with_terms(v, eh_el, eh_grav, :orekit) end},
      # EOP, Coordinates, PolarMotionSeries, Iau2006Rotation, Iers2010
      {"EOP.finals_row_at (index)", eop_err, fn v -> EOP.finals_row_at(ctx.finals, v) end},
      {"EOP.finals_row_resolved (index)", eop_err, fn v -> EOP.finals_row_resolved(ctx.finals, v, true) end},
      {"EOP.finals_bracket_iers2010_samples (mjd)", eop_err,
       fn v -> EOP.finals_bracket_iers2010_samples(ctx.finals, v) end},
      {"EOP.c04_row_at (index)", eop_err, fn v -> EOP.c04_row_at(ctx.c04, v) end},
      {"EOP.c04_bracket_iers2010_samples (mjd)", eop_err, fn v -> EOP.c04_bracket_iers2010_samples(ctx.c04, v) end},
      {"EOP.leap_second_is_expired_at_mjd (mjd)", eop_err,
       fn v -> EOP.leap_second_is_expired_at_mjd(ctx.leap_file, v) end},
      {"EOP.leap_second_is_expired_at_jd (jd)", eop_err,
       fn v -> EOP.leap_second_is_expired_at_jd(ctx.leap_file, v) end},
      {"EOP.leap_second_expiration_status_at_mjd (mjd)", eop_err,
       fn v -> EOP.leap_second_expiration_status_at_mjd(ctx.leap_file, v) end},
      {"EOP.leap_second_tai_minus_utc_at_mjd (mjd)", eop_err,
       fn v -> EOP.leap_second_tai_minus_utc_at_mjd(ctx.leap_file, v) end},
      {"EOP.time_tables_new (leap mjd)", eop_or_frame_err,
       fn v -> EOP.time_tables_new([%LeapSecondEntry{mjd: v, tai_utc: 37.0}], ctx.ut1s) end},
      {"EOP.time_tables_new (ut1 mjd)", eop_or_frame_err,
       fn v -> EOP.time_tables_new(ctx.leaps, [%Ut1Entry{mjd: v, ut1_utc: 0.0}]) end},
      {"EOP.time_scales_from_utc_with_tables (year)", frame_err,
       fn v -> EOP.time_scales_from_utc_with_tables(ctx.tables, v, 1, 1, 0, 0, 0.0) end},
      {"EOP.time_scales_from_utc_with_tables (second)", frame_err,
       fn v -> EOP.time_scales_from_utc_with_tables(ctx.tables, 2024, 1, 1, 0, 0, v) end},
      {"EOP.time_scales_from_scale_validated_with_tables (year)", frame_err,
       fn v -> EOP.time_scales_from_scale_validated_with_tables(ctx.tables, :utc, v, 1, 1, 0, 0, 0.0) end},
      {"Coordinates.teme_to_gcrs_with_tables", frame_err,
       fn v ->
         Coordinates.teme_to_gcrs_with_tables(%{position: {v, 0.0, 0.0}, velocity: {0.0, 7.5, 0.0}}, dt, ctx.tables)
       end},
      {"Coordinates.gcrs_to_itrs_with_tables", frame_err,
       fn v -> Coordinates.gcrs_to_itrs_with_tables(%{position: {v, 0.0, 0.0}}, dt, ctx.tables) end},
      {"Coordinates.itrs_to_gcrs_with_tables", frame_err,
       fn v -> Coordinates.itrs_to_gcrs_with_tables({v, 0.0, 0.0}, dt, ctx.tables) end},
      {"Coordinates.to_topocentric_with_tables (position)", frame_err,
       fn v ->
         Coordinates.to_topocentric_with_tables(
           %{position: {v, 0.0, 0.0}},
           ~U[2026-11-01 12:00:00Z],
           %{latitude: 40.0, longitude: -105.0, altitude_m: 0.0},
           ctx.tables
         )
       end},
      {"Coordinates.to_topocentric_with_tables (station latitude)", frame_err,
       fn v ->
         Coordinates.to_topocentric_with_tables(
           %{position: {7000.0, 0.0, 0.0}},
           ~U[2026-11-01 12:00:00Z],
           %{latitude: v, longitude: -105.0, altitude_m: 0.0},
           ctx.tables
         )
       end},
      {"PolarMotionSeriesEarthOrientationProvider.new", frame_err,
       fn v ->
         PolarMotionSeriesEarthOrientationProvider.new([
           %PolarMotionSample{epoch_tdb_seconds: v, xp_rad: 0.0, yp_rad: 0.0}
         ])
       end},
      {"PolarMotionSeriesEarthOrientationProvider.polar_motion_at_tdb_seconds", frame_err,
       fn v -> PolarMotionSeriesEarthOrientationProvider.polar_motion_at_tdb_seconds(ctx.pm_prov, v) end},
      {"PolarMotionSeriesEarthOrientationProvider.orientation_at_tdb_seconds", frame_err,
       fn v -> PolarMotionSeriesEarthOrientationProvider.orientation_at_tdb_seconds(ctx.pm_prov, v) end},
      {"PolarMotionSeriesEarthOrientationProvider.orientation_handle_at_tdb_seconds", frame_err,
       fn v -> PolarMotionSeriesEarthOrientationProvider.orientation_handle_at_tdb_seconds(ctx.pm_prov, v) end},
      {"Iau2006Rotation.from_utc_with_leap_seconds", frame_err,
       fn v ->
         Iau2006Rotation.from_utc_with_leap_seconds(
           {2_460_310.0, 0.5},
           %{eop_sample | mjd_utc: v},
           eop_sample,
           ctx.leaps
         )
       end},
      {"Iau2006Rotation.interpolate_eop_utc", frame_err,
       fn v ->
         Iau2006Rotation.interpolate_eop_utc({2_460_310.0, 0.5}, %{eop_sample | xp_arcsec: v}, eop_sample)
       end},
      {"Iers2010EarthOrientationProvider.new_with_leap_seconds", frame_err,
       fn v ->
         Iers2010EarthOrientationProvider.new_with_leap_seconds([%{eop_sample | mjd_utc: v}], ctx.leaps)
       end},
      # Almanac & IgsErp & NMEA
      {"Almanac.record_new (week)", alm_err, fn v -> Almanac.record_new("G01", v, 0.0) end},
      {"Almanac.record_new (toa_s)", alm_err, fn v -> Almanac.record_new("G01", 2402, v) end},
      {"Almanac.parse_sem_with_reference_week (week)", alm_err,
       fn v -> Almanac.parse_sem_with_reference_week(ctx.sem_bytes, v) end},
      {"Almanac.parse_yuma_with_reference_week (week)", alm_err,
       fn v -> Almanac.parse_yuma_with_reference_week(ctx.yuma_bytes, v) end},
      {"Almanac.parse_sem (rollover_modulus)", alm_err,
       fn v -> Almanac.parse_sem(ctx.sem_bytes, {:utc_civil, 2026, 2, 1, 0, 0, 0.0}, rollover_modulus: v) end},
      {"Almanac.satellite_state_at (sqrt_a)", alm_err,
       fn v -> Almanac.satellite_state_at(%{ctx.rec | sqrt_a_m_sqrt: v}, {:utc_civil, 2026, 2, 1, 0, 0, 0.0}) end},
      {"IgsErp.lunisolar_fundamental_arguments", erp_err, fn v -> IgsErp.lunisolar_fundamental_arguments(v) end},
      {"IgsErp.zonal_tide_ut1r_correction", erp_err, fn v -> IgsErp.zonal_tide_ut1r_correction(v) end},
      {"IgsErp.zonal_tide_ut1s_correction", erp_err, fn v -> IgsErp.zonal_tide_ut1s_correction(v) end},
      {"IgsErp.evaluate_at_utc_mjd", erp_err, fn v -> IgsErp.evaluate_at_utc_mjd(ctx.erp, v) end},
      {"NMEA.write_gns (satellites_used)", any_error, fn v -> NMEA.write_gns("GN", satellites_used: v) end},
      {"NMEA.write_gns (hdop)", any_error, fn v -> NMEA.write_gns("GN", hdop: v) end},
      {"NMEA.write_hdt (heading_true_deg)", any_error, fn v -> NMEA.write_hdt("GP", heading_true_deg: v) end},
      {"NMEA.write_ths (heading_true_deg)", any_error, fn v -> NMEA.write_ths("GN", heading_true_deg: v) end},
      {"NMEA.write_rot (rate_of_turn_deg_min)", any_error, fn v -> NMEA.write_rot("GP", rate_of_turn_deg_min: v) end},
      {"NMEA.write_vtg (speed_kn)", any_error, fn v -> NMEA.write_vtg("GP", speed_kn: v) end},
      {"NMEA.write_gst (rms_range_residual_m)", any_error, fn v -> NMEA.write_gst("GN", rms_range_residual_m: v) end},
      # Geoid, TerrainHorizon, Geodesic, FrameCatalog
      {"Geoid.from_samples (n_lat)", grid_err,
       fn v -> Geoid.from_samples(GeoidGridSpec.new(40.0, -105.0, 1.0, 1.0, v, 2), [1.0, 2.0, 3.0, 4.0]) end},
      {"Geoid.from_samples (dlat_deg)", grid_err,
       fn v -> Geoid.from_samples(GeoidGridSpec.new(40.0, -105.0, v, 1.0, 2, 2), [1.0, 2.0, 3.0, 4.0]) end},
      {"Geoid.from_samples (sample)", grid_err,
       fn v -> Geoid.from_samples(GeoidGridSpec.new(40.0, -105.0, 1.0, 1.0, 2, 2), [v, 2.0, 3.0, 4.0]) end},
      {"Geoid.new_cell_centered (n_lat)", grid_err,
       fn v -> Geoid.new_cell_centered(40.0, -105.0, 1.0, 1.0, v, 2, [1.0, 2.0, 3.0, 4.0]) end},
      {"Geoid.new_cell_centered (dlat_deg)", grid_err,
       fn v -> Geoid.new_cell_centered(40.0, -105.0, v, 1.0, 2, 2, [1.0, 2.0, 3.0, 4.0]) end},
      {"Geoid.grid_undulation_biquadratic_deg", lookup_err,
       fn v -> Geoid.grid_undulation_biquadratic_deg(ctx.geoid_grid, v, -104.5) end},
      {"Geoid.grid_undulation_biquadratic_rad", lookup_err,
       fn v -> Geoid.grid_undulation_biquadratic_rad(ctx.geoid_grid, v, -1.824) end},
      {"Geoid.grid_undulation_ngs_intg_deg", lookup_err,
       fn v -> Geoid.grid_undulation_ngs_intg_deg(ctx.geoid_grid, v, -104.5) end},
      {"Geoid.grid_undulation_ngs_intg_rad", lookup_err,
       fn v -> Geoid.grid_undulation_ngs_intg_rad(ctx.geoid_grid, v, -1.824) end},
      {"Geoid.grid_undulation_checked_deg", lookup_err,
       fn v -> Geoid.grid_undulation_checked_deg(ctx.geoid_grid, v, -104.5, :bilinear) end},
      {"Geoid.grid_undulation_checked_rad", lookup_err,
       fn v -> Geoid.grid_undulation_checked_rad(ctx.geoid_grid, v, -1.824, :bilinear) end},
      {"Geoid.grid_undulation_or_gap_deg", lookup_err,
       fn v -> Geoid.grid_undulation_or_gap_deg(ctx.geoid_grid, v, -104.5, :bilinear) end},
      {"Geoid.grid_undulation_or_gap_rad", lookup_err,
       fn v -> Geoid.grid_undulation_or_gap_rad(ctx.geoid_grid, v, -1.824, :bilinear) end},
      {"Geoid.grid_orthometric_height_checked_deg", lookup_err,
       fn v -> Geoid.grid_orthometric_height_checked_deg(ctx.geoid_grid, v, 40.5, -104.5, :wgs84, :bilinear) end},
      {"Geoid.grid_ellipsoidal_height_checked_deg", lookup_err,
       fn v -> Geoid.grid_ellipsoidal_height_checked_deg(ctx.geoid_grid, v, 40.5, -104.5, :wgs84, :bilinear) end},
      {"Geoid.grid_orthometric_height_or_gap_rad", lookup_err,
       fn v -> Geoid.grid_orthometric_height_or_gap_rad(ctx.geoid_grid, v, 0.707, -1.824, :wgs84, :bilinear) end},
      {"Geoid.grid_ellipsoidal_height_or_gap_rad", lookup_err,
       fn v -> Geoid.grid_ellipsoidal_height_or_gap_rad(ctx.geoid_grid, v, 0.707, -1.824, :wgs84, :bilinear) end},
      {"TerrainHorizon.compute (azimuth_step_deg)", horizon_err,
       fn v ->
         TerrainHorizon.compute(ctx.dted, HorizonStation.terrain_surface_deg(36.5, -106.5), azimuth_step_deg: v)
       end},
      {"TerrainHorizon.sector_at_azimuth_deg", horizon_err,
       fn v -> TerrainHorizon.sector_at_azimuth_deg(ctx.mask, v) end},
      {"TerrainHorizon.sector_at_azimuth_rad", horizon_err,
       fn v -> TerrainHorizon.sector_at_azimuth_rad(ctx.mask, v) end},
      {"TerrainHorizon.verdict_rad", horizon_err, fn v -> TerrainHorizon.verdict_rad(ctx.mask, v, 0.5) end},
      {"TerrainHorizon.verdict_deg", horizon_err, fn v -> TerrainHorizon.verdict_deg(ctx.mask, v, 10.0) end},
      {"TerrainHorizon.verdict_for_target", horizon_err,
       fn v -> TerrainHorizon.verdict_for_target(ctx.mask, {v, 0.0, 0.0}) end},
      {"GeodesicEllipsoid.new (a)", geod_err, fn v -> GeodesicEllipsoid.new(v, 0.0) end},
      {"GeodesicEllipsoid.new (f)", geod_err, fn v -> GeodesicEllipsoid.new(6_378_137.0, v) end},
      {"GeodesicEllipsoid.sphere", geod_err, fn v -> GeodesicEllipsoid.sphere(v) end},
      {"GeodesicEllipsoid.direct", geod_err, fn v -> GeodesicEllipsoid.direct(ellip, 0.0, 0.0, 45.0, v) end},
      {"GeodesicEllipsoid.inverse", geod_err, fn v -> GeodesicEllipsoid.inverse(ellip, v, 0.0, 1.0, 1.0) end},
      {"Geodesic.polygon_area_perimeter", geod_err,
       fn v -> Geodesic.polygon_area_perimeter([{v, 0.0}, {0.0, 1.0}, {1.0, 0.0}]) end},
      {"Geodesic.polyline_length", geod_err, fn v -> Geodesic.polyline_length([{v, 0.0}, {0.0, 1.0}]) end},
      {"GeodesicPolygon.add_point", geod_err, fn v -> GeodesicPolygon.add_point(poly, v, 0.0) end},
      {"GeodesicPolygon.add_edge", geod_err, fn v -> GeodesicPolygon.add_edge(poly, 45.0, v) end},
      {"GeodesicPolygon.test_point", geod_err, fn v -> GeodesicPolygon.test_point(poly, v, 0.0) end},
      {"GeodesicPolygon.test_edge", geod_err, fn v -> GeodesicPolygon.test_edge(poly, 45.0, v) end},
      {"FrameCatalog.plate_velocity", fc_err,
       fn v -> FrameCatalog.plate_velocity({v, 0.0, 0.0}, :eurasia, :itrf2020_pmm) end},
      {"FrameCatalog.plate_velocity_enu", fc_err,
       fn v -> FrameCatalog.plate_velocity_enu({v, 0.0, 0.0}, :eurasia, :itrf2020_pmm) end},
      {"FrameCatalog.plate_displacement", fc_err,
       fn v -> FrameCatalog.plate_displacement({6_378_137.0, 0.0, 0.0}, :eurasia, :itrf2020_pmm, 2020.0, v) end},
      {"FrameCatalog.propagate_position_on_plate", fc_err,
       fn v ->
         FrameCatalog.propagate_position_on_plate({6_378_137.0, 0.0, 0.0}, :eurasia, :itrf2020_pmm, 2020.0, v)
       end},
      {"FrameCatalog.transform_between_epochs", fc_err,
       fn v ->
         FrameCatalog.transform_between_epochs(
           {6_378_137.0, 0.0, 0.0},
           :itrf2020,
           2020.0,
           :itrf2014,
           v,
           :eurasia,
           :itrf2020_pmm
         )
       end}
    ]

    for {label, check_err, fun} <- cases, probe <- @probes do
      assert_no_exception_and_typed(fun, check_err, label, probe)
    end

    # Confirm valid values reach the solver/NIF and invalid probes hit the intended checks
    assert {:ok, [_]} = LeastSquares.compute_absolute_step_2point([1.0], [1.0])
    assert {:ok, _} = ILS.lambda_ils_search_with_options([1.1, 2.2], [[1.0, 0.0], [0.0, 1.0]], 2, iteration_limit: 100)

    for probe <- @probes do
      assert {:error, :invalid_input} =
               ILS.lambda_ils_search_with_options([1.1, 2.2], [[1.0, 0.0], [0.0, 1.0]], 2, iteration_limit: probe)
    end

    assert {:ok, %Sidereon.LookAngle{}} =
             Coordinates.to_topocentric_with_tables(
               %{position: {7000.0, 0.0, 0.0}},
               ~U[2026-11-01 12:00:00Z],
               %{latitude: 40.0, longitude: -105.0, altitude_m: 0.0},
               ctx.tables,
               :strict
             )
  end

  test "Geoid grid_is_nodata? and grid_sample_m handle out-of-range and non-finite indices cleanly", ctx do
    for probe <- @probes do
      assert Geoid.grid_is_nodata?(ctx.geoid_grid, probe, 0) == false
      assert Geoid.grid_is_nodata?(ctx.geoid_grid, 0, probe) == false
      assert Geoid.grid_sample_m(ctx.geoid_grid, probe, 0) == nil
      assert Geoid.grid_sample_m(ctx.geoid_grid, 0, probe) == nil
    end

    assert Geoid.grid_is_nodata?(ctx.geoid_grid, @big, 0) == false
    assert Geoid.grid_sample_m(ctx.geoid_grid, @big, 0) == nil
  end

  test "overflowing results return typed errors instead of crashing enif_make_double", ctx do
    {:ok, huge_geoid} =
      Geoid.from_samples(
        %{GeoidGridSpec.new(40.0, -105.0, 0.5, 0.5, 3, 3) | reference: GeoidReference.egm96()},
        List.duplicate(1.0e308, 9)
      )

    assert {:error, %GeoidLookupError{kind: :non_finite_coordinate, field: :height}} =
             Geoid.grid_ellipsoidal_height_checked_deg(
               huge_geoid,
               1.0e308,
               40.5,
               -104.5,
               :wgs84,
               :bilinear
             )

    assert {:error, %GeodesicError{}} = GeodesicEllipsoid.sphere(1.0e200)
    assert {:error, %GeodesicError{}} = GeodesicEllipsoid.new(1.0e200, 0.0)

    assert {:error, %{kind: :invalid_input}} =
             FrameCatalog.plate_displacement({1.0e308, 0.0, 0.0}, :eurasia, :itrf2020_pmm, 0.0, 1.0e30)

    assert {:error, %ErpError{kind: :invalid_input}} =
             IgsErp.lunisolar_fundamental_arguments(1.0e100)

    assert {:error, %FrameTransformError{kind: :invalid_input}} =
             Coordinates.gcrs_to_itrs_with_tables(
               %{position: {1.7976931348623157e308, 1.7976931348623157e308, 1.7976931348623157e308}},
               ~U[2024-01-01 12:00:00Z],
               ctx.tables,
               :permissive
             )
  end
end

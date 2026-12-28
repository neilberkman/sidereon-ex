defmodule Sidereon.ValidationNumbers47Test do
  use ExUnit.Case, async: true

  import Bitwise

  alias Sidereon.Astro.Almanac, as: AstroAlmanac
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
    PckError,
    PlanetocentricPosition,
    PlanetographicPosition
  }

  alias Sidereon.{Conjunction, Constellation, Coordinates, EOP, FrameCatalog, Geodesic, Geoid, Iau2006Rotation, Passes}
  alias Sidereon.EOP.{LeapSecondEntry, PolarMotionSample, TimeScales, Ut1Entry}
  alias Sidereon.Geodesic.{GeodesicEllipsoid, GeodesicError, GeodesicPolygon}
  alias Sidereon.Geoid.{GeoidGridSpec, GeoidLookupError, GeoidReference, GridError}

  alias Sidereon.GNSS.{
    Almanac,
    Broadcast,
    DGNSS,
    IgsErp,
    Ionosphere,
    NMEA,
    Observables,
    Positioning,
    SP3,
    Time,
    Troposphere
  }

  alias Sidereon.GNSS.Almanac.AlmanacError
  alias Sidereon.GNSS.Broadcast.{BeidouSatelliteType, GroupDelays, ModernBroadcastRecord}
  alias Sidereon.GNSS.IgsErp.ErpError
  alias Sidereon.GNSS.Positioning.SppPlacementOptions
  alias Sidereon.GNSS.SBAS.IonoGrid
  alias Sidereon.GNSS.Time.{Ccsds, GpsCoord, Iso8601, RtklibEpoch, TimeModelError}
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
  alias Sidereon.Terrain.MmapTerrain
  alias Sidereon.Terrain.MmapTerrain.{DtedTileListEntry, TerrainTileId}
  alias Sidereon.TerrainHorizon
  alias Sidereon.TerrainHorizon.{HorizonMaskError, HorizonStation}
  alias Sidereon.Validation.Numbers

  @fixtures Path.expand("fixtures", __DIR__)
  @big 1 <<< 100
  @probes [1 <<< 100, -1, :nan, :infinity]

  @iss_l1 "1 25544U 98067A   24001.50000000  .00016717  00000-0  10270-3 0  9009"
  @iss_l2 "2 25544  51.6416 247.4627 0006703 130.5360 325.0288 15.72125391563537"

  setup_all do
    nav = Broadcast.load!(Path.join(@fixtures, "nav/ESBC00DNK_R_20201770000_01D_MN.rnx"))
    sp3 = SP3.load!(Path.join(@fixtures, "sp3/GRG0MGXFIN_20201760000_01D_15M_ORB.SP3"))
    {:ok, ionex} = Ionosphere.parse_ionex(File.read!(Path.join(@fixtures, "synthetic_2map_7x7.20i")))
    {:ok, rtk_epoch} = RtklibEpoch.from_civil(2020, 6, 25, 0, 0, 0.0)
    {:ok, ionex_rtk_epoch} = RtklibEpoch.from_civil(2020, 6, 24, 1, 0, 0.0)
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
    constellation = Constellation.from_tles("nums-test", [tle])
    dted_dir = Path.join(@fixtures, "dted/tiles")

    %{
      nav: nav,
      sp3: sp3,
      ionex: ionex,
      rtk_epoch: rtk_epoch,
      ionex_rtk_epoch: ionex_rtk_epoch,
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
      dted_dir: dted_dir,
      mask: mask,
      geoid_grid: geoid_grid,
      tle: tle,
      constellation: constellation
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
    l1 = 1_575_420_000.0
    dops = [{"G01", 100.0, l1}, {"G02", -50.0, l1}, {"G03", 25.0, l1}, {"G04", -10.0, l1}]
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
       fn v -> Positioning.solve_with_doppler(ctx.nav, obs, [{"G01", v, l1}], {{2020, 6, 25}, {0, 0, 0}}) end},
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

  test "exact passes, covariance, time formats, batch observables, terrain builders, and DGNSS numeric probes never raise alongside valid calls",
       ctx do
    any_error = fn _ -> true end
    frame_err = &match?(%FrameTransformError{}, &1)
    iso_err = &match?(%Iso8601.Error{}, &1)
    tm_err = &match?(%TimeModelError{}, &1)
    ccsds_err = &match?(%Ccsds.Error{}, &1)

    gs = %{latitude: 40.0, longitude: -105.0, altitude_m: 1600.0}
    win_start = ~U[2024-01-01 12:00:00Z]
    win_end = ~U[2024-01-01 13:00:00Z]
    tt_inst = {:julian_date, "TT", 2_460_310.5, 0.5}
    utc_inst = {:julian_date, "UTC", 2_460_310.5, 0.5}
    tai_inst = {:julian_date, "TAI", 2_460_310.5, 0.5}
    met = %{pressure_hpa: 1013.25, temperature_k: 288.15, relative_humidity: 0.5}
    eye3 = [[1.0, 0.0, 0.0], [0.0, 1.0, 0.0], [0.0, 0.0, 1.0]]
    {:ok, %TimeScales{} = ts} = EOP.time_scales_from_tt_split(2_460_310.5, 0.5)
    {:ok, gps_sec} = GpsCoord.seconds_new(:gps, 1_000_000, 0.25)
    {:ok, gps_days} = GpsCoord.days_new(:gps, 15_000, 0.5)
    {:ok, mjd_split} = GpsCoord.mjd_split_new(:tt, 60_310.0, 0.5)
    {:ok, cds_time} = Ccsds.cds_new(:standard_1958, :bits_16, 24_000, 1000, :none)
    {:ok, cds_bytes} = Ccsds.encode_cds(cds_time)
    rx = {4_484_127.992325785, 550_581.6865701446, 4_487_560.540900275}
    sp3_ep = ~N[2020-06-24 12:00:00]
    dt2_path = Path.join(ctx.dted_dir, "n36_w106_1arc_v3.dt2")

    cases = [
      {"Passes.predict_exact (station lat)", any_error, fn -> Passes.predict_exact(ctx.tle, gs, win_start, win_end) end,
       fn v -> Passes.predict_exact(ctx.tle, %{gs | latitude: v}, win_start, win_end) end},
      {"Passes.predict_exact (coarse_step_seconds)", any_error,
       fn -> Passes.predict_exact(ctx.tle, gs, win_start, win_end, coarse_step_seconds: 60.0) end,
       fn v -> Passes.predict_exact(ctx.tle, gs, win_start, win_end, coarse_step_seconds: v) end},
      {"Passes.predict_exact_with_validity (elevation_mask_deg)", any_error,
       fn -> Passes.predict_exact_with_validity(ctx.tle, gs, win_start, win_end, elevation_mask_deg: 5.0) end,
       fn v -> Passes.predict_exact_with_validity(ctx.tle, gs, win_start, win_end, elevation_mask_deg: v) end},
      {"Passes.look_angle_at_instant (station lat)", any_error,
       fn -> Passes.look_angle_at_instant(ctx.tle, tt_inst, gs) end,
       fn v -> Passes.look_angle_at_instant(ctx.tle, tt_inst, %{gs | latitude: v}) end},
      {"Passes.look_angle_at_instant_with_validity (instant jd)", any_error,
       fn -> Passes.look_angle_at_instant_with_validity(ctx.tle, tt_inst, gs) end,
       fn v -> Passes.look_angle_at_instant_with_validity(ctx.tle, {:julian_date, "TT", v, 0.0}, gs) end},
      {"Passes.look_angle_arc_at_instants (station alt)", any_error,
       fn -> Passes.look_angle_arc_at_instants(ctx.tle, [tt_inst], gs) end,
       fn v -> Passes.look_angle_arc_at_instants(ctx.tle, [tt_inst], %{gs | altitude_m: v}) end},
      {"Passes.look_angle_arc_at_instants_with_validity (instant jd)", any_error,
       fn -> Passes.look_angle_arc_at_instants_with_validity(ctx.tle, [tt_inst], gs) end,
       fn v -> Passes.look_angle_arc_at_instants_with_validity(ctx.tle, [{:julian_date, "TT", v, 0.0}], gs) end},
      {"Constellation.exact_passes (elevation_mask_deg)", any_error,
       fn -> Constellation.exact_passes(ctx.constellation, gs, win_start, win_end) end,
       fn v -> Constellation.exact_passes(ctx.constellation, gs, win_start, win_end, elevation_mask_deg: v) end},
      {"Constellation.exact_passes_detailed (time_tolerance_seconds)", any_error,
       fn -> Constellation.exact_passes_detailed(ctx.constellation, gs, win_start, win_end) end,
       fn v ->
         Constellation.exact_passes_detailed(ctx.constellation, gs, win_start, win_end, time_tolerance_seconds: v)
       end},
      {"Constellation.look_angle_arcs_at_instants (station lat)", any_error,
       fn -> Constellation.look_angle_arcs_at_instants(ctx.constellation, gs, [tt_inst]) end,
       fn v -> Constellation.look_angle_arcs_at_instants(ctx.constellation, %{gs | latitude: v}, [tt_inst]) end},
      {"Constellation.look_angle_arcs_at_instants_detailed (instant jd)", any_error,
       fn -> Constellation.look_angle_arcs_at_instants_detailed(ctx.constellation, gs, [tt_inst]) end,
       fn v ->
         Constellation.look_angle_arcs_at_instants_detailed(ctx.constellation, gs, [{:julian_date, "TT", v, 0.0}])
       end},
      {"Troposphere.mapping_at_rtklib_epoch (elevation)", any_error,
       fn -> Troposphere.mapping_at_rtklib_epoch(30.0, 40.0, 100.0, ctx.rtk_epoch) end,
       fn v -> Troposphere.mapping_at_rtklib_epoch(v, 40.0, 100.0, ctx.rtk_epoch) end},
      {"Troposphere.mapping_at_rtklib_epoch_detailed (vmf1 ah)", any_error,
       fn ->
         Troposphere.mapping_at_rtklib_epoch_detailed(30.0, 40.0, 100.0, ctx.rtk_epoch, model: {:vmf1, 0.0012, 0.0005})
       end,
       fn v ->
         Troposphere.mapping_at_rtklib_epoch_detailed(30.0, 40.0, 100.0, ctx.rtk_epoch, model: {:vmf1, v, 0.0005})
       end},
      {"Troposphere.slant_delay_at_rtklib_epoch (pressure)", any_error,
       fn -> Troposphere.slant_delay_at_rtklib_epoch(30.0, 40.0, -105.0, 100.0, met, ctx.rtk_epoch) end,
       fn v ->
         Troposphere.slant_delay_at_rtklib_epoch(30.0, 40.0, -105.0, 100.0, %{met | pressure_hpa: v}, ctx.rtk_epoch)
       end},
      {"Troposphere.slant_delay_at_rtklib_epoch_detailed (lat)", any_error,
       fn -> Troposphere.slant_delay_at_rtklib_epoch_detailed(30.0, 40.0, -105.0, 100.0, met, ctx.rtk_epoch) end,
       fn v -> Troposphere.slant_delay_at_rtklib_epoch_detailed(30.0, v, -105.0, 100.0, met, ctx.rtk_epoch) end},
      {"Ionosphere.ionex_slant_delay_at_rtklib_epoch (frequency)", any_error,
       fn ->
         Ionosphere.ionex_slant_delay_at_rtklib_epoch(
           ctx.ionex,
           35.0,
           -15.0,
           180.0,
           45.0,
           ctx.ionex_rtk_epoch,
           1.57542e9
         )
       end,
       fn v ->
         Ionosphere.ionex_slant_delay_at_rtklib_epoch(ctx.ionex, 35.0, -15.0, 180.0, 45.0, ctx.ionex_rtk_epoch, v)
       end},
      {"Ionosphere.ionex_slant_evaluation_at_rtklib_epoch (lat)", any_error,
       fn ->
         Ionosphere.ionex_slant_evaluation_at_rtklib_epoch(
           ctx.ionex,
           35.0,
           -15.0,
           180.0,
           45.0,
           ctx.ionex_rtk_epoch,
           1.57542e9
         )
       end,
       fn v ->
         Ionosphere.ionex_slant_evaluation_at_rtklib_epoch(
           ctx.ionex,
           v,
           -15.0,
           180.0,
           45.0,
           ctx.ionex_rtk_epoch,
           1.57542e9
         )
       end},
      {"Coordinates.teme_to_gcrs_matrix (TimeScales jd_whole)", frame_err,
       fn -> Coordinates.teme_to_gcrs_matrix(ts) end, fn v -> Coordinates.teme_to_gcrs_matrix(%{ts | jd_whole: v}) end},
      {"Conjunction.teme_to_gcrs_position_covariance (cov)", any_error,
       fn -> Conjunction.teme_to_gcrs_position_covariance(eye3, {2_460_310.5, 0.5}) end,
       fn v ->
         Conjunction.teme_to_gcrs_position_covariance(
           [[v, 0.0, 0.0], [0.0, 1.0, 0.0], [0.0, 0.0, 1.0]],
           {2_460_310.5, 0.5}
         )
       end},
      {"Conjunction.teme_to_gcrs_position_covariance (jd_whole)", any_error,
       fn -> Conjunction.teme_to_gcrs_position_covariance(eye3, {2_460_310.5, 0.5}) end,
       fn v -> Conjunction.teme_to_gcrs_position_covariance(eye3, {v, 0.5}) end},
      {"EOP.time_scales_from_tt_split (jd_whole)", frame_err, fn -> EOP.time_scales_from_tt_split(2_460_310.5, 0.5) end,
       fn v -> EOP.time_scales_from_tt_split(v, 0.5) end},
      {"EOP.time_scales_from_tt_split_validated (tt_fraction)", frame_err,
       fn -> EOP.time_scales_from_tt_split_validated(2_460_310.5, 0.5, :strict) end,
       fn v -> EOP.time_scales_from_tt_split_validated(2_460_310.5, v, :strict) end},
      {"Time.time_scales_from_tt_split (jd_whole)", frame_err,
       fn -> Time.time_scales_from_tt_split(2_460_310.5, 0.5) end, fn v -> Time.time_scales_from_tt_split(v, 0.5) end},
      {"Time.time_scales_from_tt_split_validated (tt_fraction)", frame_err,
       fn -> Time.time_scales_from_tt_split_validated(2_460_310.5, 0.5, :strict) end,
       fn v -> Time.time_scales_from_tt_split_validated(2_460_310.5, v, :strict) end},
      {"Iso8601.format_fixed (digits)", iso_err, fn -> Iso8601.format_fixed(utc_inst, 3) end,
       fn v -> Iso8601.format_fixed(utc_inst, v) end},
      {"Iso8601.format (precision digits)", iso_err, fn -> Iso8601.format(utc_inst, precision: {:fixed, 3}) end,
       fn v -> Iso8601.format(utc_inst, precision: {:fixed, v}) end},
      {"GpsCoord.seconds_new (whole_s)", tm_err, fn -> GpsCoord.seconds_new(:gps, 100, 0.5) end,
       fn v -> GpsCoord.seconds_new(:gps, v, 0.5) end},
      {"GpsCoord.seconds_new (frac_s)", tm_err, fn -> GpsCoord.seconds_new(:gps, 100, 0.5) end,
       fn v -> GpsCoord.seconds_new(:gps, 100, v) end},
      {"GpsCoord.seconds_from_float (seconds)", tm_err, fn -> GpsCoord.seconds_from_float(:gps, 100.5) end,
       fn v -> GpsCoord.seconds_from_float(:gps, v) end},
      {"GpsCoord.seconds_to_float (whole_s)", tm_err, fn -> GpsCoord.seconds_to_float(gps_sec) end,
       fn v -> GpsCoord.seconds_to_float(%{gps_sec | whole_s: v}) end},
      {"GpsCoord.seconds_to_instant (frac_s)", tm_err, fn -> GpsCoord.seconds_to_instant(gps_sec) end,
       fn v -> GpsCoord.seconds_to_instant(%{gps_sec | frac_s: v}) end},
      {"GpsCoord.instant_from_gps_coord_seconds (seconds)", tm_err,
       fn -> GpsCoord.instant_from_gps_coord_seconds(:gps, 100.5) end,
       fn v -> GpsCoord.instant_from_gps_coord_seconds(:gps, v) end},
      {"GpsCoord.days_new (days)", tm_err, fn -> GpsCoord.days_new(:gps, 100, 0.5) end,
       fn v -> GpsCoord.days_new(:gps, v, 0.5) end},
      {"GpsCoord.days_to_float (fraction)", tm_err, fn -> GpsCoord.days_to_float(gps_days) end,
       fn v -> GpsCoord.days_to_float(%{gps_days | fraction: v}) end},
      {"GpsCoord.days_to_instant (days)", tm_err, fn -> GpsCoord.days_to_instant(gps_days) end,
       fn v -> GpsCoord.days_to_instant(%{gps_days | days: v}) end},
      {"GpsCoord.mjd_split_new (mjd_whole)", tm_err, fn -> GpsCoord.mjd_split_new(:tt, 60_000.0, 0.5) end,
       fn v -> GpsCoord.mjd_split_new(:tt, v, 0.5) end},
      {"GpsCoord.mjd_split_to_mjd (fraction)", tm_err, fn -> GpsCoord.mjd_split_to_mjd(mjd_split) end,
       fn v -> GpsCoord.mjd_split_to_mjd(%{mjd_split | fraction: v}) end},
      {"GpsCoord.mjd_split_to_instant (mjd_whole)", tm_err, fn -> GpsCoord.mjd_split_to_instant(mjd_split) end,
       fn v -> GpsCoord.mjd_split_to_instant(%{mjd_split | mjd_whole: v}) end},
      {"Ccsds.cds_p_field_from_byte (byte)", ccsds_err, fn -> Ccsds.cds_p_field_from_byte(0x40) end,
       fn v -> Ccsds.cds_p_field_from_byte(v) end},
      {"Ccsds.cds_new (days)", ccsds_err, fn -> Ccsds.cds_new(:standard_1958, :bits_16, 24_000, 1000, :none) end,
       fn v -> Ccsds.cds_new(:standard_1958, :bits_16, v, 1000, :none) end},
      {"Ccsds.cds_from_instant (agency mjd)", ccsds_err,
       fn -> Ccsds.cds_from_instant(utc_inst, epoch: {:agency, 36_204}) end,
       fn v -> Ccsds.cds_from_instant(utc_inst, epoch: {:agency, v}) end},
      {"Ccsds.decode_cds (implicit_p_field)", ccsds_err, fn -> Ccsds.decode_cds(cds_bytes) end,
       fn v -> Ccsds.decode_cds(cds_bytes, implicit_p_field: v) end},
      {"Ccsds.cuc_p_field_new (coarse_octets)", ccsds_err, fn -> Ccsds.cuc_p_field_new(false, 4, 2) end,
       fn v -> Ccsds.cuc_p_field_new(false, v, 2) end},
      {"Ccsds.cuc_new (coarse_seconds)", ccsds_err, fn -> Ccsds.cuc_new(:standard_1958_tai, 4, 2, 1000, 0) end,
       fn v -> Ccsds.cuc_new(:standard_1958_tai, 4, 2, v, 0) end},
      {"Ccsds.cuc_from_instant (fine_octets)", ccsds_err, fn -> Ccsds.cuc_from_instant(tai_inst, fine_octets: 2) end,
       fn v -> Ccsds.cuc_from_instant(tai_inst, fine_octets: v) end},
      {"Observables.predict_with_media (carrier_hz)", any_error,
       fn -> Observables.predict_with_media(ctx.sp3, "G21", rx, sp3_ep) end,
       fn v -> Observables.predict_with_media(ctx.sp3, "G21", rx, sp3_ep, carrier_hz: v) end},
      {"Observables.predict_with_media_detailed (tropo pressure)", any_error,
       fn -> Observables.predict_with_media_detailed(ctx.sp3, "G21", rx, sp3_ep, troposphere: met) end,
       fn v ->
         Observables.predict_with_media_detailed(ctx.sp3, "G21", rx, sp3_ep, troposphere: %{met | pressure_hpa: v})
       end},
      {"Observables.predict_batch_with_media (klobuchar alpha)", any_error,
       fn ->
         Observables.predict_batch_with_media(ctx.sp3, [{"G21", rx, sp3_ep}],
           carrier_hz: 1_575.42e6,
           ionosphere: {:klobuchar, {1.0e-8, 0.0, 0.0, 0.0}, {1.0e5, 0.0, 0.0, 0.0}}
         )
       end,
       fn v ->
         Observables.predict_batch_with_media(ctx.sp3, [{"G21", rx, sp3_ep}],
           carrier_hz: 1_575.42e6,
           ionosphere: {:klobuchar, {v, 0.0, 0.0, 0.0}, {1.0e5, 0.0, 0.0, 0.0}}
         )
       end},
      {"Observables.predict_batch_with_media_detailed (nequick ai0)", any_error,
       fn ->
         Observables.predict_batch_with_media_detailed(ctx.sp3, [{"G21", rx, sp3_ep}],
           carrier_hz: 1_575.42e6,
           ionosphere: {:galileo_nequick_g, 120.0, 0.4, 0.01}
         )
       end,
       fn v ->
         Observables.predict_batch_with_media_detailed(ctx.sp3, [{"G21", rx, sp3_ep}],
           carrier_hz: 1_575.42e6,
           ionosphere: {:galileo_nequick_g, v, 0.4, 0.01}
         )
       end},
      {"MmapTerrain.from_dted_tile_list (tile lat)", any_error,
       fn -> MmapTerrain.from_dted_tile_list([DtedTileListEntry.new(TerrainTileId.new(36, -106), dt2_path)]) end,
       fn v ->
         MmapTerrain.from_dted_tile_list([
           %DtedTileListEntry{tile_id: %TerrainTileId{lat_index: v, lon_index: -106}, path: dt2_path}
         ])
       end},
      {"Troposphere.zwd_zenith_wet_delay (height_m)", any_error, fn -> Troposphere.zwd_zenith_wet_delay(1000.0) end,
       fn v -> Troposphere.zwd_zenith_wet_delay(v) end},
      {"Troposphere.zwd_zenith_wet_delay_detailed (scale_height)", any_error,
       fn -> Troposphere.zwd_zenith_wet_delay_detailed(1000.0) end,
       fn v -> Troposphere.zwd_zenith_wet_delay_detailed(1000.0, wet_scale_height_m: v) end},
      {"Troposphere.zwd_slant_delay_xyz (day_of_year)", any_error,
       fn -> Troposphere.zwd_slant_delay_xyz({15_000_000.0, 10_000_000.0, 18_000_000.0}, rx, 176) end,
       fn v -> Troposphere.zwd_slant_delay_xyz({15_000_000.0, 10_000_000.0, 18_000_000.0}, rx, v) end},
      {"Troposphere.zwd_slant_delay_xyz_detailed (sat x)", any_error,
       fn -> Troposphere.zwd_slant_delay_xyz_detailed({15_000_000.0, 10_000_000.0, 18_000_000.0}, rx, 176) end,
       fn v -> Troposphere.zwd_slant_delay_xyz_detailed({v, 10_000_000.0, 18_000_000.0}, rx, 176) end}
    ]

    bf_err = &match?(%BodyFrameError{}, &1)
    pck_err = &match?(%PckError{}, &1)
    {:ok, bf_pck} = BinaryPck.load(Path.join(@fixtures, "body_frames/moon_pa_de440_excerpt.bpc"))
    {:ok, bf_pool} = BinaryPckKernels.push(BinaryPckKernels.new(), bf_pck)
    {:ok, mars_frame} = BodyFixedFrame.iau(:mars)
    {:ok, mars_ell} = BodyEllipsoid.from_iau_body(:mars)

    cases =
      cases ++
        [
          {"BodyFrames.iau_body_from_naif_id", bf_err, fn -> BodyFrames.iau_body_from_naif_id(499) end,
           fn v -> BodyFrames.iau_body_from_naif_id(v) end},
          {"BodyFrames.iau_orientation_angles", bf_err, fn -> BodyFrames.iau_orientation_angles(:mars, 0.0) end,
           fn v -> BodyFrames.iau_orientation_angles(:mars, v) end},
          {"BodyFrames.iau_orientation", bf_err, fn -> BodyFrames.iau_orientation(:mars, 0.0) end,
           fn v -> BodyFrames.iau_orientation(:mars, v) end},
          {"BodyFrames.iau_orientation_by_naif_id", bf_err, fn -> BodyFrames.iau_orientation_by_naif_id(499, 0.0) end,
           fn v -> BodyFrames.iau_orientation_by_naif_id(v, 0.0) end},
          {"BodyFixedFrame.pck_frame", bf_err, fn -> BodyFixedFrame.pck_frame(31_008, 301) end,
           fn v -> BodyFixedFrame.pck_frame(v, 301) end},
          {"BodyFixedPositionKm.new", bf_err, fn -> BodyFixedPositionKm.new(mars_frame, {3396.19, 0.0, 0.0}) end,
           fn v -> BodyFixedPositionKm.new(mars_frame, {v, 0.0, 0.0}) end},
          {"BodyFixedStateKm.new", bf_err,
           fn -> BodyFixedStateKm.new(mars_frame, {3396.19, 0.0, 0.0}, {0.0, 1.0, 0.0}) end,
           fn v -> BodyFixedStateKm.new(mars_frame, {3396.19, 0.0, 0.0}, {v, 1.0, 0.0}) end},
          {"BodyInertialPositionKm.new", bf_err, fn -> BodyInertialPositionKm.new(499, {3396.19, 0.0, 0.0}) end,
           fn v -> BodyInertialPositionKm.new(v, {3396.19, 0.0, 0.0}) end},
          {"BodyInertialStateKm.new", bf_err,
           fn -> BodyInertialStateKm.new(499, {3396.19, 0.0, 0.0}, {0.0, 1.0, 0.0}) end,
           fn v -> BodyInertialStateKm.new(499, {3396.19, 0.0, 0.0}, {v, 1.0, 0.0}) end},
          {"BinaryPck.raw_transform", pck_err, fn -> BinaryPck.raw_transform(bf_pck, 31_008, 755_000_000.5) end,
           fn v -> BinaryPck.raw_transform(bf_pck, 31_008, v) end},
          {"BinaryPck.orientation", pck_err, fn -> BinaryPck.orientation(bf_pck, 31_008, 301, 755_000_000.5) end,
           fn v -> BinaryPck.orientation(bf_pck, v, 301, 755_000_000.5) end},
          {"BinaryPck.transform_from_inertial_frame", pck_err,
           fn -> BinaryPck.transform_from_inertial_frame(bf_pck, 31_008, 1, 755_000_000.5) end,
           fn v -> BinaryPck.transform_from_inertial_frame(bf_pck, 31_008, v, 755_000_000.5) end},
          {"BinaryPckKernels.orientation", pck_err,
           fn -> BinaryPckKernels.orientation(bf_pool, 31_008, 301, 755_000_000.5) end,
           fn v -> BinaryPckKernels.orientation(bf_pool, 31_008, 301, v) end},
          {"BodyFrames.moon_pa_orientation_from_pck", pck_err,
           fn -> BodyFrames.moon_pa_orientation_from_pck(bf_pck, :de440, 755_000_000.5) end,
           fn v -> BodyFrames.moon_pa_orientation_from_pck(bf_pck, :de440, v) end},
          {"BodyFrames.moon_me_orientation_from_kernels", pck_err,
           fn -> BodyFrames.moon_me_orientation_from_kernels(bf_pool, :de440, 755_000_000.5) end,
           fn v -> BodyFrames.moon_me_orientation_from_kernels(bf_pool, :de440, v) end},
          {"BodyEllipsoid.triaxial", bf_err, fn -> BodyEllipsoid.triaxial(13.0, 11.4, 9.1) end,
           fn v -> BodyEllipsoid.triaxial(v, 11.4, 9.1) end},
          {"BodyEllipsoid.sphere", bf_err, fn -> BodyEllipsoid.sphere(1737.4) end, fn v -> BodyEllipsoid.sphere(v) end},
          {"BodyEllipsoid.oblate", bf_err, fn -> BodyEllipsoid.oblate(3396.19, 3376.2) end,
           fn v -> BodyEllipsoid.oblate(3396.19, v) end},
          {"BodyEllipsoid.from_flattening", bf_err, fn -> BodyEllipsoid.from_flattening(6378.137, 0.003) end,
           fn v -> BodyEllipsoid.from_flattening(6378.137, v) end},
          {"BodyEllipsoid.surface_normal", bf_err,
           fn -> BodyEllipsoid.surface_normal(mars_ell, {3396.19, 0.0, 0.0}) end,
           fn v -> BodyEllipsoid.surface_normal(mars_ell, {v, 0.0, 0.0}) end},
          {"BodyEllipsoid.nearest_point", bf_err, fn -> BodyEllipsoid.nearest_point(mars_ell, {4000.0, 0.0, 0.0}) end,
           fn v -> BodyEllipsoid.nearest_point(mars_ell, {v, 0.0, 0.0}) end},
          {"BodyEllipsoid.surface_point_at_direction", bf_err,
           fn -> BodyEllipsoid.surface_point_at_direction(mars_ell, {4000.0, 0.0, 0.0}) end,
           fn v -> BodyEllipsoid.surface_point_at_direction(mars_ell, {v, 0.0, 0.0}) end},
          {"BodyEllipsoid.surface_intercept", bf_err,
           fn -> BodyEllipsoid.surface_intercept(mars_ell, {5000.0, 0.0, 0.0}, {-1.0, 0.0, 0.0}) end,
           fn v -> BodyEllipsoid.surface_intercept(mars_ell, {v, 0.0, 0.0}, {-1.0, 0.0, 0.0}) end},
          {"PlanetocentricPosition.from_radians", bf_err,
           fn -> PlanetocentricPosition.from_radians(0.1, 0.2, 3400.0) end,
           fn v -> PlanetocentricPosition.from_radians(0.1, 0.2, v) end},
          {"PlanetocentricPosition.from_degrees", bf_err,
           fn -> PlanetocentricPosition.from_degrees(10.0, 20.0, 3400.0) end,
           fn v -> PlanetocentricPosition.from_degrees(10.0, v, 3400.0) end},
          {"BodyFrames.planetocentric_surface_to_body_fixed", bf_err,
           fn -> BodyFrames.planetocentric_surface_to_body_fixed(mars_frame, mars_ell, 0.1, 0.2) end,
           fn v -> BodyFrames.planetocentric_surface_to_body_fixed(mars_frame, mars_ell, v, 0.2) end},
          {"PlanetographicPosition.from_radians", bf_err,
           fn -> PlanetographicPosition.from_radians(0.1, 0.2, 1.0, :west) end,
           fn v -> PlanetographicPosition.from_radians(0.1, v, 1.0, :west) end},
          {"PlanetographicPosition.from_degrees", bf_err,
           fn -> PlanetographicPosition.from_degrees(10.0, 20.0, 1.0, :east) end,
           fn v -> PlanetographicPosition.from_degrees(10.0, v, 1.0, :east) end},
          {"GroupDelays.try_beidou_code_delay_m", any_error,
           fn -> GroupDelays.try_beidou_code_delay_m(%GroupDelays{beidou_tgd1_s: 1.0e-8}, :b1i) end,
           fn v -> GroupDelays.try_beidou_code_delay_m(%GroupDelays{beidou_tgd1_s: v}, :b1i) end},
          {"BeidouSatelliteType.from_code", any_error, fn -> BeidouSatelliteType.from_code(3) end,
           fn v -> BeidouSatelliteType.from_code(v) end},
          {"ModernBroadcastRecord.evaluate", any_error,
           fn ->
             {:ok, [rec | _]} =
               Broadcast.parse_rinex_modern_records(File.read!(Path.join(@fixtures, "rinex_nav_modern/beidou.rnx")))

             ModernBroadcastRecord.evaluate(rec, 0.0, 0.0)
           end,
           fn v ->
             {:ok, [rec | _]} =
               Broadcast.parse_rinex_modern_records(File.read!(Path.join(@fixtures, "rinex_nav_modern/beidou.rnx")))

             ModernBroadcastRecord.evaluate(rec, v, 0.0)
           end},
          {"Broadcast.select_modern_record_at", any_error,
           fn -> Broadcast.select_modern_record_at(ctx.nav, "C19", 0.0) end,
           fn v -> Broadcast.select_modern_record_at(ctx.nav, "C19", v) end},
          {"Broadcast.select_modern_by_issue_at (issue)", any_error,
           fn -> Broadcast.select_modern_by_issue_at(ctx.nav, "C19", :beidou_cnav1, 0, 0.0) end,
           fn v -> Broadcast.select_modern_by_issue_at(ctx.nav, "C19", :beidou_cnav1, v, 0.0) end},
          {"Broadcast.select_modern_by_issue_at (epoch)", any_error,
           fn -> Broadcast.select_modern_by_issue_at(ctx.nav, "C19", :beidou_cnav1, 0, 0.0) end,
           fn v -> Broadcast.select_modern_by_issue_at(ctx.nav, "C19", :beidou_cnav1, 0, v) end}
        ]

    for {label, check_err, valid_fn, probe_fn} <- cases do
      assert {:ok, _} = valid_fn.(), "#{label} valid call failed"

      for probe <- @probes do
        assert_no_exception_and_typed(probe_fn, check_err, label, probe)
      end
    end

    # DGNSS.apply/2 numeric probes
    assert {[{"G01", 99.0}], []} = DGNSS.apply([{"G01", 100.0}], %{"G01" => 1.0})

    for probe <- [:nan, :infinity, 1 <<< 1024] do
      assert {:error, :invalid_input} = DGNSS.apply([{"G01", probe}], %{"G01" => 1.0})
      assert {:error, :invalid_input} = DGNSS.apply([{"G01", 100.0}], %{"G01" => probe})
    end
  end

  test "Numbers.finite_float_list refuses improper lists without raising" do
    assert {:ok, [1.0, 2.0]} == Numbers.finite_float_list([1, 2.0])
    assert {:error, :not_a_number} == Numbers.finite_float_list([1.0 | :tail])
    assert {:error, :bad_list} == Numbers.finite_float_list([1.0 | :tail], on_error: fn _ -> :bad_list end)
  end
end

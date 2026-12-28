defmodule Sidereon.ValidationTerms47Test do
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
    BodyFrameError,
    BodyObserveError,
    BodyOrientation,
    BodySurfaceObserver,
    IauOrientationAngles,
    IlluminationAngles,
    PckError,
    PckTransform,
    PlanetocentricPosition,
    PlanetographicPosition
  }

  alias Sidereon.{
    Conjunction,
    Constellation,
    Coordinates,
    EOP,
    Ephemeris,
    ExactPass,
    FrameCatalog,
    Geodesic,
    Geoid,
    Iau2006Rotation,
    Passes
  }

  alias Sidereon.Geodesic.{GeodesicEllipsoid, GeodesicError, GeodesicPolygon}
  alias Sidereon.Geoid.{GeoidGridSpec, GeoidLookupError, GeoidReference, GridError}

  alias Sidereon.GNSS.{
    Almanac,
    Broadcast,
    Data,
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
  alias Sidereon.GNSS.Broadcast.{BeidouSatelliteType, GroupDelays, ModernBroadcastRecord, ModernNavMessage}
  alias Sidereon.GNSS.IgsErp.ErpError
  alias Sidereon.GNSS.SBAS.IonoGrid
  alias Sidereon.GNSS.Time.{Ccsds, GpsCoord, Iso8601, RtklibEpoch, TimeModelError}
  alias Sidereon.{Iers2010EarthOrientationProvider, PolarMotionSeriesEarthOrientationProvider}
  alias Sidereon.Iers2010EarthOrientationProvider.FrameTransformError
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
  alias Sidereon.Validation.Terms

  @fixtures Path.expand("fixtures", __DIR__)

  @iss_l1 "1 25544U 98067A   24001.50000000  .00016717  00000-0  10270-3 0  9009"
  @iss_l2 "2 25544  51.6416 247.4627 0006703 130.5360 325.0288 15.72125391563537"

  setup_all do
    nav = Broadcast.load!(Path.join(@fixtures, "nav/ESBC00DNK_R_20201770000_01D_MN.rnx"))
    sp3 = SP3.load!(Path.join(@fixtures, "sp3/GRG0MGXFIN_20201760000_01D_15M_ORB.SP3"))
    {:ok, ionex} = Ionosphere.parse_ionex(File.read!(Path.join(@fixtures, "synthetic_2map_7x7.20i")))
    {:ok, rtk_epoch} = RtklibEpoch.from_civil(2020, 6, 25, 0, 0, 0.0)
    {:ok, ionex_rtk_epoch} = RtklibEpoch.from_civil(2020, 6, 24, 1, 0, 0.0)
    {:ok, tle} = Sidereon.parse_tle(@iss_l1, @iss_l2)
    constellation = Constellation.from_tles("terms-test", [tle])
    dted_dir = Path.join(@fixtures, "dted/tiles")
    {:ok, grid} = IonoGrid.new([{40.0, -100.0, 1.5, 0.25, 0.0}], 1)
    {:ok, finals} = EOP.parse_finals2000a(File.read!(Path.join(@fixtures, "eop/finals2000A_daily_excerpt.txt")))
    {:ok, c04} = EOP.parse_eop_20_c04(File.read!(Path.join(@fixtures, "eop/eopc04_20_excerpt.txt")))
    {:ok, leap_file} = EOP.parse_leap_seconds_list(File.read!(Path.join(@fixtures, "eop/iers_leap-seconds.list")))
    {:ok, leaps} = EOP.leap_second_to_entries(leap_file)
    {:ok, ut1s} = EOP.finals_to_ut1_entries(finals)
    {:ok, tables} = EOP.time_tables_new(leaps, ut1s)
    {:ok, pm_samples} = EOP.finals_to_polar_motion_samples(finals, leap_file)
    {:ok, pm_prov} = PolarMotionSeriesEarthOrientationProvider.new(pm_samples)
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

    %{
      nav: nav,
      sp3: sp3,
      ionex: ionex,
      rtk_epoch: rtk_epoch,
      ionex_rtk_epoch: ionex_rtk_epoch,
      tle: tle,
      constellation: constellation,
      dted_dir: dted_dir,
      grid: grid,
      finals: finals,
      c04: c04,
      leap_file: leap_file,
      leaps: leaps,
      tables: tables,
      pm_prov: pm_prov,
      sem_bytes: sem_bytes,
      yuma_bytes: yuma_bytes,
      almanac: almanac,
      rec: rec,
      erp: erp,
      dted: dted,
      mask: mask,
      geoid_grid: geoid_grid
    }
  end

  test "unknown modes, scales, forms, structs, and malformed instants return typed errors instead of raising", ctx do
    dt = ~U[2024-01-01 12:00:00Z]
    bad_struct = %URI{}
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
    obs = [{"G01", 21_000_000.0}]
    dops = [{"G01", 100.0, 1_575_420_000.0}]

    frame_err = &match?(%FrameTransformError{kind: :invalid_input}, &1)

    validity_err =
      &match?(
        %FrameTransformError{
          kind: :invalid_input,
          detail: %{field: "validity", reason: "must be :strict or :permissive"}
        },
        &1
      )

    covered_dt = ~U[2026-11-01 12:00:00Z]
    station = %{latitude: 40.0, longitude: -105.0, altitude_m: 0.0}
    eop_err = &match?(%EOP.EopFileError{}, &1)
    alm_err = &match?(%AlmanacError{}, &1)
    erp_err = &match?(%ErpError{}, &1)
    grid_err = &match?(%GridError{}, &1)
    lookup_err = &match?(%GeoidLookupError{}, &1)
    horizon_err = &match?(%HorizonMaskError{kind: :invalid_input}, &1)
    geod_err = &match?(%GeodesicError{}, &1)
    analytic_err = &match?(%AnalyticPropagationError{}, &1)
    any_error = fn _ -> true end

    table = [
      # Validity atoms
      {"EOP.time_scales_from_utc_with_tables (validity)", validity_err,
       fn -> EOP.time_scales_from_utc_with_tables(ctx.tables, 2026, 11, 1, 12, 0, 0.0, :bad) end},
      {"EOP.time_scales_from_scale_validated_with_tables (scale)", frame_err,
       fn -> EOP.time_scales_from_scale_validated_with_tables(ctx.tables, 123, 2026, 11, 1, 12, 0, 0.0, :strict) end},
      {"EOP.greenwich_mean_sidereal_time_radians (validity)", validity_err,
       fn -> EOP.greenwich_mean_sidereal_time_radians(ctx.tables, covered_dt, :bad) end},
      {"EOP.gcrs_to_itrs_matrix (validity)", validity_err,
       fn -> EOP.gcrs_to_itrs_matrix(ctx.tables, covered_dt, :bad) end},
      {"Coordinates.teme_to_gcrs_with_tables (validity)", validity_err,
       fn ->
         Coordinates.teme_to_gcrs_with_tables(
           %{position: {7000.0, 0.0, 0.0}, velocity: {0.0, 7.5, 0.0}},
           covered_dt,
           ctx.tables,
           :bad
         )
       end},
      {"Coordinates.gcrs_to_itrs_with_tables (validity)", validity_err,
       fn -> Coordinates.gcrs_to_itrs_with_tables(%{position: {7000.0, 0.0, 0.0}}, covered_dt, ctx.tables, :bad) end},
      {"Coordinates.itrs_to_gcrs_with_tables (validity)", validity_err,
       fn -> Coordinates.itrs_to_gcrs_with_tables({7000.0, 0.0, 0.0}, covered_dt, ctx.tables, :bad) end},
      {"Coordinates.to_topocentric_with_tables (validity)", validity_err,
       fn ->
         Coordinates.to_topocentric_with_tables(
           %{position: {7000.0, 0.0, 0.0}},
           covered_dt,
           station,
           ctx.tables,
           :bad
         )
       end},
      {"PolarMotionSeriesEarthOrientationProvider.with_validity (validity)", validity_err,
       fn -> PolarMotionSeriesEarthOrientationProvider.with_validity(ctx.pm_prov, :bad) end},
      # Wrong structs across EOP, Coordinates, Providers
      {"EOP.finals_rows (struct)", eop_err, fn -> EOP.finals_rows(bad_struct) end},
      {"EOP.c04_rows (struct)", eop_err, fn -> EOP.c04_rows(bad_struct) end},
      {"EOP.leap_second_to_entries (struct)", eop_err, fn -> EOP.leap_second_to_entries(bad_struct) end},
      {"EOP.greenwich_mean_sidereal_time_radians (struct)", frame_err,
       fn -> EOP.greenwich_mean_sidereal_time_radians(bad_struct, dt) end},
      {"EOP.gcrs_to_itrs_matrix (datetime)", frame_err, fn -> EOP.gcrs_to_itrs_matrix(ctx.tables, :bad_datetime) end},
      {"Coordinates.teme_to_gcrs_with_tables (struct)", frame_err,
       fn ->
         Coordinates.teme_to_gcrs_with_tables(
           %{position: {7000.0, 0.0, 0.0}, velocity: {0.0, 7.5, 0.0}},
           dt,
           bad_struct
         )
       end},
      {"PolarMotionSeriesEarthOrientationProvider.with_validity (struct)", frame_err,
       fn -> PolarMotionSeriesEarthOrientationProvider.with_validity(bad_struct, :strict) end},
      {"Iau2006Rotation.from_utc_with_leap_seconds (struct)", frame_err,
       fn -> Iau2006Rotation.from_utc_with_leap_seconds({2_460_310.0, 0.5}, bad_struct, bad_struct, ctx.leaps) end},
      {"Iers2010EarthOrientationProvider.new_with_leap_seconds (struct)", frame_err,
       fn -> Iers2010EarthOrientationProvider.new_with_leap_seconds([bad_struct], ctx.leaps) end},
      # Almanac & IgsErp malformed scales, instants, structs, policies
      {"Almanac.parse_sem (integer scale)", alm_err,
       fn -> Almanac.parse_sem(ctx.sem_bytes, {:julian_date, 123, 2_460_000.0, 0.0}) end},
      {"Almanac.parse_yuma (unknown scale)", alm_err,
       fn -> Almanac.parse_yuma(ctx.yuma_bytes, {:julian_date, :bad_scale, 2_460_000.0, 0.0}) end},
      {"Almanac.parse_sem (nanos huge int)", alm_err,
       fn -> Almanac.parse_sem(ctx.sem_bytes, {:nanos, :gps, 1 <<< 200}) end},
      {"Almanac.parse_sem (utc_civil huge year)", alm_err,
       fn -> Almanac.parse_sem(ctx.sem_bytes, {:utc_civil, 1 <<< 100, 1, 1, 0, 0, 0.0}) end},
      {"Almanac.parse_sem (non-binary bytes)", alm_err, fn -> Almanac.parse_sem(123, dt) end},
      {"Almanac.to_yuma (wrong struct)", alm_err, fn -> Almanac.to_yuma(bad_struct) end},
      {"Almanac.to_sem (wrong struct)", alm_err, fn -> Almanac.to_sem(bad_struct, "T") end},
      {"Almanac.to_sem (bad format)", alm_err, fn -> Almanac.to_sem(%{ctx.almanac | format: :bogus}, "T") end},
      {"Almanac.health_status (wrong struct)", alm_err, fn -> Almanac.health_status(bad_struct) end},
      {"Almanac.toa_instant (wrong struct)", alm_err, fn -> Almanac.toa_instant(bad_struct) end},
      {"Almanac.satellite_state_at (integer scale)", alm_err,
       fn -> Almanac.satellite_state_at(ctx.rec, {:julian_date, 123, 2_460_000.0, 0.0}) end},
      {"Almanac.position_ecef_at (wrong struct)", alm_err, fn -> Almanac.position_ecef_at(bad_struct, dt) end},
      {"IgsErp.parse (non-binary)", erp_err, fn -> IgsErp.parse(123) end},
      {"IgsErp.restore_zonal_tides (wrong struct)", erp_err, fn -> IgsErp.restore_zonal_tides(bad_struct) end},
      {"IgsErp.evaluate (integer scale)", erp_err,
       fn -> IgsErp.evaluate(ctx.erp, {:julian_date, 123, 2_460_000.0, 0.0}) end},
      {"IgsErp.evaluate_with_options (bad policy)", erp_err,
       fn -> IgsErp.evaluate_with_options(ctx.erp, dt, zonal_tide_policy: :bad) end},
      {"IgsErp.to_iers2010_eop_samples (bad policy)", erp_err, fn -> IgsErp.to_iers2010_eop_samples(ctx.erp, :bad) end},
      {"IgsErp.to_iers2010_provider (bad policy)", erp_err, fn -> IgsErp.to_iers2010_provider(ctx.erp, "bad") end},
      {"IgsErp.to_polar_motion_samples (wrong struct)", erp_err, fn -> IgsErp.to_polar_motion_samples(bad_struct) end},
      # Geoid modes, units, frames, structs
      {"Geoid.from_proj_gtx (non-binary)", grid_err, fn -> Geoid.from_proj_gtx(123) end},
      {"Geoid.from_proj_gtx_with_unit (bad unit)", grid_err, fn -> Geoid.from_proj_gtx_with_unit(<<>>, :furlongs) end},
      {"Geoid.from_ngs_bin_with_reference (wrong struct)", grid_err,
       fn -> Geoid.from_ngs_bin_with_reference(<<>>, bad_struct) end},
      {"Geoid.from_isg (non-binary)", grid_err, fn -> Geoid.from_isg(123) end},
      {"Geoid.from_samples (wrong struct)", grid_err, fn -> Geoid.from_samples(bad_struct, []) end},
      {"Geoid.from_samples (bad registration)", grid_err,
       fn ->
         Geoid.from_samples(%{GeoidGridSpec.new(0.0, 0.0, 1.0, 1.0, 2, 2) | registration: :bad}, [1.0, 2.0, 3.0, 4.0])
       end},
      {"Geoid.grid_with_reference (wrong struct)", any_error,
       fn -> Geoid.grid_with_reference(ctx.geoid_grid, bad_struct) end},
      {"Geoid.grid_check_frame_compatibility (bad frame)", lookup_err,
       fn -> Geoid.grid_check_frame_compatibility(ctx.geoid_grid, :bad_frame) end},
      {"Geoid.grid_undulation_checked_deg (bad method)", lookup_err,
       fn -> Geoid.grid_undulation_checked_deg(ctx.geoid_grid, 40.5, -104.5, :bad_method) end},
      {"Geoid.grid_undulation_checked_rad (non-atom method)", lookup_err,
       fn -> Geoid.grid_undulation_checked_rad(ctx.geoid_grid, 0.707, -1.824, 123) end},
      {"Geoid.grid_undulation_or_gap_deg (bad method)", lookup_err,
       fn -> Geoid.grid_undulation_or_gap_deg(ctx.geoid_grid, 40.5, -104.5, :bad_method) end},
      {"Geoid.grid_orthometric_height_checked_deg (bad frame)", lookup_err,
       fn -> Geoid.grid_orthometric_height_checked_deg(ctx.geoid_grid, 100.0, 40.5, -104.5, :bad_frame, :bilinear) end},
      {"Geoid.grid_ellipsoidal_height_or_gap_rad (bad method)", lookup_err,
       fn -> Geoid.grid_ellipsoidal_height_or_gap_rad(ctx.geoid_grid, 100.0, 0.707, -1.824, :wgs84, "bad") end},
      # TerrainHorizon
      {"TerrainHorizon.compute (bad terrain)", horizon_err,
       fn -> TerrainHorizon.compute(bad_struct, HorizonStation.terrain_surface_deg(36.5, -106.5)) end},
      {"TerrainHorizon.compute (bad station)", horizon_err, fn -> TerrainHorizon.compute(ctx.dted, :bad_station) end},
      {"TerrainHorizon.compute (bad interpolation)", horizon_err,
       fn ->
         TerrainHorizon.compute(ctx.dted, HorizonStation.terrain_surface_deg(36.5, -106.5), interpolation: :bad)
       end},
      {"TerrainHorizon.compute (bad coverage)", horizon_err,
       fn -> TerrainHorizon.compute(ctx.dted, HorizonStation.terrain_surface_deg(36.5, -106.5), coverage: :bad) end},
      {"TerrainHorizon.sector_at_azimuth_deg (wrong struct)", horizon_err,
       fn -> TerrainHorizon.sector_at_azimuth_deg(bad_struct, 0.0) end},
      {"TerrainHorizon.verdict_deg (wrong struct)", horizon_err,
       fn -> TerrainHorizon.verdict_deg(bad_struct, 0.0, 5.0) end},
      {"TerrainHorizon.verdict_for_target (bad target)", horizon_err,
       fn -> TerrainHorizon.verdict_for_target(ctx.mask, :bad_target) end},
      # Geodesic
      {"GeodesicEllipsoid.direct (wrong struct)", geod_err,
       fn -> GeodesicEllipsoid.direct(bad_struct, 0.0, 0.0, 45.0, 1000.0) end},
      {"GeodesicEllipsoid.inverse (wrong struct)", geod_err,
       fn -> GeodesicEllipsoid.inverse(bad_struct, 0.0, 0.0, 1.0, 1.0) end},
      {"GeodesicEllipsoid.polygon_area_perimeter (wrong struct)", geod_err,
       fn -> GeodesicEllipsoid.polygon_area_perimeter(bad_struct, [{0.0, 0.0}]) end},
      {"GeodesicPolygon.add_point (wrong struct)", geod_err, fn -> GeodesicPolygon.add_point(bad_struct, 0.0, 0.0) end},
      {"GeodesicPolygon.compute (wrong struct)", geod_err, fn -> GeodesicPolygon.compute(bad_struct) end},
      {"Geodesic.polygon_area_perimeter (non-list)", geod_err, fn -> Geodesic.polygon_area_perimeter(:bad) end},
      # FrameCatalog
      {"FrameCatalog.plate_velocity (bad plate)", any_error,
       fn -> FrameCatalog.plate_velocity({6_378_137.0, 0.0, 0.0}, :atlantis, :itrf2020_pmm) end},
      {"FrameCatalog.plate_velocity (bad model)", any_error,
       fn -> FrameCatalog.plate_velocity({6_378_137.0, 0.0, 0.0}, :eurasia, :bad_model) end},
      {"FrameCatalog.transform_between_epochs (bad frame)", any_error,
       fn ->
         FrameCatalog.transform_between_epochs(
           {6_378_137.0, 0.0, 0.0},
           %{},
           2020.0,
           :itrf2014,
           2025.0,
           :eurasia,
           :itrf2020_pmm
         )
       end},
      # Analytic, Astro.Almanac, Data, Broadcast, Positioning, SBAS, NMEA
      {"Analytic.eckstein_hechler_mean_elements_with_terms (bad terms)", analytic_err,
       fn -> Analytic.eckstein_hechler_mean_elements_with_terms(eh_state, eh_grav, eh_opts, :bad_terms) end},
      {"Analytic.eckstein_hechler_osculating_elements_with_terms (bad terms)", analytic_err,
       fn -> Analytic.eckstein_hechler_osculating_elements_with_terms(eh_el, eh_grav, :bad_terms) end},
      {"EcksteinHechlerPropagator.new_with_terms (bad terms)", analytic_err,
       fn -> EcksteinHechlerPropagator.new_with_terms(eh_state, eh_grav, eh_opts, :bad_terms) end},
      {"EcksteinHechlerPropagator.from_mean_elements_with_terms (bad terms)", analytic_err,
       fn -> EcksteinHechlerPropagator.from_mean_elements_with_terms(0.0, eh_el, eh_grav, :bad_terms) end},
      {"Astro.Almanac.moon_phase_deg_jd (bad scale)", any_error,
       fn -> AstroAlmanac.moon_phase_deg_jd(:bad_scale, {2_460_310.0, 0.0}) end},
      {"Astro.Almanac.moon_phase_deg_jd (bad source)", any_error,
       fn -> AstroAlmanac.moon_phase_deg_jd(:bad_source, :tt, {2_460_310.0, 0.0}) end},
      {"Data.earth_orientation_filename (non-atom map)", any_error, fn -> Data.earth_orientation_filename(%{}) end},
      {"Data.earth_orientation_archive_url (bad product)", any_error,
       fn -> Data.earth_orientation_archive_url(:bad_product) end},
      {"Data.earth_orientation_cache_relpath (non-atom)", any_error,
       fn -> Data.earth_orientation_cache_relpath(123) end},
      {"Broadcast.with_selection_policy (wrong struct)", any_error,
       fn -> Broadcast.with_selection_policy(bad_struct, :latest_usable) end},
      {"Broadcast.with_beidou_spp_signals (bad signal)", any_error,
       fn -> Broadcast.with_beidou_spp_signals(ctx.nav, :bad_sig, :b3i) end},
      {"GroupDelays.beidou_code_delay_m (wrong struct)", any_error,
       fn -> GroupDelays.beidou_code_delay_m(bad_struct, :b1i) end},
      {"GroupDelays.beidou_code_delay_m (bad signal)", any_error,
       fn -> GroupDelays.beidou_code_delay_m(%GroupDelays{}, :bad_sig) end},
      {"Positioning.solve_with_doppler (wrong struct)", any_error,
       fn -> Positioning.solve_with_doppler(bad_struct, obs, dops, dt) end},
      {"Positioning.solve_with_placement_pseudoranges (wrong struct)", any_error,
       fn -> Positioning.solve_with_placement_pseudoranges(bad_struct, obs, obs, dt) end},
      {"SBAS.IonoGrid.with_variance_model (wrong struct)", any_error,
       fn -> IonoGrid.with_variance_model(bad_struct, :do229) end},
      {"NMEA.parse_message (non-binary)", any_error, fn -> NMEA.parse_message(123) end},
      {"NMEA.parse_messages (non-binary)", any_error, fn -> NMEA.parse_messages(123) end},
      {"NMEA.write_rot (bad status)", any_error,
       fn -> NMEA.write_rot("GP", rate_of_turn_deg_min: 1.0, status: :bad_status) end}
    ]

    for {label, check_err, fun} <- table do
      result = fun.()
      assert {:error, reason} = result, "#{label} expected {:error, _}, got: #{inspect(result)}"
      assert check_err.(reason), "#{label} returned unexpected error shape: #{inspect(reason)}"
    end

    assert {:ok, %Sidereon.LookAngle{}} =
             Coordinates.to_topocentric_with_tables(
               %{position: {7000.0, 0.0, 0.0}},
               covered_dt,
               station,
               ctx.tables,
               :strict
             )

    assert FrameCatalog.TectonicPlate.from_name(123) == nil
  end

  test "4-tuple UTC datetimes refuse out-of-range seconds and microseconds instead of folding", ctx do
    station = %{latitude: 40.0, longitude: -105.0, altitude_m: 0.0}
    state = %{position: {7000.0, 0.0, 0.0}, velocity: {0.0, 7.5, 0.0}}

    bad_eop_tuples = [
      {{2026, 11, 1}, {12, 0, -1, 2_000_000}},
      {{2026, 11, 1}, {12, 0, -1, 0}},
      {{2026, 11, 1}, {12, 0, 61, 0}},
      {{2026, 11, 1}, {12, 0, 10, -500_000}},
      {{2026, 11, 1}, {12, 0, 10, 1_000_000}},
      {{2026, 11, 1}, {12, 0, 10, 1_500_000}}
    ]

    for bad_dt <- bad_eop_tuples do
      assert {:error, %FrameTransformError{kind: :invalid_input}} =
               EOP.greenwich_mean_sidereal_time_radians(ctx.tables, bad_dt)

      assert {:error, %FrameTransformError{kind: :invalid_input}} =
               EOP.gcrs_to_itrs_matrix(ctx.tables, bad_dt)

      assert {:error, %FrameTransformError{kind: :invalid_input}} =
               Coordinates.teme_to_gcrs_with_tables(state, bad_dt, ctx.tables)

      assert {:error, %FrameTransformError{kind: :invalid_input}} =
               Coordinates.gcrs_to_itrs_with_tables(%{position: {7000.0, 0.0, 0.0}}, bad_dt, ctx.tables)

      assert {:error, %FrameTransformError{kind: :invalid_input}} =
               Coordinates.itrs_to_gcrs_with_tables({7000.0, 0.0, 0.0}, bad_dt, ctx.tables)

      assert {:error, %FrameTransformError{kind: :invalid_input}} =
               Coordinates.to_topocentric_with_tables(%{position: {7000.0, 0.0, 0.0}}, bad_dt, station, ctx.tables)

      assert {:error, %{kind: :invalid_input}} =
               Sidereon.NIF.eop_gmst_radians_with_tables(ctx.tables.handle, bad_dt, :strict)
    end

    bad_gnss_tuples = [
      {{2026, 2, 1}, {0, 0, -1, 2_000_000}},
      {{2026, 2, 1}, {0, 0, -1, 0}},
      {{2026, 2, 1}, {0, 0, 61, 0}},
      {{2026, 2, 1}, {0, 0, 10, -500_000}},
      {{2026, 2, 1}, {0, 0, 10, 1_000_000}},
      {{2026, 2, 1}, {0, 0, 10, 1_500_000}}
    ]

    for bad_dt <- bad_gnss_tuples do
      assert {:error, %AlmanacError{}} = Almanac.parse_sem(ctx.sem_bytes, bad_dt)
      assert {:error, %AlmanacError{}} = Almanac.parse_yuma(ctx.yuma_bytes, bad_dt)
      assert {:error, %AlmanacError{}} = Almanac.satellite_state_at(ctx.rec, bad_dt)
      assert {:error, %AlmanacError{}} = Almanac.position_ecef_at(ctx.rec, bad_dt)
    end

    bad_erp_tuples = [
      {{2024, 2, 5}, {0, 0, -1, 2_000_000}},
      {{2024, 2, 5}, {0, 0, -1, 0}},
      {{2024, 2, 5}, {0, 0, 61, 0}},
      {{2024, 2, 5}, {0, 0, 10, -500_000}},
      {{2024, 2, 5}, {0, 0, 10, 1_000_000}},
      {{2024, 2, 5}, {0, 0, 10, 1_500_000}}
    ]

    for bad_dt <- bad_erp_tuples do
      assert {:error, %ErpError{}} = IgsErp.evaluate(ctx.erp, bad_dt)
      assert {:error, %ErpError{}} = IgsErp.evaluate_with_options(ctx.erp, bad_dt)
    end

    # Valid boundary seconds and microseconds succeed.
    assert {:ok, _} = EOP.greenwich_mean_sidereal_time_radians(ctx.tables, {{2026, 11, 1}, {12, 0, 0, 0}})
    assert {:ok, _} = EOP.greenwich_mean_sidereal_time_radians(ctx.tables, {{2026, 11, 1}, {12, 0, 59, 999_999}})

    assert {:ok, _} =
             Coordinates.gcrs_to_itrs_with_tables(
               %{position: {7000.0, 0.0, 0.0}},
               {{2026, 11, 1}, {12, 0, 59, 999_999}},
               ctx.tables
             )

    assert {:ok, _} = Almanac.parse_sem(ctx.sem_bytes, {{2026, 2, 1}, {0, 0, 59, 999_999}})
    assert {:ok, _} = IgsErp.evaluate(ctx.erp, {{2024, 2, 5}, {0, 0, 59, 999_999}})
  end

  test "exact passes, covariance, time formats, batch observables, terrain builders, and DGNSS refuse wrong structs, bad scales, bad modes, and malformed instants next to valid calls",
       ctx do
    bad_struct = %URI{}
    gs = %{latitude: 40.0, longitude: -105.0, altitude_m: 1600.0}
    win_start = ~U[2024-01-01 12:00:00Z]
    win_end = ~U[2024-01-01 13:00:00Z]
    tt_inst = {:julian_date, "TT", 2_460_310.5, 0.5}
    utc_inst = {:julian_date, "UTC", 2_460_310.5, 0.5}
    tai_inst = {:julian_date, "TAI", 2_460_310.5, 0.5}
    bad_inst = {:julian_date, 123, 2_460_310.5, 0.5}
    met = %{pressure_hpa: 1013.25, temperature_k: 288.15, relative_humidity: 0.5}
    eye3 = [[1.0, 0.0, 0.0], [0.0, 1.0, 0.0], [0.0, 0.0, 1.0]]
    rx = {4_484_127.992325785, 550_581.6865701446, 4_487_560.540900275}
    sp3_ep = ~N[2020-06-24 12:00:00]
    dt2_path = Path.join(ctx.dted_dir, "n36_w106_1arc_v3.dt2")

    {:ok, [exact_pass | _]} =
      Passes.predict_exact(ctx.tle, gs, win_start, DateTime.add(win_start, 86_400, :second))

    {:ok, iso_dt} = Iso8601.parse_datetime("2024-01-01T12:00:00Z", :utc)
    {:ok, gps_sec} = GpsCoord.seconds_new(:gps, 1_000_000, 0.25)
    {:ok, gps_days} = GpsCoord.days_new(:gps, 15_000, 0.5)
    {:ok, mjd_split} = GpsCoord.mjd_split_new(:tt, 60_310.0, 0.5)
    {:ok, cds_pf} = Ccsds.cds_p_field_new(false, :bits_16, :none)
    {:ok, cds_time} = Ccsds.cds_new(:standard_1958, :bits_16, 24_000, 1000, :none)
    {:ok, cds_bytes} = Ccsds.encode_cds(cds_time)
    {:ok, cuc_pf} = Ccsds.cuc_p_field_new(false, 4, 2)
    {:ok, cuc_pf_bytes} = Ccsds.cuc_p_field_to_bytes(cuc_pf)
    {:ok, cuc_time} = Ccsds.cuc_new(:standard_1958_tai, 4, 2, 1_000_000, 0)
    {:ok, cuc_bytes} = Ccsds.encode_cuc(cuc_time)

    any_error = fn _ -> true end
    frame_err = &match?(%FrameTransformError{kind: :invalid_input}, &1)
    iso_err = &match?(%Iso8601.Error{}, &1)
    tm_err = &match?(%TimeModelError{}, &1)
    ccsds_err = &match?(%Ccsds.Error{}, &1)

    pairs = [
      {"ExactPass.to_utc_pass (wrong struct)", any_error, fn -> ExactPass.to_utc_pass(exact_pass) end,
       fn -> ExactPass.to_utc_pass(bad_struct) end},
      {"Passes.predict_exact (wrong struct)", any_error,
       fn -> Passes.predict_exact(ctx.tle, gs, win_start, win_end) end,
       fn -> Passes.predict_exact(bad_struct, gs, win_start, win_end) end},
      {"Passes.predict_exact_with_validity (bad validity)", any_error,
       fn -> Passes.predict_exact_with_validity(ctx.tle, gs, win_start, win_end, validity: :strict) end,
       fn -> Passes.predict_exact_with_validity(ctx.tle, gs, win_start, win_end, validity: :bogus) end},
      {"Passes.pass_instant_to_utc_epoch (bad instant)", any_error, fn -> Passes.pass_instant_to_utc_epoch(tt_inst) end,
       fn -> Passes.pass_instant_to_utc_epoch(bad_inst) end},
      {"Passes.look_angle_at_instant (bad opsmode)", any_error,
       fn -> Passes.look_angle_at_instant(ctx.tle, tt_inst, gs, opsmode: :afspc) end,
       fn -> Passes.look_angle_at_instant(ctx.tle, tt_inst, gs, opsmode: :bogus) end},
      {"Passes.look_angle_at_instant_with_validity (bad instant)", any_error,
       fn -> Passes.look_angle_at_instant_with_validity(ctx.tle, tt_inst, gs) end,
       fn -> Passes.look_angle_at_instant_with_validity(ctx.tle, bad_inst, gs) end},
      {"Passes.look_angle_arc_at_instants (non-list)", any_error,
       fn -> Passes.look_angle_arc_at_instants(ctx.tle, [tt_inst], gs) end,
       fn -> Passes.look_angle_arc_at_instants(ctx.tle, :not_a_list, gs) end},
      {"Passes.look_angle_arc_at_instants_with_validity (bad validity)", any_error,
       fn -> Passes.look_angle_arc_at_instants_with_validity(ctx.tle, [tt_inst], gs, validity: :permissive) end,
       fn -> Passes.look_angle_arc_at_instants_with_validity(ctx.tle, [tt_inst], gs, validity: :bogus) end},
      {"Constellation.exact_passes (wrong struct)", any_error,
       fn -> Constellation.exact_passes(ctx.constellation, gs, win_start, win_end) end,
       fn -> Constellation.exact_passes(bad_struct, gs, win_start, win_end) end},
      {"Constellation.exact_passes_detailed (bad parallel)", any_error,
       fn -> Constellation.exact_passes_detailed(ctx.constellation, gs, win_start, win_end, parallel: false) end,
       fn -> Constellation.exact_passes_detailed(ctx.constellation, gs, win_start, win_end, parallel: :yes) end},
      {"Constellation.look_angle_arcs_at_instants (non-list)", any_error,
       fn -> Constellation.look_angle_arcs_at_instants(ctx.constellation, gs, [tt_inst]) end,
       fn -> Constellation.look_angle_arcs_at_instants(ctx.constellation, gs, :not_a_list) end},
      {"Constellation.look_angle_arcs_at_instants_detailed (bad validity)", any_error,
       fn ->
         Constellation.look_angle_arcs_at_instants_detailed(ctx.constellation, gs, [tt_inst], validity: :strict)
       end,
       fn -> Constellation.look_angle_arcs_at_instants_detailed(ctx.constellation, gs, [tt_inst], validity: :bogus) end},
      {"Troposphere.mapping_at_rtklib_epoch (wrong epoch struct)", any_error,
       fn -> Troposphere.mapping_at_rtklib_epoch(30.0, 40.0, 100.0, ctx.rtk_epoch) end,
       fn -> Troposphere.mapping_at_rtklib_epoch(30.0, 40.0, 100.0, bad_struct) end},
      {"Troposphere.mapping_at_rtklib_epoch_detailed (bad model)", any_error,
       fn -> Troposphere.mapping_at_rtklib_epoch_detailed(30.0, 40.0, 100.0, ctx.rtk_epoch, model: :niell) end,
       fn -> Troposphere.mapping_at_rtklib_epoch_detailed(30.0, 40.0, 100.0, ctx.rtk_epoch, model: :bogus) end},
      {"Troposphere.slant_delay_at_rtklib_epoch (bad met)", any_error,
       fn -> Troposphere.slant_delay_at_rtklib_epoch(30.0, 40.0, -105.0, 100.0, met, ctx.rtk_epoch) end,
       fn -> Troposphere.slant_delay_at_rtklib_epoch(30.0, 40.0, -105.0, 100.0, :bad_met, ctx.rtk_epoch) end},
      {"Troposphere.slant_delay_at_rtklib_epoch_detailed (wrong epoch struct)", any_error,
       fn -> Troposphere.slant_delay_at_rtklib_epoch_detailed(30.0, 40.0, -105.0, 100.0, met, ctx.rtk_epoch) end,
       fn -> Troposphere.slant_delay_at_rtklib_epoch_detailed(30.0, 40.0, -105.0, 100.0, met, bad_struct) end},
      {"Ionosphere.ionex_slant_delay_at_rtklib_epoch (wrong epoch struct)", any_error,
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
       fn ->
         Ionosphere.ionex_slant_delay_at_rtklib_epoch(ctx.ionex, 35.0, -15.0, 180.0, 45.0, bad_struct, 1.57542e9)
       end},
      {"Ionosphere.ionex_slant_evaluation_at_rtklib_epoch (bad policy)", any_error,
       fn ->
         Ionosphere.ionex_slant_evaluation_at_rtklib_epoch(
           ctx.ionex,
           35.0,
           -15.0,
           180.0,
           45.0,
           ctx.ionex_rtk_epoch,
           1.57542e9,
           coverage: :hold
         )
       end,
       fn ->
         Ionosphere.ionex_slant_evaluation_at_rtklib_epoch(
           ctx.ionex,
           35.0,
           -15.0,
           180.0,
           45.0,
           ctx.ionex_rtk_epoch,
           1.57542e9,
           coverage: :bogus
         )
       end},
      {"Coordinates.teme_to_gcrs_matrix (wrong struct)", frame_err,
       fn -> Coordinates.teme_to_gcrs_matrix(win_start) end, fn -> Coordinates.teme_to_gcrs_matrix(bad_struct) end},
      {"Conjunction.teme_to_gcrs_position_covariance (bad time)", any_error,
       fn -> Conjunction.teme_to_gcrs_position_covariance(eye3, {2_460_310.5, 0.5}) end,
       fn -> Conjunction.teme_to_gcrs_position_covariance(eye3, bad_struct) end},
      {"EOP.time_scales_from_tt_split_validated (bad validity)", frame_err,
       fn -> EOP.time_scales_from_tt_split_validated(2_460_310.5, 0.5, :strict) end,
       fn -> EOP.time_scales_from_tt_split_validated(2_460_310.5, 0.5, :bogus) end},
      {"Time.time_scales_from_tt_split_validated (bad validity)", frame_err,
       fn -> Time.time_scales_from_tt_split_validated(2_460_310.5, 0.5, :strict) end,
       fn -> Time.time_scales_from_tt_split_validated(2_460_310.5, 0.5, :bogus) end},
      {"Iso8601.parse_datetime (non-binary)", iso_err, fn -> Iso8601.parse_datetime("2024-01-01T12:00:00Z", :utc) end,
       fn -> Iso8601.parse_datetime(123, :utc) end},
      {"Iso8601.parse_instant (bad scale)", iso_err, fn -> Iso8601.parse_instant("2024-01-01T12:00:00Z", :utc) end,
       fn -> Iso8601.parse_instant("2024-01-01T12:00:00Z", 123) end},
      {"Iso8601.to_time_scales (wrong struct)", frame_err, fn -> Iso8601.to_time_scales(iso_dt) end,
       fn -> Iso8601.to_time_scales(bad_struct) end},
      {"Iso8601.format_fixed (bad instant)", iso_err, fn -> Iso8601.format_fixed(utc_inst, 3) end,
       fn -> Iso8601.format_fixed(bad_inst, 3) end},
      {"Iso8601.format_full (bad instant)", iso_err, fn -> Iso8601.format_full(utc_inst) end,
       fn -> Iso8601.format_full(bad_inst) end},
      {"Iso8601.format (wrong option struct)", iso_err,
       fn -> Iso8601.format(utc_inst, Iso8601.FormatOptions.full()) end,
       fn -> Iso8601.format(utc_inst, bad_struct) end},
      {"GpsCoord.seconds_new (bad scale)", tm_err, fn -> GpsCoord.seconds_new(:gps, 100, 0.5) end,
       fn -> GpsCoord.seconds_new(123, 100, 0.5) end},
      {"GpsCoord.seconds_from_float (bad scale)", tm_err, fn -> GpsCoord.seconds_from_float(:gps, 100.5) end,
       fn -> GpsCoord.seconds_from_float(:bogus, 100.5) end},
      {"GpsCoord.seconds_to_float (wrong struct)", tm_err, fn -> GpsCoord.seconds_to_float(gps_sec) end,
       fn -> GpsCoord.seconds_to_float(bad_struct) end},
      {"GpsCoord.seconds_to_instant (wrong struct)", tm_err, fn -> GpsCoord.seconds_to_instant(gps_sec) end,
       fn -> GpsCoord.seconds_to_instant(bad_struct) end},
      {"GpsCoord.seconds_from_instant (bad instant)", tm_err, fn -> GpsCoord.seconds_from_instant(tai_inst) end,
       fn -> GpsCoord.seconds_from_instant(bad_inst) end},
      {"GpsCoord.instant_from_gps_coord_seconds (bad scale)", tm_err,
       fn -> GpsCoord.instant_from_gps_coord_seconds(:gps, 100.5) end,
       fn -> GpsCoord.instant_from_gps_coord_seconds(:bogus, 100.5) end},
      {"GpsCoord.instant_to_gps_coord_seconds (bad instant)", tm_err,
       fn -> GpsCoord.instant_to_gps_coord_seconds(tai_inst) end,
       fn -> GpsCoord.instant_to_gps_coord_seconds(bad_inst) end},
      {"GpsCoord.days_new (bad scale)", tm_err, fn -> GpsCoord.days_new(:gps, 100, 0.5) end,
       fn -> GpsCoord.days_new(:bogus, 100, 0.5) end},
      {"GpsCoord.days_to_float (wrong struct)", tm_err, fn -> GpsCoord.days_to_float(gps_days) end,
       fn -> GpsCoord.days_to_float(bad_struct) end},
      {"GpsCoord.days_to_instant (wrong struct)", tm_err, fn -> GpsCoord.days_to_instant(gps_days) end,
       fn -> GpsCoord.days_to_instant(bad_struct) end},
      {"GpsCoord.days_from_instant (bad instant)", tm_err, fn -> GpsCoord.days_from_instant(tai_inst) end,
       fn -> GpsCoord.days_from_instant(bad_inst) end},
      {"GpsCoord.mjd_split_new (bad scale)", tm_err, fn -> GpsCoord.mjd_split_new(:tt, 60_000.0, 0.5) end,
       fn -> GpsCoord.mjd_split_new(:bogus, 60_000.0, 0.5) end},
      {"GpsCoord.mjd_split_to_mjd (wrong struct)", tm_err, fn -> GpsCoord.mjd_split_to_mjd(mjd_split) end,
       fn -> GpsCoord.mjd_split_to_mjd(bad_struct) end},
      {"GpsCoord.mjd_split_to_instant (wrong struct)", tm_err, fn -> GpsCoord.mjd_split_to_instant(mjd_split) end,
       fn -> GpsCoord.mjd_split_to_instant(bad_struct) end},
      {"GpsCoord.mjd_split_from_instant (bad instant)", tm_err, fn -> GpsCoord.mjd_split_from_instant(tt_inst) end,
       fn -> GpsCoord.mjd_split_from_instant(bad_inst) end},
      {"Ccsds.cds_p_field_new (bad resolution)", ccsds_err, fn -> Ccsds.cds_p_field_new(false, :bits_16, :none) end,
       fn -> Ccsds.cds_p_field_new(false, :bits_16, :bogus) end},
      {"Ccsds.cds_p_field_to_byte (wrong struct)", ccsds_err, fn -> Ccsds.cds_p_field_to_byte(cds_pf) end,
       fn -> Ccsds.cds_p_field_to_byte(bad_struct) end},
      {"Ccsds.cds_new (bad epoch)", ccsds_err, fn -> Ccsds.cds_new(:standard_1958, :bits_16, 24_000, 1000, :none) end,
       fn -> Ccsds.cds_new(:bogus, :bits_16, 24_000, 1000, :none) end},
      {"Ccsds.cds_p_field (wrong struct)", ccsds_err, fn -> Ccsds.cds_p_field(cds_time) end,
       fn -> Ccsds.cds_p_field(bad_struct) end},
      {"Ccsds.cds_p_field_byte (wrong struct)", ccsds_err, fn -> Ccsds.cds_p_field_byte(cds_time) end,
       fn -> Ccsds.cds_p_field_byte(bad_struct) end},
      {"Ccsds.cds_epoch_mjd (wrong struct)", ccsds_err, fn -> Ccsds.cds_epoch_mjd(cds_time) end,
       fn -> Ccsds.cds_epoch_mjd(bad_struct) end},
      {"Ccsds.cds_to_instant (wrong struct)", ccsds_err, fn -> Ccsds.cds_to_instant(cds_time) end,
       fn -> Ccsds.cds_to_instant(bad_struct) end},
      {"Ccsds.cds_from_instant (bad instant)", ccsds_err, fn -> Ccsds.cds_from_instant(utc_inst) end,
       fn -> Ccsds.cds_from_instant(bad_inst) end},
      {"Ccsds.decode_cds (non-binary)", ccsds_err, fn -> Ccsds.decode_cds(cds_bytes) end,
       fn -> Ccsds.decode_cds(123) end},
      {"Ccsds.encode_cds (wrong struct)", ccsds_err, fn -> Ccsds.encode_cds(cds_time) end,
       fn -> Ccsds.encode_cds(bad_struct) end},
      {"Ccsds.cuc_p_field_new (non-bool agency)", ccsds_err, fn -> Ccsds.cuc_p_field_new(false, 4, 2) end,
       fn -> Ccsds.cuc_p_field_new(:yes, 4, 2) end},
      {"Ccsds.cuc_p_field_from_bytes (non-binary)", ccsds_err, fn -> Ccsds.cuc_p_field_from_bytes(cuc_pf_bytes) end,
       fn -> Ccsds.cuc_p_field_from_bytes(123) end},
      {"Ccsds.cuc_p_field_to_bytes (wrong struct)", ccsds_err, fn -> Ccsds.cuc_p_field_to_bytes(cuc_pf) end,
       fn -> Ccsds.cuc_p_field_to_bytes(bad_struct) end},
      {"Ccsds.cuc_new (bad epoch)", ccsds_err, fn -> Ccsds.cuc_new(:standard_1958_tai, 4, 2, 1000, 0) end,
       fn -> Ccsds.cuc_new(:bogus, 4, 2, 1000, 0) end},
      {"Ccsds.cuc_p_field (wrong struct)", ccsds_err, fn -> Ccsds.cuc_p_field(cuc_time) end,
       fn -> Ccsds.cuc_p_field(bad_struct) end},
      {"Ccsds.cuc_to_instant (wrong struct)", ccsds_err, fn -> Ccsds.cuc_to_instant(cuc_time) end,
       fn -> Ccsds.cuc_to_instant(bad_struct) end},
      {"Ccsds.cuc_from_instant (bad instant)", ccsds_err, fn -> Ccsds.cuc_from_instant(tai_inst) end,
       fn -> Ccsds.cuc_from_instant(bad_inst) end},
      {"Ccsds.decode_cuc (non-binary)", ccsds_err, fn -> Ccsds.decode_cuc(cuc_bytes) end,
       fn -> Ccsds.decode_cuc(123) end},
      {"Ccsds.encode_cuc (wrong struct)", ccsds_err, fn -> Ccsds.encode_cuc(cuc_time) end,
       fn -> Ccsds.encode_cuc(bad_struct) end},
      {"Observables.predict_with_media (wrong source struct)", any_error,
       fn -> Observables.predict_with_media(ctx.sp3, "G21", rx, sp3_ep) end,
       fn -> Observables.predict_with_media(bad_struct, "G21", rx, sp3_ep) end},
      {"Observables.predict_with_media_detailed (bad ionosphere)", any_error,
       fn -> Observables.predict_with_media_detailed(ctx.sp3, "G21", rx, sp3_ep) end,
       fn -> Observables.predict_with_media_detailed(ctx.sp3, "G21", rx, sp3_ep, ionosphere: :bogus) end},
      {"Observables.predict_batch_with_media (non-list requests)", any_error,
       fn -> Observables.predict_batch_with_media(ctx.sp3, [{"G21", rx, sp3_ep}]) end,
       fn -> Observables.predict_batch_with_media(ctx.sp3, :not_a_list) end},
      {"Observables.predict_batch_with_media_detailed (bad troposphere)", any_error,
       fn -> Observables.predict_batch_with_media_detailed(ctx.sp3, [{"G21", rx, sp3_ep}]) end,
       fn -> Observables.predict_batch_with_media_detailed(ctx.sp3, [{"G21", rx, sp3_ep}], troposphere: :bogus) end},
      {"MmapTerrain.from_dted_tree (non-binary)", any_error, fn -> MmapTerrain.from_dted_tree(ctx.dted_dir) end,
       fn -> MmapTerrain.from_dted_tree(123) end},
      {"MmapTerrain.from_dted_tile_list (non-list)", any_error,
       fn -> MmapTerrain.from_dted_tile_list([DtedTileListEntry.new(TerrainTileId.new(36, -106), dt2_path)]) end,
       fn -> MmapTerrain.from_dted_tile_list(bad_struct) end},
      {"Troposphere.zwd_zenith_wet_delay (bad height)", any_error, fn -> Troposphere.zwd_zenith_wet_delay(1000.0) end,
       fn -> Troposphere.zwd_zenith_wet_delay(bad_struct) end},
      {"Troposphere.zwd_zenith_wet_delay_detailed (bad clamp)", any_error,
       fn -> Troposphere.zwd_zenith_wet_delay_detailed(1000.0) end,
       fn -> Troposphere.zwd_zenith_wet_delay_detailed(1000.0, altitude_clamp: bad_struct) end},
      {"Troposphere.zwd_slant_delay_xyz (bad epoch)", any_error,
       fn -> Troposphere.zwd_slant_delay_xyz({15_000_000.0, 10_000_000.0, 18_000_000.0}, rx, 176) end,
       fn -> Troposphere.zwd_slant_delay_xyz({15_000_000.0, 10_000_000.0, 18_000_000.0}, rx, bad_struct) end},
      {"Troposphere.zwd_slant_delay_xyz_detailed (bad receiver_lla)", any_error,
       fn -> Troposphere.zwd_slant_delay_xyz_detailed({15_000_000.0, 10_000_000.0, 18_000_000.0}, rx, 176) end,
       fn ->
         Troposphere.zwd_slant_delay_xyz_detailed({15_000_000.0, 10_000_000.0, 18_000_000.0}, rx, 176,
           receiver_lla: bad_struct
         )
       end}
    ]

    bf_err = &match?(%BodyFrameError{}, &1)
    pck_err = &match?(%PckError{}, &1)
    obs_err = &match?(%BodyObserveError{}, &1)
    {:ok, bf_pck} = BinaryPck.load(Path.join(@fixtures, "body_frames/moon_pa_de440_excerpt.bpc"))
    {:ok, bf_pool} = BinaryPckKernels.push(BinaryPckKernels.new(), bf_pck)
    {:ok, bf_spk} = Ephemeris.load(Path.join(@fixtures, "body_frames/moon_mars_de440s_excerpt.bsp"))
    {:ok, mars_frame} = BodyFixedFrame.iau(:mars)
    {:ok, moon_me_frame} = BodyFixedFrame.moon_me(:de440)
    {:ok, mars_ell} = BodyEllipsoid.from_iau_body(:mars)
    {:ok, moon_ell} = BodyEllipsoid.from_iau_body(:moon)
    {:ok, mars_angles} = BodyFrames.iau_orientation_angles(:mars, 0.0)
    {:ok, mars_orient} = BodyFrames.iau_orientation(:mars, 0.0)
    {:ok, moon_me_orient} = BodyFrames.moon_me_orientation_from_pck(bf_pck, :de440, 755_000_000.5)
    {:ok, pck_tf} = BinaryPck.raw_transform(bf_pck, 31_008, 755_000_000.5)
    {:ok, mars_pos} = BodyFixedPositionKm.new(mars_frame, {3396.19, 0.0, 0.0})
    {:ok, mars_obs_pos} = BodyFixedPositionKm.new(mars_frame, {10_000.0, 0.0, 0.0})
    {:ok, mars_sun_pos} = BodyFixedPositionKm.new(mars_frame, {1.5e8, 0.0, 0.0})
    {:ok, illum} = BodyFrames.surface_illumination_angles(mars_ell, mars_pos, mars_sun_pos, mars_obs_pos)
    {:ok, pc} = PlanetocentricPosition.from_degrees(10.0, 20.0, 3400.0)
    {:ok, pgr} = PlanetographicPosition.from_degrees(23.47297, 0.67408, 0.0, :east)
    {:ok, moon_obs} = BodySurfaceObserver.from_planetographic(moon_me_frame, moon_ell, pgr)
    {:ok, moon_pos} = BodyFixedPositionKm.new(moon_me_frame, {2500.0, 1200.0, 500.0})

    pairs =
      pairs ++
        [
          {"BodyFrames.iau_body_info", bf_err, fn -> BodyFrames.iau_body_info(:mars) end,
           fn -> BodyFrames.iau_body_info(:unknown_planet) end},
          {"BodyFrames.positive_longitude_sense_for_iau_body", bf_err,
           fn -> BodyFrames.positive_longitude_sense_for_iau_body(:mars) end,
           fn -> BodyFrames.positive_longitude_sense_for_iau_body(:unknown_planet) end},
          {"BodyFrames.positive_longitude_sense_sign", bf_err,
           fn -> BodyFrames.positive_longitude_sense_sign(:east) end,
           fn -> BodyFrames.positive_longitude_sense_sign(:north) end},
          {"BodyFixedFrame.iau", bf_err, fn -> BodyFixedFrame.iau(:mars) end, fn -> BodyFixedFrame.iau(:bogus) end},
          {"BodyFixedFrame.moon_pa", bf_err, fn -> BodyFixedFrame.moon_pa(:de440) end,
           fn -> BodyFixedFrame.moon_pa(:de999) end},
          {"BodyFixedFrame.moon_me", bf_err, fn -> BodyFixedFrame.moon_me(:de440) end,
           fn -> BodyFixedFrame.moon_me(:de999) end},
          {"BodyFixedFrame.center_body_id", bf_err, fn -> BodyFixedFrame.center_body_id(mars_frame) end,
           fn -> BodyFixedFrame.center_body_id(bad_struct) end},
          {"BodyOrientation.state_transform_6x6", bf_err, fn -> BodyOrientation.state_transform_6x6(mars_orient) end,
           fn -> BodyOrientation.state_transform_6x6(bad_struct) end},
          {"IauOrientationAngles.prime_meridian_0_2pi_rad", bf_err,
           fn -> IauOrientationAngles.prime_meridian_0_2pi_rad(mars_angles) end,
           fn -> IauOrientationAngles.prime_meridian_0_2pi_rad(bad_struct) end},
          {"IauOrientationAngles.pole_ra_0_2pi_rad", bf_err,
           fn -> IauOrientationAngles.pole_ra_0_2pi_rad(mars_angles) end,
           fn -> IauOrientationAngles.pole_ra_0_2pi_rad(bad_struct) end},
          {"IauOrientationAngles.to_orientation", bf_err, fn -> IauOrientationAngles.to_orientation(mars_angles) end,
           fn -> IauOrientationAngles.to_orientation(bad_struct) end},
          {"BodyFrames.parse_daf_pck", pck_err,
           fn ->
             BodyFrames.parse_daf_pck(File.read!(Path.join(@fixtures, "body_frames/moon_pa_de440_excerpt.bpc")))
           end, fn -> BodyFrames.parse_daf_pck(123) end},
          {"BinaryPck.from_bytes", pck_err,
           fn -> BinaryPck.from_bytes(File.read!(Path.join(@fixtures, "body_frames/moon_pa_de440_excerpt.bpc"))) end,
           fn -> BinaryPck.from_bytes(123) end},
          {"BinaryPck.load", pck_err,
           fn -> BinaryPck.load(Path.join(@fixtures, "body_frames/moon_pa_de440_excerpt.bpc")) end,
           fn -> BinaryPck.load(123) end},
          {"BinaryPck.file_record", pck_err, fn -> BinaryPck.file_record(bf_pck) end,
           fn -> BinaryPck.file_record(bad_struct) end},
          {"BinaryPck.segments", pck_err, fn -> BinaryPck.segments(bf_pck) end,
           fn -> BinaryPck.segments(bad_struct) end},
          {"PckTransform.state_transform_6x6", bf_err, fn -> PckTransform.state_transform_6x6(pck_tf) end,
           fn -> PckTransform.state_transform_6x6(bad_struct) end},
          {"PckTransform.angular_velocity_base_rad_s", bf_err,
           fn -> PckTransform.angular_velocity_base_rad_s(pck_tf) end,
           fn -> PckTransform.angular_velocity_base_rad_s(bad_struct) end},
          {"BinaryPckKernels.push", pck_err, fn -> BinaryPckKernels.push(bf_pool, bf_pck) end,
           fn -> BinaryPckKernels.push(bf_pool, bad_struct) end},
          {"BinaryPckKernels.len", pck_err, fn -> BinaryPckKernels.len(bf_pool) end,
           fn -> BinaryPckKernels.len(bad_struct) end},
          {"BodyFrames.moon_frame_series_info", bf_err, fn -> BodyFrames.moon_frame_series_info(:de440) end,
           fn -> BodyFrames.moon_frame_series_info(:de999) end},
          {"BodyFrames.moon_pa_to_me_matrix", bf_err, fn -> BodyFrames.moon_pa_to_me_matrix(:de440) end,
           fn -> BodyFrames.moon_pa_to_me_matrix(:de999) end},
          {"BodyEllipsoid.from_iau_body", bf_err, fn -> BodyEllipsoid.from_iau_body(:mars) end,
           fn -> BodyEllipsoid.from_iau_body(:bogus) end},
          {"BodyEllipsoid.biaxial?", bf_err, fn -> BodyEllipsoid.biaxial?(mars_ell) end,
           fn -> BodyEllipsoid.biaxial?(bad_struct) end},
          {"BodyEllipsoid.flattening", bf_err, fn -> BodyEllipsoid.flattening(mars_ell) end,
           fn -> BodyEllipsoid.flattening(bad_struct) end},
          {"PlanetocentricPosition.longitude_east_deg", bf_err, fn -> PlanetocentricPosition.longitude_east_deg(pc) end,
           fn -> PlanetocentricPosition.longitude_east_deg(bad_struct) end},
          {"PlanetocentricPosition.latitude_deg", bf_err, fn -> PlanetocentricPosition.latitude_deg(pc) end,
           fn -> PlanetocentricPosition.latitude_deg(bad_struct) end},
          {"PlanetographicPosition.longitude_deg", bf_err, fn -> PlanetographicPosition.longitude_deg(pgr) end,
           fn -> PlanetographicPosition.longitude_deg(bad_struct) end},
          {"PlanetographicPosition.latitude_deg", bf_err, fn -> PlanetographicPosition.latitude_deg(pgr) end,
           fn -> PlanetographicPosition.latitude_deg(bad_struct) end},
          {"BodyFrames.planetocentric_to_body_fixed", bf_err,
           fn -> BodyFrames.planetocentric_to_body_fixed(mars_frame, pc) end,
           fn -> BodyFrames.planetocentric_to_body_fixed(mars_frame, bad_struct) end},
          {"BodyFrames.body_fixed_to_planetocentric", bf_err,
           fn -> BodyFrames.body_fixed_to_planetocentric(mars_pos) end,
           fn -> BodyFrames.body_fixed_to_planetocentric(bad_struct) end},
          {"BodyFrames.planetographic_to_body_fixed", bf_err,
           fn -> BodyFrames.planetographic_to_body_fixed(moon_me_frame, moon_ell, pgr) end,
           fn -> BodyFrames.planetographic_to_body_fixed(moon_me_frame, moon_ell, bad_struct) end},
          {"BodyFrames.body_fixed_to_planetographic", bf_err,
           fn -> BodyFrames.body_fixed_to_planetographic(mars_pos, mars_ell, :west) end,
           fn -> BodyFrames.body_fixed_to_planetographic(mars_pos, mars_ell, :north) end},
          {"BodyFrames.sub_observer_point_on_body", bf_err,
           fn -> BodyFrames.sub_observer_point_on_body(mars_ell, mars_obs_pos, :near_point) end,
           fn -> BodyFrames.sub_observer_point_on_body(mars_ell, mars_obs_pos, :bogus) end},
          {"BodyFrames.surface_illumination_angles", bf_err,
           fn -> BodyFrames.surface_illumination_angles(mars_ell, mars_pos, mars_sun_pos, mars_obs_pos) end,
           fn -> BodyFrames.surface_illumination_angles(bad_struct, mars_pos, mars_sun_pos, mars_obs_pos) end},
          {"IlluminationAngles.phase_deg", bf_err, fn -> IlluminationAngles.phase_deg(illum) end,
           fn -> IlluminationAngles.phase_deg(bad_struct) end},
          {"IlluminationAngles.incidence_deg", bf_err, fn -> IlluminationAngles.incidence_deg(illum) end,
           fn -> IlluminationAngles.incidence_deg(bad_struct) end},
          {"IlluminationAngles.emission_deg", bf_err, fn -> IlluminationAngles.emission_deg(illum) end,
           fn -> IlluminationAngles.emission_deg(bad_struct) end},
          {"IlluminationAngles.illuminator_elevation_deg", bf_err,
           fn -> IlluminationAngles.illuminator_elevation_deg(illum) end,
           fn -> IlluminationAngles.illuminator_elevation_deg(bad_struct) end},
          {"BodySurfaceObserver.local_enu_basis", bf_err, fn -> BodySurfaceObserver.local_enu_basis(moon_obs) end,
           fn -> BodySurfaceObserver.local_enu_basis(bad_struct) end},
          {"BodySurfaceObserver.look_angle_from_body_fixed", bf_err,
           fn -> BodySurfaceObserver.look_angle_from_body_fixed(moon_obs, moon_pos) end,
           fn -> BodySurfaceObserver.look_angle_from_body_fixed(moon_obs, bad_struct) end},
          {"BodyFrames.observe_from_body_surface", obs_err,
           fn -> BodyFrames.observe_from_body_surface(moon_obs, moon_me_orient, {:spk, bf_spk, 10}) end,
           fn -> BodyFrames.observe_from_body_surface(moon_obs, moon_me_orient, {:bogus_target}) end},
          {"ModernNavMessage.from_rinex", any_error, fn -> ModernNavMessage.from_rinex(:beidou, "CNV1") end,
           fn -> ModernNavMessage.from_rinex(:bogus, "CNV1") end},
          {"ModernNavMessage.rinex_token", any_error, fn -> ModernNavMessage.rinex_token(:beidou_cnav1) end,
           fn -> ModernNavMessage.rinex_token(:bogus) end},
          {"BeidouSatelliteType.reference_axis_m", any_error, fn -> BeidouSatelliteType.reference_axis_m(:meo) end,
           fn -> BeidouSatelliteType.reference_axis_m(:bogus) end},
          {"GroupDelays.try_beidou_code_delay_m", any_error,
           fn -> GroupDelays.try_beidou_code_delay_m(%GroupDelays{beidou_tgd1_s: 1.0e-8}, :b1i) end,
           fn -> GroupDelays.try_beidou_code_delay_m(bad_struct, :b1i) end},
          {"Broadcast.parse_rinex_modern_records", any_error,
           fn ->
             Broadcast.parse_rinex_modern_records(File.read!(Path.join(@fixtures, "rinex_nav_modern/beidou.rnx")))
           end, fn -> Broadcast.parse_rinex_modern_records(123) end},
          {"Broadcast.encode_rinex_modern_nav", any_error,
           fn ->
             {:ok, recs} =
               Broadcast.parse_rinex_modern_records(File.read!(Path.join(@fixtures, "rinex_nav_modern/beidou.rnx")))

             Broadcast.encode_rinex_modern_nav(recs)
           end, fn -> Broadcast.encode_rinex_modern_nav(bad_struct) end},
          {"Broadcast.with_message_preference", any_error,
           fn -> Broadcast.with_message_preference(ctx.nav, :modern) end,
           fn -> Broadcast.with_message_preference(ctx.nav, :bogus) end},
          {"Broadcast.extend_modern_records", any_error,
           fn ->
             {:ok, recs} =
               Broadcast.parse_rinex_modern_records(File.read!(Path.join(@fixtures, "rinex_nav_modern/beidou.rnx")))

             Broadcast.extend_modern_records(ctx.nav, recs)
           end, fn -> Broadcast.extend_modern_records(ctx.nav, [bad_struct]) end},
          {"ModernBroadcastRecord.from_rinex", any_error,
           fn ->
             {:ok, [r | _]} =
               Broadcast.parse_rinex_modern_records(File.read!(Path.join(@fixtures, "rinex_nav_modern/beidou.rnx")))

             {:ok, txt} = ModernBroadcastRecord.to_rinex(r)
             ModernBroadcastRecord.from_rinex(txt)
           end, fn -> ModernBroadcastRecord.from_rinex(123) end},
          {"ModernBroadcastRecord.to_rinex", any_error,
           fn ->
             {:ok, [r | _]} =
               Broadcast.parse_rinex_modern_records(File.read!(Path.join(@fixtures, "rinex_nav_modern/beidou.rnx")))

             ModernBroadcastRecord.to_rinex(r)
           end, fn -> ModernBroadcastRecord.to_rinex(bad_struct) end},
          {"ModernBroadcastRecord.beidou_code_delay_s", any_error,
           fn ->
             {:ok, [r | _]} =
               Broadcast.parse_rinex_modern_records(File.read!(Path.join(@fixtures, "rinex_nav_modern/beidou.rnx")))

             ModernBroadcastRecord.beidou_code_delay_s(r, :b3i)
           end, fn -> ModernBroadcastRecord.beidou_code_delay_s(bad_struct, :b3i) end},
          {"ModernBroadcastRecord.navic_l1_code_delay_s", any_error,
           fn ->
             {:ok, [r | _]} =
               Broadcast.parse_rinex_modern_records(File.read!(Path.join(@fixtures, "rinex_nav_modern/navic.rnx")))

             ModernBroadcastRecord.navic_l1_code_delay_s(r, false)
           end, fn -> ModernBroadcastRecord.navic_l1_code_delay_s(bad_struct, false) end},
          {"ModernBroadcastRecord.navic_l5_code_delay_s", any_error,
           fn ->
             {:ok, [r | _]} =
               Broadcast.parse_rinex_modern_records(File.read!(Path.join(@fixtures, "rinex_nav_modern/navic.rnx")))

             ModernBroadcastRecord.navic_l5_code_delay_s(r)
           end, fn -> ModernBroadcastRecord.navic_l5_code_delay_s(bad_struct) end},
          {"ModernBroadcastRecord.issue", any_error,
           fn ->
             {:ok, [r | _]} =
               Broadcast.parse_rinex_modern_records(File.read!(Path.join(@fixtures, "rinex_nav_modern/beidou.rnx")))

             ModernBroadcastRecord.issue(r)
           end, fn -> ModernBroadcastRecord.issue(bad_struct) end},
          {"ModernBroadcastRecord.validity_limit_s", any_error,
           fn ->
             {:ok, [r | _]} =
               Broadcast.parse_rinex_modern_records(File.read!(Path.join(@fixtures, "rinex_nav_modern/beidou.rnx")))

             ModernBroadcastRecord.validity_limit_s(r)
           end, fn -> ModernBroadcastRecord.validity_limit_s(bad_struct) end},
          {"ModernBroadcastRecord.usable?", any_error,
           fn ->
             {:ok, [r | _]} =
               Broadcast.parse_rinex_modern_records(File.read!(Path.join(@fixtures, "rinex_nav_modern/beidou.rnx")))

             ModernBroadcastRecord.usable?(r)
           end, fn -> ModernBroadcastRecord.usable?(bad_struct) end},
          {"ModernBroadcastRecord.delta_a_m", any_error,
           fn ->
             {:ok, [r | _]} =
               Broadcast.parse_rinex_modern_records(File.read!(Path.join(@fixtures, "rinex_nav_modern/beidou.rnx")))

             ModernBroadcastRecord.delta_a_m(r)
           end, fn -> ModernBroadcastRecord.delta_a_m(bad_struct) end},
          {"ModernBroadcastRecord.transmission_time_sow", any_error,
           fn ->
             {:ok, [r | _]} =
               Broadcast.parse_rinex_modern_records(File.read!(Path.join(@fixtures, "rinex_nav_modern/beidou.rnx")))

             ModernBroadcastRecord.transmission_time_sow(r)
           end, fn -> ModernBroadcastRecord.transmission_time_sow(bad_struct) end}
        ]

    for {label, check_err, valid_fn, invalid_fn} <- pairs do
      assert {:ok, _} = valid_fn.(), "#{label} valid call failed"
      result = invalid_fn.()
      assert {:error, reason} = result, "#{label} expected {:error, _}, got: #{inspect(result)}"
      assert check_err.(reason), "#{label} returned unexpected error shape: #{inspect(reason)}"
    end

    # DGNSS.apply/2 term probes
    assert {[{"G01", 99.0}], []} = DGNSS.apply([{"G01", 100.0}], %{"G01" => 1.0})
    assert {:error, :invalid_input} = DGNSS.apply(bad_struct, %{"G01" => 1.0})
    assert {:error, :invalid_input} = DGNSS.apply([{"G01", 100.0}], bad_struct)
  end

  test "shared Terms helpers refuse improper lists and non-UTF-8 text" do
    assert {:ok, []} == Terms.list([], fn _ -> :bad_list end)
    assert {:ok, [1, 2]} == Terms.list([1, 2], fn _ -> :bad_list end)
    assert {:error, :bad_list} == Terms.list([1 | :tail], fn _ -> :bad_list end)
    assert {:error, :bad_list} == Terms.list(:not_a_list, fn _ -> :bad_list end)

    assert {:ok, "hello"} == Terms.text("hello", fn _ -> :bad_text end)
    assert {:error, :bad_text} == Terms.text(<<255, 255>>, fn _ -> :bad_text end)
    assert {:error, :bad_text} == Terms.text(123, fn _ -> :bad_text end)

    assert {:ok, "UTC"} == Terms.scale_label(:utc, fn _ -> :bad_scale end)
    assert {:ok, "UTC"} == Terms.scale_label("UTC", fn _ -> :bad_scale end)
    assert {:error, :bad_scale} == Terms.scale_label(<<255, 255>>, fn _ -> :bad_scale end)

    assert {:ok, "gps"} == Terms.code_label(:gps, fn _ -> :bad_code end)
    assert {:ok, "gps"} == Terms.code_label("gps", fn _ -> :bad_code end)
    assert {:error, :bad_code} == Terms.code_label(<<255, 255>>, fn _ -> :bad_code end)
  end
end

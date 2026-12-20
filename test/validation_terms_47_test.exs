defmodule Sidereon.ValidationTerms47Test do
  use ExUnit.Case, async: true

  import Bitwise

  alias Sidereon.Astro.Almanac, as: AstroAlmanac
  alias Sidereon.{Coordinates, EOP, FrameCatalog, Geodesic, Geoid, Iau2006Rotation}
  alias Sidereon.Geodesic.{GeodesicEllipsoid, GeodesicError, GeodesicPolygon}
  alias Sidereon.Geoid.{GeoidGridSpec, GeoidLookupError, GeoidReference, GridError}
  alias Sidereon.GNSS.{Almanac, Broadcast, Data, IgsErp, NMEA, Positioning}
  alias Sidereon.GNSS.Almanac.AlmanacError
  alias Sidereon.GNSS.Broadcast.GroupDelays
  alias Sidereon.GNSS.IgsErp.ErpError
  alias Sidereon.GNSS.SBAS.IonoGrid
  alias Sidereon.GNSS.Time.RtklibEpoch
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
  alias Sidereon.TerrainHorizon
  alias Sidereon.TerrainHorizon.{HorizonMaskError, HorizonStation}

  @fixtures Path.expand("fixtures", __DIR__)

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
      rtk_epoch: rtk_epoch,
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
    dops = [{"G01", 100.0}]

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
      # Validity atoms (Finding 5)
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
      # Almanac & IgsErp malformed scales, instants, structs, policies (Finding 5)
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
end

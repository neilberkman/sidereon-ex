defmodule Sidereon.ValidationOptions47Test do
  use ExUnit.Case, async: true

  import Bitwise

  alias Sidereon.Astro.Almanac, as: AstroAlmanac
  alias Sidereon.Astro.BodyFrames

  alias Sidereon.Astro.BodyFrames.{
    BinaryPck,
    BodyEllipsoid,
    BodyFixedFrame,
    BodyObserveOptions,
    BodySurfaceObserver,
    PlanetographicPosition
  }

  alias Sidereon.{Conjunction, Constellation, EOP, Ephemeris, Geodesic, Passes}
  alias Sidereon.Geodesic.{GeodesicEllipsoid, GeodesicPolygon}
  alias Sidereon.GNSS.{Almanac, Broadcast, IgsErp, NMEA, Observables, Positioning, SBAS, SP3, Troposphere}
  alias Sidereon.GNSS.Broadcast.ModernBroadcastRecord
  alias Sidereon.GNSS.Positioning.SppPlacementOptions
  alias Sidereon.GNSS.SBAS.IonoGrid
  alias Sidereon.GNSS.Time.{Ccsds, ExactEpoch, Iso8601, RtklibEpoch}
  alias Sidereon.ILS
  alias Sidereon.LeastSquares
  alias Sidereon.OptionProbe
  alias Sidereon.Terrain
  alias Sidereon.TerrainHorizon
  alias Sidereon.TerrainHorizon.HorizonStation

  @fixtures Path.expand("fixtures", __DIR__)

  @iss_l1 "1 25544U 98067A   24001.50000000  .00016717  00000-0  10270-3 0  9009"
  @iss_l2 "2 25544  51.6416 247.4627 0006703 130.5360 325.0288 15.72125391563537"

  setup_all do
    nav_path = Path.join(@fixtures, "nav/ESBC00DNK_R_20201770000_01D_MN.rnx")
    sp3_path = Path.join(@fixtures, "sp3/GRG0MGXFIN_20201760000_01D_15M_ORB.SP3")
    nav = Broadcast.load!(nav_path)
    sp3 = SP3.load!(sp3_path)
    nav_text = File.read!(nav_path)
    sbas_store = SBAS.new()
    {:ok, exact_epoch} = ExactEpoch.from_civil(2020, 6, 25, 0, 0, 0.0)
    {:ok, finals} = EOP.parse_finals2000a(File.read!(Path.join(@fixtures, "eop/finals2000A_daily_excerpt.txt")))
    {:ok, c04} = EOP.parse_eop_20_c04(File.read!(Path.join(@fixtures, "eop/eopc04_20_excerpt.txt")))
    {:ok, leap_file} = EOP.parse_leap_seconds_list(File.read!(Path.join(@fixtures, "eop/iers_leap-seconds.list")))
    sem_bytes = File.read!(Path.join(@fixtures, "gnss_almanac/navcen_2026_w402.al3"))
    yuma_bytes = File.read!(Path.join(@fixtures, "gnss_almanac/navcen_2026_w402.alm"))
    {:ok, almanac} = Almanac.parse_sem_with_reference_week(sem_bytes, 2402)
    {:ok, erp} = IgsErp.parse(File.read!(Path.join(@fixtures, "igs_erp/IGS0OPSFIN_20240350000_07D_01D_ERP.ERP")))
    {:ok, dted} = Terrain.dted(Path.join(@fixtures, "dted/tiles"))
    {:ok, tle} = Sidereon.parse_tle(@iss_l1, @iss_l2)
    {:ok, rtk_epoch} = RtklibEpoch.from_civil(2020, 6, 24, 12, 0, 0.0)
    constellation = Constellation.from_tles("opts-test", [tle])
    {:ok, cds_time} = Ccsds.cds_new(:standard_1958, :bits_16, 24_000, 1000, :none)
    {:ok, cds_bytes} = Ccsds.encode_cds(cds_time)
    {:ok, cuc_time} = Ccsds.cuc_new(:standard_1958_tai, 4, 2, 1_000_000, 0)
    {:ok, cuc_bytes} = Ccsds.encode_cuc(cuc_time)
    {:ok, moon_pck} = BinaryPck.load(Path.join(@fixtures, "body_frames/moon_pa_de440_excerpt.bpc"))
    {:ok, bf_spk} = Ephemeris.load(Path.join(@fixtures, "body_frames/moon_mars_de440s_excerpt.bsp"))
    {:ok, moon_me_frame} = BodyFixedFrame.moon_me(:de440)
    {:ok, moon_ell} = BodyEllipsoid.from_iau_body(:moon)
    {:ok, moon_me_orient} = BodyFrames.moon_me_orientation_from_pck(moon_pck, :de440, 755_000_000.5)
    {:ok, moon_pgr} = PlanetographicPosition.from_degrees(23.47297, 0.67408, 0.0, :east)
    {:ok, bf_obs} = BodySurfaceObserver.from_planetographic(moon_me_frame, moon_ell, moon_pgr)

    {:ok, modern_recs} =
      Broadcast.parse_rinex_modern_records(File.read!(Path.join(@fixtures, "rinex_nav_modern/beidou.rnx")))

    %{
      nav_path: nav_path,
      nav_text: nav_text,
      nav: nav,
      sp3: sp3,
      sbas_store: sbas_store,
      exact_epoch: exact_epoch,
      finals: finals,
      c04: c04,
      leap_file: leap_file,
      sem_bytes: sem_bytes,
      yuma_bytes: yuma_bytes,
      almanac: almanac,
      erp: erp,
      dted: dted,
      tle: tle,
      rtk_epoch: rtk_epoch,
      constellation: constellation,
      cds_time: cds_time,
      cds_bytes: cds_bytes,
      cuc_time: cuc_time,
      cuc_bytes: cuc_bytes,
      bf_spk: bf_spk,
      moon_me_orient: moon_me_orient,
      bf_obs: bf_obs,
      modern_rec: hd(modern_recs)
    }
  end

  defp assert_error_mentions(result, key, label) do
    assert {:error, reason} = result, "#{label} expected {:error, _}, got: #{inspect(result)}"
    text = inspect(reason)
    assert String.contains?(text, Atom.to_string(key)), "#{label} error #{text} did not mention #{inspect(key)}"
  end

  test "every keyword-option function refuses %{}, unknown option names, and cross-mode options", ctx do
    epoch = {{2020, 6, 25}, {0, 0, 0}}
    obs = [{"G01", 21_000_000.0}, {"G02", 22_000_000.0}, {"G03", 23_000_000.0}, {"G04", 24_000_000.0}]
    l1 = 1_575_420_000.0
    dops = [{"G01", 100.0, l1}, {"G02", -50.0, l1}, {"G03", 25.0, l1}, {"G04", -10.0, l1}]
    placement = SppPlacementOptions.new(obs)
    igps = [{40.0, -100.0, 1.5, 0.25, 0.0}]
    a = [[1.0, 0.0], [0.0, 1.0]]
    b = [1.0, 2.0]
    h = [[2.0, 0.0], [0.0, 2.0]]
    g = [-2.0, -4.0]
    linear_spec = %{kind: :linear, a: [[1.0], [1.0]], b: [1.0, 2.0]}
    t0 = {2_460_310.0, 0.5}
    t1 = {2_460_310.0, 0.6}
    jd0 = {2_460_310.0, 0.5}
    jd1 = {2_460_320.0, 0.5}
    ref_instant = {:utc_civil, 2026, 2, 1, 0, 0, 0.0}
    erp_instant = {:utc_civil, 2024, 2, 5, 0, 0, 0.0}
    station = HorizonStation.terrain_surface_deg(36.5, -106.5)
    ring = [{0.0, 0.0}, {0.0, 1.0}, {1.0, 0.0}]
    ellipsoid = GeodesicEllipsoid.wgs84()
    {:ok, poly} = GeodesicPolygon.wgs84() |> GeodesicPolygon.add_point(0.0, 0.0)
    {:ok, poly} = GeodesicPolygon.add_point(poly, 0.0, 1.0)

    table = [
      {"Positioning.solve_with_doppler (SP3)", :coarse_search_seeds, 8,
       fn opts -> Positioning.solve_with_doppler(ctx.sp3, obs, dops, epoch, opts) end},
      {"Positioning.solve_with_doppler (SP3 galileo_ionosphere)", :galileo_ionosphere, :nequick_g,
       fn opts -> Positioning.solve_with_doppler(ctx.sp3, obs, dops, epoch, opts) end},
      {"Positioning.solve_with_doppler (Broadcast)", :beidou_if_bias_corrected, true,
       fn opts -> Positioning.solve_with_doppler(ctx.nav, obs, dops, epoch, opts) end},
      {"Positioning.solve_with_placement_pseudoranges (SP3)", :earth_rotation, :rtklib_resdop,
       fn opts -> Positioning.solve_with_placement_pseudoranges(ctx.sp3, obs, placement, epoch, opts) end},
      {"Positioning.solve_with_placement_pseudoranges (Broadcast)", :coarse_search_seeds, 8,
       fn opts -> Positioning.solve_with_placement_pseudoranges(ctx.nav, obs, placement, epoch, opts) end},
      {"Broadcast.load/2", :max_pdop, 1.0, fn opts -> Broadcast.load(ctx.nav_path, opts) end},
      {"Broadcast.parse/2", :max_pdop, 1.0, fn opts -> Broadcast.parse(ctx.nav_text, opts) end},
      {"SBAS.IonoGrid.new/3", :max_pdop, 1.0, fn opts -> IonoGrid.new(igps, 1, opts) end},
      {"SBAS.solve_broadcast/6", :earth_rotation, :rtklib_resdop,
       fn opts -> SBAS.solve_broadcast(ctx.nav, ctx.sbas_store, "S120", obs, epoch, opts) end},
      {"SBAS.solve_broadcast_at_exact_epoch/7", :earth_rotation, :rtklib_resdop,
       fn opts ->
         SBAS.solve_broadcast_at_exact_epoch(ctx.nav, ctx.sbas_store, "S120", obs, epoch, ctx.exact_epoch, opts)
       end},
      {"LeastSquares.least_squares/2", :max_steps, 10, fn opts -> LeastSquares.least_squares(linear_spec, opts) end},
      {"LeastSquares.least_squares_drop_one/2", :max_steps, 10,
       fn opts -> LeastSquares.least_squares_drop_one(linear_spec, opts) end},
      {"LeastSquares.compute_absolute_step_2point/3", :max_iter, 10,
       fn opts -> LeastSquares.compute_absolute_step_2point([1.0], [1.0], opts) end},
      {"LeastSquares.lsq_linear_bvls/5", :max_steps, 10,
       fn opts -> LeastSquares.lsq_linear_bvls(a, b, [-1.0, -1.0], [5.0, 5.0], opts) end},
      {"LeastSquares.nnls_with_options/3", :tol, 1.0e-8, fn opts -> LeastSquares.nnls_with_options(a, b, opts) end},
      {"LeastSquares.solve_dense_qp/7", :tol, 1.0e-8,
       fn opts -> LeastSquares.solve_dense_qp(h, g, nil, nil, [0.0, 0.0], [10.0, 10.0], opts) end},
      {"ILS.lambda_ils_search_with_options/4", :max_iter, 10,
       fn opts -> ILS.lambda_ils_search_with_options([1.1, 2.2], [[1.0, 0.0], [0.0, 1.0]], 2, opts) end},
      {"Conjunction.screen_tca_catalog_serial/5", :method, :equal_area,
       fn opts -> Conjunction.screen_tca_catalog_serial([ctx.tle], t0, t1, 10.0, opts) end},
      {"Conjunction.screen_tca_catalog_parallel/5", :method, :equal_area,
       fn opts -> Conjunction.screen_tca_catalog_parallel([ctx.tle], t0, t1, 10.0, opts) end},
      {"Astro.Almanac.seasons_jd/3", :coarse_step_seconds, 60.0,
       fn opts -> AstroAlmanac.seasons_jd(:tt, {jd0, jd1}, opts) end},
      {"Astro.Almanac.seasons_jd/4", :coarse_step_seconds, 60.0,
       fn opts -> AstroAlmanac.seasons_jd(:analytic, :tt, {jd0, jd1}, opts) end},
      {"Astro.Almanac.moon_phases_jd/3", :coarse_step_seconds, 60.0,
       fn opts -> AstroAlmanac.moon_phases_jd(:tt, {jd0, jd1}, opts) end},
      {"Astro.Almanac.moon_phases_jd/4", :coarse_step_seconds, 60.0,
       fn opts -> AstroAlmanac.moon_phases_jd(:analytic, :tt, {jd0, jd1}, opts) end},
      {"Astro.Almanac.lunar_solar_eclipses_jd/3", :coarse_step_seconds, 60.0,
       fn opts -> AstroAlmanac.lunar_solar_eclipses_jd(:tt, {jd0, jd1}, opts) end},
      {"Astro.Almanac.lunar_solar_eclipses_jd/4", :coarse_step_seconds, 60.0,
       fn opts -> AstroAlmanac.lunar_solar_eclipses_jd(:analytic, :tt, {jd0, jd1}, opts) end},
      {"EOP.finals_to_ut1_entries/2", :use_pole_rates, true,
       fn opts -> EOP.finals_to_ut1_entries(ctx.finals, opts) end},
      {"EOP.finals_to_iers2010_samples/2", :use_pole_rates, true,
       fn opts -> EOP.finals_to_iers2010_samples(ctx.finals, opts) end},
      {"EOP.finals_to_iers2010_provider/2", :use_pole_rates, true,
       fn opts -> EOP.finals_to_iers2010_provider(ctx.finals, opts) end},
      {"EOP.finals_to_iers2010_provider_with_leap_seconds/3", :use_pole_rates, true,
       fn opts -> EOP.finals_to_iers2010_provider_with_leap_seconds(ctx.finals, ctx.leap_file, opts) end},
      {"EOP.finals_to_polar_motion_samples/3", :use_pole_rates, true,
       fn opts -> EOP.finals_to_polar_motion_samples(ctx.finals, ctx.leap_file, opts) end},
      {"EOP.finals_to_polar_motion_provider/3", :use_pole_rates, true,
       fn opts -> EOP.finals_to_polar_motion_provider(ctx.finals, ctx.leap_file, opts) end},
      {"EOP.finals_bracket_iers2010_samples/3", :use_pole_rates, true,
       fn opts -> EOP.finals_bracket_iers2010_samples(ctx.finals, 60_310, opts) end},
      {"EOP.c04_to_iers2010_samples/2", :prefer_bulletin_b, true,
       fn opts -> EOP.c04_to_iers2010_samples(ctx.c04, opts) end},
      {"EOP.c04_to_iers2010_provider/2", :prefer_bulletin_b, true,
       fn opts -> EOP.c04_to_iers2010_provider(ctx.c04, opts) end},
      {"EOP.c04_to_iers2010_provider_with_leap_seconds/3", :prefer_bulletin_b, true,
       fn opts -> EOP.c04_to_iers2010_provider_with_leap_seconds(ctx.c04, ctx.leap_file, opts) end},
      {"EOP.c04_bracket_iers2010_samples/3", :prefer_bulletin_b, true,
       fn opts -> EOP.c04_bracket_iers2010_samples(ctx.c04, 60_310, opts) end},
      {"Almanac.parse_sem/3", :week_modulo_1024, true,
       fn opts -> Almanac.parse_sem(ctx.sem_bytes, ref_instant, opts) end},
      {"Almanac.parse_sem_bytes/3", :week_modulo_1024, true,
       fn opts -> Almanac.parse_sem_bytes(ctx.sem_bytes, ref_instant, opts) end},
      {"Almanac.parse_sem_with_reference_week/3", :week_modulo_1024, true,
       fn opts -> Almanac.parse_sem_with_reference_week(ctx.sem_bytes, 2402, opts) end},
      {"Almanac.parse_yuma/3", :week_modulo_1024, true,
       fn opts -> Almanac.parse_yuma(ctx.yuma_bytes, ref_instant, opts) end},
      {"Almanac.parse_yuma_bytes/3", :week_modulo_1024, true,
       fn opts -> Almanac.parse_yuma_bytes(ctx.yuma_bytes, ref_instant, opts) end},
      {"Almanac.parse_yuma_with_reference_week/3", :week_modulo_1024, true,
       fn opts -> Almanac.parse_yuma_with_reference_week(ctx.yuma_bytes, 2402, opts) end},
      {"Almanac.to_yuma/2", :rollover_modulus, 1024, fn opts -> Almanac.to_yuma(ctx.almanac, opts) end},
      {"Almanac.to_sem/3", :rollover_modulus, 1024, fn opts -> Almanac.to_sem(ctx.almanac, "TITLE", opts) end},
      {"IgsErp.evaluate_with_options/3", :prefer_bulletin_b, true,
       fn opts -> IgsErp.evaluate_with_options(ctx.erp, erp_instant, opts) end},
      {"IgsErp.evaluate_at_utc_mjd/3", :prefer_bulletin_b, true,
       fn opts -> IgsErp.evaluate_at_utc_mjd(ctx.erp, 60_345.0, opts) end},
      {"NMEA.parse_message/2", :heading_true_deg, 10.0, fn opts -> NMEA.parse_message("$GPHDT,10.0,T*17", opts) end},
      {"NMEA.parse_messages/2", :heading_true_deg, 10.0,
       fn opts -> NMEA.parse_messages("$GPHDT,10.0,T*17\r\n", opts) end},
      {"TerrainHorizon.compute/3", :reverse, true, fn opts -> TerrainHorizon.compute(ctx.dted, station, opts) end},
      {"TerrainHorizon.horizon_mask/3", :reverse, true,
       fn opts -> TerrainHorizon.horizon_mask(ctx.dted, station, opts) end},
      {"Geodesic.polygon_area_perimeter_with/2", :azimuth_step_deg, 1.0,
       fn opts -> Geodesic.polygon_area_perimeter_with(ring, opts) end},
      {"Geodesic.polygon_with_holes_area_perimeter_with/3", :azimuth_step_deg, 1.0,
       fn opts -> Geodesic.polygon_with_holes_area_perimeter_with(ring, [], opts) end},
      {"GeodesicEllipsoid.polygon_area_perimeter_with/3", :azimuth_step_deg, 1.0,
       fn opts -> GeodesicEllipsoid.polygon_area_perimeter_with(ellipsoid, ring, opts) end},
      {"GeodesicEllipsoid.polygon_with_holes_area_perimeter_with/4", :azimuth_step_deg, 1.0,
       fn opts -> GeodesicEllipsoid.polygon_with_holes_area_perimeter_with(ellipsoid, ring, [], opts) end},
      {"GeodesicPolygon.compute_with/2", :azimuth_step_deg, 1.0,
       fn opts -> GeodesicPolygon.compute_with(poly, opts) end},
      {"GeodesicPolygon.test_point_with/4", :azimuth_step_deg, 1.0,
       fn opts -> GeodesicPolygon.test_point_with(poly, 1.0, 0.0, opts) end},
      {"GeodesicPolygon.test_edge_with/4", :azimuth_step_deg, 1.0,
       fn opts -> GeodesicPolygon.test_edge_with(poly, 45.0, 1000.0, opts) end}
    ]

    for {label, cross_key, cross_val, fun} <- table do
      # 1. Plain map refused
      assert {:error, _} = fun.(%{}), "#{label} accepted %{} or raised"

      # 2. Unknown option name refused
      assert_error_mentions(fun.(bogus_option_name: true), :bogus_option_name, "#{label} (unknown)")

      # 3. An option that is nil is not stated
      plain = OptionProbe.outcome(fn -> fun.([]) end)

      for key <- OptionProbe.keys(fun) do
        assert OptionProbe.outcome(fn -> fun.([{key, nil}]) end) == plain, "#{label} (#{key}: nil)"
      end

      # 4. Option of another mode/policy refused with its name
      assert_error_mentions(fun.([{cross_key, cross_val}]), cross_key, "#{label} (cross-mode)")
    end

    # Confirm valid baseline options succeed on the LeastSquares linear and step entries
    assert {:ok, _} = LeastSquares.least_squares(linear_spec, [])
    assert {:ok, _} = LeastSquares.least_squares_drop_one(linear_spec, [])
    assert {:ok, _} = LeastSquares.compute_absolute_step_2point([1.0], [1.0], [])
  end

  test "SBAS and Positioning refuse malformed :glonass_channels options without raising", ctx do
    epoch = {{2020, 6, 25}, {0, 0, 0}}
    obs = [{"G01", 21_000_000.0}, {"G02", 22_000_000.0}, {"G03", 23_000_000.0}, {"G04", 24_000_000.0}]
    l1 = 1_575_420_000.0
    dops = [{"G01", 100.0, l1}, {"G02", -50.0, l1}, {"G03", 25.0, l1}, {"G04", -10.0, l1}]
    placement = SppPlacementOptions.new(obs)

    invalid_channels = [
      :bad,
      [1],
      [{1, 0}],
      %URI{},
      %{1 => 1 <<< 100},
      %{1 => :nan},
      %{-1 => 0},
      %{256 => 0},
      %{1 => 128},
      %{1 => -129},
      %{"R01" => 0}
    ]

    for bad <- invalid_channels do
      assert {:error, {:invalid_option, :glonass_channels}} =
               SBAS.solve_broadcast(ctx.nav, ctx.sbas_store, "S120", obs, epoch, glonass_channels: bad)

      assert {:error, {:invalid_option, :glonass_channels}} =
               SBAS.solve_broadcast_at_exact_epoch(
                 ctx.nav,
                 ctx.sbas_store,
                 "S120",
                 obs,
                 epoch,
                 ctx.exact_epoch,
                 glonass_channels: bad
               )

      assert {:error, {:invalid_option, :glonass_channels}} =
               Positioning.solve_with_doppler(ctx.nav, obs, dops, epoch, glonass_channels: bad)

      assert {:error, {:invalid_option, :glonass_channels}} =
               Positioning.solve_with_placement_pseudoranges(ctx.nav, obs, placement, epoch, glonass_channels: bad)
    end

    # Valid :glonass_channels passes option validation cleanly
    refute match?(
             {:error, {:invalid_option, :glonass_channels}},
             SBAS.solve_broadcast(ctx.nav, ctx.sbas_store, "S120", obs, epoch, glonass_channels: %{1 => 0})
           )

    refute match?(
             {:error, {:invalid_option, :glonass_channels}},
             SBAS.solve_broadcast_at_exact_epoch(
               ctx.nav,
               ctx.sbas_store,
               "S120",
               obs,
               epoch,
               ctx.exact_epoch,
               glonass_channels: %{1 => 0}
             )
           )
  end

  test "NMEA writers refuse unknown fields, cross-sentence fields, conflicting aliases, and bad containers" do
    writer_table = [
      {"write_gns/1", :heading_true_deg, 1.0, &NMEA.write_gns/1},
      {"write_gns/2", :heading_true_deg, 1.0, &NMEA.write_gns("GN", &1)},
      {"write_hdt/1", :rate_of_turn_deg_min, 1.0, &NMEA.write_hdt/1},
      {"write_hdt/2", :rate_of_turn_deg_min, 1.0, &NMEA.write_hdt("GP", &1)},
      {"write_ths/1", :rate_of_turn_deg_min, 1.0, &NMEA.write_ths/1},
      {"write_ths/2", :rate_of_turn_deg_min, 1.0, &NMEA.write_ths("GN", &1)},
      {"write_rot/1", :heading_true_deg, 1.0, &NMEA.write_rot/1},
      {"write_rot/2", :heading_true_deg, 1.0, &NMEA.write_rot("GP", &1)},
      {"write_vtg/1", :heading_true_deg, 1.0, &NMEA.write_vtg/1},
      {"write_vtg/2", :heading_true_deg, 1.0, &NMEA.write_vtg("GP", &1)},
      {"write_gst/1", :heading_true_deg, 1.0, &NMEA.write_gst/1},
      {"write_gst/2", :heading_true_deg, 1.0, &NMEA.write_gst("GN", &1)},
      {"write_proprietary/1", :heading_true_deg, 1.0, &NMEA.write_proprietary/1}
    ]

    for {label, cross_key, cross_val, fun} <- writer_table do
      assert_error_mentions(fun.(bogus_option_name: true), :bogus_option_name, "#{label} (unknown)")
      assert_error_mentions(fun.([{cross_key, cross_val}]), cross_key, "#{label} (cross-sentence)")
      assert {:error, _} = fun.([:not_a_keyword])
      assert {:error, _} = fun.(%URI{})
    end

    assert {:error, msg} = NMEA.write_gns("GN", time: "120000", time_seconds_of_day: 0.0)
    assert msg =~ "time"
    assert {:error, msg} = NMEA.write_gst("GN", time: "120000", time_seconds_of_day: 0.0)
    assert msg =~ "time"

    assert {:error, msg} =
             NMEA.write_proprietary(talker: "PUBX", fields: ["00"], checksum: :valid, include_checksum: true)

    assert msg =~ "checksum"
  end

  test "options contradicting input data are refused", ctx do
    # nnls_with_options explicit :n disagreeing with non-empty A width
    assert {:error, {:invalid_argument, "n", _}} =
             LeastSquares.nnls_with_options([[1.0, 2.0]], [1.0], n: 5)

    # Matching :n succeeds
    assert {:ok, _} = LeastSquares.nnls_with_options([[1.0, 2.0]], [1.0], n: 2)

    # SppPlacementOptions.beidou_if_bias_corrected contradicting kw opt
    obs = [{"G01", 21_000_000.0}, {"G02", 22_000_000.0}, {"G03", 23_000_000.0}, {"G04", 24_000_000.0}]
    placement = SppPlacementOptions.new(obs, beidou_if_bias_corrected: true)

    assert {:error, {:invalid_option, :beidou_if_bias_corrected}} =
             Positioning.solve_with_placement_pseudoranges(
               ctx.nav,
               obs,
               placement,
               {{2020, 6, 25}, {0, 0, 0}},
               beidou_if_bias_corrected: false
             )
  end

  test "exact passes, media, time format, and batch observable option functions refuse maps, unknown, unsupported, and conflicting options alongside valid calls",
       ctx do
    gs = %{latitude: 40.0, longitude: -105.0, altitude_m: 1600.0}
    win_start = ~U[2024-01-01 12:00:00Z]
    win_end = ~U[2024-01-01 13:00:00Z]
    tt_inst = {:julian_date, "TT", 2_460_310.5, 0.5}
    utc_inst = {:julian_date, "UTC", 2_460_310.5, 0.5}
    tai_inst = {:julian_date, "TAI", 2_460_310.5, 0.5}
    rx = {4_484_127.992325785, 550_581.6865701446, 4_487_560.540900275}
    sp3_ep = ~N[2020-06-24 12:00:00]
    sp3_req = [{"G21", rx, sp3_ep}]

    table = [
      {"Passes.predict_exact/5", :validity, :permissive,
       fn opts -> Passes.predict_exact(ctx.tle, gs, win_start, win_end, opts) end},
      {"Passes.predict_exact_with_validity/5", :parallel, true,
       fn opts -> Passes.predict_exact_with_validity(ctx.tle, gs, win_start, win_end, opts) end},
      {"Passes.look_angle_at_instant/4", :validity, :permissive,
       fn opts -> Passes.look_angle_at_instant(ctx.tle, tt_inst, gs, opts) end},
      {"Passes.look_angle_at_instant_with_validity/4", :parallel, true,
       fn opts -> Passes.look_angle_at_instant_with_validity(ctx.tle, tt_inst, gs, opts) end},
      {"Passes.look_angle_arc_at_instants/4", :validity, :permissive,
       fn opts -> Passes.look_angle_arc_at_instants(ctx.tle, [tt_inst], gs, opts) end},
      {"Passes.look_angle_arc_at_instants_with_validity/4", :parallel, true,
       fn opts -> Passes.look_angle_arc_at_instants_with_validity(ctx.tle, [tt_inst], gs, opts) end},
      {"Constellation.exact_passes/5", :validity, :permissive,
       fn opts -> Constellation.exact_passes(ctx.constellation, gs, win_start, win_end, opts) end},
      {"Constellation.exact_passes_detailed/5", :extrapolate, true,
       fn opts -> Constellation.exact_passes_detailed(ctx.constellation, gs, win_start, win_end, opts) end},
      {"Constellation.look_angle_arcs_at_instants/4", :validity, :permissive,
       fn opts -> Constellation.look_angle_arcs_at_instants(ctx.constellation, gs, [tt_inst], opts) end},
      {"Constellation.look_angle_arcs_at_instants_detailed/4", :extrapolate, true,
       fn opts -> Constellation.look_angle_arcs_at_instants_detailed(ctx.constellation, gs, [tt_inst], opts) end},
      {"Troposphere.mapping_at_rtklib_epoch/5", :validity, :strict,
       fn opts -> Troposphere.mapping_at_rtklib_epoch(30.0, 40.0, 100.0, ctx.rtk_epoch, opts) end},
      {"Troposphere.mapping_at_rtklib_epoch_detailed/5", :validity, :strict,
       fn opts -> Troposphere.mapping_at_rtklib_epoch_detailed(30.0, 40.0, 100.0, ctx.rtk_epoch, opts) end},
      {"Troposphere.zenith_delay/4", :validity, :strict,
       fn opts ->
         Troposphere.zenith_delay(
           45.0,
           100.0,
           %{pressure_hpa: 1013.25, temperature_k: 288.15, relative_humidity: 0.5},
           opts
         )
       end},
      {"Troposphere.zenith_delay_detailed/4", :validity, :strict,
       fn opts ->
         Troposphere.zenith_delay_detailed(
           45.0,
           100.0,
           %{pressure_hpa: 1013.25, temperature_k: 288.15, relative_humidity: 0.5},
           opts
         )
       end},
      {"Troposphere.mapping/5", :validity, :strict,
       fn opts -> Troposphere.mapping(30.0, 40.0, 100.0, sp3_ep, opts) end},
      {"Troposphere.mapping_detailed/5", :validity, :strict,
       fn opts -> Troposphere.mapping_detailed(30.0, 40.0, 100.0, sp3_ep, opts) end},
      {"Troposphere.zwd_zenith_wet_delay/2", :validity, :strict,
       fn opts -> Troposphere.zwd_zenith_wet_delay(1000.0, opts) end},
      {"Troposphere.zwd_zenith_wet_delay_detailed/2", :validity, :strict,
       fn opts -> Troposphere.zwd_zenith_wet_delay_detailed(1000.0, opts) end},
      {"Troposphere.zwd_slant_delay_xyz/4", :validity, :strict,
       fn opts ->
         Troposphere.zwd_slant_delay_xyz({15_000_000.0, 10_000_000.0, 18_000_000.0}, rx, 176, opts)
       end},
      {"Troposphere.zwd_slant_delay_xyz_detailed/4", :validity, :strict,
       fn opts ->
         Troposphere.zwd_slant_delay_xyz_detailed({15_000_000.0, 10_000_000.0, 18_000_000.0}, rx, 176, opts)
       end},
      {"Iso8601.parse_datetime/3", :date_format, :ordinal,
       fn opts -> Iso8601.parse_datetime("2024-01-01T12:00:00Z", :utc, opts) end},
      {"Iso8601.parse_instant/3", :date_format, :ordinal,
       fn opts -> Iso8601.parse_instant("2024-01-01T12:00:00Z", :utc, opts) end},
      {"Iso8601.format/2", :allow_24_hour, true, fn opts -> Iso8601.format(utc_inst, opts) end},
      {"Ccsds.cds_from_instant/2", :coarse_octets, 4, fn opts -> Ccsds.cds_from_instant(utc_inst, opts) end},
      {"Ccsds.decode_cds/2", :include_p_field, true, fn opts -> Ccsds.decode_cds(ctx.cds_bytes, opts) end},
      {"Ccsds.encode_cds/2", :implicit_p_field, 0x40, fn opts -> Ccsds.encode_cds(ctx.cds_time, opts) end},
      {"Ccsds.cuc_p_field_new/4", :include_p_field, true, fn opts -> Ccsds.cuc_p_field_new(false, 4, 2, opts) end},
      {"Ccsds.cuc_from_instant/2", :day_width, :bits_16, fn opts -> Ccsds.cuc_from_instant(tai_inst, opts) end},
      {"Ccsds.decode_cuc/2", :include_p_field, true, fn opts -> Ccsds.decode_cuc(ctx.cuc_bytes, opts) end},
      {"Ccsds.encode_cuc/2", :implicit_p_field, nil, fn opts -> Ccsds.encode_cuc(ctx.cuc_time, opts) end},
      {"Observables.predict_with_media/5", :parallel, true,
       fn opts -> Observables.predict_with_media(ctx.sp3, "G21", rx, sp3_ep, opts) end},
      {"Observables.predict_with_media_detailed/5", :parallel, true,
       fn opts -> Observables.predict_with_media_detailed(ctx.sp3, "G21", rx, sp3_ep, opts) end},
      {"Observables.predict_batch_with_media/3", :validity, :strict,
       fn opts -> Observables.predict_batch_with_media(ctx.sp3, sp3_req, opts) end},
      {"Observables.predict_batch_with_media_detailed/3", :validity, :strict,
       fn opts -> Observables.predict_batch_with_media_detailed(ctx.sp3, sp3_req, opts) end},
      {"BodyObserveOptions.new/1", :max_pdop, 1.0, fn opts -> BodyObserveOptions.new(opts) end},
      {"BodyFrames.observe_from_body_surface/4", :max_pdop, 1.0,
       fn opts -> BodyFrames.observe_from_body_surface(ctx.bf_obs, ctx.moon_me_orient, {:spk, ctx.bf_spk, 10}, opts) end},
      {"Broadcast.new/1", :max_pdop, 1.0, fn opts -> Broadcast.new(opts) end},
      {"Broadcast.encode_rinex_modern_nav/2", :max_pdop, 1.0,
       fn opts -> Broadcast.encode_rinex_modern_nav([ctx.modern_rec], opts) end},
      {"ModernBroadcastRecord.new/9", :max_pdop, 1.0,
       fn opts ->
         r = ctx.modern_rec

         ModernBroadcastRecord.new(
           r.satellite_id,
           r.message,
           r.clock_epoch,
           r.toc,
           r.toe,
           r.elements,
           r.clock,
           r.parameters,
           opts
         )
       end}
    ]

    for {label, cross_key, cross_val, fun} <- table do
      # Valid default call succeeds
      assert {:ok, _} = fun.([]), "#{label} valid baseline failed"
      # Plain map refused
      assert {:error, _} = fun.(%{}), "#{label} accepted %{} or raised"
      # Unknown option refused with its name
      assert_error_mentions(fun.(bogus_option_name: true), :bogus_option_name, "#{label} (unknown)")
      # Cross-mode / unsupported option refused with its name
      assert_error_mentions(fun.([{cross_key, cross_val}]), cross_key, "#{label} (cross-mode)")
    end

    # Conflicting step_seconds + coarse_step_seconds refused on exact pass finders
    conflict_opts = [step_seconds: 60.0, coarse_step_seconds: 60.0]
    assert {:error, _} = Passes.predict_exact(ctx.tle, gs, win_start, win_end, conflict_opts)
    assert {:error, _} = Passes.predict_exact_with_validity(ctx.tle, gs, win_start, win_end, conflict_opts)
    assert {:error, _} = Constellation.exact_passes(ctx.constellation, gs, win_start, win_end, conflict_opts)
    assert {:error, _} = Constellation.exact_passes_detailed(ctx.constellation, gs, win_start, win_end, conflict_opts)

    # Observables.predict_batch/3 and predict_batch_detailed/3 return per-row errors on invalid options
    for source <- [ctx.sp3, ctx.nav] do
      for batch_fn <- [&Observables.predict_batch/3, &Observables.predict_batch_detailed/3] do
        assert [{:error, _}] = batch_fn.(source, sp3_req, %{})
        assert [{:error, reason}] = batch_fn.(source, sp3_req, bogus_option_name: true)
        assert inspect(reason) =~ "bogus_option_name"
      end
    end

    assert [{:ok, _}] = Observables.predict_batch(ctx.sp3, sp3_req, [])
    assert [{:ok, _}] = Observables.predict_batch_detailed(ctx.sp3, sp3_req, [])
  end
end

defmodule Sidereon.ValidationOptions47Test do
  use ExUnit.Case, async: true

  import Bitwise

  alias Sidereon.Astro.Almanac, as: AstroAlmanac
  alias Sidereon.Conjunction
  alias Sidereon.EOP
  alias Sidereon.Geodesic
  alias Sidereon.Geodesic.{GeodesicEllipsoid, GeodesicPolygon}
  alias Sidereon.GNSS.{Almanac, Broadcast, IgsErp, NMEA, Positioning, SBAS, SP3}
  alias Sidereon.GNSS.Positioning.SppPlacementOptions
  alias Sidereon.GNSS.SBAS.IonoGrid
  alias Sidereon.GNSS.Time.ExactEpoch
  alias Sidereon.ILS
  alias Sidereon.LeastSquares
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
      tle: tle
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
    dops = [{"G01", 100.0}, {"G02", -50.0}, {"G03", 25.0}, {"G04", -10.0}]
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
      {"Positioning.solve_with_doppler (SP3)", :max_pdop, 1.0,
       fn opts -> Positioning.solve_with_doppler(ctx.sp3, obs, dops, epoch, opts) end},
      {"Positioning.solve_with_doppler (SP3 galileo_ionosphere)", :galileo_ionosphere, :nequick_g,
       fn opts -> Positioning.solve_with_doppler(ctx.sp3, obs, dops, epoch, opts) end},
      {"Positioning.solve_with_doppler (Broadcast)", :beidou_if_bias_corrected, true,
       fn opts -> Positioning.solve_with_doppler(ctx.nav, obs, dops, epoch, opts) end},
      {"Positioning.solve_with_placement_pseudoranges (SP3)", :earth_rotation, :range_derivative,
       fn opts -> Positioning.solve_with_placement_pseudoranges(ctx.sp3, obs, placement, epoch, opts) end},
      {"Positioning.solve_with_placement_pseudoranges (Broadcast)", :max_pdop, 1.0,
       fn opts -> Positioning.solve_with_placement_pseudoranges(ctx.nav, obs, placement, epoch, opts) end},
      {"Broadcast.load/2", :max_pdop, 1.0, fn opts -> Broadcast.load(ctx.nav_path, opts) end},
      {"Broadcast.parse/2", :max_pdop, 1.0, fn opts -> Broadcast.parse(ctx.nav_text, opts) end},
      {"SBAS.IonoGrid.new/3", :max_pdop, 1.0, fn opts -> IonoGrid.new(igps, 1, opts) end},
      {"SBAS.solve_broadcast/6", :earth_rotation, :range_derivative,
       fn opts -> SBAS.solve_broadcast(ctx.nav, ctx.sbas_store, "S120", obs, epoch, opts) end},
      {"SBAS.solve_broadcast_at_exact_epoch/7", :earth_rotation, :range_derivative,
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

      # 3. Option of another mode/policy refused with its name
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
    dops = [{"G01", 100.0}, {"G02", -50.0}, {"G03", 25.0}, {"G04", -10.0}]
    placement = SppPlacementOptions.new(obs)

    invalid_channels = [
      :bad,
      [1],
      [{1, 0}],
      %URI{},
      nil,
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
    # Finding 4: nnls_with_options explicit :n disagreeing with non-empty A width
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
end

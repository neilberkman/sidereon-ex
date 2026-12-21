defmodule Sidereon.ValidationNativeResults47Test do
  use ExUnit.Case, async: true

  alias Sidereon.Astro.BodyFrames

  alias Sidereon.Astro.BodyFrames.{
    BinaryPck,
    BinaryPckKernels,
    BodyEllipsoid,
    BodyFixedFrame,
    BodyFixedPositionKm,
    BodySurfaceObserver,
    PlanetographicPosition
  }

  alias Sidereon.CCSDS.TDM.WritePolicy
  alias Sidereon.{Conjunction, Constellation, Coordinates, EOP, Ephemeris, ExactPass, Forces, Passes}
  alias Sidereon.GNSS.{Broadcast, DGNSS, Ionosphere, Observables, RTCM, SBAS, SP3, Time, Troposphere}
  alias Sidereon.GNSS.Broadcast.{GroupDelays, ModernBroadcastRecord}
  alias Sidereon.GNSS.SBAS.IonoGrid
  alias Sidereon.GNSS.Time.{Ccsds, GpsCoord, Iso8601, RtklibEpoch}
  alias Sidereon.Terrain.MmapTerrain
  alias Sidereon.Terrain.MmapTerrain.{DtedTileListEntry, TerrainTileId}

  @fixtures Path.expand("fixtures", __DIR__)

  @iss_l1 "1 25544U 98067A   24001.50000000  .00016717  00000-0  10270-3 0  9009"
  @iss_l2 "2 25544  51.6416 247.4627 0006703 130.5360 325.0288 15.72125391563537"

  setup_all do
    nav = Broadcast.load!(Path.join(@fixtures, "nav/ESBC00DNK_R_20201770000_01D_MN.rnx"))
    sp3 = SP3.load!(Path.join(@fixtures, "sp3/GRG0MGXFIN_20201760000_01D_15M_ORB.SP3"))
    {:ok, ionex} = Ionosphere.parse_ionex(File.read!(Path.join(@fixtures, "synthetic_2map_7x7.20i")))
    {:ok, rtk_epoch} = RtklibEpoch.from_civil(2020, 6, 25, 0, 0, 0.0)
    {:ok, sp3_rtk_epoch} = RtklibEpoch.from_civil(2020, 6, 24, 1, 0, 0.0)
    {:ok, grid} = IonoGrid.new([{40.0, -100.0, 1.5, 0.25, 0.0}], 1)
    {:ok, tle} = Sidereon.parse_tle(@iss_l1, @iss_l2)
    constellation = Constellation.from_tles("test", [tle])
    dted_dir = Path.join(@fixtures, "dted/tiles")

    %{
      nav: nav,
      sp3: sp3,
      ionex: ionex,
      rtk_epoch: rtk_epoch,
      sp3_rtk_epoch: sp3_rtk_epoch,
      grid: grid,
      tle: tle,
      constellation: constellation,
      dted_dir: dted_dir
    }
  end

  test "every native-result wrapper returns {:error, _} at the top level on invalid input", ctx do
    good_dt = ~U[2024-01-01 12:00:00Z]
    bad_dt_struct = %{good_dt | month: 13}
    good_station = %{latitude: 40.0, longitude: -105.0, altitude_m: 0.0}
    bad_station = %{latitude: 95.0, longitude: 0.0, altitude_m: 0.0}

    bad_msm = %{
      message_type: 1074,
      constellation: :unknown_constellation,
      station_id: 0,
      epoch_ms: 0,
      multiple_message: false,
      iods: 0,
      clock_steering: 0,
      external_clock: 0,
      smoothing: false,
      smoothing_interval: 0,
      satellites: [],
      signals: [],
      cells: []
    }

    table = [
      # New 4.7 wrappers
      {"SBAS.IonoGrid.new/3", fn -> IonoGrid.new([{40.0, -100.0, 1.5, 0.25, 0.0}], 1, variance_model: :bogus) end},
      {"SBAS.IonoGrid.with_variance_model/2", fn -> IonoGrid.with_variance_model(ctx.grid, :bogus) end},
      {"SBAS.IonoGrid.slant_delay_m/5",
       fn -> IonoGrid.slant_delay_m(ctx.grid, {95.0, -100.0, 0.0}, 45.0, 90.0, 1.57542e9) end},
      {"SBAS.IonoGrid.slant_variance_m2/6",
       fn -> IonoGrid.slant_variance_m2(ctx.grid, {95.0, -100.0, 0.0}, 45.0, 90.0, 1.57542e9, 700_000_000.0) end},
      {"SBAS.IonoGrid.slant_variance_do229_m2/5",
       fn -> IonoGrid.slant_variance_do229_m2(ctx.grid, {95.0, -100.0, 0.0}, 45.0, 90.0, 1.57542e9) end},
      {"SBAS.IonoGrid.slant_variance_m2_with_model/7 (lat)",
       fn ->
         IonoGrid.slant_variance_m2_with_model(
           ctx.grid,
           {95.0, -100.0, 0.0},
           45.0,
           90.0,
           1.57542e9,
           700_000_000.0,
           :do229
         )
       end},
      {"SBAS.IonoGrid.slant_variance_m2_with_model/7 (model)",
       fn ->
         IonoGrid.slant_variance_m2_with_model(
           ctx.grid,
           {40.0, -100.0, 0.0},
           45.0,
           90.0,
           1.57542e9,
           700_000_000.0,
           :bogus
         )
       end},
      {"Broadcast.beidou_ionosphere_free_code_at/5",
       fn -> Broadcast.beidou_ionosphere_free_code_at(ctx.nav, "G00", ctx.rtk_epoch, 2.0e7, 2.0e7) end},
      # Propagation, constellation, and ephemeris wrappers
      {"Passes.predict/4",
       fn -> Passes.predict(ctx.tle, bad_station, good_dt, DateTime.add(good_dt, 3600, :second)) end},
      {"Constellation.look_angle_arcs/3",
       fn -> Constellation.look_angle_arcs(ctx.constellation, good_station, [bad_dt_struct]) end},
      {"Constellation.ground_tracks/2", fn -> Constellation.ground_tracks(ctx.constellation, [bad_dt_struct]) end},
      {"Constellation.passes/4",
       fn -> Constellation.passes(ctx.constellation, good_station, bad_dt_struct, good_dt) end},
      {"Constellation.visible_from/3", fn -> Constellation.visible_from(ctx.constellation, bad_station, good_dt) end},
      {"Ephemeris.position/4 (et_from_utc)",
       fn -> Ephemeris.position(%Ephemeris{handle: make_ref()}, :sun, :earth, bad_dt_struct) end},
      {"Ephemeris.position/4 (et_from_split)",
       fn -> Ephemeris.position(%Ephemeris{handle: make_ref()}, :sun, :earth, 1.0e308) end},
      # Solid earth tide and RTCM wrappers
      {"Sidereon.solid_earth_tide/8",
       fn ->
         Sidereon.solid_earth_tide({6.378e6, 0.0, 0.0}, 2024, 13, 1, 0.0, {1.5e11, 0.0, 0.0}, {3.8e8, 0.0, 0.0}, [])
       end},
      {"Sidereon.solid_earth_pole_tide/7",
       fn -> Sidereon.solid_earth_pole_tide({6.378e6, 0.0, 0.0}, 2024, 13, 1, 0.0, 0.1, 0.2) end},
      {"RTCM.msm_lli/1", fn -> RTCM.msm_lli([bad_msm]) end},
      # Wrappers whose Elixir guards reject invalid inputs before calling infallible NIFs
      {"TDM.WritePolicy.as_read/1", fn -> WritePolicy.as_read(%{bad: true}) end},
      {"Forces.parameters/1", fn -> Forces.parameters(:not_a_model) end},
      {"Forces.parameter_count/1", fn -> Forces.parameter_count(:not_a_model) end},
      {"Forces.composite (native_model)",
       fn -> Forces.parameters(%Forces.CompositeForceModel{models: [:not_a_model]}) end},
      {"SBAS.ready_geos/2", fn -> SBAS.ready_geos(SBAS.new(), :bad_epoch) end},
      {"GNSS.Time.epoch_to_split_jd/1", fn -> Time.epoch_to_split_jd(:bad_epoch) end},
      {"GNSS.Time.second_of_day/1", fn -> Time.second_of_day(:bad_epoch) end},
      {"GNSS.Time.day_of_year/1", fn -> Time.day_of_year(:bad_epoch) end},
      {"GNSS.Time.epoch_to_j2000_seconds/1", fn -> Time.epoch_to_j2000_seconds(:bad_epoch) end},
      {"GNSS.Time.epoch_to_j2000_seconds_fractional/1", fn -> Time.epoch_to_j2000_seconds_fractional(:bad_epoch) end}
    ]

    for {label, fun} <- table do
      result = fun.()

      refute match?({:ok, {:error, _}}, result),
             "#{label} leaked nested error inside :ok: #{inspect(result)}"

      assert match?({:error, _}, result),
             "#{label} expected {:error, _} at top level, got: #{inspect(result)}"
    end
  end

  test "all exact-pass, covariance, time-format, media-batch, terrain-builder, and DGNSS wrappers return top-level {:error, _} next to valid calls",
       ctx do
    good_dt = ~U[2024-01-01 12:00:00Z]
    win_end = DateTime.add(good_dt, 3600, :second)
    good_station = %{latitude: 40.0, longitude: -105.0, altitude_m: 1600.0}
    bad_station = %{latitude: 95.0, longitude: 0.0, altitude_m: 0.0}
    tt_inst = {:julian_date, "TT", 2_460_310.5, 0.5}
    utc_inst = {:julian_date, "UTC", 2_460_310.5, 0.5}
    tai_inst = {:julian_date, "TAI", 2_460_310.5, 0.5}
    bad_inst = {:julian_date, "NOPE", 2_460_310.5, 0.5}
    met = %{pressure_hpa: 1013.25, temperature_k: 288.15, relative_humidity: 0.5}
    eye3 = [[1.0, 0.0, 0.0], [0.0, 1.0, 0.0], [0.0, 0.0, 1.0]]
    rx = {4_484_127.992325785, 550_581.6865701446, 4_487_560.540900275}
    sp3_ep = ~N[2020-06-24 12:00:00]

    {:ok, [exact_pass | _]} =
      Passes.predict_exact(ctx.tle, good_station, good_dt, DateTime.add(good_dt, 86_400, :second))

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

    dted_entries = [
      DtedTileListEntry.new(TerrainTileId.new(36, -106), Path.join(ctx.dted_dir, "n36_w106_1arc_v3.dt2"))
    ]

    pairs = [
      {"ExactPass.to_utc_pass/1", fn -> ExactPass.to_utc_pass(exact_pass) end, fn -> ExactPass.to_utc_pass(:bad) end},
      {"Passes.predict_exact/5", fn -> Passes.predict_exact(ctx.tle, good_station, good_dt, win_end) end,
       fn -> Passes.predict_exact(ctx.tle, bad_station, good_dt, win_end) end},
      {"Passes.predict_exact_with_validity/5",
       fn -> Passes.predict_exact_with_validity(ctx.tle, good_station, good_dt, win_end) end,
       fn -> Passes.predict_exact_with_validity(ctx.tle, bad_station, good_dt, win_end) end},
      {"Passes.pass_instant_to_utc_epoch/1", fn -> Passes.pass_instant_to_utc_epoch(tt_inst) end,
       fn -> Passes.pass_instant_to_utc_epoch(bad_inst) end},
      {"Passes.look_angle_at_instant/4", fn -> Passes.look_angle_at_instant(ctx.tle, tt_inst, good_station) end,
       fn -> Passes.look_angle_at_instant(ctx.tle, tt_inst, bad_station) end},
      {"Passes.look_angle_at_instant_with_validity/4",
       fn -> Passes.look_angle_at_instant_with_validity(ctx.tle, tt_inst, good_station) end,
       fn -> Passes.look_angle_at_instant_with_validity(ctx.tle, tt_inst, bad_station) end},
      {"Passes.look_angle_arc_at_instants/4",
       fn -> Passes.look_angle_arc_at_instants(ctx.tle, [tt_inst], good_station) end,
       fn -> Passes.look_angle_arc_at_instants(ctx.tle, [tt_inst], bad_station) end},
      {"Passes.look_angle_arc_at_instants_with_validity/4",
       fn -> Passes.look_angle_arc_at_instants_with_validity(ctx.tle, [tt_inst], good_station) end,
       fn -> Passes.look_angle_arc_at_instants_with_validity(ctx.tle, [tt_inst], bad_station) end},
      {"Constellation.exact_passes/5",
       fn -> Constellation.exact_passes(ctx.constellation, good_station, good_dt, win_end) end,
       fn -> Constellation.exact_passes(ctx.constellation, good_station, %{good_dt | month: 13}, win_end) end},
      {"Constellation.exact_passes_detailed/5",
       fn -> Constellation.exact_passes_detailed(ctx.constellation, good_station, good_dt, win_end) end,
       fn -> Constellation.exact_passes_detailed(ctx.constellation, good_station, %{good_dt | month: 13}, win_end) end},
      {"Constellation.look_angle_arcs_at_instants/4",
       fn -> Constellation.look_angle_arcs_at_instants(ctx.constellation, good_station, [tt_inst]) end,
       fn -> Constellation.look_angle_arcs_at_instants(ctx.constellation, good_station, [bad_inst]) end},
      {"Constellation.look_angle_arcs_at_instants_detailed/4",
       fn -> Constellation.look_angle_arcs_at_instants_detailed(ctx.constellation, good_station, [tt_inst]) end,
       fn -> Constellation.look_angle_arcs_at_instants_detailed(ctx.constellation, good_station, [bad_inst]) end},
      {"Troposphere.mapping_at_rtklib_epoch/5",
       fn -> Troposphere.mapping_at_rtklib_epoch(30.0, 40.0, 100.0, ctx.rtk_epoch) end,
       fn -> Troposphere.mapping_at_rtklib_epoch(-5.0, 40.0, 100.0, ctx.rtk_epoch) end},
      {"Troposphere.mapping_at_rtklib_epoch_detailed/5",
       fn -> Troposphere.mapping_at_rtklib_epoch_detailed(30.0, 40.0, 100.0, ctx.rtk_epoch) end,
       fn -> Troposphere.mapping_at_rtklib_epoch_detailed(-5.0, 40.0, 100.0, ctx.rtk_epoch) end},
      {"Troposphere.slant_delay_at_rtklib_epoch/6",
       fn -> Troposphere.slant_delay_at_rtklib_epoch(30.0, 40.0, -105.0, 100.0, met, ctx.rtk_epoch) end,
       fn -> Troposphere.slant_delay_at_rtklib_epoch(30.0, 95.0, -105.0, 100.0, met, ctx.rtk_epoch) end},
      {"Troposphere.slant_delay_at_rtklib_epoch_detailed/6",
       fn -> Troposphere.slant_delay_at_rtklib_epoch_detailed(30.0, 40.0, -105.0, 100.0, met, ctx.rtk_epoch) end,
       fn -> Troposphere.slant_delay_at_rtklib_epoch_detailed(30.0, 95.0, -105.0, 100.0, met, ctx.rtk_epoch) end},
      {"Ionosphere.ionex_slant_delay_at_rtklib_epoch/8",
       fn ->
         Ionosphere.ionex_slant_delay_at_rtklib_epoch(
           ctx.ionex,
           35.0,
           -15.0,
           180.0,
           45.0,
           ctx.sp3_rtk_epoch,
           1.57542e9
         )
       end,
       fn ->
         Ionosphere.ionex_slant_delay_at_rtklib_epoch(
           ctx.ionex,
           95.0,
           -15.0,
           180.0,
           45.0,
           ctx.sp3_rtk_epoch,
           1.57542e9
         )
       end},
      {"Ionosphere.ionex_slant_evaluation_at_rtklib_epoch/9",
       fn ->
         Ionosphere.ionex_slant_evaluation_at_rtklib_epoch(
           ctx.ionex,
           35.0,
           -15.0,
           180.0,
           45.0,
           ctx.sp3_rtk_epoch,
           1.57542e9,
           coverage: :hold
         )
       end,
       fn ->
         Ionosphere.ionex_slant_evaluation_at_rtklib_epoch(
           ctx.ionex,
           95.0,
           -15.0,
           180.0,
           45.0,
           ctx.sp3_rtk_epoch,
           1.57542e9,
           coverage: :strict
         )
       end},
      {"Coordinates.teme_to_gcrs_matrix/1", fn -> Coordinates.teme_to_gcrs_matrix(good_dt) end,
       fn -> Coordinates.teme_to_gcrs_matrix({{2020, 2, 30}, {0, 0, 0}}) end},
      {"Conjunction.teme_to_gcrs_position_covariance/2",
       fn -> Conjunction.teme_to_gcrs_position_covariance(eye3, {2_460_310.5, 0.5}) end,
       fn -> Conjunction.teme_to_gcrs_position_covariance([[1.0]], {2_460_310.5, 0.5}) end},
      {"EOP.time_scales_from_tt_split/2", fn -> EOP.time_scales_from_tt_split(2_460_310.5, 0.5) end,
       fn -> EOP.time_scales_from_tt_split(:nan, 0.5) end},
      {"EOP.time_scales_from_tt_split_validated/3",
       fn -> EOP.time_scales_from_tt_split_validated(2_460_310.5, 0.5, :strict) end,
       fn -> EOP.time_scales_from_tt_split_validated(2_460_310.5, 0.5, :bad) end},
      {"Time.time_scales_from_tt_split/2", fn -> Time.time_scales_from_tt_split(2_460_310.5, 0.5) end,
       fn -> Time.time_scales_from_tt_split(:nan, 0.5) end},
      {"Time.time_scales_from_tt_split_validated/3",
       fn -> Time.time_scales_from_tt_split_validated(2_460_310.5, 0.5, :strict) end,
       fn -> Time.time_scales_from_tt_split_validated(2_460_310.5, 0.5, :bad) end},
      {"Iso8601.parse_datetime/3", fn -> Iso8601.parse_datetime("2024-01-01T12:00:00Z", :utc) end,
       fn -> Iso8601.parse_datetime("not-a-timestamp", :utc) end},
      {"Iso8601.parse_instant/3", fn -> Iso8601.parse_instant("2024-01-01T12:00:00Z", :utc) end,
       fn -> Iso8601.parse_instant("not-a-timestamp", :utc) end},
      {"Iso8601.to_time_scales/1", fn -> Iso8601.to_time_scales(iso_dt) end, fn -> Iso8601.to_time_scales(:bad) end},
      {"Iso8601.format_fixed/2", fn -> Iso8601.format_fixed(utc_inst, 3) end,
       fn -> Iso8601.format_fixed(utc_inst, 99) end},
      {"Iso8601.format_full/1", fn -> Iso8601.format_full(utc_inst) end, fn -> Iso8601.format_full(bad_inst) end},
      {"Iso8601.format/2", fn -> Iso8601.format(utc_inst, date_format: :ordinal) end,
       fn -> Iso8601.format(utc_inst, date_format: :bad) end},
      {"GpsCoord.seconds_new/3", fn -> GpsCoord.seconds_new(:gps, 100, 0.5) end,
       fn -> GpsCoord.seconds_new(:bad, 100, 0.5) end},
      {"GpsCoord.seconds_from_float/2", fn -> GpsCoord.seconds_from_float(:gps, 100.5) end,
       fn -> GpsCoord.seconds_from_float(:gps, :nan) end},
      {"GpsCoord.seconds_to_float/1", fn -> GpsCoord.seconds_to_float(gps_sec) end,
       fn -> GpsCoord.seconds_to_float(:bad) end},
      {"GpsCoord.seconds_to_instant/1", fn -> GpsCoord.seconds_to_instant(gps_sec) end,
       fn -> GpsCoord.seconds_to_instant(:bad) end},
      {"GpsCoord.seconds_from_instant/1", fn -> GpsCoord.seconds_from_instant(tai_inst) end,
       fn -> GpsCoord.seconds_from_instant(bad_inst) end},
      {"GpsCoord.instant_from_gps_coord_seconds/2", fn -> GpsCoord.instant_from_gps_coord_seconds(:gps, 100.5) end,
       fn -> GpsCoord.instant_from_gps_coord_seconds(:gps, :nan) end},
      {"GpsCoord.instant_to_gps_coord_seconds/1", fn -> GpsCoord.instant_to_gps_coord_seconds(tai_inst) end,
       fn -> GpsCoord.instant_to_gps_coord_seconds(bad_inst) end},
      {"GpsCoord.days_new/3", fn -> GpsCoord.days_new(:gps, 100, 0.5) end, fn -> GpsCoord.days_new(:bad, 100, 0.5) end},
      {"GpsCoord.days_to_float/1", fn -> GpsCoord.days_to_float(gps_days) end, fn -> GpsCoord.days_to_float(:bad) end},
      {"GpsCoord.days_to_instant/1", fn -> GpsCoord.days_to_instant(gps_days) end,
       fn -> GpsCoord.days_to_instant(:bad) end},
      {"GpsCoord.days_from_instant/1", fn -> GpsCoord.days_from_instant(tai_inst) end,
       fn -> GpsCoord.days_from_instant(bad_inst) end},
      {"GpsCoord.mjd_split_new/3", fn -> GpsCoord.mjd_split_new(:tt, 60_000.0, 0.5) end,
       fn -> GpsCoord.mjd_split_new(:tt, :nan, 0.5) end},
      {"GpsCoord.mjd_split_to_mjd/1", fn -> GpsCoord.mjd_split_to_mjd(mjd_split) end,
       fn -> GpsCoord.mjd_split_to_mjd(:bad) end},
      {"GpsCoord.mjd_split_to_instant/1", fn -> GpsCoord.mjd_split_to_instant(mjd_split) end,
       fn -> GpsCoord.mjd_split_to_instant(:bad) end},
      {"GpsCoord.mjd_split_from_instant/1", fn -> GpsCoord.mjd_split_from_instant(tt_inst) end,
       fn -> GpsCoord.mjd_split_from_instant(bad_inst) end},
      {"Ccsds.cds_p_field_new/3", fn -> Ccsds.cds_p_field_new(false, :bits_16, :none) end,
       fn -> Ccsds.cds_p_field_new(false, :bad, :none) end},
      {"Ccsds.cds_p_field_from_byte/1", fn -> Ccsds.cds_p_field_from_byte(0x40) end,
       fn -> Ccsds.cds_p_field_from_byte(0x00) end},
      {"Ccsds.cds_p_field_to_byte/1", fn -> Ccsds.cds_p_field_to_byte(cds_pf) end,
       fn -> Ccsds.cds_p_field_to_byte(:bad) end},
      {"Ccsds.cds_new/5", fn -> Ccsds.cds_new(:standard_1958, :bits_16, 24_000, 1000, :none) end,
       fn -> Ccsds.cds_new(:standard_1958, :bits_16, 99_999, 1000, :none) end},
      {"Ccsds.cds_p_field/1", fn -> Ccsds.cds_p_field(cds_time) end, fn -> Ccsds.cds_p_field(:bad) end},
      {"Ccsds.cds_p_field_byte/1", fn -> Ccsds.cds_p_field_byte(cds_time) end, fn -> Ccsds.cds_p_field_byte(:bad) end},
      {"Ccsds.cds_epoch_mjd/1", fn -> Ccsds.cds_epoch_mjd(cds_time) end, fn -> Ccsds.cds_epoch_mjd(:bad) end},
      {"Ccsds.cds_to_instant/1", fn -> Ccsds.cds_to_instant(cds_time) end, fn -> Ccsds.cds_to_instant(:bad) end},
      {"Ccsds.cds_from_instant/2", fn -> Ccsds.cds_from_instant(utc_inst) end,
       fn -> Ccsds.cds_from_instant(tai_inst) end},
      {"Ccsds.decode_cds/2", fn -> Ccsds.decode_cds(cds_bytes) end, fn -> Ccsds.decode_cds(<<>>) end},
      {"Ccsds.encode_cds/2", fn -> Ccsds.encode_cds(cds_time) end, fn -> Ccsds.encode_cds(:bad) end},
      {"Ccsds.cuc_p_field_new/4", fn -> Ccsds.cuc_p_field_new(false, 4, 2) end,
       fn -> Ccsds.cuc_p_field_new(false, 9, 2) end},
      {"Ccsds.cuc_p_field_from_bytes/1", fn -> Ccsds.cuc_p_field_from_bytes(cuc_pf_bytes) end,
       fn -> Ccsds.cuc_p_field_from_bytes(<<>>) end},
      {"Ccsds.cuc_p_field_to_bytes/1", fn -> Ccsds.cuc_p_field_to_bytes(cuc_pf) end,
       fn -> Ccsds.cuc_p_field_to_bytes(:bad) end},
      {"Ccsds.cuc_new/5", fn -> Ccsds.cuc_new(:standard_1958_tai, 4, 2, 1000, 0) end,
       fn -> Ccsds.cuc_new(:standard_1958_tai, 9, 2, 1000, 0) end},
      {"Ccsds.cuc_p_field/1", fn -> Ccsds.cuc_p_field(cuc_time) end, fn -> Ccsds.cuc_p_field(:bad) end},
      {"Ccsds.cuc_to_instant/1", fn -> Ccsds.cuc_to_instant(cuc_time) end, fn -> Ccsds.cuc_to_instant(:bad) end},
      {"Ccsds.cuc_from_instant/2", fn -> Ccsds.cuc_from_instant(tai_inst) end,
       fn -> Ccsds.cuc_from_instant(utc_inst) end},
      {"Ccsds.decode_cuc/2", fn -> Ccsds.decode_cuc(cuc_bytes) end, fn -> Ccsds.decode_cuc(<<>>) end},
      {"Ccsds.encode_cuc/2", fn -> Ccsds.encode_cuc(cuc_time) end, fn -> Ccsds.encode_cuc(:bad) end},
      {"Observables.predict_with_media/5", fn -> Observables.predict_with_media(ctx.sp3, "G21", rx, sp3_ep) end,
       fn -> Observables.predict_with_media(ctx.sp3, "G99", rx, sp3_ep) end},
      {"Observables.predict_with_media_detailed/5",
       fn -> Observables.predict_with_media_detailed(ctx.sp3, "G21", rx, sp3_ep) end,
       fn -> Observables.predict_with_media_detailed(ctx.sp3, "G99", rx, sp3_ep) end},
      {"Observables.predict_batch_with_media/3",
       fn -> Observables.predict_batch_with_media(ctx.sp3, [{"G21", rx, sp3_ep}]) end,
       fn -> Observables.predict_batch_with_media(:bad, [{"G21", rx, sp3_ep}]) end},
      {"Observables.predict_batch_with_media_detailed/3",
       fn -> Observables.predict_batch_with_media_detailed(ctx.sp3, [{"G21", rx, sp3_ep}]) end,
       fn -> Observables.predict_batch_with_media_detailed(:bad, [{"G21", rx, sp3_ep}]) end},
      {"MmapTerrain.from_dted_tree/1", fn -> MmapTerrain.from_dted_tree(ctx.dted_dir) end,
       fn -> MmapTerrain.from_dted_tree(Path.join(ctx.dted_dir, "missing")) end},
      {"MmapTerrain.from_dted_tile_list/1", fn -> MmapTerrain.from_dted_tile_list(dted_entries) end,
       fn -> MmapTerrain.from_dted_tile_list([:bad]) end},
      {"DGNSS.corrections/5", fn -> DGNSS.corrections(ctx.sp3, rx, [{"G21", 2.1e7}], sp3_ep) end,
       fn -> DGNSS.corrections(ctx.sp3, rx, [{"G05", 2.1e7}, {"G5", 2.1e7}], sp3_ep) end},
      {"Sidereon.predict_exact_passes/5",
       fn -> Sidereon.predict_exact_passes(ctx.tle, good_station, good_dt, win_end) end,
       fn -> Sidereon.predict_exact_passes(ctx.tle, bad_station, good_dt, win_end) end},
      {"Sidereon.predict_exact_passes_with_validity/5",
       fn -> Sidereon.predict_exact_passes_with_validity(ctx.tle, good_station, good_dt, win_end) end,
       fn -> Sidereon.predict_exact_passes_with_validity(ctx.tle, bad_station, good_dt, win_end) end},
      {"Sidereon.pass_instant_to_utc_epoch/1", fn -> Sidereon.pass_instant_to_utc_epoch(tt_inst) end,
       fn -> Sidereon.pass_instant_to_utc_epoch(bad_inst) end},
      {"Sidereon.look_angle_at_instant/4", fn -> Sidereon.look_angle_at_instant(ctx.tle, tt_inst, good_station) end,
       fn -> Sidereon.look_angle_at_instant(ctx.tle, tt_inst, bad_station) end},
      {"Sidereon.look_angle_at_instant_with_validity/4",
       fn -> Sidereon.look_angle_at_instant_with_validity(ctx.tle, tt_inst, good_station) end,
       fn -> Sidereon.look_angle_at_instant_with_validity(ctx.tle, tt_inst, bad_station) end},
      {"Sidereon.look_angle_arc_at_instants/4",
       fn -> Sidereon.look_angle_arc_at_instants(ctx.tle, [tt_inst], good_station) end,
       fn -> Sidereon.look_angle_arc_at_instants(ctx.tle, [tt_inst], bad_station) end},
      {"Sidereon.look_angle_arc_at_instants_with_validity/4",
       fn -> Sidereon.look_angle_arc_at_instants_with_validity(ctx.tle, [tt_inst], good_station) end,
       fn -> Sidereon.look_angle_arc_at_instants_with_validity(ctx.tle, [tt_inst], bad_station) end},
      {"Sidereon.teme_to_gcrs_position_covariance/2",
       fn -> Sidereon.teme_to_gcrs_position_covariance(eye3, {2_460_310.5, 0.5}) end,
       fn -> Sidereon.teme_to_gcrs_position_covariance([[1.0]], {2_460_310.5, 0.5}) end},
      {"Troposphere.zwd_zenith_wet_delay/2", fn -> Troposphere.zwd_zenith_wet_delay(1000.0) end,
       fn -> Troposphere.zwd_zenith_wet_delay(1000.0, wet_scale_height_m: -1.0) end},
      {"Troposphere.zwd_zenith_wet_delay_detailed/2", fn -> Troposphere.zwd_zenith_wet_delay_detailed(1000.0) end,
       fn -> Troposphere.zwd_zenith_wet_delay_detailed(1000.0, wet_scale_height_m: -1.0) end},
      {"Troposphere.zwd_slant_delay_xyz/4",
       fn -> Troposphere.zwd_slant_delay_xyz({15_000_000.0, 10_000_000.0, 18_000_000.0}, rx, 176) end,
       fn -> Troposphere.zwd_slant_delay_xyz({15_000_000.0, 10_000_000.0, 18_000_000.0}, rx, 0) end},
      {"Troposphere.zwd_slant_delay_xyz_detailed/4",
       fn -> Troposphere.zwd_slant_delay_xyz_detailed({15_000_000.0, 10_000_000.0, 18_000_000.0}, rx, 176) end,
       fn -> Troposphere.zwd_slant_delay_xyz_detailed({15_000_000.0, 10_000_000.0, 18_000_000.0}, rx, 0) end}
    ]

    {:ok, bf_pck} = BinaryPck.load(Path.join(@fixtures, "body_frames/moon_pa_de440_excerpt.bpc"))
    {:ok, bf_pool} = BinaryPckKernels.push(BinaryPckKernels.new(), bf_pck)
    {:ok, bf_spk} = Ephemeris.load(Path.join(@fixtures, "body_frames/moon_mars_de440s_excerpt.bsp"))
    {:ok, mars_frame} = BodyFixedFrame.iau(:mars)
    {:ok, moon_me_frame} = BodyFixedFrame.moon_me(:de440)
    {:ok, mars_ell} = BodyEllipsoid.from_iau_body(:mars)
    {:ok, moon_ell} = BodyEllipsoid.from_iau_body(:moon)
    {:ok, moon_me_orient} = BodyFrames.moon_me_orientation_from_pck(bf_pck, :de440, 755_000_000.5)
    {:ok, mars_pos} = BodyFixedPositionKm.new(mars_frame, {3396.19, 0.0, 0.0})
    {:ok, mars_obs_pos} = BodyFixedPositionKm.new(mars_frame, {10_000.0, 0.0, 0.0})
    {:ok, mars_sun_pos} = BodyFixedPositionKm.new(mars_frame, {1.5e8, 0.0, 0.0})
    {:ok, pgr} = PlanetographicPosition.from_degrees(23.47297, 0.67408, 0.0, :east)
    {:ok, moon_obs} = BodySurfaceObserver.from_planetographic(moon_me_frame, moon_ell, pgr)

    pairs =
      pairs ++
        [
          {"BodyFrames.iau_orientation/2", fn -> BodyFrames.iau_orientation(:mars, 0.0) end,
           fn -> BodyFrames.iau_orientation(:mars, :nan) end},
          {"BodyFrames.iau_orientation_by_naif_id/2", fn -> BodyFrames.iau_orientation_by_naif_id(499, 0.0) end,
           fn -> BodyFrames.iau_orientation_by_naif_id(99_999, 0.0) end},
          {"BodyFrames.parse_daf_pck/1",
           fn ->
             BodyFrames.parse_daf_pck(File.read!(Path.join(@fixtures, "body_frames/moon_pa_de440_excerpt.bpc")))
           end, fn -> BodyFrames.parse_daf_pck(<<"bad">>) end},
          {"BinaryPck.from_bytes/1",
           fn -> BinaryPck.from_bytes(File.read!(Path.join(@fixtures, "body_frames/moon_pa_de440_excerpt.bpc"))) end,
           fn -> BinaryPck.from_bytes(<<"bad">>) end},
          {"BinaryPck.orientation/4", fn -> BinaryPck.orientation(bf_pck, 31_008, 301, 755_000_000.5) end,
           fn -> BinaryPck.orientation(bf_pck, 99_999, 301, 755_000_000.5) end},
          {"BinaryPckKernels.orientation/4",
           fn -> BinaryPckKernels.orientation(bf_pool, 31_008, 301, 755_000_000.5) end,
           fn -> BinaryPckKernels.orientation(bf_pool, 99_999, 301, 755_000_000.5) end},
          {"BodyFrames.moon_pa_orientation_from_pck/3",
           fn -> BodyFrames.moon_pa_orientation_from_pck(bf_pck, :de440, 755_000_000.5) end,
           fn -> BodyFrames.moon_pa_orientation_from_pck(bf_pck, :de440, -1.0e12) end},
          {"BodyEllipsoid.triaxial/3", fn -> BodyEllipsoid.triaxial(13.0, 11.4, 9.1) end,
           fn -> BodyEllipsoid.triaxial(-1.0, 11.4, 9.1) end},
          {"BodyFrames.sub_observer_point_on_body/3",
           fn -> BodyFrames.sub_observer_point_on_body(mars_ell, mars_obs_pos, :near_point) end,
           fn -> BodyFrames.sub_observer_point_on_body(mars_ell, mars_obs_pos, :invalid) end},
          {"BodyFrames.surface_illumination_angles/4",
           fn -> BodyFrames.surface_illumination_angles(mars_ell, mars_pos, mars_sun_pos, mars_obs_pos) end,
           fn -> BodyFrames.surface_illumination_angles(mars_ell, mars_pos, mars_pos, mars_obs_pos) end},
          {"BodyFrames.observe_from_body_surface/4",
           fn -> BodyFrames.observe_from_body_surface(moon_obs, moon_me_orient, {:spk, bf_spk, 10}) end,
           fn -> BodyFrames.observe_from_body_surface(moon_obs, moon_me_orient, {:spk, bf_spk, 999}) end},
          {"GroupDelays.try_beidou_code_delay_m/2",
           fn -> GroupDelays.try_beidou_code_delay_m(%GroupDelays{beidou_tgd1_s: 1.0e-8}, :b1i) end,
           fn -> GroupDelays.try_beidou_code_delay_m(%GroupDelays{}, :b1i) end},
          {"Broadcast.parse_rinex_modern_records/1",
           fn ->
             Broadcast.parse_rinex_modern_records(File.read!(Path.join(@fixtures, "rinex_nav_modern/beidou.rnx")))
           end, fn -> Broadcast.parse_rinex_modern_records("not rinex") end},
          {"Broadcast.encode_rinex_modern_nav/2",
           fn ->
             {:ok, [r | _]} =
               Broadcast.parse_rinex_modern_records(File.read!(Path.join(@fixtures, "rinex_nav_modern/beidou.rnx")))

             Broadcast.encode_rinex_modern_nav([r])
           end,
           fn ->
             {:ok, [r | _]} =
               Broadcast.parse_rinex_modern_records(File.read!(Path.join(@fixtures, "rinex_nav_modern/beidou.rnx")))

             Broadcast.encode_rinex_modern_nav([r], version: {3, 4})
           end},
          {"ModernBroadcastRecord.from_rinex/1",
           fn ->
             {:ok, [r | _]} =
               Broadcast.parse_rinex_modern_records(File.read!(Path.join(@fixtures, "rinex_nav_modern/beidou.rnx")))

             {:ok, txt} = ModernBroadcastRecord.to_rinex(r)
             ModernBroadcastRecord.from_rinex(txt)
           end, fn -> ModernBroadcastRecord.from_rinex("> EPH C19 CNV1\ntruncated") end},
          {"Broadcast.with_beidou_spp_signals/3",
           fn -> Broadcast.with_beidou_spp_signals(ctx.nav, :b1c_pilot, :b3i) end,
           fn -> Broadcast.with_beidou_spp_signals(ctx.nav, :b2i, :b2b_i) end}
        ]

    for {label, valid_fn, invalid_fn} <- pairs do
      valid = valid_fn.()
      assert match?({:ok, _}, valid), "#{label} valid call failed: #{inspect(valid)}"

      invalid = invalid_fn.()

      refute match?({:ok, {:error, _}}, invalid),
             "#{label} leaked nested error inside :ok: #{inspect(invalid)}"

      assert match?({:error, _}, invalid),
             "#{label} expected {:error, _} at top level, got: #{inspect(invalid)}"
    end

    # DGNSS.apply/2 returns {corrected, dropped} on valid input and {:error, :invalid_input} on refusal
    assert {[{"G05", 99.0}], []} = DGNSS.apply([{"G05", 100.0}], %{"G05" => 1.0})
    assert {:error, :invalid_input} = DGNSS.apply([{"G05", 100.0}], %{"G05" => 1.0, "G5" => 2.0})
  end
end

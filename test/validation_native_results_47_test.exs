defmodule Sidereon.ValidationNativeResults47Test do
  use ExUnit.Case, async: true

  alias Sidereon.CCSDS.TDM.WritePolicy
  alias Sidereon.Constellation
  alias Sidereon.Ephemeris
  alias Sidereon.Forces
  alias Sidereon.GNSS.{Broadcast, RTCM, SBAS, Time}
  alias Sidereon.GNSS.SBAS.IonoGrid
  alias Sidereon.GNSS.Time.RtklibEpoch
  alias Sidereon.Passes

  @fixtures Path.expand("fixtures", __DIR__)

  @iss_l1 "1 25544U 98067A   24001.50000000  .00016717  00000-0  10270-3 0  9009"
  @iss_l2 "2 25544  51.6416 247.4627 0006703 130.5360 325.0288 15.72125391563537"

  setup_all do
    nav = Broadcast.load!(Path.join(@fixtures, "nav/ESBC00DNK_R_20201770000_01D_MN.rnx"))
    {:ok, rtk_epoch} = RtklibEpoch.from_civil(2020, 6, 25, 0, 0, 0.0)
    {:ok, grid} = IonoGrid.new([{40.0, -100.0, 1.5, 0.25, 0.0}], 1)
    {:ok, tle} = Sidereon.parse_tle(@iss_l1, @iss_l2)
    constellation = Constellation.from_tles("test", [tle])

    %{
      nav: nav,
      rtk_epoch: rtk_epoch,
      grid: grid,
      tle: tle,
      constellation: constellation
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
      # Branch-changed wrappers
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
      # Pre-existing fallible wrappers fixed so no {:ok, {:error, _}} leaks anywhere
      {"Sidereon.solid_earth_tide/8",
       fn ->
         Sidereon.solid_earth_tide({6.378e6, 0.0, 0.0}, 2024, 13, 1, 0.0, {1.5e11, 0.0, 0.0}, {3.8e8, 0.0, 0.0}, [])
       end},
      {"Sidereon.solid_earth_pole_tide/7",
       fn -> Sidereon.solid_earth_pole_tide({6.378e6, 0.0, 0.0}, 2024, 13, 1, 0.0, 0.1, 0.2) end},
      {"RTCM.msm_lli/1", fn -> RTCM.msm_lli([bad_msm]) end},
      # Audited 4.6.0 wrappers whose Elixir guards reject invalid inputs before calling infallible NIFs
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
end

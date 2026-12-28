defmodule Sidereon.GNSS.BroadcastStoreRecordsTest do
  use ExUnit.Case, async: true

  alias Sidereon.GNSS.Broadcast
  alias Sidereon.GNSS.Broadcast.{ClockOffset, DetailedRecord, GlonassRecord, OrbitState, SbasRecord, State}
  alias Sidereon.GNSS.BroadcastComparison
  alias Sidereon.GNSS.SP3

  @nav Path.join(__DIR__, "fixtures/nav")
  @v4 Path.join(@nav, "KMS300DNK_R_20221591000_01H_MN.rnx")
  @j2000_gps_s 630_763_200

  setup_all do
    {:ok, store} = Broadcast.load(@v4)
    %{store: store, record: Enum.find(Broadcast.records_detailed(store), &(&1.message == :gps_lnav))}
  end

  defp time_of(record), do: record.toe.week * 604_800 + record.toe.tow_s - @j2000_gps_s

  describe "retain/2" do
    test "keeps what the condition accepts and leaves the store", %{store: store} do
      before = Broadcast.records(store)
      {:ok, gps} = Broadcast.retain(store, &String.starts_with?(&1.satellite_id, "G"))
      assert Broadcast.records(gps) == Enum.filter(before, &String.starts_with?(&1.satellite_id, "G"))
      assert Broadcast.glonass_records(gps) == Broadcast.glonass_records(store)
      assert Broadcast.records(store) == before
    end

    test "is asked with records and also about the Galileo messages beside them", %{store: store} do
      test = self()

      {:ok, all} =
        Broadcast.retain(store, fn %DetailedRecord{} = record ->
          send(test, {:asked, record.message, self()})
          true
        end)

      assert Broadcast.records(all) == Broadcast.records(store)
      asked = for {:asked, message, ^test} <- elem(Process.info(self(), :messages), 1), do: message
      assert length(asked) > Broadcast.record_count(store)
      assert :galileo_fnav in asked
    end

    test "survives a later change of the store", %{store: store} do
      {:ok, gps} = Broadcast.retain(store, &String.starts_with?(&1.satellite_id, "G"))
      count = Broadcast.record_count(gps)
      {:ok, changed} = Broadcast.with_selection_policy(gps, :rtklib_nearest_reference)
      {:ok, changed} = Broadcast.with_message_preference(changed, :modern)
      {:ok, changed} = Broadcast.with_beidou_spp_signals(changed, :b1i, :b2i)
      {:ok, changed} = Broadcast.extend_modern_records(changed, [])
      assert Broadcast.record_count(changed) == count
      assert Broadcast.selection_policy(changed) == :rtklib_nearest_reference
      assert Broadcast.message_preference(changed) == :modern
      assert Broadcast.beidou_spp_signals(changed) == {:b1i, :b2i}
      assert Broadcast.leap_seconds(changed) == Broadcast.leap_seconds(store)
    end

    test "passes a failure of the condition on", %{store: store} do
      assert_raise KeyError, fn -> Broadcast.retain(store, fn _ -> raise KeyError, key: :a, term: %{} end) end
      assert catch_throw(Broadcast.retain(store, fn _ -> throw(:stop) end)) == :stop
      assert Broadcast.retain(store, fn _ -> nil end) == {:error, {:invalid_return, nil}}
      assert Broadcast.retain(store, :all) == {:error, :invalid_input}
      assert {:ok, _} = Broadcast.retain(store, fn _ -> match?({:ok, _}, Broadcast.retain(store, fn _ -> true end)) end)
    end
  end

  describe "a record" do
    test "is selected by time and by issue", %{store: store, record: record} do
      sat = record.satellite_id
      time = time_of(record)
      assert {:ok, %DetailedRecord{} = selected} = Broadcast.select_record_at(store, sat, time)
      assert selected.satellite_id == sat
      iode = selected.issue_of_data.issue
      assert Broadcast.select_by_issue_at(store, sat, :gps_lnav, iode, time) == {:ok, selected}
      assert Broadcast.select_by_issue_at(store, sat, :gps_lnav, rem(iode + 1, 256), time) == {:ok, nil}
      assert Broadcast.select_by_issue_at(store, sat, :galileo_inav, iode, time) == {:ok, nil}

      epoch = ~N[2000-01-01 12:00:00] |> NaiveDateTime.add(trunc(time))
      assert Broadcast.select_record_at(store, sat, epoch) == {:ok, selected}
      assert {:ok, state} = Broadcast.position(store, sat, epoch)
      assert Broadcast.state_by_issue_at(store, sat, iode, time) == {:ok, state}
      assert Broadcast.state_by_issue_at(store, sat, rem(iode + 1, 256), time) == {:error, :no_ephemeris}

      assert Broadcast.select_record_at(store, "G31", time - 1.0e6) == {:ok, nil}
      assert Broadcast.select_record_at(store, "R01", time) == {:ok, nil}
    end

    test "is refused for what no record can have", %{store: store} do
      assert {:error, {:invalid_field, :message}} = Broadcast.select_by_issue_at(store, "G01", :other, 1, 0)
      assert {:error, {:invalid_field, :issue}} = Broadcast.select_by_issue_at(store, "G01", :gps_lnav, -1, 0)
      assert {:error, {:invalid_field, :iode}} = Broadcast.state_by_issue_at(store, "G01", 256, 0)
      assert {:error, :invalid_input} = Broadcast.state_by_issue_at(store, "E01", 1, 0)
      assert {:error, :non_finite_input} = Broadcast.select_record_at(store, "G01", :nan)
      assert {:error, _reason} = Broadcast.select_record_at(store, "Z01", 0)
      assert {:error, :invalid_input} = Broadcast.select_record_at(store, 1, 0)
    end

    test "gives the clock that places a transmission time", %{store: store, record: record} do
      time = time_of(record)
      {:ok, selected} = Broadcast.select_record_at(store, record.satellite_id, time)
      assert {:ok, clock} = Broadcast.transmit_epoch_clock_at(store, record.satellite_id, time - 0.07, time)
      assert Broadcast.clock_bias_s(selected.clock, selected.toe.tow_s - 0.07) == {:ok, clock}
      assert {:error, :no_ephemeris} = Broadcast.transmit_epoch_clock_at(store, "G31", time, time - 1.0e6)
    end
  end

  describe "the parameters of a record" do
    test "give the orbit and the clock of the store", %{store: store, record: record} do
      time = time_of(record) + 600
      {:ok, record} = Broadcast.select_record_at(store, record.satellite_id, time)
      t_sow = record.toe.tow_s + (time - time_of(record))
      {:ok, state} = Broadcast.state_by_issue_at(store, record.satellite_id, record.issue_of_data.issue, time)

      assert {:ok, %OrbitState{} = orbit} = Broadcast.evaluate_orbit(record.elements, :gps, t_sow)
      assert {orbit.x_m, orbit.y_m, orbit.z_m} == {state.x_m, state.y_m, state.z_m}
      assert orbit.tk == t_sow - record.elements.toe_sow

      assert {:ok, %{value_rad: value, iterations: iterations}} =
               Broadcast.eccentric_anomaly(orbit.mk, record.elements.e)

      assert {value, iterations} == {orbit.eccentric_anomaly, orbit.kepler_iterations}

      assert {:ok, %ClockOffset{} = clock} = Broadcast.evaluate_clock(record.clock, record.elements, :gps, t_sow)
      assert clock.group_delay_s == 0.0
      assert clock.total_s == clock.polynomial_s + clock.relativistic_s
      assert_in_delta clock.total_s, state.clock_s, 1.0e-15

      {:ok, relativistic} =
        Broadcast.relativistic_clock_correction_s(:gps, record.elements.e, record.elements.sqrt_a, orbit.sin_e)

      assert_in_delta relativistic, clock.relativistic_s, 1.0e-20

      assert {:ok, %{orbit: ^orbit, clock: whole}} = Broadcast.evaluate_record(record, t_sow)
      assert whole.group_delay_s == record.group_delay_s

      assert Broadcast.evaluate_clock(record.clock, record.elements, :gps, t_sow, group_delay_s: record.group_delay_s) ==
               {:ok, whole}
    end

    test "of a geostationary BeiDou satellite say so", %{store: store} do
      record = Enum.find(Broadcast.records_detailed(store), &(&1.message == :beidou_d2))
      assert Broadcast.beidou_geo?(record.satellite_id) == {:ok, true}
      t_sow = record.toe.tow_s + 1800
      elements = record.elements
      assert {:error, {:missing_field, :geostationary}} = Broadcast.evaluate_orbit(elements, :beidou, t_sow)
      {:ok, geo} = Broadcast.evaluate_orbit(elements, :beidou, t_sow, geostationary: true)
      {:ok, other} = Broadcast.evaluate_orbit(elements, :beidou, t_sow, geostationary: false)
      assert {:ok, %{orbit: ^geo}} = Broadcast.evaluate_record(record, t_sow)
      assert geo.x_m != other.x_m
      assert_in_delta :math.sqrt(geo.x_m ** 2 + geo.y_m ** 2 + geo.z_m ** 2), 42_164_000.0, 50_000.0

      assert {:error, {:invalid_option, :geostationary}} =
               Broadcast.evaluate_orbit(elements, :gps, t_sow, geostationary: true)

      assert {:error, {:incompatible_options, [:cnav_rates, :geostationary]}} =
               Broadcast.evaluate_orbit(elements, :beidou, t_sow, geostationary: true, cnav_rates: {0.0, 0.0})
    end

    test "of a CNAV message take its rates" do
      {:ok, records} =
        @nav
        |> Path.join("BRD400DLR_S_20261800000_01H_MN_trim.rnx")
        |> File.read!()
        |> Broadcast.parse_rinex_nav_records()

      record = Enum.find(records, & &1.cnav)
      t_sow = record.toe.tow_s + 1800
      rates = {record.cnav.adot_m_s, record.cnav.delta_n0_dot_rad_s2}
      {:ok, %{orbit: orbit, clock: clock}} = Broadcast.evaluate_record(record, t_sow)
      assert Broadcast.evaluate_orbit(record.elements, :gps, t_sow, cnav_rates: rates) == {:ok, orbit}
      opts = [cnav_rates: rates, group_delay_s: record.group_delay_s]
      assert Broadcast.evaluate_clock(record.clock, record.elements, :gps, t_sow, opts) == {:ok, clock}
      {:ok, without} = Broadcast.evaluate_orbit(record.elements, :gps, t_sow)
      assert without.x_m != orbit.x_m
    end

    test "are refused where they are not numbers", %{record: record} do
      %{elements: elements, clock: clock} = record
      assert {:error, {:invalid_field, :e}} = Broadcast.evaluate_orbit(%{elements | e: :nan}, :gps, 0)
      assert {:error, {:invalid_field, :elements}} = Broadcast.evaluate_orbit(nil, :gps, 0)
      assert {:error, {:invalid_field, :constants}} = Broadcast.evaluate_orbit(elements, :glonass, 0)
      assert {:error, {:invalid_field, :t_sow_s}} = Broadcast.evaluate_orbit(elements, :gps, :infinity)
      assert {:error, {:invalid_input, message}} = Broadcast.evaluate_orbit(%{elements | e: 1.5}, :gps, 0)
      assert is_binary(message)
      assert {:error, {:invalid_field, :af0}} = Broadcast.evaluate_clock(%{clock | af0: "1"}, elements, :gps, 0)

      assert {:error, {:invalid_option, :group_delay_s}} =
               Broadcast.evaluate_clock(clock, elements, :gps, 0, group_delay_s: :nan)

      assert {:error, {:invalid_option, :cnav_rates}} =
               Broadcast.evaluate_clock(clock, elements, :gps, 0, cnav_rates: 1.0)

      assert {:error, {:invalid_option, :tgd_s}} = Broadcast.evaluate_clock(clock, elements, :gps, 0, tgd_s: 0.0)
      assert {:error, {:invalid_input, _}} = Broadcast.eccentric_anomaly(1.0, 1.0)
    end
  end

  test "the geostationary satellites of BeiDou" do
    geo =
      for n <- 1..63, sat = "C" <> String.pad_leading("#{n}", 2, "0"), {:ok, true} == Broadcast.beidou_geo?(sat), do: n

    assert geo == [1, 2, 3, 4, 5, 59, 60, 61, 62, 63]
    assert Broadcast.beidou_geo?("G01") == {:ok, false}
    assert {:error, {:invalid_input, _}} = Broadcast.beidou_geo?("nope")
    assert {:error, :invalid_input} = Broadcast.beidou_geo?(1)
  end

  describe "GLONASS records" do
    test "say their health and their delays", %{store: store} do
      records = Broadcast.glonass_records(store)

      for record <- records do
        assert {:ok, healthy} = GlonassRecord.healthy?(record)
        if record.sv_health != 0.0, do: refute(healthy)
        assert {:ok, word} = GlonassRecord.status_flags_word(record)
        assert word == record.status_flags && trunc(record.status_flags)
        assert {:ok, delay} = GlonassRecord.l1_l2_group_delay_s(record)
        assert {:ok, single} = GlonassRecord.single_frequency_group_delay_s(record)
        assert is_nil(delay) == is_nil(single)
        # GPS time is 18 s ahead of UTC in 2022.
        assert GlonassRecord.toe_gpst_j2000_s(record) == {:ok, record.toe_utc_j2000_s + 18}
        {:ok, toe} = GlonassRecord.toe_gpst_j2000_s(record)
        {:ok, bias} = GlonassRecord.clock_bias_s(record, toe)
        assert_in_delta bias, record.clock_bias_s, 1.0e-12
      end

      record = hd(records)
      assert GlonassRecord.health_flags_word(%{record | health_flags: 5}) == {:ok, 5}
      # Bit 1 says that the almanac reports the satellite, bit 0 that it is healthy there.
      healthy = %{record | sv_health: 0, status_flags: nil, health_flags: 3}
      assert GlonassRecord.healthy?(healthy) == {:ok, true}
      assert GlonassRecord.healthy?(%{healthy | health_flags: 2}) == {:ok, false}
      assert GlonassRecord.healthy?(%{healthy | health_flags: 4}) == {:ok, false}
      assert GlonassRecord.l1_l2_group_delay_s(%{record | l1_l2_group_delay_field_s: 999_999_999.999}) == {:ok, nil}
      assert {:error, {:invalid_field, :urai}} = GlonassRecord.healthy?(%{record | urai: :nan})
      assert {:error, {:invalid_field, :t_sv_gpst_j2000_s}} = GlonassRecord.clock_bias_s(record, :nan)
    end

    test "give the frequency channels by satellite", %{store: store} do
      channels = Broadcast.glonass_frequency_channels(store)
      records = Broadcast.glonass_records(store)
      assert channels == Map.new(records, &{&1.satellite_id, &1.freq_channel})
      assert map_size(channels) > 0
    end
  end

  test "SBAS records are read and evaluated", %{store: store} do
    {:ok, records} = Broadcast.parse_rinex_sbas_records(File.read!(@v4))
    assert length(records) == 158
    assert Broadcast.sbas_records(store) == records
    record = %SbasRecord{} = hd(records)
    {:ok, t0} = SbasRecord.t0_j2000_s(record)
    {x, y, z} = record.position_m
    assert SbasRecord.position_clock_at(record, t0) == {:ok, %State{x_m: x, y_m: y, z_m: z, clock_s: record.af0_s}}
    {:ok, later} = SbasRecord.position_clock_at(record, t0 + 10)
    {vx, _, _} = record.velocity_m_s
    {ax, _, _} = record.acceleration_m_s2
    assert_in_delta later.x_m, x + 10 * vx + 50 * ax, 1.0e-6

    assert SbasRecord.known_message_frame_time_s(%{record | message_frame_time_s: 5}) == {:ok, 5.0}
    assert SbasRecord.known_message_frame_time_s(%{record | message_frame_time_s: 999_900_000.0}) == {:ok, nil}
    assert {:error, :non_finite_input} = SbasRecord.position_clock_at(record, :nan)
    assert {:error, {:invalid_field, :af0_s}} = SbasRecord.position_clock_at(%{record | af0_s: nil}, t0)
    assert {:error, :invalid_input} = Broadcast.parse_rinex_sbas_records(nil)
    assert {:error, message} = Broadcast.parse_rinex_sbas_records("")
    assert is_binary(message)
  end

  describe "a comparison at epochs of the caller" do
    setup do
      {:ok, nav} = Broadcast.load(Path.join(@nav, "ESBC00DNK_R_20201770000_01D_MN.rnx"))
      {:ok, sp3} = SP3.load(Path.join(__DIR__, "fixtures/sp3/GRG0MGXFIN_20201760000_01D_15M_ORB.SP3"))
      %{nav: nav, sp3: sp3}
    end

    test "gives what the window with these epochs gives", %{nav: nav, sp3: sp3} do
      from = ~N[2020-06-24 22:00:00]
      window = %{from: from, to: NaiveDateTime.add(from, 3600), step_s: 900}
      epochs = for n <- 0..4, do: NaiveDateTime.add(from, n * 900)
      stated = %{epochs: epochs, velocity_half_s: 450}
      satellites = ["E11", "E12", "G01"]
      report = BroadcastComparison.compare(nav, sp3, satellites, window)
      assert report.overall.count > 0
      assert BroadcastComparison.compare(nav, sp3, satellites, stated) == report

      # The limit counts the epochs of a window, and those of the caller are not limited.
      count = length(epochs)
      assert BroadcastComparison.compare(nav, sp3, satellites, window, max_epochs: count) == report

      for {span, limit} <- [{window, count - 1}, {window, 0}, {window, 1.0}, {stated, count}] do
        assert_raise ArgumentError, fn -> BroadcastComparison.compare(nav, sp3, satellites, span, max_epochs: limit) end
      end

      one = BroadcastComparison.compare(nav, sp3, satellites, %{stated | epochs: [List.last(epochs)]})
      assert one.overall.count <= 3
    end

    test "is refused without epochs or with a window", %{nav: nav, sp3: sp3} do
      epoch = ~N[2020-06-24 22:00:00]

      for stated <- [
            %{epochs: [], velocity_half_s: 450},
            %{epochs: [epoch]},
            %{epochs: [epoch], velocity_half_s: 0},
            %{epochs: [epoch], velocity_half_s: :nan},
            %{epochs: [:now], velocity_half_s: 450},
            %{epochs: [epoch], velocity_half_s: 450, step_s: 900}
          ] do
        assert_raise ArgumentError, fn -> BroadcastComparison.compare(nav, sp3, ["E11"], stated) end
      end
    end
  end
end

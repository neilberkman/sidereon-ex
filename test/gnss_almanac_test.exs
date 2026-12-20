defmodule Sidereon.GNSS.AlmanacTest do
  use ExUnit.Case, async: true

  alias Sidereon.GNSS.Almanac

  alias Sidereon.GNSS.Almanac.{
    AlmanacError,
    AlmanacRecord,
    AlmanacState,
    GpsAlmanacHealth,
    QzssAlmanacHealth
  }

  alias Sidereon.Test.CoreGolden

  @fixture_dir Path.expand("fixtures/gnss_almanac", __DIR__)

  defp golden do
    CoreGolden.load("gnss_eop_47.json")["gnss_almanac"]
  end

  defp assert_same_bits(actual, expected_hex), do: assert(CoreGolden.bits(actual) == CoreGolden.bits(expected_hex))

  defp assert_same_bits_list(actuals, expected_hexes) do
    assert length(actuals) == length(expected_hexes)
    Enum.zip(actuals, expected_hexes) |> Enum.each(fn {a, e} -> assert_same_bits(a, e) end)
  end

  test "constants, rollover resolution, and health word decoding match core" do
    ref = golden()
    assert Almanac.semicircle_to_rad() == 3.1415926535898
    assert Almanac.sem_nominal_inclination_semicircles() == 0.3
    assert Almanac.resolve_week_rollover(402, 2400, 1024) == ref["rollover_example"]

    gps_h = GpsAlmanacHealth.decode(0)
    assert gps_h.all_ok == ref["gps_health_0"]["all_ok"]
    assert gps_h.satellite_absent == ref["gps_health_0"]["satellite_absent"]

    qzss_h = QzssAlmanacHealth.decode(0)
    assert qzss_h.l1ca_healthy == ref["qzss_health_0"]["l1ca_healthy"]
    assert QzssAlmanacHealth.any_signal_healthy?(qzss_h) == ref["qzss_health_0"]["any_signal_healthy"]
  end

  test "SEM, YUMA, and QZSS almanac parsing and alm2pos evaluation match core bit-for-bit" do
    ref = golden()

    sem_bytes = File.read!(Path.join(@fixture_dir, "navcen_2026_w402.al3"))
    yuma_bytes = File.read!(Path.join(@fixture_dir, "navcen_2026_w402.alm"))
    qzss_bytes = File.read!(Path.join(@fixture_dir, "qzss_q2024155.alm"))

    assert {:ok, sem} = Almanac.parse_sem_with_reference_week(sem_bytes, 2400)
    assert length(sem.records) == ref["sem"]["record_count"]
    sem0 = hd(sem.records)
    assert sem0.satellite == ref["sem"]["first_satellite"]
    assert sem0.week == ref["sem"]["first_week"]
    assert_same_bits(sem0.toa_s, ref["sem"]["first_toa_s"])

    sem_query = {:nanos, ref["sem"]["query_scale"], String.to_integer(ref["sem"]["query_nanos"])}
    assert {:ok, %AlmanacState{} = sem_state} = AlmanacRecord.satellite_state_at(sem0, sem_query)

    assert_same_bits_list(
      [sem_state.position_ecef_m.x_m, sem_state.position_ecef_m.y_m, sem_state.position_ecef_m.z_m],
      ref["sem"]["position_ecef_m"]
    )

    assert_same_bits(sem_state.clock_bias_s, ref["sem"]["clock_bias_s"])
    assert_same_bits(sem_state.tk_s, ref["sem"]["tk_s"])

    assert {:ok, yuma} = Almanac.parse_yuma_with_reference_week(yuma_bytes, 2400)
    assert length(yuma.records) == ref["yuma"]["record_count"]
    yuma0 = hd(yuma.records)
    assert yuma0.satellite == ref["yuma"]["first_satellite"]
    yuma_query = {:nanos, ref["yuma"]["query_scale"], String.to_integer(ref["yuma"]["query_nanos"])}
    assert {:ok, yuma_state} = AlmanacRecord.satellite_state_at(yuma0, yuma_query)

    assert_same_bits_list(
      [yuma_state.position_ecef_m.x_m, yuma_state.position_ecef_m.y_m, yuma_state.position_ecef_m.z_m],
      ref["yuma"]["position_ecef_m"]
    )

    assert_same_bits(yuma_state.clock_bias_s, ref["yuma"]["clock_bias_s"])

    assert {:ok, qzss} = Almanac.parse_yuma_with_reference_week(qzss_bytes, 2317, default_system: :qzss)
    assert length(qzss.records) == ref["qzss"]["record_count"]
    qzss0 = hd(qzss.records)
    assert qzss0.satellite == ref["qzss"]["first_satellite"]
    qzss_query = {:nanos, ref["qzss"]["query_scale"], String.to_integer(ref["qzss"]["query_nanos"])}
    assert {:ok, qzss_state} = AlmanacRecord.satellite_state_at(qzss0, qzss_query)

    assert_same_bits_list(
      [qzss_state.position_ecef_m.x_m, qzss_state.position_ecef_m.y_m, qzss_state.position_ecef_m.z_m],
      ref["qzss"]["position_ecef_m"]
    )

    assert_same_bits(qzss_state.clock_bias_s, ref["qzss"]["clock_bias_s"])

    # Round-trip writing for both YUMA and SEM
    assert {:ok, yuma_out} = Almanac.to_yuma(yuma)
    assert {:ok, yuma_rt} = Almanac.parse_yuma_with_reference_week(yuma_out, 2400)
    assert length(yuma_rt.records) == length(yuma.records)

    assert {:ok, sem_out} = Almanac.to_sem(sem, "ROUNDTRIP")
    assert {:ok, sem_rt} = Almanac.parse_sem_with_reference_week(sem_out, 2400)
    assert length(sem_rt.records) == length(sem.records)
  end

  test "record construction and error cases return typed AlmanacError" do
    assert {:ok, rec} = AlmanacRecord.new("G01", 2400, 319_488.0)
    assert {:ok, :healthy} = AlmanacRecord.health_status(rec)
    assert {:ok, {:nanos, "GPST", _}} = AlmanacRecord.toa_instant(rec)

    assert {:error, %AlmanacError{kind: :empty_input}} = Almanac.parse_yuma_with_reference_week("", 2400)
    assert {:error, %AlmanacError{kind: :invalid_orbit}} = AlmanacRecord.new("G01", 2400, :nan)
  end

  test "instant-based parsing, SEM/YUMA writers (modulo 1024 true/false), and programmatic construction match core" do
    ref = golden()
    inst_ref = ref["instant_parse"]
    writers_ref = ref["writers"]
    prog_ref = ref["programmatic"]

    sem_bytes = File.read!(Path.join(@fixture_dir, "navcen_2026_w402.al3"))
    yuma_bytes = File.read!(Path.join(@fixture_dir, "navcen_2026_w402.alm"))

    [y, mo, d, h, mi, s] = inst_ref["ref_utc"]
    ref_dt = {{y, mo, d}, {h, mi, s}}

    assert {:ok, sem_inst} = Almanac.parse_sem(sem_bytes, ref_dt)
    assert length(sem_inst.records) == inst_ref["sem_record_count"]
    assert {:ok, yuma_inst} = Almanac.parse_yuma(yuma_bytes, ref_dt)
    assert length(yuma_inst.records) == inst_ref["yuma_record_count"]
    assert hd(yuma_inst.records).week == inst_ref["yuma_first_week"]

    g01 = Almanac.record(sem_inst, "G01")
    assert g01 != nil
    assert g01.week == inst_ref["sem_g01_week"]
    assert Almanac.record(sem_inst, "G99") == nil

    inst_query = {:nanos, inst_ref["query_scale"], String.to_integer(inst_ref["query_nanos"])}
    assert {:ok, g01_pos} = AlmanacRecord.position_ecef_at(g01, inst_query)
    assert {:ok, g01_pos_mod} = Almanac.position_ecef_at(g01, inst_query)
    assert g01_pos == g01_pos_mod
    assert_same_bits_list([g01_pos.x_m, g01_pos.y_m, g01_pos.z_m], inst_ref["g01_position_ecef_m"])

    # Exact byte-for-byte writer comparison against engine for both week_modulo_1024 settings.
    assert {:ok, sem} = Almanac.parse_sem_with_reference_week(sem_bytes, 2400)
    assert {:ok, yuma} = Almanac.parse_yuma_with_reference_week(yuma_bytes, 2400)
    assert {:ok, sem_mod} = Almanac.to_sem(sem, "TEST.ALM")
    assert {:ok, sem_full} = Almanac.to_sem(sem, "TEST.ALM", week_modulo_1024: false)
    assert sem_mod == writers_ref["sem_mod"]
    assert sem_full == writers_ref["sem_full"]
    assert sem_mod != sem_full

    assert {:ok, yuma_mod} = Almanac.to_yuma(yuma)
    assert {:ok, yuma_full} = Almanac.to_yuma(yuma, week_modulo_1024: false)
    assert yuma_mod == writers_ref["yuma_mod"]
    assert yuma_full == writers_ref["yuma_full"]
    assert yuma_mod != yuma_full

    # Programmatic Almanac.new / with_title / record / AlmanacRecord.with_sem_metadata
    assert {:ok, rec} = AlmanacRecord.new("G07", 2450, 147_456.0)

    rec =
      rec
      |> AlmanacRecord.with_sem_metadata(63, 2, 11)
      |> Map.merge(%{
        eccentricity: 2.42519378662109e-3,
        inclination_rad: 0.955,
        omega_dot_rad_s: -8.0e-9,
        sqrt_a_m_sqrt: 5153.669921875,
        omega0_rad: -2.128,
        argument_of_perigee_rad: 0.156,
        mean_anomaly_rad: -1.413,
        af0_s: 1.0e-4,
        af1_s_s: -7.2e-12
      })

    custom = Almanac.new(:sem, [rec]) |> Almanac.with_title("CUSTOM.ALM")
    assert custom.title == "CUSTOM.ALM"
    found = Almanac.record(custom, "G07")
    assert found.svn == 63
    assert found.ura == 2
    assert found.satellite_config == 11

    prog_query = {:nanos, prog_ref["query_scale"], String.to_integer(prog_ref["query_nanos"])}
    assert {:ok, custom_pos} = AlmanacRecord.position_ecef_at(found, prog_query)
    assert_same_bits_list([custom_pos.x_m, custom_pos.y_m, custom_pos.z_m], prog_ref["position_ecef_m"])

    assert {:ok, custom_sem_mod} = Almanac.to_sem(custom, "CUSTOM.ALM")
    assert {:ok, custom_sem_full} = Almanac.to_sem(custom, "CUSTOM.ALM", week_modulo_1024: false)
    assert {:ok, custom_yuma_mod} = Almanac.to_yuma(custom)
    assert {:ok, custom_yuma_full} = Almanac.to_yuma(custom, week_modulo_1024: false)
    assert custom_sem_mod == prog_ref["sem_mod"]
    assert custom_sem_full == prog_ref["sem_full"]
    assert custom_yuma_mod == prog_ref["yuma_mod"]
    assert custom_yuma_full == prog_ref["yuma_full"]
  end
end

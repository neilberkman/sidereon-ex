defmodule Sidereon.ModernNav47Test do
  use ExUnit.Case, async: true

  import Bitwise

  alias Sidereon.GNSS.Broadcast

  alias Sidereon.GNSS.Broadcast.{
    BeidouCnavFields,
    BeidouSatelliteType,
    ClockPolynomial,
    GroupDelays,
    KeplerianElements,
    ModernBroadcastRecord,
    ModernNavMessage,
    NavEpoch,
    NavicL1Fields,
    WeekTow
  }

  alias Sidereon.GNSS.{Observables, Positioning, QC}
  alias Sidereon.GNSS.Positioning.RtklibSppError
  alias Sidereon.GNSS.Time.RtklibEpoch
  alias Sidereon.Test.CoreGolden

  @modern_dir Path.expand("fixtures/rinex_nav_modern", __DIR__)

  setup_all do
    golden = CoreGolden.load("modern_nav_47.json")
    beidou_text = File.read!(Path.join(@modern_dir, "beidou.rnx"))
    navic_text = File.read!(Path.join(@modern_dir, "navic.rnx"))
    station_text = File.read!(Path.join(@modern_dir, "station.rnx"))

    {:ok, golden: golden, beidou_text: beidou_text, navic_text: navic_text, station_text: station_text}
  end

  defp assert_f64_bits(actual, expected_hex) do
    assert is_float(actual)
    assert CoreGolden.bits(actual) == CoreGolden.bits(expected_hex)
  end

  defp assert_opt_f64_bits(nil, nil), do: :ok
  defp assert_opt_f64_bits(actual, expected_hex), do: assert_f64_bits(actual, expected_hex)

  defp assert_vec3_bits({x, y, z}, [ex, ey, ez]) do
    assert_f64_bits(x, ex)
    assert_f64_bits(y, ey)
    assert_f64_bits(z, ez)
  end

  test "BeiDou signal frequencies, ModernNavMessage, BeidouSatelliteType, and legacy GroupDelays checked delays",
       %{golden: g} do
    for entry <- g["signal_frequencies"] do
      sig = String.to_existing_atom(entry["signal"])
      assert_f64_bits(Broadcast.beidou_spp_signal_frequency_hz(sig), entry["frequency_hz"])
    end

    assert {:ok, :beidou_cnav1} == ModernNavMessage.from_rinex(:beidou, "CNV1")
    assert {:ok, :beidou_cnav2} == ModernNavMessage.from_rinex("C", "CNV2")
    assert {:ok, :beidou_cnav3} == ModernNavMessage.from_rinex(:beidou, "CNV3")
    assert {:ok, :navic_l1} == ModernNavMessage.from_rinex(:navic, "L1NV")
    assert {:ok, nil} == ModernNavMessage.from_rinex(:gps, "CNV1")
    assert {:ok, nil} == ModernNavMessage.from_rinex(:beidou, "LNAV")

    assert {:ok, "CNV1"} == ModernNavMessage.rinex_token(:beidou_cnav1)
    assert {:ok, "CNV2"} == ModernNavMessage.rinex_token(:beidou_cnav2)
    assert {:ok, "CNV3"} == ModernNavMessage.rinex_token(:beidou_cnav3)
    assert {:ok, "L1NV"} == ModernNavMessage.rinex_token(:navic_l1)

    assert {:ok, :geo} == BeidouSatelliteType.from_code(1)
    assert {:ok, :igso} == BeidouSatelliteType.from_code(2)
    assert {:ok, :meo} == BeidouSatelliteType.from_code(3)
    assert {:ok, nil} == BeidouSatelliteType.from_code(0)
    assert {:ok, 42_162_200.0} == BeidouSatelliteType.reference_axis_m(:geo)
    assert {:ok, 42_162_200.0} == BeidouSatelliteType.reference_axis_m(:igso)
    assert {:ok, 27_906_100.0} == BeidouSatelliteType.reference_axis_m(:meo)

    # Checked legacy GroupDelays
    delays = %GroupDelays{beidou_tgd1_s: 1.25e-8, beidou_tgd2_s: -7.5e-9}
    exp = g["legacy_try_beidou_code_delay_m"]
    {:ok, b1i_m} = GroupDelays.try_beidou_code_delay_m(delays, :b1i)
    {:ok, b2i_m} = GroupDelays.try_beidou_code_delay_m(delays, :b2i)
    {:ok, b3i_m} = GroupDelays.try_beidou_code_delay_m(delays, :b3i)
    assert_f64_bits(b1i_m, exp["b1i_m"])
    assert_f64_bits(b2i_m, exp["b2i_m"])
    assert_f64_bits(b3i_m, exp["b3i_m"])

    # Absent legacy TGD or modern code on legacy GroupDelays returns typed missing error
    assert {:error, {:missing_broadcast_group_delay, _}} =
             GroupDelays.try_beidou_code_delay_m(%GroupDelays{}, :b1i)

    for modern_sig <- [:b1c_data, :b1c_pilot, :b2a_data, :b2a_pilot, :b2b_i] do
      assert {:error, {:missing_broadcast_group_delay, _}} =
               GroupDelays.try_beidou_code_delay_m(delays, modern_sig)

      assert {:error, {:missing_broadcast_group_delay, _}} =
               GroupDelays.beidou_code_delay_m(delays, modern_sig)

      assert {:error, {:missing_broadcast_group_delay, _}} =
               GroupDelays.beidou_ionosphere_free_delay_m(delays, modern_sig, :b3i)

      assert {:error, {:missing_broadcast_group_delay, _}} =
               GroupDelays.beidou_ionosphere_free_code_m(delays, modern_sig, :b3i, 2.3e7, 2.3e7)
    end

    # Non-finite and overflowing BeiDou group delays are refused with typed errors
    assert {:error, :non_finite_input} ==
             GroupDelays.try_beidou_code_delay_m(%GroupDelays{beidou_tgd1_s: :nan}, :b1i)

    assert {:error, :non_finite_input} ==
             GroupDelays.beidou_code_delay_m(%GroupDelays{beidou_tgd1_s: :infinity}, :b1i)

    assert {:error, :non_finite_result} ==
             GroupDelays.try_beidou_code_delay_m(%GroupDelays{beidou_tgd1_s: 1.0e305}, :b1i)

    assert {:error, :non_finite_result} ==
             GroupDelays.beidou_code_delay_m(%GroupDelays{beidou_tgd1_s: 1.0e305}, :b1i)

    assert {:error, :non_finite_result} ==
             GroupDelays.beidou_ionosphere_free_delay_m(
               %GroupDelays{beidou_tgd1_s: 1.0e305, beidou_tgd2_s: 0.0},
               :b1i,
               :b2i
             )

    assert {:error, :non_finite_result} ==
             GroupDelays.beidou_ionosphere_free_code_m(
               %GroupDelays{beidou_tgd1_s: 1.0e305, beidou_tgd2_s: 0.0},
               :b1i,
               :b2i,
               2.3e7,
               2.3e7
             )
  end

  test "parsing, inspecting, evaluating, and writing BeiDou CNAV and NavIC L1 records match bit for bit", ctx do
    g = ctx.golden
    {:ok, bds_records} = Broadcast.parse_rinex_modern_records(ctx.beidou_text)
    {:ok, navic_records} = Broadcast.parse_rinex_modern_records(ctx.navic_text)

    assert length(bds_records) == length(g["beidou_records"])
    assert length(navic_records) == length(g["navic_records"])

    for {rec, exp} <- Enum.zip(bds_records, g["beidou_records"]) do
      assert_record_matches(rec, exp)
    end

    for {rec, exp} <- Enum.zip(navic_records, g["navic_records"]) do
      assert_record_matches(rec, exp)
    end

    # Code delays by code and message
    c19_cnv1 = Enum.find(bds_records, &(&1.satellite_id == "C19" and &1.message == :beidou_cnav1))
    c19_cnv2 = Enum.find(bds_records, &(&1.satellite_id == "C19" and &1.message == :beidou_cnav2))
    c19_cnv3 = Enum.find(bds_records, &(&1.satellite_id == "C19" and &1.message == :beidou_cnav3))
    navic_rec = hd(navic_records)

    cd = g["code_delays"]
    assert_f64_bits(elem(ModernBroadcastRecord.beidou_code_delay_s(c19_cnv1, :b1c_data), 1), cd["cnv1_b1c_data_s"])
    assert_f64_bits(elem(ModernBroadcastRecord.beidou_code_delay_s(c19_cnv1, :b1c_pilot), 1), cd["cnv1_b1c_pilot_s"])
    assert_f64_bits(elem(ModernBroadcastRecord.beidou_code_delay_s(c19_cnv1, :b2a_pilot), 1), cd["cnv1_b2a_pilot_s"])
    assert_f64_bits(elem(ModernBroadcastRecord.beidou_code_delay_s(c19_cnv1, :b3i), 1), cd["cnv1_b3i_s"])

    assert_f64_bits(
      elem(ModernBroadcastRecord.beidou_ionosphere_free_delay_s(c19_cnv1, :b1c_data, :b3i), 1),
      cd["cnv1_if_b1c_data_b3i_s"]
    )

    assert_f64_bits(
      elem(ModernBroadcastRecord.beidou_ionosphere_free_delay_s(c19_cnv1, :b1c_pilot, :b2a_pilot), 1),
      cd["cnv1_if_b1c_pilot_b2a_pilot_s"]
    )

    assert_f64_bits(elem(ModernBroadcastRecord.beidou_code_delay_s(c19_cnv2, :b2a_data), 1), cd["cnv2_b2a_data_s"])
    assert_f64_bits(elem(ModernBroadcastRecord.beidou_code_delay_s(c19_cnv2, :b2a_pilot), 1), cd["cnv2_b2a_pilot_s"])

    assert_f64_bits(
      elem(ModernBroadcastRecord.beidou_ionosphere_free_delay_s(c19_cnv2, :b2a_data, :b3i), 1),
      cd["cnv2_if_b2a_data_b3i_s"]
    )

    assert_f64_bits(elem(ModernBroadcastRecord.beidou_code_delay_s(c19_cnv3, :b2b_i), 1), cd["cnv3_b2b_i_s"])

    assert_f64_bits(
      elem(ModernBroadcastRecord.beidou_ionosphere_free_delay_s(c19_cnv3, :b2b_i, :b3i), 1),
      cd["cnv3_if_b2b_i_b3i_s"]
    )

    # Missing code delays on records return typed error
    assert {:error, {:missing_broadcast_group_delay, _}} =
             ModernBroadcastRecord.beidou_code_delay_s(c19_cnv1, :b2a_data)

    assert {:error, {:missing_broadcast_group_delay, _}} =
             ModernBroadcastRecord.beidou_code_delay_s(c19_cnv1, :b2b_i)

    assert {:error, {:missing_broadcast_group_delay, _}} =
             ModernBroadcastRecord.beidou_ionosphere_free_delay_s(c19_cnv1, :b1c_data, :b2a_data)

    # NavIC L1 & L5 delays (RSF = 1 from fixture and constructed RSF = 0)
    assert_f64_bits(elem(ModernBroadcastRecord.navic_l1_code_delay_s(navic_rec, false), 1), cd["navic_rsf1_l1_pilot_s"])
    assert_f64_bits(elem(ModernBroadcastRecord.navic_l1_code_delay_s(navic_rec, true), 1), cd["navic_rsf1_l1_data_s"])
    assert_f64_bits(elem(ModernBroadcastRecord.navic_l5_code_delay_s(navic_rec), 1), cd["navic_rsf1_l5_s"])

    navic_rsf0 = %{
      navic_rec
      | parameters: %NavicL1Fields{
          iodec: navic_rec.parameters.iodec,
          urai: navic_rec.parameters.urai,
          rsf: 0,
          tgd_l1p_l5_s: -2.5e-9,
          isc_s_l1p_s: 1.25e-9,
          isc_l1d_l1p_s: 0.75e-9
        }
    }

    assert_f64_bits(
      elem(ModernBroadcastRecord.navic_l1_code_delay_s(navic_rsf0, false), 1),
      cd["navic_rsf0_l1_pilot_s"]
    )

    assert_f64_bits(elem(ModernBroadcastRecord.navic_l1_code_delay_s(navic_rsf0, true), 1), cd["navic_rsf0_l1_data_s"])
    assert_f64_bits(elem(ModernBroadcastRecord.navic_l5_code_delay_s(navic_rsf0), 1), cd["navic_rsf0_l5_s"])

    # Serialize individual frame and RINEX 4.02 file, then re-parse cleanly
    {:ok, frame_text} = ModernBroadcastRecord.to_rinex(c19_cnv1)
    {:ok, reparsed_one} = ModernBroadcastRecord.from_rinex(frame_text)
    assert reparsed_one == c19_cnv1

    {:ok, encoded_file} = Broadcast.encode_rinex_modern_nav([c19_cnv1, navic_rec])
    assert encoded_file == g["encoded_modern_file"]
    {:ok, reparsed_file} = Broadcast.parse_rinex_modern_records(encoded_file)
    assert reparsed_file == [c19_cnv1, navic_rec]

    # Writing modern records in RINEX < 4 is refused
    assert {:error, {:not_representable, _, _}} =
             Broadcast.encode_rinex_modern_nav([c19_cnv1], version: {3, 4})
  end

  test "building modern records programmatically and refusing invalid fields and ranges" do
    toc = %WeekTow{system: "BDT", week: 1044, tow_s: 0.0}
    epoch = %NavEpoch{year: 2026, month: 1, day: 4, hour: 0, minute: 0, second: 0.0}

    elements = %KeplerianElements{
      sqrt_a: :math.sqrt(27_906_100.0),
      e: 0.001,
      m0: 0.3,
      delta_n: 1.0e-9,
      omega0: 0.1,
      i0: 0.96,
      omega: 0.2,
      omega_dot: -6.5e-9,
      idot: 0.0,
      cuc: 0.0,
      cus: 0.0,
      crc: 0.0,
      crs: 0.0,
      cic: 0.0,
      cis: 0.0,
      toe_sow: 0.0
    }

    clock = %ClockPolynomial{af0: 1.0e-4, af1: 0.0, af2: 0.0, toc_sow: 0.0}

    fields = %{
      BeidouCnavFields.new()
      | satellite_type: :meo,
        sismai: -1,
        integrity: 0,
        tgd_b1cp_s: 5.0e-9,
        iode: 3,
        iodc: 3
    }

    {:ok, rec} =
      ModernBroadcastRecord.new("C19", :beidou_cnav1, epoch, toc, toc, elements, clock, fields,
        adot_m_s: 0.0,
        delta_n_dot_rad_s2: 0.0,
        health: 0,
        stated_transmission_time_sow: 18.0
      )

    assert {:ok, true} == ModernBroadcastRecord.usable?(rec)
    assert {:ok, 3} == ModernBroadcastRecord.issue(rec)
    assert {:ok, 3600.0} == ModernBroadcastRecord.validity_limit_s(rec)
    assert {:ok, 18.0} == ModernBroadcastRecord.transmission_time_sow(rec)

    # Valid record whose delta_a_m overflows keeps finite siblings and returns :non_finite_result for delta_a_m/1
    {:ok, huge_sqrt_a_rec} =
      ModernBroadcastRecord.new(
        "C19",
        :beidou_cnav1,
        epoch,
        toc,
        toc,
        %{elements | sqrt_a: 1.0e200},
        clock,
        fields,
        adot_m_s: 0.0,
        delta_n_dot_rad_s2: 0.0,
        health: 0,
        stated_transmission_time_sow: 18.0
      )

    assert {:ok, 3} == ModernBroadcastRecord.issue(huge_sqrt_a_rec)
    assert {:ok, 3600.0} == ModernBroadcastRecord.validity_limit_s(huge_sqrt_a_rec)
    assert {:ok, false} == ModernBroadcastRecord.usable?(huge_sqrt_a_rec)
    assert {:ok, 18.0} == ModernBroadcastRecord.transmission_time_sow(huge_sqrt_a_rec)
    assert {:error, :non_finite_result} == ModernBroadcastRecord.delta_a_m(huge_sqrt_a_rec)

    # Disallowed fields and out-of-range values refused on new() and to_rinex()
    assert {:error, {:invalid_input, msg}} =
             ModernBroadcastRecord.new(
               "C19",
               :beidou_cnav1,
               epoch,
               toc,
               toc,
               elements,
               clock,
               %{fields | isc_b2ad_s: 1.0e-9}
             )

    assert msg =~ "isc_b2ad_s"

    assert {:error, {:invalid_input, msg}} =
             ModernBroadcastRecord.new(
               "C19",
               :beidou_cnav1,
               epoch,
               toc,
               toc,
               elements,
               clock,
               %{fields | integrity: 8}
             )

    assert msg =~ "integrity"

    assert {:error, {:invalid_input, msg}} =
             ModernBroadcastRecord.new(
               "C19",
               :beidou_cnav3,
               epoch,
               toc,
               toc,
               elements,
               clock,
               %BeidouCnavFields{satellite_type: :geo}
             )

    assert msg =~ "satellite_type"

    assert {:error, {:invalid_input, msg}} =
             ModernBroadcastRecord.new(
               "C19",
               :beidou_cnav1,
               epoch,
               toc,
               toc,
               elements,
               clock,
               fields,
               health: 4
             )

    assert msg =~ "health"

    assert {:error, {:not_representable, 0, reason}} = ModernBroadcastRecord.to_rinex(%{rec | health: 4})
    assert reason =~ "health"

    assert {:error, {:not_representable, 0, _}} =
             ModernBroadcastRecord.to_rinex(%{rec | clock_epoch: %{epoch | second: -1.0}})

    # Mutated integrity flag marks record unusable
    assert {:ok, false} == ModernBroadcastRecord.usable?(%{rec | parameters: %{fields | integrity: 0b100}})

    # NavIC L1 disallowed RSF conflict and separate toe refused
    navic_toc = %WeekTow{system: "GPST", week: 2399, tow_s: 0.0}
    navic_toe_diff = %WeekTow{system: "GPST", week: 2399, tow_s: 900.0}

    assert {:error, {:invalid_input, msg}} =
             ModernBroadcastRecord.new(
               "I10",
               :navic_l1,
               epoch,
               navic_toc,
               navic_toe_diff,
               elements,
               clock,
               %NavicL1Fields{rsf: 0, tgd_l1p_l5_s: 1.0e-9}
             )

    assert msg =~ "toe"

    assert {:error, {:invalid_input, msg}} =
             ModernBroadcastRecord.new(
               "I10",
               :navic_l1,
               epoch,
               navic_toc,
               navic_toc,
               elements,
               clock,
               %NavicL1Fields{rsf: 0, tgd_s_l5_s: 1.0e-9}
             )

    assert msg =~ "tgd_s_l5_s"
  end

  test "store message preference, issue matching, extend_modern_records, and positioning code delays match bit for bit",
       ctx do
    g = ctx.golden
    bds_epoch = CoreGolden.f(g["bds_epoch_j2000_s"])

    {:ok, store_legacy} = Broadcast.parse(ctx.beidou_text)
    assert length(Broadcast.modern_records(store_legacy)) == 6
    assert {:ok, nil} == Broadcast.select_modern_record_at(store_legacy, "C19", bds_epoch)

    {:ok, store_modern} = Broadcast.with_message_preference(store_legacy, :modern)
    assert Broadcast.message_preference(store_modern) == :modern
    {:ok, selected_c19} = Broadcast.select_modern_record_at(store_modern, "C19", bds_epoch)
    assert selected_c19.satellite_id == "C19"
    assert {:ok, nil} == Broadcast.select_modern_record_at(store_modern, "C19", bds_epoch + 3600.125)

    {:ok, by_issue} = Broadcast.select_modern_by_issue_at(store_modern, "C19", :beidou_cnav1, 0, bds_epoch)
    assert by_issue.message == :beidou_cnav1
    assert by_issue.parameters.iode == 0
    assert {:ok, nil} == Broadcast.select_modern_by_issue_at(store_modern, "C19", :beidou_cnav1, 99, bds_epoch)

    # Empty store + extend_modern_records
    {:ok, empty} = Broadcast.new(message_preference: :modern)
    {:ok, modern_only} = Broadcast.extend_modern_records(empty, [by_issue])
    assert length(Broadcast.modern_records(modern_only)) == 1
    assert {:ok, ^by_issue} = Broadcast.select_modern_record_at(modern_only, "C19", bds_epoch)

    # Equal-frequency BeiDou signal pairs are refused
    assert {:error, {:invalid_input, _}} = Broadcast.with_beidou_spp_signals(store_legacy, :b2i, :b2b_i)
    assert {:error, {:invalid_input, _}} = Broadcast.with_beidou_spp_signals(store_legacy, :b1c_data, :b1c_pilot)

    # Position/clock under legacy vs modern preference match bit for bit
    bds_dt = ~N[2026-01-04 00:00:14]
    {:ok, leg_state} = Broadcast.position(store_legacy, "C19", bds_dt)
    [lx, ly, lz, lclk] = g["bds_legacy_pos_clk"]
    assert_f64_bits(leg_state.x_m, lx)
    assert_f64_bits(leg_state.y_m, ly)
    assert_f64_bits(leg_state.z_m, lz)
    assert_f64_bits(leg_state.clock_s, lclk)

    {:ok, mod_state} = Broadcast.position(store_modern, "C19", bds_dt)
    [mx, my, mz, mclk] = g["bds_modern_pos_clk"]
    assert_f64_bits(mod_state.x_m, mx)
    assert_f64_bits(mod_state.y_m, my)
    assert_f64_bits(mod_state.z_m, mz)
    assert_f64_bits(mod_state.clock_s, mclk)

    # beidou_ionosphere_free_code_at with modern B1cData / B3i
    {:ok, store_b1c_data} = Broadcast.with_beidou_spp_signals(store_legacy, :b1c_data, :b3i)
    {:ok, rtk_ep} = RtklibEpoch.new(trunc(bds_epoch), 0.0)
    {:ok, if_code} = Broadcast.beidou_ionosphere_free_code_at(store_b1c_data, "C19", rtk_ep, 23_100_000.0, 23_100_004.5)
    assert_f64_bits(if_code, g["bds_if_code_b1c_data_b3i_m"])

    # Positioning solves on station.rnx across B1cPilot SF, B2aPilot SF, and B1cPilot/B2aPilot IF
    {:ok, station_base} = Broadcast.parse(ctx.station_text)
    station_nominal = CoreGolden.tuple3(g["station_nominal_m"])
    {nx, ny, nz} = station_nominal
    guess = {nx + 30.0, ny + 30.0, nz + 30.0, 0.0}
    guess3 = {nx + 30.0, ny + 30.0, nz + 30.0}
    station_dt = ~N[2026-01-04 00:00:00]
    station_epoch_s = CoreGolden.f(g["station_epoch_j2000_s"])
    {:ok, station_rtk_ep} = RtklibEpoch.new(trunc(station_epoch_s), 0.0)

    for entry <- g["station_solves"] do
      first = String.to_existing_atom(entry["first"])
      second = String.to_existing_atom(entry["second"])

      code =
        case entry["code"] do
          "single_frequency" -> :single_frequency
          "ionosphere_free" -> :ionosphere_free
        end

      obs = CoreGolden.observations(entry["observations"])

      {:ok, store} = Broadcast.with_beidou_spp_signals(station_base, first, second)

      {:ok, sol} =
        Positioning.solve(store, obs, station_dt,
          initial_guess: guess,
          ionosphere: false,
          troposphere: true,
          troposphere_model: :rtklib,
          pseudorange_code: code
        )

      assert_vec3_bits({sol.position.x_m, sol.position.y_m, sol.position.z_m}, entry["position_m"])
      assert_f64_bits(sol.rx_clock_s, entry["rx_clock_s"])

      if entry["rtklib"] != nil do
        {:ok, rtk_sol} =
          Positioning.solve_rtklib(
            store,
            obs,
            station_rtk_ep,
            initial_guess: guess3,
            ionosphere: false,
            troposphere: true
          )

        assert_vec3_bits(rtk_sol.position_m, entry["rtklib"]["position_m"])
        assert_f64_bits(rtk_sol.gps_clock_s, entry["rtklib"]["gps_clock_s"])
      end
    end

    # Observables.predict on station.rnx
    {:ok, store_b1cp} = Broadcast.with_beidou_spp_signals(station_base, :b1c_pilot, :b3i)
    {:ok, pred} = Observables.predict(store_b1cp, g["station_predict_sat"], station_nominal, station_dt)
    exp_pred = g["station_predict"]
    assert_f64_bits(pred.geometric_range_m, exp_pred["geometric_range_m"])
    assert_f64_bits(pred.sat_clock_s, exp_pred["sat_clock_s"])
    assert %NaiveDateTime{} = pred.transmit_time
    assert_vec3_bits(pred.sat_pos_ecef_m, exp_pred["sat_position_ecef_m"])

    # Missing group delay typed errors in positioning, RTKLIB SPP, QC.fde, and Observables
    first_obs = CoreGolden.observations(hd(g["station_solves"])["observations"])
    {:ok, store_missing_if} = Broadcast.with_beidou_spp_signals(station_base, :b1c_pilot, :b2a_data)

    assert {:error, :missing_broadcast_group_delay} ==
             Positioning.solve(store_missing_if, first_obs, station_dt,
               initial_guess: guess,
               ionosphere: false,
               troposphere: false,
               pseudorange_code: :ionosphere_free
             )

    {:ok, store_missing_sf} = Broadcast.with_beidou_spp_signals(station_base, :b2b_i, :b3i)

    assert {:error, :missing_broadcast_group_delay} ==
             Positioning.solve(store_missing_sf, first_obs, station_dt,
               initial_guess: guess,
               ionosphere: false,
               troposphere: false
             )

    assert {:error, %RtklibSppError{kind: :missing_group_delay}} =
             Positioning.solve_rtklib(
               store_missing_sf,
               first_obs,
               station_rtk_ep,
               initial_guess: guess3,
               ionosphere: false,
               troposphere: false
             )

    assert {:error, :missing_broadcast_group_delay} ==
             QC.fde(store_missing_sf, first_obs, station_dt,
               initial_guess: guess,
               ionosphere: false,
               troposphere: false
             )

    # NavIC L1 missing RSF/TGD returns typed missing error in positioning
    {:ok, [navic_rec]} = Broadcast.parse_rinex_modern_records(ctx.navic_text)

    navic_no_rsf = %{
      navic_rec
      | parameters: %{navic_rec.parameters | rsf: nil, tgd_l1p_l5_s: nil, tgd_s_l5_s: nil}
    }

    {:ok, navic_empty} = Broadcast.new(message_preference: :modern)
    {:ok, navic_store} = Broadcast.extend_modern_records(navic_empty, [navic_no_rsf])
    ce = navic_rec.clock_epoch
    navic_dt = NaiveDateTime.new!(ce.year, ce.month, ce.day, ce.hour, ce.minute, trunc(ce.second))

    assert {:error, :missing_broadcast_group_delay} ==
             Positioning.solve(navic_store, [{navic_rec.satellite_id, 38_000_000.0}], navic_dt,
               ionosphere: false,
               troposphere: false
             )

    # Broadcast.modern_records/1 raises descriptive ArgumentError on non-struct and invalid handles
    assert_raise ArgumentError, ~r/could not read modern broadcast records/, fn ->
      Broadcast.modern_records(:bad)
    end

    assert_raise ArgumentError, ~r/could not read modern broadcast records/, fn ->
      Broadcast.modern_records(%Broadcast{handle: :bad})
    end

    assert_raise ArgumentError, ~r/could not read modern broadcast records/, fn ->
      Broadcast.modern_records(%Broadcast{handle: make_ref()})
    end

    # Non-finite epochs return :non_finite_input consistently on modern selection calls
    for probe <- [:nan, :infinity, :neg_infinity, 1 <<< 2000] do
      assert {:error, :non_finite_input} == Broadcast.select_modern_record_at(store_modern, "C19", probe)

      assert {:error, :non_finite_input} ==
               Broadcast.select_modern_by_issue_at(store_modern, "C19", :beidou_cnav1, 0, probe)
    end

    for bad_epoch <- ["2026-01-04", :other_atom, %URI{}] do
      assert {:error, :invalid_input} == Broadcast.select_modern_record_at(store_modern, "C19", bad_epoch)

      assert {:error, :invalid_input} ==
               Broadcast.select_modern_by_issue_at(store_modern, "C19", :beidou_cnav1, 0, bad_epoch)
    end

    # Non-UTF-8 binaries never leak native decoder strings or private NIF atoms
    {:ok, [bds_rec | _]} = Broadcast.parse_rinex_modern_records(ctx.beidou_text)
    {:ok, [navic_rec | _]} = Broadcast.parse_rinex_modern_records(ctx.navic_text)
    bad_utf8 = <<255, 255>>

    assert {:error, :invalid_input} ==
             ModernBroadcastRecord.new(
               bad_utf8,
               bds_rec.message,
               bds_rec.clock_epoch,
               bds_rec.toc,
               bds_rec.toe,
               bds_rec.elements,
               bds_rec.clock,
               bds_rec.parameters
             )

    assert {:error, :invalid_input} ==
             ModernBroadcastRecord.new(
               bds_rec.satellite_id,
               bds_rec.message,
               bds_rec.clock_epoch,
               %{bds_rec.toc | system: bad_utf8},
               bds_rec.toe,
               bds_rec.elements,
               bds_rec.clock,
               bds_rec.parameters
             )

    assert {:error, :invalid_input} ==
             ModernBroadcastRecord.new(
               bds_rec.satellite_id,
               bds_rec.message,
               bds_rec.clock_epoch,
               bds_rec.toc,
               %{bds_rec.toe | system: bad_utf8},
               bds_rec.elements,
               bds_rec.clock,
               bds_rec.parameters
             )

    bad_sat_bds = %{bds_rec | satellite_id: bad_utf8}
    bad_sat_navic = %{navic_rec | satellite_id: bad_utf8}
    assert {:error, :invalid_input} == ModernBroadcastRecord.to_rinex(bad_sat_bds)
    assert {:error, :invalid_input} == ModernBroadcastRecord.beidou_code_delay_s(bad_sat_bds, :b1c_pilot)

    assert {:error, :invalid_input} ==
             ModernBroadcastRecord.beidou_ionosphere_free_delay_s(bad_sat_bds, :b1c_pilot, :b2a_pilot)

    assert {:error, :invalid_input} == ModernBroadcastRecord.navic_l1_code_delay_s(bad_sat_navic, false)
    assert {:error, :invalid_input} == ModernBroadcastRecord.navic_l5_code_delay_s(bad_sat_navic)
    assert {:error, :invalid_input} == ModernBroadcastRecord.evaluate(bad_sat_bds, 0.0, 0.0)
    assert {:error, :invalid_input} == ModernBroadcastRecord.from_rinex(bad_utf8)
    assert {:error, :invalid_input} == ModernNavMessage.from_rinex(<<255>>, "CNV1")
    assert {:error, :invalid_input} == ModernNavMessage.from_rinex(:beidou, bad_utf8)
    assert {:error, :invalid_input} == Broadcast.parse_rinex_modern_records(bad_utf8)
    assert {:error, :invalid_input} == Broadcast.extend_modern_records(store_modern, [bad_sat_bds])
    assert {:error, :invalid_input} == Broadcast.encode_rinex_modern_nav([bad_sat_bds])

    # Improper record lists return :invalid_input instead of raising FunctionClauseError
    assert {:error, :invalid_input} == Broadcast.encode_rinex_modern_nav([bds_rec | :tail])
    assert {:error, :invalid_input} == Broadcast.extend_modern_records(store_modern, [bds_rec | :tail])
  end

  defp assert_record_matches(%ModernBroadcastRecord{} = rec, exp) do
    assert rec.satellite_id == exp["satellite_id"]
    assert Atom.to_string(rec.message) == exp["message"]
    assert {:ok, exp["issue"]} == ModernBroadcastRecord.issue(rec)
    {:ok, vlim} = ModernBroadcastRecord.validity_limit_s(rec)
    assert_opt_f64_bits(vlim, exp["validity_limit_s"])
    assert {:ok, exp["usable"]} == ModernBroadcastRecord.usable?(rec)
    {:ok, da} = ModernBroadcastRecord.delta_a_m(rec)
    assert_opt_f64_bits(da, exp["delta_a_m"])
    {:ok, ttm} = ModernBroadcastRecord.transmission_time_sow(rec)
    assert_opt_f64_bits(ttm, exp["transmission_time_sow"])
    assert_opt_f64_bits(rec.adot_m_s, exp["adot_m_s"])
    assert_opt_f64_bits(rec.delta_n_dot_rad_s2, exp["delta_n_dot_rad_s2"])
    assert rec.health == exp["health"]

    ep = exp["parameters"]

    case ep["kind"] do
      "beidou" ->
        assert %BeidouCnavFields{} = f = rec.parameters
        assert (f.satellite_type && Atom.to_string(f.satellite_type)) == ep["satellite_type"]
        assert_opt_f64_bits(f.top_sow, ep["top_sow"])
        assert Tuple.to_list(f.sisai) == ep["sisai"]
        assert f.sismai == ep["sismai"]
        assert f.integrity == ep["integrity"]
        assert_opt_f64_bits(f.isc_b1cd_s, ep["isc_b1cd_s"])
        assert_opt_f64_bits(f.isc_b2ad_s, ep["isc_b2ad_s"])
        assert_opt_f64_bits(f.tgd_b1cp_s, ep["tgd_b1cp_s"])
        assert_opt_f64_bits(f.tgd_b2ap_s, ep["tgd_b2ap_s"])
        assert_opt_f64_bits(f.tgd_b2bi_s, ep["tgd_b2bi_s"])
        assert f.iode == ep["iode"]
        assert f.iodc == ep["iodc"]

      "navic" ->
        assert %NavicL1Fields{} = f = rec.parameters
        assert f.iodec == ep["iodec"]
        assert f.urai == ep["urai"]
        assert f.rsf == ep["rsf"]
        assert_opt_f64_bits(f.tgd_l1p_l5_s, ep["tgd_l1p_l5_s"])
        assert_opt_f64_bits(f.tgd_s_l5_s, ep["tgd_s_l5_s"])
        assert_opt_f64_bits(f.isc_s_l1p_s, ep["isc_s_l1p_s"])
        assert_opt_f64_bits(f.isc_l1d_l1p_s, ep["isc_l1d_l1p_s"])
        assert_opt_f64_bits(f.isc_l1p_s_s, ep["isc_l1p_s_s"])
        assert_opt_f64_bits(f.isc_l1d_s_s, ep["isc_l1d_s_s"])
    end

    for ev <- exp["evaluations"] do
      off = CoreGolden.f(ev["offset_s"])
      {:ok, got} = ModernBroadcastRecord.evaluate(rec, off, off)
      assert_vec3_bits(got.position_m, ev["position_m"])
      assert_vec3_bits(got.velocity_m_s, ev["velocity_m_s"])
      assert_f64_bits(got.clock_poly_s, ev["clock_poly_s"])
      assert_f64_bits(got.clock_rel_s, ev["clock_rel_s"])
      assert_f64_bits(got.clock_total_s, ev["clock_total_s"])
    end
  end
end

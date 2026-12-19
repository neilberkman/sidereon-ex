defmodule Sidereon.GNSS.BroadcastFitTest do
  use ExUnit.Case, async: true

  alias Sidereon.GNSS.Broadcast
  alias Sidereon.GNSS.Broadcast.DetailedRecord
  alias Sidereon.GNSS.Broadcast.WeekTow
  alias Sidereon.GNSS.BroadcastFit

  alias Sidereon.GNSS.BroadcastFit.{
    BroadcastFitAccuracy,
    BroadcastFitError,
    BroadcastFitMessage,
    BroadcastFitOptions,
    BroadcastFitSolution,
    BroadcastQuantizeError
  }

  alias Sidereon.GNSS.PreciseEphemeris.Interpolant
  alias Sidereon.GNSS.SP3

  @golden_path Path.join(__DIR__, "fixtures/core_goldens/broadcast_fit.json")
  @sp3_180 Path.join(__DIR__, "fixtures/sp3/IGS0OPSULT_20261791200_02D_15M_ORB_G01_G03_2130_0530.SP3")
  @nav_180 Path.join(__DIR__, "fixtures/nav/BRD400DLR_S_20261800000_01H_MN_trim.rnx")
  @sp3_177 Path.join(__DIR__, "fixtures/sp3/COD0MGXFIN_20201770000_01D_05M_ORB.SP3")
  @nav_177 Path.join(__DIR__, "fixtures/nav/ESBC00DNK_R_20201770000_01D_MN.rnx")

  defp float_hex(value) when is_float(value) do
    <<bits::unsigned-big-64>> = <<value::float-big-64>>
    "0x" <> String.pad_leading(String.downcase(Integer.to_string(bits, 16)), 16, "0")
  end

  defp golden do
    @golden_path |> File.read!() |> Jason.decode!()
  end

  defp encode_acc(%BroadcastFitAccuracy{} = acc) do
    %{
      "position_max_m" => float_hex(acc.position_max_m),
      "position_rms_m" => float_hex(acc.position_rms_m),
      "orbit_ure_max_m" => float_hex(acc.orbit_ure_max_m),
      "orbit_ure_rms_m" => float_hex(acc.orbit_ure_rms_m),
      "clock_max_m" => float_hex(acc.clock_max_m),
      "clock_rms_m" => float_hex(acc.clock_rms_m),
      "ure_max_m" => float_hex(acc.ure_max_m),
      "ure_rms_m" => float_hex(acc.ure_rms_m)
    }
  end

  defp encode_record(%DetailedRecord{} = r) do
    e = r.elements
    c = r.clock

    msg =
      case r.message do
        :gps_lnav -> "GpsLnav"
        :gps_cnav -> "GpsCnav"
      end

    %{
      "satellite_id" => r.satellite_id,
      "message" => msg,
      "week" => r.week,
      "toe_tow_s" => float_hex(r.toe.tow_s),
      "elements" =>
        Enum.map(
          [
            e.sqrt_a,
            e.e,
            e.m0,
            e.delta_n,
            e.omega0,
            e.i0,
            e.omega,
            e.omega_dot,
            e.idot,
            e.cuc,
            e.cus,
            e.crc,
            e.crs,
            e.cic,
            e.cis,
            e.toe_sow
          ],
          &float_hex/1
        ),
      "clock" => Enum.map([c.af0, c.af1, c.af2, c.toc_sow], &float_hex/1),
      "cnav" =>
        if r.cnav do
          %{
            "adot_m_s" => float_hex(r.cnav.adot_m_s),
            "delta_n0_dot_rad_s2" => float_hex(r.cnav.delta_n0_dot_rad_s2)
          }
        end
    }
  end

  defp encode_solution(%BroadcastFitSolution{} = sol) do
    %{
      "record" => encode_record(sol.record),
      "accuracy" => encode_acc(sol.accuracy)
    }
  end

  describe "constants and defaults" do
    test "match the core golden bit-for-bit" do
      c = golden()["constants"]
      assert float_hex(BroadcastFit.gps_cnav_a_ref_m()) == c["gps_cnav_a_ref_m"]

      assert float_hex(BroadcastFit.gps_cnav_omega_dot_ref_semicircles_s()) ==
               c["gps_cnav_omega_dot_ref_semicircles_s"]

      assert float_hex(BroadcastFitMessage.nominal_fit_interval_s(:gps_lnav)) ==
               c["lnav_nominal_fit_interval_s"]

      assert float_hex(BroadcastFitMessage.nominal_fit_interval_s(:gps_cnav)) ==
               c["cnav_nominal_fit_interval_s"]

      assert float_hex(BroadcastFitMessage.reference_time_step_s(:gps_lnav)) ==
               c["lnav_reference_time_step_s"]

      assert float_hex(BroadcastFitMessage.reference_time_step_s(:gps_cnav)) ==
               c["cnav_reference_time_step_s"]

      lnav = BroadcastFitOptions.default()
      assert lnav == BroadcastFitOptions.for_message(:gps_lnav)
      assert lnav.fit_interval_s == 14_400.0
      assert lnav.sample_step_s == 300.0

      cnav = BroadcastFitOptions.for_message(:gps_cnav)
      assert cnav.message == :gps_cnav
      assert cnav.fit_interval_s == 10_800.0
    end
  end

  describe "day 180 LNAV and CNAV fits" do
    test "match core goldens bit-for-bit across G01 and G03 LNAV and CNAV" do
      {:ok, sp3} = SP3.load(@sp3_180)
      {:ok, records} = @nav_180 |> File.read!() |> Broadcast.parse_rinex_nav_records()
      gps_records = Enum.filter(records, &(&1.message in [:gps_lnav, :gps_cnav]))
      cases = golden()["day_180_cases"]
      assert length(gps_records) == length(cases)

      for {record, expected} <- Enum.zip(gps_records, cases) do
        opts = BroadcastFitOptions.for_message(record.message)
        assert {:ok, fit} = BroadcastFit.fit_broadcast_ephemeris(sp3, record.satellite_id, record.toe, opts)
        assert {:ok, trans_acc} = BroadcastFit.broadcast_record_fit_accuracy(sp3, record, opts)

        assert fit.sample_count == expected["sample_count"]
        assert fit.status == expected["status"]
        assert fit.nfev == expected["nfev"]
        assert fit.njev == expected["njev"]
        assert float_hex(fit.cost) == expected["cost"]
        assert float_hex(fit.optimality) == expected["optimality"]
        assert encode_solution(fit.float) == expected["float"]
        assert encode_solution(fit.quantized) == expected["quantized"]
        assert encode_acc(trans_acc) == expected["transmitted_accuracy"]

        # Quantizing the float record directly matches fit.quantized.record bit-for-bit,
        # and quantizing an already quantized record is idempotent.
        assert {:ok, q} = BroadcastFit.quantize_broadcast_record(fit.float.record)
        assert encode_record(q) == encode_record(fit.quantized.record)
        assert {:ok, q2} = BroadcastFit.quantize_broadcast_record(q)
        assert encode_record(q2) == encode_record(q)
      end
    end
  end

  describe "day 177 CODE MGEX fits and alternative ephemeris sources" do
    test "matches core goldens bit-for-bit and works with PreciseEphemeris and Broadcast sources" do
      {:ok, sp3} = SP3.load(@sp3_177)
      {:ok, records} = @nav_177 |> File.read!() |> Broadcast.parse_rinex_nav_records()
      cases = golden()["day_177_cases"]

      for expected <- cases do
        sat = expected["satellite_id"]
        toe_hex = expected["toe_tow_s"]

        record =
          Enum.find(records, fn r ->
            r.satellite_id == sat and r.message == :gps_lnav and r.toe.week == expected["toe_week"] and
              float_hex(r.toe.tow_s) == toe_hex
          end)

        assert {:ok, fit} = BroadcastFit.fit_broadcast_ephemeris(sp3, sat, record.toe)
        assert {:ok, trans_acc} = BroadcastFit.broadcast_record_fit_accuracy(sp3, record)

        assert fit.sample_count == expected["sample_count"]
        assert fit.status == expected["status"]
        assert float_hex(fit.cost) == expected["cost"]
        assert encode_solution(fit.float) == expected["float"]
        assert encode_solution(fit.quantized) == expected["quantized"]
        assert encode_acc(trans_acc) == expected["transmitted_accuracy"]
      end

      # Also confirm non-SP3 sources (Interpolant and Broadcast) work through the shared dispatcher.
      {:ok, interpolant} = Interpolant.from_sp3(sp3)
      first_case = hd(cases)

      first_record =
        Enum.find(records, fn r ->
          r.satellite_id == first_case["satellite_id"] and r.message == :gps_lnav and
            r.toe.week == first_case["toe_week"] and float_hex(r.toe.tow_s) == first_case["toe_tow_s"]
        end)

      assert {:ok, fit_interp} =
               BroadcastFit.fit_broadcast_ephemeris(interpolant, first_record.satellite_id, first_record.toe)

      assert encode_solution(fit_interp.quantized) == first_case["quantized"]

      {:ok, nav} = Broadcast.load(@nav_177)

      assert {:ok, fit_nav} =
               BroadcastFit.fit_broadcast_ephemeris(nav, first_record.satellite_id, first_record.toe)

      assert fit_nav.quantized.accuracy.position_rms_m < 1.0
    end
  end

  describe "typed errors" do
    test "returns structured BroadcastFitError and BroadcastQuantizeError values" do
      {:ok, sp3} = SP3.load(@sp3_180)
      {:ok, records} = @nav_180 |> File.read!() |> Broadcast.parse_rinex_nav_records()
      g01_lnav = Enum.find(records, &(&1.satellite_id == "G01" and &1.message == :gps_lnav))

      assert {:error, %BroadcastFitError{kind: :not_gps, detail: %{satellite: "E01"}}} =
               BroadcastFit.fit_broadcast_ephemeris(sp3, "E01", g01_lnav.toe)

      off_grid = %{g01_lnav.toe | tow_s: g01_lnav.toe.tow_s + 1.0}

      assert {:error, %BroadcastFitError{kind: :reference_time_not_representable}} =
               BroadcastFit.fit_broadcast_ephemeris(sp3, "G01", off_grid)

      assert {:error, %BroadcastFitError{kind: :too_few_samples}} =
               BroadcastFit.fit_broadcast_ephemeris(sp3, "G01", g01_lnav.toe,
                 fit_interval_s: 600.0,
                 sample_step_s: 300.0
               )

      # DidNotConverge attaches the intermediate BroadcastFit
      assert {:error, %BroadcastFitError{kind: :did_not_converge, detail: %{result: partial}}} =
               BroadcastFit.fit_broadcast_ephemeris(sp3, "G01", g01_lnav.toe, max_nfev: 1)

      assert %BroadcastFit.BroadcastFit{status: 0} = partial

      # Quantize errors: off-grid toe, out-of-range field, unsupported non-GPS record
      off_grid_record = %{g01_lnav | elements: %{g01_lnav.elements | toe_sow: g01_lnav.elements.toe_sow + 1.0}}

      assert {:error, %BroadcastQuantizeError{kind: :reference_time, detail: %{field: "toe"}}} =
               BroadcastFit.quantize_broadcast_record(off_grid_record)

      huge_e_record = %{g01_lnav | elements: %{g01_lnav.elements | e: 10.0}}

      assert {:error, %BroadcastQuantizeError{kind: :out_of_range, detail: %{field: "e"}}} =
               BroadcastFit.quantize_broadcast_record(huge_e_record)

      gal_record = %{g01_lnav | satellite_id: "E01", message: :galileo_inav}

      assert {:error, %BroadcastQuantizeError{kind: :unsupported_record, detail: %{satellite: "E01"}}} =
               BroadcastFit.quantize_broadcast_record(gal_record)

      assert {:error, %BroadcastFitError{kind: :invalid_input, detail: %{field: "satellite"}}} =
               BroadcastFit.fit_broadcast_ephemeris(sp3, "BAD", g01_lnav.toe)

      assert {:error, %BroadcastFitError{kind: :invalid_input, detail: %{field: "toe"}}} =
               BroadcastFit.fit_broadcast_ephemeris(sp3, "G03", %WeekTow{system: "BAD", week: 2295, tow_s: 0.0})

      assert {:error, %BroadcastFitError{kind: :invalid_input, detail: %{field: "record"}}} =
               BroadcastFit.broadcast_record_fit_accuracy(sp3, %{g01_lnav | satellite_id: "BAD"})

      assert {:error, %BroadcastQuantizeError{kind: :invalid_input, detail: %{field: "record"}}} =
               BroadcastFit.quantize_broadcast_record(%{g01_lnav | satellite_id: "BAD"})
    end
  end
end

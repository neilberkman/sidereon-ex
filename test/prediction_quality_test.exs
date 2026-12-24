defmodule Sidereon.GNSS.PredictionQualityTest do
  use ExUnit.Case, async: true

  alias Sidereon.GNSS.Broadcast
  alias Sidereon.GNSS.EphemerisSource
  alias Sidereon.GNSS.PreciseEphemeris
  alias Sidereon.GNSS.PreciseEphemeris.{Interpolant, InterpolantArtifact, PreciseInterpolantArtifact}
  alias Sidereon.GNSS.PredictionQuality

  alias Sidereon.GNSS.PredictionQuality.{
    LineOfSightErrorStats,
    PredictionContinuity,
    PredictionContinuityReport,
    PredictionQualityError,
    PredictionQualityOptions,
    PredictionQualityReport,
    PredictionSpan,
    ReceiverGrid,
    SatellitePredictionQuality
  }

  alias Sidereon.GNSS.SBAS
  alias Sidereon.GNSS.SP3
  alias Sidereon.GNSS.SPP.RinexSppSource
  alias Sidereon.GNSS.SSR
  alias Sidereon.GNSS.Staleness
  alias Sidereon.GNSS.Staleness.Sp3Selection
  alias Sidereon.OrbitScoring.ErrorStats

  @golden_path Path.join(__DIR__, "fixtures/core_goldens/prediction_quality.json")
  @final_sp3 Path.join(__DIR__, "fixtures/sp3/IGS0OPSFIN_20261330000_03H_15M_ORB.SP3")
  @ult_1800 Path.join(__DIR__, "fixtures/sp3/IGS0OPSULT_20261311800_02D_15M_ORB_2245_0415.SP3")
  @ult_0000 Path.join(__DIR__, "fixtures/sp3/IGS0OPSULT_20261320000_02D_15M_ORB_2145_0415.SP3")
  @brdc_2026 Path.join(__DIR__, "fixtures/nav/BRDC00IGS_R_20261330000_ZIM2_GPS.rnx")
  @day120_sp3 Path.join(__DIR__, "fixtures/sp3/IGS0OPSFIN_20261200945_02H30M_15M_ORB.SP3")
  @day120_nav Path.join(__DIR__, "fixtures/nav/BRDC00WRD_R_20261200800_06H_MN.rnx")
  @sbas_nav Path.join(__DIR__, "fixtures/nav/ESBC00DNK_R_20201770000_01D_MN.rnx")
  @sbas_log Path.join(__DIR__, "fixtures/sbas/g02.rtklib")

  defp float_hex(value) when is_float(value) do
    <<bits::unsigned-big-64>> = <<value::float-big-64>>
    "0x" <> String.pad_leading(String.downcase(Integer.to_string(bits, 16)), 16, "0")
  end

  defp hex_float("0x" <> hex) do
    bits = String.to_integer(hex, 16)
    <<value::float-big-64>> = <<bits::unsigned-big-64>>
    value
  end

  defp vec3_hex({x, y, z}), do: [float_hex(x), float_hex(y), float_hex(z)]

  defp encode_err(nil), do: nil

  defp encode_err(%ErrorStats{} = s) do
    %{
      "rms_m" => float_hex(s.rms_m),
      "mean_m" => float_hex(s.mean_m),
      "max_abs_m" => float_hex(s.max_abs_m)
    }
  end

  defp encode_los(nil), do: nil

  defp encode_los(%LineOfSightErrorStats{} = s) do
    %{
      "count" => s.count,
      "range_max_abs_m" => float_hex(s.range_max_abs_m),
      "range_rms_m" => float_hex(s.range_rms_m),
      "range_rate_max_abs_m_s" => float_hex(s.range_rate_max_abs_m_s),
      "range_rate_rms_m_s" => float_hex(s.range_rate_rms_m_s),
      "code_phase_max_abs_chips" => float_hex(s.code_phase_max_abs_chips),
      "code_phase_rms_chips" => float_hex(s.code_phase_rms_chips),
      "doppler_max_abs_hz" => float_hex(s.doppler_max_abs_hz),
      "doppler_rms_hz" => float_hex(s.doppler_rms_hz)
    }
  end

  defp encode_sat(%SatellitePredictionQuality{} = s) do
    regime =
      case s.orbit_regime do
        nil -> nil
        :meo -> "Meo"
        :igso -> "Igso"
        :geo -> "Geo"
      end

    first_ep =
      case s.epochs do
        [] ->
          nil

        [ep | _] ->
          %{
            "epoch_index" => ep.epoch_index,
            "t_j2000_s" => float_hex(ep.t_j2000_s),
            "radial_m" => float_hex(ep.components.radial_m),
            "transverse_m" => float_hex(ep.components.transverse_m),
            "normal_m" => float_hex(ep.components.normal_m),
            "orbit_3d_m" => float_hex(ep.orbit_3d_m),
            "clock_m" => if(ep.clock_m, do: float_hex(ep.clock_m)),
            "clock_rate_m_s" => if(ep.clock_rate_m_s, do: float_hex(ep.clock_rate_m_s)),
            "sisre_orbit_m" => float_hex(ep.sisre_orbit_m),
            "sisre_m" => if(ep.sisre_m, do: float_hex(ep.sisre_m))
          }
      end

    %{
      "satellite" => s.satellite,
      "orbit_regime" => regime,
      "coverage" => %{
        "epochs" => s.coverage.epochs,
        "scored" => s.coverage.scored,
        "clocked" => s.coverage.clocked,
        "truth_missing" => s.coverage.truth_missing,
        "predicted_missing" => s.coverage.predicted_missing
      },
      "radial" => encode_err(s.radial),
      "transverse" => encode_err(s.transverse),
      "normal" => encode_err(s.normal),
      "orbit_3d" => encode_err(s.orbit_3d),
      "sisre_orbit" => encode_err(s.sisre_orbit),
      "clock" => encode_err(s.clock),
      "sisre" => encode_err(s.sisre),
      "line_of_sight_orbit" => encode_los(s.line_of_sight_orbit),
      "line_of_sight" => encode_los(s.line_of_sight),
      "first_epoch" => first_ep
    }
  end

  defp encode_cont(%PredictionContinuity{} = c) do
    %{
      "satellite" => c.satellite,
      "overlap_epochs" => c.overlap_epochs,
      "overlap_start_j2000_s" => if(c.overlap_start_j2000_s, do: float_hex(c.overlap_start_j2000_s)),
      "overlap_end_j2000_s" => if(c.overlap_end_j2000_s, do: float_hex(c.overlap_end_j2000_s)),
      "orbit_3d_max_m" => if(c.orbit_3d_max_m, do: float_hex(c.orbit_3d_max_m)),
      "clock_max_abs_m" => if(c.clock_max_abs_m, do: float_hex(c.clock_max_abs_m)),
      "line_of_sight_orbit" => encode_los(c.line_of_sight_orbit),
      "line_of_sight" => encode_los(c.line_of_sight)
    }
  end

  describe "constants, PredictionSpan, and ReceiverGrid" do
    test "match core goldens bit-for-bit" do
      g = @golden_path |> File.read!() |> Jason.decode!()
      c = g["constants"]
      assert PredictionQuality.max_span_epochs() == c["max_span_epochs"]
      assert PredictionQuality.default_grid_latitude_bands() == c["default_grid_latitude_bands"]
      assert PredictionQuality.default_grid_longitudes() == c["default_grid_longitudes"]
      assert PredictionQuality.max_grid_receivers() == c["max_grid_receivers"]

      default_grid = ReceiverGrid.default()
      assert ReceiverGrid.receiver_count(default_grid) == 36 * 72

      assert {:ok, grid_2x3} = ReceiverGrid.equal_area(2, 3)
      assert ReceiverGrid.receiver_count(grid_2x3) == 6
      assert Enum.map(ReceiverGrid.positions_ecef_m(grid_2x3), &vec3_hex/1) == g["small_grid_2x3_positions"]

      assert {:ok, custom_grid} = ReceiverGrid.from_ecef_m([{6_378_137.0, 0.0, 0.0}])
      assert ReceiverGrid.receiver_count(custom_grid) == 1
      assert ReceiverGrid.positions_ecef_m(custom_grid) == [{6_378_137.0, 0.0, 0.0}]

      assert {:ok, instant} = PredictionSpan.instant(831_902_400.0)
      assert {:ok, [831_902_400.0]} = PredictionSpan.epochs_j2000_s(instant)
    end
  end

  describe "try_position_optional_clock_selected_at_j2000_s across every exposed ephemeris source" do
    test "works bit-for-bit on SP3, Broadcast, PreciseEphemeris, Interpolant, Artifacts, SSR, SBAS, Sp3Selection, and RinexSppSource" do
      g = @golden_path |> File.read!() |> Jason.decode!()
      oc = g["optional_clock"]
      g21_t = hex_float(oc["g21_epoch_j2000_s"])
      g05_t = hex_float(oc["g05_epoch_j2000_s"])

      {:ok, final_sp3} = SP3.load(@final_sp3)
      {:ok, brdc} = Broadcast.load(@brdc_2026)
      {:ok, day120_sp3} = SP3.load(@day120_sp3)

      # 1. SP3: clocked G05 and orbit-only missing-clock G21
      assert {:ok, %{position_m: pos_g05, clock_s: clk_g05, degraded: nil}} =
               SP3.try_position_optional_clock_selected_at_j2000_s(final_sp3, "G05", g05_t, g05_t)

      assert vec3_hex(pos_g05) == oc["g05_sp3_position_m"]
      assert float_hex(clk_g05) == oc["g05_sp3_clock_s"]

      assert {:ok, %{position_m: pos_g21, clock_s: nil, degraded: nil}} =
               SP3.try_position_optional_clock_selected_at_j2000_s(day120_sp3, "G21", g21_t, g21_t)

      assert vec3_hex(pos_g21) == oc["g21_position_m"]

      # 2. Broadcast
      assert {:ok, %{position_m: b_pos, clock_s: b_clk, degraded: nil}} =
               Broadcast.try_position_optional_clock_selected_at_j2000_s(brdc, "G05", g05_t, g05_t)

      assert vec3_hex(b_pos) == oc["g05_brdc_position_m"]
      assert float_hex(b_clk) == oc["g05_brdc_clock_s"]

      # 3. PreciseEphemeris (sample-backed, including orbit-only G21!)
      samples_day120 = SP3.precise_ephemeris_samples(day120_sp3)
      {:ok, sample_src} = PreciseEphemeris.from_samples(samples_day120)

      assert {:ok, %{position_m: s_pos, clock_s: nil}} =
               PreciseEphemeris.try_position_optional_clock_selected_at_j2000_s(sample_src, "G21", g21_t, g21_t)

      assert vec3_hex(s_pos) == oc["g21_position_m"]

      # 4. Interpolant, 5. InterpolantArtifact, 6. PreciseInterpolantArtifact
      {:ok, interp} = Interpolant.from_sp3(day120_sp3)

      assert {:ok, %{position_m: i_pos, clock_s: nil}} =
               Interpolant.try_position_optional_clock_selected_at_j2000_s(interp, "G21", g21_t, g21_t)

      assert vec3_hex(i_pos) == oc["g21_position_m"]

      {:ok, bytes} = InterpolantArtifact.artifact_bytes(interp)
      {:ok, artifact} = InterpolantArtifact.open(bytes)

      assert {:ok, %{position_m: a_pos, clock_s: nil}} =
               InterpolantArtifact.try_position_optional_clock_selected_at_j2000_s(artifact, "G21", g21_t, g21_t)

      assert vec3_hex(a_pos) == oc["g21_position_m"]

      assert {:ok, %{position_m: pa_pos, clock_s: nil}} =
               PreciseInterpolantArtifact.try_position_optional_clock_selected_at_j2000_s(
                 artifact,
                 "G21",
                 g21_t,
                 g21_t
               )

      assert vec3_hex(pa_pos) == oc["g21_position_m"]

      # 7. Staleness.Sp3Selection
      {:ok, %Sp3Selection{} = selection} =
        Staleness.select_sp3([day120_sp3], ~N[2026-04-30 11:00:00], Staleness.Policy.default())

      assert {:ok, %{position_m: sel_pos, clock_s: nil}} =
               Sp3Selection.try_position_optional_clock_selected_at_j2000_s(selection, "G21", g21_t, g21_t)

      assert vec3_hex(sel_pos) == oc["g21_position_m"]

      # 8. SPP.RinexSppSource
      rinex_src = RinexSppSource.new(day120_sp3)

      assert {:ok, %{position_m: r_pos, clock_s: nil}} =
               RinexSppSource.try_position_optional_clock_selected_at_j2000_s(rinex_src, "G21", g21_t, g21_t)

      assert vec3_hex(r_pos) == oc["g21_position_m"]

      # 9. SSR & SSR.CorrectedEphemeris (fallback to broadcast matches broadcast bit-for-bit)
      ssr_store = SSR.new()

      assert {:ok, %{position_m: ssr_pos, clock_s: ssr_clk}} =
               SSR.try_position_optional_clock_selected_at_j2000_s(
                 brdc,
                 ssr_store,
                 "G05",
                 g05_t,
                 g05_t,
                 fallback_to_broadcast: true
               )

      assert vec3_hex(ssr_pos) == oc["g05_brdc_position_m"]
      assert float_hex(ssr_clk) == oc["g05_brdc_clock_s"]

      ssr_src = SSR.CorrectedEphemeris.new(brdc, ssr_store, fallback_to_broadcast: true)

      assert {:ok, %{position_m: ^ssr_pos, clock_s: ^ssr_clk}} =
               SSR.CorrectedEphemeris.try_position_optional_clock_selected_at_j2000_s(ssr_src, "G05", g05_t, g05_t)

      # 10. SBAS & SBAS.CorrectedEphemeris
      {:ok, sbas_nav} = Broadcast.load(@sbas_nav)
      {:ok, sbas_store} = SBAS.store_from_rtklib(File.read!(@sbas_log), allow_partial: true)
      t_sbas = hex_float(oc["sbas_epoch_j2000_s"])

      assert {:ok, %{position_m: sbas_pos, clock_s: sbas_clk}} =
               SBAS.try_position_optional_clock_selected_at_j2000_s(
                 sbas_nav,
                 sbas_store,
                 "S120",
                 "G02",
                 t_sbas,
                 t_sbas,
                 mode: :sbas_only
               )

      assert vec3_hex(sbas_pos) == oc["sbas_position_m"]
      assert float_hex(sbas_clk) == oc["sbas_clock_s"]

      sbas_src = SBAS.CorrectedEphemeris.new(sbas_nav, sbas_store, "S120", mode: :sbas_only)

      assert {:ok, %{position_m: ^sbas_pos, clock_s: ^sbas_clk}} =
               SBAS.CorrectedEphemeris.try_position_optional_clock_selected_at_j2000_s(
                 sbas_src,
                 "G02",
                 t_sbas,
                 t_sbas
               )

      # Polymorphic helper matches too
      assert {:ok, %{position_m: ^pos_g21, clock_s: nil}} =
               EphemerisSource.try_position_optional_clock_selected_at_j2000_s(day120_sp3, "G21", g21_t, g21_t)
    end
  end

  describe "assess_prediction/5 and prediction_continuity/5" do
    test "matches core goldens bit-for-bit across ultra-rapid, broadcast, orbit-only G21, and continuity" do
      g = @golden_path |> File.read!() |> Jason.decode!()
      {:ok, final_sp3} = SP3.load(@final_sp3)
      {:ok, ult_1800} = SP3.load(@ult_1800)
      {:ok, ult_0000} = SP3.load(@ult_0000)
      {:ok, brdc_2026} = Broadcast.load(@brdc_2026, selection_policy: :rtklib_nearest_reference)

      start = 831_902_400.0
      step = 900.0
      {:ok, span} = PredictionSpan.new(start, start + 12.0 * step, step)
      sats = ["G05", "G10", "G12"]

      assert {:ok, %PredictionQualityReport{} = ult_report} =
               PredictionQuality.assess_prediction(ult_1800, final_sp3, sats, span)

      assert Enum.map(ult_report.per_satellite, &encode_sat/1) == g["ult_vs_final"]

      {:ok, small_grid} = ReceiverGrid.equal_area(4, 8)

      ef_opts = %{
        PredictionQualityOptions.default()
        | triad: :earth_fixed,
          clock_datum: :unadjusted,
          grid: small_grid
      }

      assert {:ok, %PredictionQualityReport{} = brdc_report} =
               PredictionQuality.assess_prediction(brdc_2026, final_sp3, sats, span, ef_opts)

      assert Enum.map(brdc_report.per_satellite, &encode_sat/1) == g["brdc_vs_final_ef"]

      assert {:ok, %PredictionContinuityReport{} = cont_report} =
               PredictionQuality.prediction_continuity(ult_1800, ult_0000, sats, span)

      assert Enum.map(cont_report.per_satellite, &encode_cont/1) == g["continuity_ult"]

      # Orbit-only G21 on 2026-04-30
      {:ok, day120_sp3} = SP3.load(@day120_sp3)
      {:ok, day120_nav} = Broadcast.load(@day120_nav, selection_policy: :rtklib_nearest_reference)
      g21_g = g["g21_orbit_only"]
      {:ok, g21_span} = PredictionSpan.new(hex_float(g21_g["start_j2000_s"]), hex_float(g21_g["end_j2000_s"]), 900.0)

      assert {:ok, %PredictionQualityReport{per_satellite: [g21_sat]}} =
               PredictionQuality.assess_prediction(day120_nav, day120_sp3, ["G21"], g21_span, ef_opts)

      assert g21_sat.coverage.scored > 0
      assert g21_sat.coverage.clocked == 0
      assert g21_sat.clock == nil
      assert g21_sat.sisre == nil
      assert g21_sat.line_of_sight == nil
      assert g21_sat.line_of_sight_orbit != nil
      assert encode_sat(g21_sat) == g21_g["report"]
    end
  end

  describe "typed errors" do
    test "returns structured PredictionQualityError values for invalid inputs" do
      assert {:error, %PredictionQualityError{kind: :invalid_input, detail: %{field: "span.step_s"}}} =
               PredictionSpan.new(0.0, 100.0, 0.0)

      assert {:error, %PredictionQualityError{kind: :invalid_input, detail: %{field: "span.start_j2000_s"}}} =
               PredictionSpan.new(100.0, 0.0, 10.0)

      assert {:error, %PredictionQualityError{kind: :invalid_input, detail: %{field: "grid.latitude_bands"}}} =
               ReceiverGrid.equal_area(0, 4)

      assert {:error, %PredictionQualityError{kind: :invalid_input, detail: %{field: "grid.positions_ecef_m"}}} =
               ReceiverGrid.from_ecef_m([])

      assert {:error, %PredictionQualityError{kind: :invalid_input, detail: %{field: "grid.position_ecef_m"}}} =
               ReceiverGrid.from_ecef_m([{0.0, 0.0, 0.0}])

      {:ok, sp3} = SP3.load(@final_sp3)
      {:ok, span} = PredictionSpan.instant(831_902_400.0)

      assert {:error, %PredictionQualityError{kind: :invalid_input, detail: %{field: "satellites"}}} =
               PredictionQuality.assess_prediction(sp3, sp3, ["G01", "G01"], span)

      assert {:error, %PredictionQualityError{kind: :invalid_input, detail: %{field: "elevation_mask_deg"}}} =
               PredictionQuality.assess_prediction(sp3, sp3, ["G01"], span, elevation_mask_deg: 95.0)

      assert {:error, %PredictionQualityError{kind: :invalid_input, detail: %{field: "satellites"}}} =
               PredictionQuality.assess_prediction(sp3, sp3, ["BAD"], span)

      assert {:error, %PredictionQualityError{kind: :invalid_input, detail: %{field: "satellites"}}} =
               PredictionQuality.prediction_continuity(sp3, sp3, ["BAD"], span)

      bad_weights = {:fixed, %{radial: -1.0, transverse_normal_squared: 1.0}}

      assert {:error, %PredictionQualityError{kind: :invalid_input, detail: %{field: "sisre_weights"}}} =
               PredictionQuality.assess_prediction(sp3, sp3, ["G05"], span, sisre_weights: bad_weights)

      assert {:error, %PredictionQualityError{kind: :invalid_input, detail: %{field: "sisre_weights"}}} =
               PredictionQuality.prediction_continuity(sp3, sp3, ["G05"], span, sisre_weights: bad_weights)
    end
  end
end

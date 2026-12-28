defmodule Sidereon.FrameIntegrityHasOrbitFitTest do
  use ExUnit.Case, async: true

  alias Sidereon.Frame
  alias Sidereon.Frame.FrameValueError
  alias Sidereon.Frame.ItrfPositionM
  alias Sidereon.Frame.ItrfVelocityMS
  alias Sidereon.Frame.Wgs84Geodetic
  alias Sidereon.GNSS.HAS
  alias Sidereon.GNSS.HAS.ClockBlock
  alias Sidereon.GNSS.HAS.ClockCorrection
  alias Sidereon.GNSS.HAS.ClockSystem
  alias Sidereon.GNSS.HAS.CodeBias
  alias Sidereon.GNSS.HAS.CodeBiasBlock
  alias Sidereon.GNSS.HAS.Context
  alias Sidereon.GNSS.HAS.GnssMask
  alias Sidereon.GNSS.HAS.Header
  alias Sidereon.GNSS.HAS.MaskBlock
  alias Sidereon.GNSS.HAS.Message
  alias Sidereon.GNSS.HAS.OrbitBlock
  alias Sidereon.GNSS.HAS.OrbitCorrection
  alias Sidereon.GNSS.HAS.PhaseBias
  alias Sidereon.GNSS.HAS.PhaseBiasBlock
  alias Sidereon.GNSS.PreciseEphemerisStateSample
  alias Sidereon.GNSS.SP3
  alias Sidereon.GNSS.SSR
  alias Sidereon.Iers2010EarthOrientationProvider
  alias Sidereon.Iers2010EarthOrientationProvider.Iers2010EopSample
  alias Sidereon.Integrity
  alias Sidereon.Integrity.ErrorEllipse2
  alias Sidereon.Integrity.IntegrityError
  alias Sidereon.OrbitDetermination
  alias Sidereon.OrbitDetermination.OrbitArcSpan
  alias Sidereon.OrbitDetermination.OrientedPreciseEphemerisStateSample
  alias Sidereon.Propagator.PropagationContext
  alias Sidereon.Tolerances

  @golden_path Path.expand("fixtures/core_goldens/frame_integrity_has_orbit_fit.json", __DIR__)
  @bds_sp3 Path.expand("fixtures/sp3/made_up_day_20201770000_01D_05M_C08_C14.sp3", __DIR__)
  @vel_sp3 Path.expand("fixtures/sp3/accuracy_merge/A-velocity.sp3", __DIR__)

  defp hex_float("0x" <> hex) do
    bits = String.to_integer(hex, 16)
    <<value::float-64>> = <<bits::unsigned-64>>
    value
  end

  defp float_hex(value) when is_float(value) do
    <<bits::unsigned-64>> = <<value::float-64>>
    "0x" <> (bits |> Integer.to_string(16) |> String.downcase() |> String.pad_leading(16, "0"))
  end

  defp vec3_hex({x, y, z}), do: [float_hex(x), float_hex(y), float_hex(z)]

  defp load_golden, do: @golden_path |> File.read!() |> Jason.decode!()

  defp encode_signal_key({:physical, %{system: system, code: code}}) do
    %{"kind" => "physical", "system" => system, "code" => code}
  end

  defp encode_signal_key({:unknown, %{source: source, system: system, index: index}}) do
    %{"kind" => "unknown", "source" => Atom.to_string(source), "system" => system, "index" => index}
  end

  defp encode_continuity_token(nil), do: nil

  defp encode_continuity_token(tok) do
    %{
      "satellite" => tok.satellite,
      "signal" => encode_signal_key(tok.signal),
      "source" => Atom.to_string(tok.source),
      "provider_id" => tok.provider_id,
      "solution_id" => tok.solution_id,
      "continuity_ref_epoch_j2000_s" => float_hex(tok.continuity_ref_epoch_j2000_s),
      "raw_indicator" => tok.raw_indicator,
      "generation" => tok.generation
    }
  end

  describe "Sidereon.Tolerances" do
    test "every named tolerance matches core IEEE-754 bits" do
      expected = load_golden()["tolerances"]
      all = Tolerances.all()

      pairs = [
        {"pivot_epsilon", Tolerances.pivot_epsilon(), all.pivot_epsilon},
        {"frequency_match_eps_hz", Tolerances.frequency_match_eps_hz(), all.frequency_match_eps_hz},
        {"frequency_denominator_eps_hz", Tolerances.frequency_denominator_eps_hz(), all.frequency_denominator_eps_hz},
        {"whole_second_eps_s", Tolerances.whole_second_eps_s(), all.whole_second_eps_s},
        {"eccentricity_zero_eps", Tolerances.eccentricity_zero_eps(), all.eccentricity_zero_eps},
        {"vector_norm_zero_eps", Tolerances.vector_norm_zero_eps(), all.vector_norm_zero_eps},
        {"yaw_singularity_eps_rad", Tolerances.yaw_singularity_eps_rad(), all.yaw_singularity_eps_rad},
        {"glonass_time_eps_s", Tolerances.glonass_time_eps_s(), all.glonass_time_eps_s},
        {"doppler_grid_edge_eps_hz", Tolerances.doppler_grid_edge_eps_hz(), all.doppler_grid_edge_eps_hz},
        {"sbas_igp_coord_eps_deg", Tolerances.sbas_igp_coord_eps_deg(), all.sbas_igp_coord_eps_deg},
        {"ppp_frequency_rel_eps", Tolerances.ppp_frequency_rel_eps(), all.ppp_frequency_rel_eps},
        {"ppp_frequency_abs_eps_hz", Tolerances.ppp_frequency_abs_eps_hz(), all.ppp_frequency_abs_eps_hz},
        {"lambda_reduction_eps", Tolerances.lambda_reduction_eps(), all.lambda_reduction_eps},
        {"reduced_orbit_solver_tol", Tolerances.reduced_orbit_solver_tol(), all.reduced_orbit_solver_tol},
        {"reduced_orbit_kepler_step_eps_rad", Tolerances.reduced_orbit_kepler_step_eps_rad(),
         all.reduced_orbit_kepler_step_eps_rad}
      ]

      for {key, val, map_val} <- pairs do
        assert float_hex(val) == expected[key]
        assert float_hex(map_val) == expected[key]
      end
    end
  end

  describe "Sidereon.Frame" do
    test "frame value types, Display strings, WGS84/ITRF conversions, and geocentric NEU match core bit-for-bit" do
      expected = load_golden()["frame"]

      {:ok, geo} = Wgs84Geodetic.new(0.85, 0.13, 512.75)
      assert to_string(geo) == expected["geo_display"]

      {:ok, itrf} = Frame.geodetic_to_itrf(geo)
      assert vec3_hex(ItrfPositionM.as_array(itrf)) == expected["itrf_from_geo"]
      assert to_string(itrf) == expected["itrf_display"]

      {:ok, geo_rt} = Frame.itrf_to_geodetic(itrf)

      assert [float_hex(geo_rt.lat_rad), float_hex(geo_rt.lon_rad), float_hex(geo_rt.height_m)] ==
               expected["geo_roundtrip"]

      {:ok, vel} = ItrfVelocityMS.new(12.5, -34.25, 56.75)
      assert vec3_hex(ItrfVelocityMS.as_array(vel)) == expected["vel_array"]

      pos_mid = {4_027_894.0, 307_045.0, 4_919_474.0}
      up = Frame.geocentric_up(pos_mid)
      east = Frame.geocentric_east(up)
      {n, e, u} = Frame.geocentric_neu_basis(pos_mid)
      assert vec3_hex(up) == expected["mid_up"]
      assert vec3_hex(east) == expected["mid_east"]
      assert [vec3_hex(n), vec3_hex(e), vec3_hex(u)] == expected["mid_neu"]

      {:ok, pos_struct} = ItrfPositionM.new(4_027_894.0, 307_045.0, 4_919_474.0)
      assert Frame.geocentric_neu_basis(pos_struct) == {n, e, u}

      {nz, ez, uz} = Frame.geocentric_neu_basis({0.0, 0.0, 0.0})
      assert [vec3_hex(nz), vec3_hex(ez), vec3_hex(uz)] == expected["zero_neu"]

      # Validation errors
      assert {:error, %FrameValueError{field: "x_m", reason: "must be finite"} = err} =
               ItrfPositionM.new(:nan, 0.0, 0.0)

      assert to_string(err) =~ "x_m"

      assert {:error, %FrameValueError{field: "vy_m_s", reason: "must be finite"}} =
               ItrfVelocityMS.new(0.0, :infinity, 0.0)

      assert {:error, %FrameValueError{field: "lat_rad"}} = Wgs84Geodetic.new(2.0, 0.0, 0.0)
      assert {:error, %FrameValueError{field: "lon_rad"}} = Wgs84Geodetic.new(0.0, -4.0, 0.0)
      assert {:error, %FrameValueError{field: "height_m"}} = Wgs84Geodetic.new(0.0, 0.0, :neg_infinity)
    end

    test "rejects unrecognized atoms in frame value constructors with FrameValueError" do
      assert {:error, %FrameValueError{field: "x_m"}} = ItrfPositionM.new(:bad, 0.0, 0.0)
      assert {:error, %FrameValueError{field: "y_m"}} = ItrfPositionM.new(0.0, :bad, 0.0)
      assert {:error, %FrameValueError{field: "z_m"}} = ItrfPositionM.new(0.0, 0.0, :bad)

      assert {:error, %FrameValueError{field: "vx_m_s"}} = ItrfVelocityMS.new(:bad, 0.0, 0.0)
      assert {:error, %FrameValueError{field: "vy_m_s"}} = ItrfVelocityMS.new(0.0, :bad, 0.0)
      assert {:error, %FrameValueError{field: "vz_m_s"}} = ItrfVelocityMS.new(0.0, 0.0, :bad)

      assert {:error, %FrameValueError{field: "lat_rad"}} = Wgs84Geodetic.new(:bad, 0.0, 0.0)
      assert {:error, %FrameValueError{field: "lon_rad"}} = Wgs84Geodetic.new(0.0, :bad, 0.0)
      assert {:error, %FrameValueError{field: "height_m"}} = Wgs84Geodetic.new(0.0, 0.0, :bad)
    end
  end

  describe "Sidereon.Integrity" do
    test "ellipses, gain metrics, and normal-tail special functions match core bit-for-bit" do
      expected = load_golden()["integrity"]

      cov = [[4.0, 1.2], [0.8, 2.5]]
      {:ok, %ErrorEllipse2{} = ell95} = Integrity.error_ellipse_2x2(cov, 0.95)
      {:ok, %ErrorEllipse2{} = ell_unit} = Integrity.error_ellipse_2x2_unit(cov)

      for {ell, exp} <- [{ell95, expected["ellipse_95"]}, {ell_unit, expected["ellipse_unit"]}] do
        assert float_hex(ell.confidence) == exp["confidence"]
        assert float_hex(ell.chi_square_scale) == exp["chi_square_scale"]
        assert float_hex(ell.semi_major) == exp["semi_major"]
        assert float_hex(ell.semi_minor) == exp["semi_minor"]
        assert float_hex(ell.orientation_rad) == exp["orientation_rad"]
      end

      gain_a = [0.4, -0.3, 0.5, 0.25]
      gain_b = [-0.2, 0.6, 0.1, -0.35]
      sigmas = [1.2, 0.8, 1.5, 2.0]
      assert float_hex(Integrity.metric_sigma(gain_a, sigmas)) == expected["metric_sigma"]
      assert float_hex(Integrity.metric_cross(gain_a, gain_b, sigmas)) == expected["metric_cross"]

      assert Enum.map([0.5, 1.0, 1.0e-12, 1.75], &float_hex(Integrity.erfc_inv(&1))) == expected["erfc_inv"]
      assert Integrity.erfc_inv(0.0) == nil
      assert Integrity.erfc_inv(2.0) == nil
      assert Integrity.erfc_inv(:nan) == nil

      assert Enum.map([-2.0, 0.0, 1.96, 5.0], &float_hex(Integrity.normal_q(&1))) == expected["normal_q"]

      assert Enum.map([1.0e-7, 0.025, 0.5, 0.9], &float_hex(Integrity.normal_q_inv(&1))) ==
               expected["normal_q_inv"]

      assert Integrity.normal_q_inv(0.0) == nil
      assert Integrity.normal_q_inv(1.0) == nil

      assert {:error, %IntegrityError{kind: :non_finite}} = Integrity.error_ellipse_2x2([[:nan, 0.0], [0.0, 1.0]], 0.95)

      assert {:error, %IntegrityError{kind: :not_positive_semidefinite}} =
               Integrity.error_ellipse_2x2_unit([[1.0, 5.0], [5.0, 1.0]])

      assert {:error, %IntegrityError{kind: :invalid_probability} = err} = Integrity.error_ellipse_2x2(cov, 1.0)
      assert to_string(err) =~ "probability"

      # Overflow and non-finite outputs encode explicitly instead of raising ArgumentError
      assert Integrity.metric_sigma([1.0e200], [1.0e200]) == :infinity
      assert Integrity.metric_cross([1.0e200], [1.0e200], [1.0e200]) == :infinity
      assert Integrity.metric_cross([1.0e200], [-1.0e200], [1.0e200]) == :neg_infinity
      assert Integrity.metric_cross([1.0e200, 1.0e200], [1.0e200, -1.0e200], [1.0e200, 1.0e200]) == :nan
      assert Integrity.normal_q(:nan) == :nan
      assert Integrity.normal_q(:infinity) == 0.0
      assert Integrity.normal_q(:neg_infinity) == 1.0
    end

    test "rejects non-2x2 covariance matrices and invalid scalar inputs" do
      assert {:error, %IntegrityError{kind: :invalid_input, detail: %{field: "covariance"}}} =
               Integrity.error_ellipse_2x2([], 0.95)

      assert {:error, %IntegrityError{kind: :invalid_input, detail: %{field: "covariance"}}} =
               Integrity.error_ellipse_2x2([[1.0]], 0.95)

      assert {:error, %IntegrityError{kind: :invalid_input, detail: %{field: "covariance"}}} =
               Integrity.error_ellipse_2x2([[1.0, 0.0, 0.0], [0.0, 1.0, 0.0]], 0.95)

      assert {:error, %IntegrityError{kind: :invalid_input, detail: %{field: "covariance"}}} =
               Integrity.error_ellipse_2x2([1.0, 2.0], 0.95)

      assert {:error, %IntegrityError{kind: :invalid_input, detail: %{field: "covariance"}}} =
               Integrity.error_ellipse_2x2_unit([[1.0]])

      assert {:error, %IntegrityError{kind: :invalid_input, detail: %{field: "covariance"}}} =
               Integrity.error_ellipse_2x2([[:bad, 0.0], [0.0, 1.0]], 0.95)

      assert {:error, %IntegrityError{kind: :invalid_input, detail: %{field: "confidence"}}} =
               Integrity.error_ellipse_2x2([[1.0, 0.0], [0.0, 1.0]], :bad)

      assert_raise ArgumentError, fn -> Integrity.erfc_inv(:bad) end
      assert_raise ArgumentError, fn -> Integrity.normal_q_inv(:bad) end
      assert_raise ArgumentError, fn -> Integrity.normal_q(:bad) end
    end
  end

  describe "Sidereon.GNSS.HAS and SSR.ingest_has_mt1" do
    test "constants, helpers, encode/decode with context, phase bias conversion, and SSR ingestion match core bit-for-bit" do
      expected = load_golden()["has"]

      c = expected["constants"]
      assert HAS.orbit_radial_invalid() == c["orbit_radial_invalid"]
      assert HAS.orbit_along_cross_invalid() == c["orbit_along_cross_invalid"]
      assert HAS.clock_invalid() == c["clock_invalid"]
      assert HAS.clock_do_not_use() == c["clock_do_not_use"]
      assert HAS.code_bias_invalid() == c["code_bias_invalid"]
      assert HAS.phase_bias_invalid() == c["phase_bias_invalid"]

      assert Enum.map(0..15, fn i ->
               case HAS.has_validity_interval_s(i) do
                 nil -> nil
                 v -> float_hex(v)
               end
             end) == expected["validity_intervals"]

      assert Enum.map(0..3, &float_hex(HAS.dcm_multiplier(&1))) == expected["dcm_multipliers"]

      assert {:ok, ref_same} = HAS.has_mt1_reference_j2000_s({2300, 3720.0}, 120)
      assert {:ok, ref_prev} = HAS.has_mt1_reference_j2000_s({:gst, 2300, 3660.0}, 3540)
      assert float_hex(ref_same) == expected["ref_same_hour_j2000_s"]
      assert float_hex(ref_prev) == expected["ref_prev_hour_j2000_s"]
      assert {:error, _} = HAS.has_mt1_reference_j2000_s({:gpst, 2300, 3720.0}, 120)

      inline_msg = %Message{
        header: %Header{
          toh_s: 120,
          mask: true,
          orbit: true,
          clock_full_set: true,
          clock_subset: false,
          code_bias: true,
          phase_bias: true,
          reserved: 0,
          mask_id: 3,
          iod_set_id: 7
        },
        mask: %MaskBlock{
          systems: [
            %GnssMask{system: :gps, satellites: [1], signals: [0, 4], cell_mask: [true, true], nav_message: 0},
            %GnssMask{system: :galileo, satellites: [2], signals: [0], cell_mask: nil, nav_message: 0}
          ],
          reserved: 0
        },
        orbit: %OrbitBlock{
          validity_interval: 5,
          records: [
            %OrbitCorrection{sat: "G01", nav_message: 0, iode: 42, radial_m: 0.125, along_m: -0.24, cross_m: 0.18},
            %OrbitCorrection{sat: "E02", nav_message: 0, iode: 105, radial_m: nil, along_m: 0.06, cross_m: -0.06}
          ]
        },
        clock_full_set: %ClockBlock{
          validity_interval: 4,
          systems: [
            %ClockSystem{system: :gps, multiplier_index: 1},
            %ClockSystem{system: :galileo, multiplier_index: 0}
          ],
          records: [
            %ClockCorrection{sat: "G01", nav_message: 0, correction_m: 0.25, do_not_use: false},
            %ClockCorrection{sat: "E02", nav_message: 0, correction_m: nil, do_not_use: true}
          ]
        },
        code_bias: %CodeBiasBlock{
          validity_interval: 5,
          records: [
            %CodeBias{sat: "G01", signal_id: 0, bias_m: -0.4},
            %CodeBias{sat: "G01", signal_id: 4, bias_m: nil},
            %CodeBias{sat: "E02", signal_id: 0, bias_m: 0.8}
          ]
        },
        phase_bias: %PhaseBiasBlock{
          validity_interval: 5,
          records: [
            %PhaseBias{sat: "G01", signal_id: 0, bias_cycles: 0.25, discontinuity_indicator: 1},
            %PhaseBias{sat: "G01", signal_id: 4, bias_cycles: nil, discontinuity_indicator: 0},
            %PhaseBias{sat: "E02", signal_id: 0, bias_cycles: -0.5, discontinuity_indicator: 2}
          ]
        }
      }

      {:ok, inline_bytes} = HAS.encode(inline_msg)
      assert Base.encode16(inline_bytes, case: :lower) == expected["inline_bytes_hex"]

      {:ok, decoded_stateless} = HAS.decode(inline_bytes)
      {:ok, {decoded, %Context{} = ctx}} = HAS.decode_with_context(inline_bytes)
      assert decoded == decoded_stateless
      assert Context.mask_id(ctx) == 3
      assert Context.iod_set_id(ctx) == 7
      assert Context.mask(ctx) == decoded.mask

      [pb_g01, pb_unavail, _pb_e02] = decoded.phase_bias.records
      assert {:available, %{bias_m: pb_m, frequency_hz: pb_freq}} = PhaseBias.conversion(pb_g01)
      assert float_hex(pb_m) == expected["phase_bias_g01_l1_bias_m"]
      assert float_hex(pb_freq) == expected["phase_bias_g01_l1_freq_hz"]
      assert float_hex(PhaseBias.bias_m(pb_g01)) == expected["phase_bias_g01_l1_bias_m"]
      assert PhaseBias.conversion(pb_unavail) == :transmitted_unavailable
      assert PhaseBias.bias_m(pb_unavail) == nil

      assert PhaseBias.conversion(%PhaseBias{sat: "G01", signal_id: 15, bias_cycles: 0.1, discontinuity_indicator: 0}) ==
               :unknown_signal

      assert PhaseBias.conversion(%PhaseBias{sat: "G01", signal_id: 0, bias_cycles: :nan, discontinuity_indicator: 0}) ==
               :invalid_input

      maskless_msg = %Message{
        header: %Header{
          toh_s: 150,
          mask: false,
          orbit: false,
          clock_full_set: true,
          clock_subset: false,
          code_bias: false,
          phase_bias: false,
          reserved: 0,
          mask_id: 3,
          iod_set_id: 7
        },
        clock_full_set: %ClockBlock{
          validity_interval: 2,
          systems: [
            %ClockSystem{system: :gps, multiplier_index: 0},
            %ClockSystem{system: :galileo, multiplier_index: 2}
          ],
          records: [
            %ClockCorrection{sat: "G01", nav_message: 0, correction_m: -0.125, do_not_use: false},
            %ClockCorrection{sat: "E02", nav_message: 0, correction_m: 0.375, do_not_use: false}
          ]
        }
      }

      assert {:error, _} = HAS.encode(maskless_msg)
      assert {:error, _} = HAS.encode_with_context(maskless_msg, nil)
      {:ok, maskless_bytes} = HAS.encode_with_context(maskless_msg, ctx)
      assert Base.encode16(maskless_bytes, case: :lower) == expected["maskless_bytes_hex"]

      assert {:error, _} = HAS.decode(maskless_bytes)
      assert {:ok, {decoded_maskless, nil}} = HAS.decode_with_context(maskless_bytes, ctx)
      assert decoded_maskless.header.toh_s == 150
      assert length(decoded_maskless.clock_full_set.records) == 2

      # SSR store ingestion (both plain and with report)
      store1 = SSR.new()
      assert :ok = SSR.ingest_has_mt1(store1, decoded, 2300, 3720.0)
      store2 = SSR.new()
      assert {:ok, report} = SSR.ingest_has_mt1_with_report(store2, decoded, 2300, 3720.0)
      assert length(report.code_records) == expected["ingest_code_records"]
      assert length(report.phase_records) == expected["ingest_phase_records"]
      assert report.has_refusals == expected["ingest_has_refusals"]

      assert Enum.map(report.code_records, fn r ->
               %{
                 "sat" => r.sat,
                 "signal_id" => r.signal_id,
                 "source" => Atom.to_string(r.source),
                 "key" => encode_signal_key(r.key)
               }
             end) == expected["ingest_code_report"]

      assert Enum.map(report.phase_records, fn r ->
               %{
                 "sat" => r.sat,
                 "signal_id" => r.signal_id,
                 "source" => Atom.to_string(r.source),
                 "key" => encode_signal_key(r.key),
                 "continuity_token" => encode_continuity_token(r.continuity_token)
               }
             end) == expected["ingest_phase_report"]

      [cr_g01_0, cr_g01_4, cr_e02_0] = report.code_records
      assert cr_g01_0.source == :galileo_has
      assert cr_g01_0.key == {:physical, %{system: "G", code: "1C"}}
      assert cr_g01_4.key == {:physical, %{system: "G", code: "1L"}}
      assert cr_e02_0.key == {:physical, %{system: "E", code: "1B"}}

      [pr_g01_0, pr_g01_4, pr_e02_0] = report.phase_records
      assert pr_g01_0.source == :galileo_has
      assert pr_g01_0.key == {:physical, %{system: "G", code: "1C"}}

      assert %{
               satellite: "G01",
               signal: {:physical, %{system: "G", code: "1C"}},
               source: :galileo_has,
               raw_indicator: 1,
               generation: 0,
               handle: h1
             } = pr_g01_0.continuity_token

      assert is_reference(h1)
      assert pr_g01_4.key == {:physical, %{system: "G", code: "1L"}}

      assert %{
               satellite: "G01",
               signal: {:physical, %{system: "G", code: "1L"}},
               source: :galileo_has,
               raw_indicator: 0,
               generation: 0,
               handle: h_unavail
             } = pr_g01_4.continuity_token

      assert is_reference(h_unavail)
      assert pr_e02_0.key == {:physical, %{system: "E", code: "1B"}}

      assert %{
               satellite: "E02",
               signal: {:physical, %{system: "E", code: "1B"}},
               source: :galileo_has,
               raw_indicator: 2,
               generation: 0,
               handle: h2
             } = pr_e02_0.continuity_token

      assert is_reference(h2)

      # Re-ingesting an older epoch is refused and retains the active continuity token
      older_msg = %{decoded | header: %{decoded.header | toh_s: 60}}
      assert {:ok, older_report} = SSR.ingest_has_mt1_with_report(store2, older_msg, 2300, 3660.0)
      assert older_report.has_refusals == true
      assert Enum.all?(older_report.phase_records, &(&1.reason == :refused_older_than_watermark))
      assert Enum.all?(older_report.phase_records, &(&1.continuity_token.continuity_ref_epoch_j2000_s == 760_280_520.0))

      # Ingesting a newer epoch with a changed PDI advances the continuity token generation
      newer_pb_records =
        Enum.map(decoded.phase_bias.records, fn rec ->
          if rec.sat == "G01" and rec.signal_id == 0 do
            %{rec | discontinuity_indicator: 3}
          else
            rec
          end
        end)

      newer_msg = %{
        decoded
        | header: %{decoded.header | toh_s: 180},
          phase_bias: %{decoded.phase_bias | records: newer_pb_records}
      }

      assert {:ok, newer_report} = SSR.ingest_has_mt1_with_report(store2, newer_msg, 2300, 3780.0)
      [newer_g01_0 | _] = newer_report.phase_records
      assert newer_g01_0.continuity_token.raw_indicator == 3
      assert newer_g01_0.continuity_token.generation == 1

      # Unknown/reserved HAS signal id surfaces as {:unknown, ...}
      unknown_sig_msg = %Message{
        header: %Header{
          toh_s: 120,
          mask: true,
          orbit: false,
          clock_full_set: false,
          clock_subset: false,
          code_bias: true,
          phase_bias: false,
          reserved: 0,
          mask_id: 4,
          iod_set_id: 8
        },
        mask: %MaskBlock{
          systems: [
            %GnssMask{system: :gps, satellites: [1], signals: [15], cell_mask: nil, nav_message: 0}
          ],
          reserved: 0
        },
        code_bias: %CodeBiasBlock{
          validity_interval: 5,
          records: [
            %CodeBias{sat: "G01", signal_id: 15, bias_m: 0.2}
          ]
        }
      }

      store_unknown = SSR.new()
      assert {:ok, unknown_report} = SSR.ingest_has_mt1_with_report(store_unknown, unknown_sig_msg, 2300, 3720.0)

      assert [%{sat: "G01", signal_id: 15, key: {:unknown, %{source: :galileo_has, system: "G", index: 15}}}] =
               unknown_report.code_records

      {:ok, orb} = SSR.orbit(store1, "G01")
      {:ok, clk} = SSR.clock(store1, "G01")
      exp_orb = expected["ingested_g01_orbit"]
      exp_clk = expected["ingested_g01_clock"]
      assert orb.iode == exp_orb["iode"]
      assert float_hex(orb.radial_m) == exp_orb["radial_m"]
      assert float_hex(orb.along_m) == exp_orb["along_m"]
      assert float_hex(orb.cross_m) == exp_orb["cross_m"]
      assert float_hex(orb.ref_epoch_j2000_s) == exp_orb["ref_epoch_j2000_s"]
      assert float_hex(clk.c0_m) == exp_clk["c0_m"]
      assert float_hex(clk.ref_epoch_j2000_s) == exp_clk["ref_epoch_j2000_s"]
    end

    test "returns error tuples for non-finite phase bias values during encode and SSR ingestion" do
      valid_msg = %Message{
        header: %Header{
          toh_s: 120,
          mask: true,
          orbit: false,
          clock_full_set: false,
          clock_subset: false,
          code_bias: false,
          phase_bias: true,
          reserved: 0,
          mask_id: 3,
          iod_set_id: 7
        },
        mask: %MaskBlock{
          systems: [
            %GnssMask{system: :gps, satellites: [1], signals: [0], cell_mask: nil, nav_message: 0}
          ],
          reserved: 0
        },
        phase_bias: %PhaseBiasBlock{
          validity_interval: 5,
          records: [
            %PhaseBias{sat: "G01", signal_id: 0, bias_cycles: 0.25, discontinuity_indicator: 1}
          ]
        }
      }

      {:ok, valid_bytes} = HAS.encode(valid_msg)
      {:ok, {_decoded, %Context{} = ctx}} = HAS.decode_with_context(valid_bytes)

      for non_finite <- [:nan, :infinity, :neg_infinity] do
        bad_pb = %PhaseBiasBlock{
          validity_interval: 5,
          records: [
            %PhaseBias{sat: "G01", signal_id: 0, bias_cycles: non_finite, discontinuity_indicator: 1}
          ]
        }

        bad_inline = %{valid_msg | phase_bias: bad_pb}

        bad_maskless = %Message{
          header: %{valid_msg.header | mask: false, toh_s: 150},
          phase_bias: bad_pb
        }

        assert {:error, reason} = HAS.encode(bad_inline)
        assert is_binary(reason)

        assert {:error, reason} = HAS.encode_with_context(bad_inline, nil)
        assert is_binary(reason)

        assert {:error, reason} = HAS.encode_with_context(bad_maskless, ctx)
        assert is_binary(reason)

        assert {:error, reason} = SSR.ingest_has_mt1(SSR.new(), bad_inline, 2300, 3720.0)
        assert is_binary(reason)

        assert {:error, reason} = SSR.ingest_has_mt1_with_report(SSR.new(), bad_inline, 2300, 3720.0)
        assert is_binary(reason)
      end

      assert_raise ArgumentError, fn ->
        PhaseBias.conversion(%PhaseBias{sat: "BAD", signal_id: 0, bias_cycles: 0.25, discontinuity_indicator: 0})
      end

      assert_raise ArgumentError, fn ->
        PhaseBias.bias_m(%PhaseBias{sat: "G01", signal_id: 0, bias_cycles: :bad, discontinuity_indicator: 0})
      end
    end
  end

  describe "Sidereon.OrbitDetermination state-only entry points" do
    defp assert_od_report(report, exp) do
      assert is_map(report.ledger.arc_span) and not is_struct(report.ledger.arc_span)
      assert report.ledger.arc_span.time_scale == exp["arc_span"]["time_scale"]
      assert float_hex(report.ledger.arc_span.start_j2000_s) == exp["arc_span"]["start_j2000_s"]
      assert float_hex(report.ledger.arc_span.end_j2000_s) == exp["arc_span"]["end_j2000_s"]
      assert float_hex(report.ledger.arc_span.duration_s) == exp["arc_span"]["duration_s"]
      assert is_binary(Jason.encode!(report.ledger.arc_span))

      arc_struct = OrbitArcSpan.from_map(report.ledger.arc_span)
      assert %OrbitArcSpan{} = arc_struct
      assert OrbitArcSpan.to_map(arc_struct) == report.ledger.arc_span

      assert length(report.fits) == length(exp["fits"])

      for {sol, esol} <- Enum.zip(report.fits, exp["fits"]) do
        assert sol.satellite == esol["satellite"]
        assert float_hex(sol.initial_state.epoch_tdb_seconds) == esol["epoch_tdb_seconds"]
        assert vec3_hex(sol.initial_state.position_km) == esol["position_km"]
        assert vec3_hex(sol.initial_state.velocity_km_s) == esol["velocity_km_s"]
        assert float_hex(sol.seed_rms_3d_m) == esol["seed_rms_3d_m"]
        assert float_hex(sol.fit_rms_3d_m) == esol["fit_rms_3d_m"]
        assert sol.iterations == esol["iterations"]
      end
    end

    # The two-satellite product, cut to its first `epochs` epochs.
    defp load_two_sat_bds_sp3(epochs \\ 288) do
      [l1, l2 | rest] = @bds_sp3 |> File.read!() |> String.split(~r/\r?\n/)

      header = [
        String.replace(l1, "    288", epochs |> Integer.to_string() |> String.pad_leading(7)),
        l2,
        "+    2   C08C14  0  0  0  0  0  0  0  0  0  0  0  0  0  0  0",
        "+          0  0  0  0  0  0  0  0  0  0  0  0  0  0  0  0  0",
        "+          0  0  0  0  0  0  0  0  0  0  0  0  0  0  0  0  0",
        "+          0  0  0  0  0  0  0  0  0  0  0  0  0  0  0  0  0",
        "+          0  0  0  0  0  0  0  0  0  0  0  0  0  0  0  0  0",
        "++        10 10  0  0  0  0  0  0  0  0  0  0  0  0  0  0  0",
        "++         0  0  0  0  0  0  0  0  0  0  0  0  0  0  0  0  0",
        "++         0  0  0  0  0  0  0  0  0  0  0  0  0  0  0  0  0",
        "++         0  0  0  0  0  0  0  0  0  0  0  0  0  0  0  0  0",
        "++         0  0  0  0  0  0  0  0  0  0  0  0  0  0  0  0  0"
      ]

      body = Enum.reject(rest, &(String.starts_with?(&1, "+ ") or String.starts_with?(&1, "++")))
      {comments, records} = Enum.split_while(body, &(not String.starts_with?(&1, "*  ")))
      # Each epoch is its header line and one position line per satellite.
      {:ok, sp3} = SP3.parse(Enum.join(header ++ comments ++ Enum.take(records, 3 * epochs) ++ ["EOF", ""], "\n"))
      assert SP3.epoch_count(sp3) == epochs
      sp3
    end

    # The C14 state of the full SP3 fit, which the seeded fits start from.
    defp golden_c14_seed(expected) do
      fit = Enum.find(expected["sp3_all"]["fits"], &(&1["satellite"] == "C14"))

      {
        hex_float(fit["epoch_tdb_seconds"]),
        fit["position_km"] |> Enum.map(&hex_float/1) |> List.to_tuple(),
        fit["velocity_km_s"] |> Enum.map(&hex_float/1) |> List.to_tuple()
      }
    end

    setup do
      %{expected: load_golden()["orbit_determination"], sp3: load_two_sat_bds_sp3(), opts: [forces: [:twobody]]}
    end

    test "SP3 fits match core bit-for-bit", %{expected: expected, sp3: sp3, opts: opts} do
      assert {:ok, {sp3_all, nil}} = OrbitDetermination.fit_all_sp3_precise_orbits_with_validity(sp3, opts, :strict)
      assert_od_report(sp3_all, expected["sp3_all"])

      assert {:ok, sp3_all_plain} = OrbitDetermination.fit_all_sp3_precise_orbits(sp3, opts)
      assert sp3_all_plain == sp3_all

      assert {:ok, sp3_pair} = OrbitDetermination.fit_sp3_precise_orbits(sp3, ["C08", "C14"], opts)
      assert_od_report(sp3_pair, expected["sp3_pair"])

      assert {:ok, {^sp3_pair, nil}} =
               OrbitDetermination.fit_sp3_precise_orbits_with_validity(sp3, ["C08", "C14"], opts, :strict)
    end

    test "SP3 fits from an initial state match core bit-for-bit", %{expected: expected, sp3: sp3, opts: opts} do
      assert {:ok, {c14_only, nil}} = OrbitDetermination.fit_sp3_precise_orbit_with_validity(sp3, "C14", opts, :strict)
      assert [%{satellite: "C14"} = c14_sol] = c14_only.fits

      c14_seed = {
        c14_sol.initial_state.epoch_tdb_seconds,
        c14_sol.initial_state.position_km,
        c14_sol.initial_state.velocity_km_s
      }

      assert c14_seed == golden_c14_seed(expected)

      assert {:ok, sp3_seeded} =
               OrbitDetermination.fit_sp3_precise_orbit_with_initial_state(sp3, "C14", c14_seed, opts)

      assert_od_report(sp3_seeded, expected["sp3_seeded_c14"])

      assert {:ok, ^sp3_seeded} =
               OrbitDetermination.fit_sp3_precise_orbit_with_initial_state(sp3, "C14", c14_sol.initial_state, opts)

      assert {:ok, {^sp3_seeded, nil}} =
               OrbitDetermination.fit_sp3_precise_orbit_with_initial_state_with_validity(
                 sp3,
                 "C14",
                 c14_seed,
                 opts,
                 :strict
               )
    end

    test "SP3 ECEF fits match core bit-for-bit", %{expected: expected, sp3: sp3, opts: opts} do
      assert {:ok, {sp3_ecef_all, nil}} =
               OrbitDetermination.fit_all_sp3_ecef_precise_orbits_with_validity(sp3, opts, :strict)

      assert_od_report(sp3_ecef_all, expected["sp3_ecef_all"])

      assert {:ok, {ecef_one, nil}} =
               OrbitDetermination.fit_sp3_ecef_precise_orbit_with_validity(sp3, "C14", opts, :strict)

      assert [%{satellite: "C14"}] = ecef_one.fits

      assert {:ok, {ecef_pair, nil}} =
               OrbitDetermination.fit_sp3_ecef_precise_orbits_with_validity(sp3, ["C08", "C14"], opts, :strict)

      assert length(ecef_pair.fits) == 2
    end

    test "precise ephemeris sample fits match core bit-for-bit", %{expected: expected, sp3: sp3, opts: opts} do
      samples = SP3.precise_ephemeris_samples(sp3)
      c14_seed = golden_c14_seed(expected)
      assert {:ok, samples_pair} = OrbitDetermination.fit_precise_ephemeris_sample_orbits(samples, ["C08", "C14"], opts)
      assert_od_report(samples_pair, expected["samples_pair"])

      assert {:ok, {^samples_pair, nil}} =
               OrbitDetermination.fit_precise_ephemeris_sample_orbits_with_validity(
                 samples,
                 ["C08", "C14"],
                 opts,
                 :strict
               )

      assert {:ok, {sample_one, nil}} =
               OrbitDetermination.fit_precise_ephemeris_sample_orbit_with_validity(samples, "C14", opts, :strict)

      assert [%{satellite: "C14"}] = sample_one.fits

      assert {:ok, samples_seeded} =
               OrbitDetermination.fit_precise_ephemeris_sample_orbit_with_initial_state(samples, "C14", c14_seed, opts)

      assert_od_report(samples_seeded, expected["samples_seeded_c14"])

      assert {:ok, {^samples_seeded, nil}} =
               OrbitDetermination.fit_precise_ephemeris_sample_orbit_with_initial_state_with_validity(
                 samples,
                 "C14",
                 c14_seed,
                 opts,
                 :strict
               )
    end

    test "oriented state-sample fits match core bit-for-bit", %{expected: expected, sp3: sp3, opts: opts} do
      # SP3.precise_ephemeris_state_samples/1 on real velocity-bearing SP3
      vel_sp3 = SP3.load!(@vel_sp3)
      vel_samples = SP3.precise_ephemeris_state_samples(vel_sp3)
      assert length(vel_samples) == 4
      assert %PreciseEphemerisStateSample{sat: "G01", velocity_ecef_m_s: {100.0, 200.0, 300.0}} = hd(vel_samples)

      samples = SP3.precise_ephemeris_samples(sp3)
      c08_first8 = samples |> Enum.filter(&(&1.sat == "C08")) |> Enum.take(8)
      c14_first8 = samples |> Enum.filter(&(&1.sat == "C14")) |> Enum.take(8)
      raw_16 = c08_first8 ++ c14_first8

      oriented =
        Enum.zip(raw_16, expected["state_sample_inputs"])
        |> Enum.map(fn {s, inp} ->
          [vx, vy, vz] = Enum.map(inp["velocity_ecef_m_s"], &hex_float/1)
          {:ok, orient} = OrbitDetermination.tdb_orientation_handle(hex_float(inp["tdb_s"]), :strict)

          state_sample = %PreciseEphemerisStateSample{
            sat: s.sat,
            epoch: s.epoch,
            position_ecef_m: s.position_ecef_m,
            velocity_ecef_m_s: {vx, vy, vz},
            clock_s: s.clock_s,
            clock_rate_s_s: nil,
            clock_event: false
          }

          OrientedPreciseEphemerisStateSample.new(state_sample, orient)
        end)

      assert {:ok, state_one} = OrbitDetermination.fit_precise_ephemeris_state_sample_orbit(oriented, "C14", opts)
      assert_od_report(state_one, expected["state_one_c14"])

      assert {:ok, {^state_one, nil}} =
               OrbitDetermination.fit_precise_ephemeris_state_sample_orbit_with_validity(oriented, "C14", opts, :strict)

      assert {:ok, state_pair} =
               OrbitDetermination.fit_precise_ephemeris_state_sample_orbits(oriented, ["C08", "C14"], opts)

      assert_od_report(state_pair, expected["state_pair"])

      assert {:ok, {^state_pair, nil}} =
               OrbitDetermination.fit_precise_ephemeris_state_sample_orbits_with_validity(
                 oriented,
                 ["C08", "C14"],
                 opts,
                 :strict
               )
    end

    test "UT1 validity modes and provider mismatches match core", %{expected: expected, sp3: sp3, opts: opts} do
      samples = SP3.precise_ephemeris_samples(sp3)

      future_samples =
        samples
        |> Enum.filter(&(&1.sat == "C14"))
        |> Enum.take(6)
        |> Enum.map(fn s ->
          %{s | epoch: %{s.epoch | jd_whole: s.epoch.jd_whole + 7300.0}}
        end)

      assert {:error, :frame} =
               OrbitDetermination.fit_precise_ephemeris_sample_orbit_with_validity(
                 future_samples,
                 "C14",
                 opts,
                 :strict
               )

      assert {:ok, {perm_report, :after_coverage}} =
               OrbitDetermination.fit_precise_ephemeris_sample_orbit_with_validity(
                 future_samples,
                 "C14",
                 opts,
                 :permissive
               )

      assert_od_report(perm_report, expected["future_permissive"])

      {:ok, strict_iers} =
        Iers2010EarthOrientationProvider.new([
          %Iers2010EopSample{
            mjd_utc: 59_024,
            xp_arcsec: 0.1,
            yp_arcsec: 0.3,
            ut1_minus_utc_s: -0.2,
            lod_s: 0.001,
            dx_arcsec: 0.0,
            dy_arcsec: 0.0
          },
          %Iers2010EopSample{
            mjd_utc: 59_025,
            xp_arcsec: 0.1,
            yp_arcsec: 0.3,
            ut1_minus_utc_s: -0.2,
            lod_s: 0.001,
            dx_arcsec: 0.0,
            dy_arcsec: 0.0
          }
        ])

      assert {:error, :ut1_validity_mismatch} =
               OrbitDetermination.fit_sp3_ecef_precise_orbit_with_validity(
                 sp3,
                 "C14",
                 Keyword.put(opts, :orientation_provider, strict_iers),
                 :permissive
               )
    end

    test "permissive fits with body-fixed forces use a permissive default propagation context" do
      # Two hours are enough here: these fits check the validity mode of the default context, not fit values.
      sp3 = load_two_sat_bds_sp3(24)
      samples = SP3.precise_ephemeris_samples(sp3)
      body_fixed_opts = [forces: [:earth_phase_b]]

      assert {:ok, {perm_bf_sp3, nil}} =
               OrbitDetermination.fit_sp3_precise_orbit_with_validity(sp3, "C14", body_fixed_opts, :permissive)

      assert [%{satellite: "C14"}] = perm_bf_sp3.fits

      assert {:ok, {perm_bf_ecef, nil}} =
               OrbitDetermination.fit_sp3_ecef_precise_orbit_with_validity(sp3, "C14", body_fixed_opts, :permissive)

      assert [%{satellite: "C14"}] = perm_bf_ecef.fits

      assert {:ok, {perm_bf_samples, nil}} =
               OrbitDetermination.fit_precise_ephemeris_sample_orbit_with_validity(
                 samples,
                 "C14",
                 body_fixed_opts,
                 :permissive
               )

      assert [%{satellite: "C14"}] = perm_bf_samples.fits

      # An explicit strict propagation context still triggers :ut1_validity_mismatch under :permissive
      strict_ctx = PropagationContext.new() |> PropagationContext.with_body_fixed_frame_provider(:tdb, :strict)

      assert {:error, :ut1_validity_mismatch} =
               OrbitDetermination.fit_sp3_precise_orbit_with_validity(
                 sp3,
                 "C14",
                 body_fixed_opts ++ [propagation_context: strict_ctx],
                 :permissive
               )
    end
  end
end

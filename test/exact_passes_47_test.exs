defmodule Sidereon.ExactPasses47Test do
  use ExUnit.Case, async: true

  alias Sidereon.Constellation
  alias Sidereon.ExactPass
  alias Sidereon.GNSS.Ionosphere
  alias Sidereon.GNSS.Ionosphere.SlantPolicy
  alias Sidereon.GNSS.Time.RtklibEpoch
  alias Sidereon.GNSS.Troposphere
  alias Sidereon.Pass
  alias Sidereon.Passes
  alias Sidereon.Test.CoreGolden

  @fixtures Path.expand("fixtures", __DIR__)

  setup_all do
    golden = CoreGolden.load("exact_passes_and_media_47.json")
    [iss_l1, iss_l2] = golden["iss_tle"]
    [noaa_l1, noaa_l2] = golden["noaa_tle"]
    {:ok, iss} = Sidereon.parse_tle(iss_l1, iss_l2)
    {:ok, noaa} = Sidereon.parse_tle(noaa_l1, noaa_l2)

    station = %{
      latitude: CoreGolden.f(golden["station"]["latitude"]),
      longitude: CoreGolden.f(golden["station"]["longitude"]),
      altitude_m: CoreGolden.f(golden["station"]["altitude_m"])
    }

    start_dt = DateTime.from_unix!(golden["window"]["start_us"], :microsecond)
    end_dt = DateTime.from_unix!(golden["window"]["end_us"], :microsecond)
    clipped_start = DateTime.from_unix!(golden["clipped_window"]["start_us"], :microsecond)
    clipped_end = DateTime.from_unix!(golden["clipped_window"]["end_us"], :microsecond)

    {:ok, ionex} = Ionosphere.parse_ionex(File.read!(Path.join(@fixtures, "synthetic_2map_7x7.20i")))

    %{
      golden: golden,
      iss: iss,
      noaa: noaa,
      station: station,
      start_dt: start_dt,
      end_dt: end_dt,
      clipped_start: clipped_start,
      clipped_end: clipped_end,
      ionex: ionex
    }
  end

  defp assert_instant_bits(actual, expected_json) do
    case expected_json["kind"] do
      "julian_date" ->
        assert {:julian_date, scale, jd_whole, fraction} = actual
        assert scale == expected_json["scale"]
        assert CoreGolden.bits(jd_whole) == CoreGolden.bits(expected_json["jd_whole"])
        assert CoreGolden.bits(fraction) == CoreGolden.bits(expected_json["fraction"])

      "nanos" ->
        assert {:nanos, scale, nanos} = actual
        assert scale == expected_json["scale"]
        assert nanos == String.to_integer(expected_json["nanos"])
    end
  end

  defp assert_exact_pass_bits(%ExactPass{} = pass, expected_json) do
    assert_instant_bits(pass.aos, expected_json["aos"])
    assert_instant_bits(pass.los, expected_json["los"])
    assert_instant_bits(pass.culmination, expected_json["culmination"])
    assert CoreGolden.bits(pass.max_elevation_deg) == CoreGolden.bits(expected_json["max_elevation_deg"])

    if expected_utc = expected_json["utc_pass"] do
      assert {:ok, %Pass{} = utc_pass} = ExactPass.to_utc_pass(pass)
      assert DateTime.to_unix(utc_pass.rise, :microsecond) == expected_utc["aos_us"]
      assert DateTime.to_unix(utc_pass.set, :microsecond) == expected_utc["los_us"]
      assert DateTime.to_unix(utc_pass.max_elevation_time, :microsecond) == expected_utc["culmination_us"]
      assert CoreGolden.bits(utc_pass.max_elevation) == CoreGolden.bits(expected_utc["max_elevation_deg"])
    end
  end

  defp assert_look_bits(look, [az_hex, el_hex, rng_hex]) do
    assert CoreGolden.bits(look.azimuth) == CoreGolden.bits(az_hex)
    assert CoreGolden.bits(look.elevation) == CoreGolden.bits(el_hex)
    assert CoreGolden.bits(look.range_km) == CoreGolden.bits(rng_hex)
  end

  test "predict_exact matches core bit-for-bit across opsmodes, masks, and clipped boundaries", ctx do
    # Default opsmode is :improved (matching the engine)
    {:ok, improved} =
      Passes.predict_exact(ctx.iss, ctx.station, ctx.start_dt, ctx.end_dt)

    assert {:ok, ^improved} =
             Passes.predict_exact(ctx.iss, ctx.station, ctx.start_dt, ctx.end_dt, opsmode: :improved)

    assert length(improved) == length(ctx.golden["passes_improved"])
    Enum.zip(improved, ctx.golden["passes_improved"]) |> Enum.each(fn {a, e} -> assert_exact_pass_bits(a, e) end)

    # Root delegate matches Passes.predict_exact
    assert {:ok, ^improved} =
             Sidereon.predict_exact_passes(ctx.iss, ctx.station, ctx.start_dt, ctx.end_dt)

    # Non-UTC offset DateTimes represent the same instant and yield identical bits
    shifted_start = %{DateTime.add(ctx.start_dt, 7200, :second) | utc_offset: 7200, time_zone: "Etc/GMT-2"}
    shifted_end = %{DateTime.add(ctx.end_dt, -18_000, :second) | utc_offset: -18_000, time_zone: "Etc/GMT+5"}

    assert {:ok, ^improved} =
             Passes.predict_exact(ctx.iss, ctx.station, shifted_start, shifted_end)

    # Explicit AFSPC matches core AFSPC exact passes bit-for-bit
    {:ok, afspc} = Passes.predict_exact(ctx.iss, ctx.station, ctx.start_dt, ctx.end_dt, opsmode: :afspc)
    assert length(afspc) == length(ctx.golden["passes_afspc"])
    Enum.zip(afspc, ctx.golden["passes_afspc"]) |> Enum.each(fn {a, e} -> assert_exact_pass_bits(a, e) end)

    # On a near-GEO low-inclination deep-space element set where Vallado 'i' and 'a' diverge,
    # default opsmode on the new 4.7 functions matches explicit :improved and differs from :afspc.
    ds = %{
      ctx.iss
      | inclination_deg: 0.1,
        raan_deg: 0.0,
        arg_perigee_deg: 0.0,
        mean_motion: 1.0027,
        eccentricity: 0.0001
    }

    ds_inst = {:julian_date, "TT", 2_460_664.5, 0.25}
    ds_station = %{latitude: 0.0, longitude: 0.0, altitude_m: 0.0}
    ds_fleet = Constellation.from_tles("ds", [ds])

    assert {:ok, ds_def_look} = Passes.look_angle_at_instant(ds, ds_inst, ds_station)
    assert {:ok, ds_imp_look} = Passes.look_angle_at_instant(ds, ds_inst, ds_station, opsmode: :improved)
    assert {:ok, ds_afspc_look} = Passes.look_angle_at_instant(ds, ds_inst, ds_station, opsmode: :afspc)
    assert ds_def_look === ds_imp_look
    assert ds_def_look != ds_afspc_look

    assert {:ok, ds_def_arcs} = Constellation.look_angle_arcs_at_instants(ds_fleet, ds_station, [ds_inst])

    assert {:ok, ds_imp_arcs} =
             Constellation.look_angle_arcs_at_instants(ds_fleet, ds_station, [ds_inst], opsmode: :improved)

    assert {:ok, ds_afspc_arcs} =
             Constellation.look_angle_arcs_at_instants(ds_fleet, ds_station, [ds_inst], opsmode: :afspc)

    assert ds_def_arcs === ds_imp_arcs
    assert ds_def_arcs != ds_afspc_arcs

    # Masked with explicit coarse step and tolerance
    {:ok, masked} =
      Passes.predict_exact(ctx.iss, ctx.station, ctx.start_dt, ctx.end_dt,
        opsmode: :improved,
        elevation_mask_deg: 10.0,
        coarse_step_seconds: 60.0,
        time_tolerance_seconds: 0.05
      )

    assert length(masked) == length(ctx.golden["passes_masked"])
    Enum.zip(masked, ctx.golden["passes_masked"]) |> Enum.each(fn {a, e} -> assert_exact_pass_bits(a, e) end)

    # Window-clipped pass preserves UTC boundary instant
    {:ok, clipped} =
      Passes.predict_exact(ctx.iss, ctx.station, ctx.clipped_start, ctx.clipped_end, opsmode: :improved)

    assert length(clipped) == length(ctx.golden["passes_clipped"])
    Enum.zip(clipped, ctx.golden["passes_clipped"]) |> Enum.each(fn {a, e} -> assert_exact_pass_bits(a, e) end)
    assert {:nanos, "UTC", _} = hd(clipped).aos

    # Raising form returns list directly and raises on error
    assert ^improved = Passes.predict_exact!(ctx.iss, ctx.station, ctx.start_dt, ctx.end_dt, opsmode: :improved)

    assert_raise ArgumentError, fn ->
      Passes.predict_exact!(ctx.iss, %{latitude: 95.0, longitude: 0.0, altitude_m: 0.0}, ctx.start_dt, ctx.end_dt)
    end

    # Tampered ExactPass is refused by to_utc_pass/1
    first = hd(improved)
    tampered = %{first | max_elevation_deg: first.max_elevation_deg + 1.0}
    assert {:error, {:invalid_field, :pass, ^tampered}} = ExactPass.to_utc_pass(tampered)
    assert {:error, {:invalid_field, :pass, :not_a_pass}} = ExactPass.to_utc_pass(:not_a_pass)
  end

  test "predict_exact_with_validity reports strict error and permissive degraded flag", ctx do
    f_start = DateTime.from_unix!(ctx.golden["permissive_window"]["start_us"], :microsecond)
    f_end = DateTime.from_unix!(ctx.golden["permissive_window"]["end_us"], :microsecond)

    assert {:error, {:ut1_outside_coverage, :after_coverage}} =
             Passes.predict_exact(ctx.noaa, ctx.station, f_start, f_end, opsmode: :improved)

    assert {:ok, %{passes: passes, degraded: :after_coverage}} =
             Passes.predict_exact_with_validity(ctx.noaa, ctx.station, f_start, f_end,
               opsmode: :improved,
               validity: :permissive
             )

    assert length(passes) == ctx.golden["permissive_window"]["pass_count"]

    assert {:ok, %{passes: ^passes, degraded: :after_coverage}} =
             Sidereon.predict_exact_passes_with_validity(ctx.noaa, ctx.station, f_start, f_end,
               opsmode: :improved,
               validity: :permissive
             )
  end

  test "look_angle_at_instant, look_angle_arc_at_instants, and constellation batch APIs match core bits", ctx do
    {:ok, [first | _]} = Passes.predict_exact(ctx.iss, ctx.station, ctx.start_dt, ctx.end_dt, opsmode: :improved)
    instants = [first.aos, first.culmination, first.los]

    {:ok, single} = Passes.look_angle_at_instant(ctx.iss, first.culmination, ctx.station)
    assert_look_bits(single, ctx.golden["single_look_culmination"])

    assert {:ok, ^single} =
             Sidereon.look_angle_at_instant(ctx.iss, first.culmination, ctx.station)

    {:ok, arc} = Passes.look_angle_arc_at_instants(ctx.iss, instants, ctx.station)
    assert length(arc) == 3
    Enum.zip(arc, ctx.golden["arc_looks"]) |> Enum.each(fn {a, e} -> assert_look_bits(a, e) end)

    assert {:ok, ^arc} =
             Sidereon.look_angle_arc_at_instants(ctx.iss, instants, ctx.station)

    # Permissive look angle outside UT1 coverage
    future_instant = {:utc_civil, 2030, 1, 1, 1, 0, 0.0}

    assert {:error, {:frame_transform, {:ut1_outside_coverage, :after_coverage}}} =
             Passes.look_angle_at_instant(ctx.noaa, future_instant, ctx.station)

    {:ok, %{look_angle: perm_look, degraded: :after_coverage}} =
      Passes.look_angle_at_instant_with_validity(ctx.noaa, future_instant, ctx.station, validity: :permissive)

    assert_look_bits(perm_look, ctx.golden["permissive_look"]["look"])

    {:ok, %{look_angles: [perm_arc_look], degraded: :after_coverage}} =
      Passes.look_angle_arc_at_instants_with_validity(ctx.noaa, [future_instant], ctx.station, validity: :permissive)

    assert perm_arc_look == perm_look

    # Constellation exact passes and look angle arcs: serial == parallel bit-for-bit
    # Default opsmode on Constellation exact_passes* and look_angle_arcs_at_instants* is :improved
    fleet = Constellation.from_tles("fleet", [ctx.iss, ctx.noaa])

    {:ok, serial_passes} =
      Constellation.exact_passes(fleet, ctx.station, ctx.start_dt, ctx.end_dt, parallel: false)

    {:ok, parallel_passes} =
      Constellation.exact_passes(fleet, ctx.station, ctx.start_dt, ctx.end_dt, parallel: true)

    assert serial_passes == parallel_passes
    [iss_count, noaa_count] = ctx.golden["batch_counts"]
    assert Enum.count(serial_passes, &(&1.satellite_index == 0)) == iss_count
    assert Enum.count(serial_passes, &(&1.satellite_index == 1)) == noaa_count

    {:ok, detailed_serial} =
      Constellation.exact_passes_detailed(fleet, ctx.station, ctx.start_dt, ctx.end_dt, parallel: false)

    {:ok, detailed_parallel} =
      Constellation.exact_passes_detailed(fleet, ctx.station, ctx.start_dt, ctx.end_dt, parallel: true)

    assert detailed_serial == detailed_parallel
    assert length(detailed_serial) == 2
    assert Enum.at(detailed_serial, 0).error == nil
    assert length(Enum.at(detailed_serial, 0).value.passes) == iss_count

    {:ok, batch_arcs_s} =
      Constellation.look_angle_arcs_at_instants(fleet, ctx.station, instants, parallel: false)

    {:ok, batch_arcs_p} =
      Constellation.look_angle_arcs_at_instants(fleet, ctx.station, instants, parallel: true)

    assert batch_arcs_s == batch_arcs_p

    # Empty constellation validates step and tolerance upper/lower bounds identically to single-sat predict_exact
    empty = Constellation.from_tles("empty", [])

    assert {:error, {:invalid_input, "coarse_step_seconds", "out of range"}} =
             Constellation.exact_passes(empty, ctx.station, ctx.start_dt, ctx.end_dt, coarse_step_seconds: 1.0e20)

    assert {:error, {:invalid_input, "coarse_step_seconds", "out of range"}} =
             Constellation.exact_passes_detailed(empty, ctx.station, ctx.start_dt, ctx.end_dt,
               coarse_step_seconds: 1.0e20
             )

    assert {:error, {:invalid_input, "time_tolerance_seconds", "out of range"}} =
             Constellation.exact_passes(empty, ctx.station, ctx.start_dt, ctx.end_dt, time_tolerance_seconds: 1.0e20)

    assert {:error, {:invalid_input, "coarse_step_seconds", "must be finite and positive"}} =
             Constellation.exact_passes(empty, ctx.station, ctx.start_dt, ctx.end_dt, coarse_step_seconds: 1.0e-9)

    # All-failing SGP4 init fleet with invalid station/options matches between serial and parallel
    bad_sat = %{ctx.iss | mean_motion: 1000.0, eccentricity: 0.99999}
    bad_fleet = Constellation.from_tles("bad", [bad_sat])
    bad_station = %{latitude: 95.0, longitude: 0.0, altitude_m: 0.0}

    assert {:error, {:invalid_input, "ground_station.latitude_deg", _}} =
             res_s =
             Constellation.exact_passes_detailed(bad_fleet, bad_station, ctx.start_dt, ctx.end_dt, parallel: false)

    assert res_s ==
             Constellation.exact_passes_detailed(bad_fleet, bad_station, ctx.start_dt, ctx.end_dt, parallel: true)

    assert {:error, {:invalid_input, "coarse_step_seconds", "out of range"}} =
             opt_s =
             Constellation.exact_passes_detailed(bad_fleet, ctx.station, ctx.start_dt, ctx.end_dt,
               coarse_step_seconds: 1.0e20,
               parallel: false
             )

    assert opt_s ==
             Constellation.exact_passes_detailed(bad_fleet, ctx.station, ctx.start_dt, ctx.end_dt,
               coarse_step_seconds: 1.0e20,
               parallel: true
             )

    Enum.zip(batch_arcs_s, ctx.golden["batch_looks"])
    |> Enum.each(fn {sat_looks, expected_looks} ->
      assert length(sat_looks) == length(expected_looks)
      Enum.zip(sat_looks, expected_looks) |> Enum.each(fn {a, e} -> assert_look_bits(a, e) end)
    end)

    {:ok, batch_det_s} =
      Constellation.look_angle_arcs_at_instants_detailed(fleet, ctx.station, instants,
        opsmode: :improved,
        parallel: false
      )

    {:ok, batch_det_p} =
      Constellation.look_angle_arcs_at_instants_detailed(fleet, ctx.station, instants,
        opsmode: :improved,
        parallel: true
      )

    assert batch_det_s == batch_det_p
    assert Enum.at(batch_det_s, 0).value == Enum.at(batch_arcs_s, 0)
  end

  test "pass_instant_to_utc_epoch, Troposphere, and Ionosphere at RtklibEpoch match core bits", ctx do
    {:ok, [first | _]} = Passes.predict_exact(ctx.iss, ctx.station, ctx.start_dt, ctx.end_dt, opsmode: :improved)
    {:ok, culm_epoch} = Passes.pass_instant_to_utc_epoch(first.culmination)
    assert {:ok, culm_epoch2} = Sidereon.pass_instant_to_utc_epoch(first.culmination)
    assert RtklibEpoch.equal?(culm_epoch, culm_epoch2)

    [exp_whole, exp_frac_hex] = ctx.golden["pass_instant_to_utc_epoch"]["culm_parts"]
    assert {^exp_whole, culm_frac} = RtklibEpoch.parts(culm_epoch)
    assert CoreGolden.bits(culm_frac) == CoreGolden.bits(exp_frac_hex)

    # GPST instant conversion
    {:ok, gpst_epoch} = Passes.pass_instant_to_utc_epoch({:julian_date, "GPST", 2_459_025.0, 0.54321})
    [gpst_whole, gpst_frac_hex] = ctx.golden["pass_instant_to_utc_epoch"]["gpst_parts"]
    assert {^gpst_whole, gpst_frac} = RtklibEpoch.parts(gpst_epoch)
    assert CoreGolden.bits(gpst_frac) == CoreGolden.bits(gpst_frac_hex)

    # Stored UTC :60 leap-second label (2016-12-31T23:59:60.0Z) is cleanly refused
    assert {:error, :unconvertible_pass_instant} =
             Passes.pass_instant_to_utc_epoch({:julian_date, "UTC", 2_457_753.5, 1.0})

    # TAI nanos inside 2016-12-31T23:59:60.5 UTC (MJD 57754 = 2017-01-01, TAI-UTC = 37)
    tai_leap_ns = ((57_754 - 51_544) * 86_400 - 43_200 + 37) * 1_000_000_000 - 500_000_000

    assert {:error, :unconvertible_pass_instant} =
             Passes.pass_instant_to_utc_epoch({:nanos, "TAI", tai_leap_ns})

    # Troposphere at RtklibEpoch
    {:ok, rtk_epoch} = RtklibEpoch.from_civil(2020, 6, 24, 1, 15, 12.345_678_901_234)
    met = %{pressure_hpa: 1013.25, temperature_k: 288.15, relative_humidity: 0.7}

    {:ok, niell} = Troposphere.mapping_at_rtklib_epoch(25.0, 49.144, 666.0, rtk_epoch)
    {:ok, niell_det} = Troposphere.mapping_at_rtklib_epoch_detailed(25.0, 49.144, 666.0, rtk_epoch)
    assert niell == niell_det
    [n_dry, n_wet] = ctx.golden["tropo"]["niell"]
    assert CoreGolden.bits(niell.dry) == CoreGolden.bits(n_dry)
    assert CoreGolden.bits(niell.wet) == CoreGolden.bits(n_wet)

    {:ok, vmf1} =
      Troposphere.mapping_at_rtklib_epoch(25.0, 49.144, 666.0, rtk_epoch, model: {:vmf1, 0.00123, 0.00056})

    {:ok, vmf1_det} =
      Troposphere.mapping_at_rtklib_epoch_detailed(25.0, 49.144, 666.0, rtk_epoch, model: {:vmf1, 0.00123, 0.00056})

    assert vmf1 == vmf1_det
    [v_dry, v_wet] = ctx.golden["tropo"]["vmf1"]
    assert CoreGolden.bits(vmf1.dry) == CoreGolden.bits(v_dry)
    assert CoreGolden.bits(vmf1.wet) == CoreGolden.bits(v_wet)

    {:ok, slant} = Troposphere.slant_delay_at_rtklib_epoch(25.0, 49.144, 12.879, 666.0, met, rtk_epoch)
    {:ok, slant_det} = Troposphere.slant_delay_at_rtklib_epoch_detailed(25.0, 49.144, 12.879, 666.0, met, rtk_epoch)
    assert CoreGolden.bits(slant) == CoreGolden.bits(ctx.golden["tropo"]["slant_m"])
    assert CoreGolden.bits(slant_det) == CoreGolden.bits(ctx.golden["tropo"]["slant_m"])

    # Sub-horizon valid elevation returns 0.0, while invalid inputs are still refused
    assert {:ok, +0.0} = Troposphere.slant_delay_at_rtklib_epoch(-5.0, 49.144, 12.879, 666.0, met, rtk_epoch)
    assert {:error, _} = Troposphere.slant_delay_at_rtklib_epoch(-5.0, 95.0, 12.879, 666.0, met, rtk_epoch)
    assert {:error, :bad_epoch} = Troposphere.slant_delay_at_rtklib_epoch(-5.0, 49.144, 12.879, 666.0, met, :not_epoch)

    assert {:error, :below_mapping_elevation} =
             Troposphere.mapping_at_rtklib_epoch(1.0, 49.144, 666.0, rtk_epoch)

    assert {:error, {:invalid_input, %{family: "CoreError"}}} =
             Troposphere.mapping_at_rtklib_epoch_detailed(1.0, 49.144, 666.0, rtk_epoch)

    # Full exact-pass -> look_angle_at_instant -> pass_instant_to_utc_epoch -> tropo pipeline
    {:ok, look} = Passes.look_angle_at_instant(ctx.iss, first.culmination, ctx.station, opsmode: :improved)

    {:ok, culm_slant} =
      Troposphere.slant_delay_at_rtklib_epoch(
        look.elevation,
        ctx.station.latitude,
        ctx.station.longitude,
        ctx.station.altitude_m,
        met,
        culm_epoch
      )

    assert CoreGolden.bits(culm_slant) == CoreGolden.bits(ctx.golden["tropo"]["slant_culm_m"])

    # IONEX at RtklibEpoch (strict + policy hold + error paths)
    {:ok, iono_delay} =
      Ionosphere.ionex_slant_delay_at_rtklib_epoch(
        ctx.ionex,
        35.0,
        -15.0,
        140.0,
        35.0,
        rtk_epoch,
        1_575_420_000.0,
        120.0
      )

    assert CoreGolden.bits(iono_delay) == CoreGolden.bits(ctx.golden["ionex"]["delay_m"])

    {:ok, hold_epoch} = RtklibEpoch.from_civil(2020, 6, 24, 3, 0, 0.125)

    assert {:error, {:out_of_coverage, :epoch_after_last_map}} =
             Ionosphere.ionex_slant_delay_at_rtklib_epoch(
               ctx.ionex,
               35.0,
               -15.0,
               140.0,
               35.0,
               hold_epoch,
               1_575_420_000.0,
               120.0
             )

    {:ok, hold_eval} =
      Ionosphere.ionex_slant_evaluation_at_rtklib_epoch(
        ctx.ionex,
        35.0,
        -15.0,
        140.0,
        35.0,
        hold_epoch,
        1_575_420_000.0,
        SlantPolicy.hold(),
        120.0
      )

    assert CoreGolden.bits(hold_eval.delay_m) == CoreGolden.bits(ctx.golden["ionex"]["hold_delay_m"])
    assert hold_eval.status.held != nil

    # Non-reference handle and wrong epoch struct are cleanly refused without raising
    assert {:error, {:invalid_resource, :ionex}} =
             Ionosphere.ionex_slant_delay_at_rtklib_epoch(:bad_handle, 35.0, -15.0, 140.0, 35.0, rtk_epoch, 1.57542e9)

    assert {:error, :invalid_rtklib_epoch} =
             Ionosphere.ionex_slant_delay_at_rtklib_epoch(ctx.ionex, 35.0, -15.0, 140.0, 35.0, %URI{}, 1.57542e9)
  end
end

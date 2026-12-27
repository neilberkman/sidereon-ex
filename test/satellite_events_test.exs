defmodule Sidereon.GNSS.SatelliteEventsTest do
  use ExUnit.Case, async: true

  alias Sidereon.Drag
  alias Sidereon.Forces.{EarthRadiationPressure, SolarRadiationPressure}
  alias Sidereon.GeometryQuality.Thresholds
  alias Sidereon.GNSS.Broadcast
  alias Sidereon.GNSS.Broadcast.Issue
  alias Sidereon.GNSS.SatelliteEvents

  alias Sidereon.GNSS.SatelliteEvents.{
    BroadcastEventOptions,
    ClockJumpOptions,
    ClockSample,
    EventFreeArc,
    GapFitOptions,
    PostEventSeed,
    SatelliteEvent,
    SatelliteEventError,
    SatelliteEventReport,
    SatelliteTimeline,
    Sp3OrbitEventOptions,
    UntestedInterval
  }

  alias Sidereon.GNSS.SP3
  alias Sidereon.OrbitDetermination
  alias Sidereon.OrbitDetermination.OrbitFitOptions
  alias Sidereon.Propagator.{IntegratorOptions, PropagationContext}
  alias Sidereon.SpaceWeather
  alias Sidereon.Test.CoreGolden

  @golden_path Path.join(__DIR__, "fixtures/core_goldens/satellite_events.json")
  @oracle_path Path.join(__DIR__, "fixtures/rtk/rtklib_ephpos_post_event_seed.json")
  @sp3_004 Path.join(__DIR__, "fixtures/sp3/IGS0OPSFIN_20240040000_01D_15M_ORB_G03_G04_G05.SP3")
  @sp3_005 Path.join(__DIR__, "fixtures/sp3/IGS0OPSFIN_20240050000_01D_15M_ORB_G03_G04_G05.SP3")
  @sp3_006 Path.join(__DIR__, "fixtures/sp3/IGS0OPSFIN_20240060000_01D_15M_ORB_G03_G04_G05.SP3")
  @nav_005 Path.join(__DIR__, "fixtures/nav/BRDC00IGS_R_20240050000_01D_MN_G03_G04_G05.rnx")
  @space_weather_csv Path.join(__DIR__, "fixtures/space_weather/drag_arc.csv")

  defp float_hex(value) when is_float(value) do
    <<bits::unsigned-64>> = <<value::float-64>>
    "0x" <> (bits |> Integer.to_string(16) |> String.downcase() |> String.pad_leading(16, "0"))
  end

  defp hex_float("0x" <> hex), do: hex_float(hex)

  defp hex_float(hex) when is_binary(hex) do
    bits = String.to_integer(hex, 16)
    <<value::float-64>> = <<bits::unsigned-64>>
    value
  end

  defp opt_float_hex(nil), do: nil
  defp opt_float_hex(v) when is_float(v), do: float_hex(v)

  defp vec3_hex({x, y, z}), do: [float_hex(x), float_hex(y), float_hex(z)]

  defp encode_evidence({:sp3_maneuver_flag, %{records: r}}), do: %{"tag" => "sp3_maneuver_flag", "records" => r}
  defp encode_evidence({:sp3_clock_event_flag, %{records: r}}), do: %{"tag" => "sp3_clock_event_flag", "records" => r}

  defp encode_evidence({:product_disagreement, %{separation_m: s, bound_m: b}}),
    do: %{"tag" => "product_disagreement", "separation_m" => float_hex(s), "bound_m" => float_hex(b)}

  defp encode_evidence({:hold_out_residual, %{residual_m: r, tolerance_m: t}}),
    do: %{"tag" => "hold_out_residual", "residual_m" => float_hex(r), "tolerance_m" => float_hex(t)}

  defp encode_evidence({:arc_fit_residual, %{rms_3d_m: r, bound_m: b, samples: s}}),
    do: %{"tag" => "arc_fit_residual", "rms_3d_m" => float_hex(r), "bound_m" => float_hex(b), "samples" => s}

  defp encode_evidence({:broadcast_health, %{health: h, records: r}}),
    do: %{"tag" => "broadcast_health", "health" => h, "records" => r}

  defp encode_evidence({:broadcast_upload, %{toe_offset_s: t}}),
    do: %{"tag" => "broadcast_upload", "toe_offset_s" => float_hex(t)}

  defp encode_evidence(
         {:broadcast_orbit_step, %{separation_m: s, bound_m: b, semi_major_axis_step_m: a, along_track_delta_v_m_s: dv}}
       ) do
    %{
      "tag" => "broadcast_orbit_step",
      "separation_m" => float_hex(s),
      "bound_m" => float_hex(b),
      "semi_major_axis_step_m" => float_hex(a),
      "along_track_delta_v_m_s" => float_hex(dv)
    }
  end

  defp encode_evidence({:broadcast_clock_step, %{step_s: s, bound_s: b}}),
    do: %{"tag" => "broadcast_clock_step", "step_s" => float_hex(s), "bound_s" => float_hex(b)}

  defp encode_evidence({:clock_series_step, %{step_s: s, noise_s: n, threshold_sigmas: th}}),
    do: %{
      "tag" => "clock_series_step",
      "step_s" => float_hex(s),
      "noise_s" => float_hex(n),
      "threshold_sigmas" => float_hex(th)
    }

  defp encode_size(nil), do: nil
  defp encode_size({tag, value}), do: %{"tag" => Atom.to_string(tag), "value" => float_hex(value)}

  defp encode_event(%SatelliteEvent{} = ev) do
    %{
      "satellite" => ev.satellite,
      "kind" => Atom.to_string(ev.kind),
      "start_j2000_s" => float_hex(ev.start_j2000_s),
      "end_j2000_s" => opt_float_hex(ev.end_j2000_s),
      "evidence" => Enum.map(ev.evidence, &encode_evidence/1),
      "size" => encode_size(SatelliteEvent.size(ev))
    }
  end

  defp encode_untested(%UntestedInterval{} = span) do
    %{
      "start_j2000_s" => float_hex(span.start_j2000_s),
      "end_j2000_s" => float_hex(span.end_j2000_s),
      "reason" => Atom.to_string(span.reason)
    }
  end

  defp encode_arc(%EventFreeArc{} = arc) do
    %{
      "satellite" => arc.satellite,
      "start_j2000_s" => float_hex(arc.start_j2000_s),
      "end_j2000_s" => float_hex(arc.end_j2000_s),
      "duration_s" => float_hex(EventFreeArc.duration_s(arc))
    }
  end

  defp encode_timeline(%SatelliteTimeline{} = tl) do
    clean_history =
      for i <- 0..(length(tl.events) - 1)//1 do
        opt_float_hex(SatelliteTimeline.clean_history_after_s(tl, i))
      end

    %{
      "satellite" => tl.satellite,
      "first_j2000_s" => float_hex(tl.first_j2000_s),
      "last_j2000_s" => float_hex(tl.last_j2000_s),
      "events" => Enum.map(tl.events, &encode_event/1),
      "untested" => Enum.map(tl.untested, &encode_untested/1),
      "clean_history_after_s" => clean_history,
      "arcs_orbit" => Enum.map(SatelliteTimeline.event_free_arcs(tl, :orbit), &encode_arc/1),
      "arcs_clock" => Enum.map(SatelliteTimeline.event_free_arcs(tl, :clock), &encode_arc/1),
      "arcs_orbit_and_clock" => Enum.map(SatelliteTimeline.event_free_arcs(tl, :orbit_and_clock), &encode_arc/1)
    }
  end

  defp encode_report(%SatelliteEventReport{} = report) do
    %{
      "time_scale" => report.time_scale,
      "satellites" => Map.new(report.satellites, fn {sat, tl} -> {sat, encode_timeline(tl)} end),
      "all_events" => Enum.map(SatelliteEventReport.events(report), &encode_event/1),
      "arcs_orbit" => Enum.map(SatelliteEventReport.event_free_arcs(report, :orbit), &encode_arc/1),
      "arcs_clock" => Enum.map(SatelliteEventReport.event_free_arcs(report, :clock), &encode_arc/1),
      "arcs_orbit_and_clock" => Enum.map(SatelliteEventReport.event_free_arcs(report, :orbit_and_clock), &encode_arc/1)
    }
  end

  defp nav_message_debug(:gps_lnav), do: "GpsLnav"
  defp nav_message_debug(:gps_cnav), do: "GpsCnav"
  defp nav_message_debug(:gps_cnav2), do: "GpsCnav2"
  defp nav_message_debug(:qzss_lnav), do: "QzssLnav"
  defp nav_message_debug(:qzss_cnav), do: "QzssCnav"
  defp nav_message_debug(:qzss_cnav2), do: "QzssCnav2"
  defp nav_message_debug(:galileo_inav), do: "GalileoInav"
  defp nav_message_debug(:galileo_fnav), do: "GalileoFnav"
  defp nav_message_debug(:galileo_unclassified), do: "GalileoUnclassified"
  defp nav_message_debug(:beidou_d1), do: "BeidouD1"
  defp nav_message_debug(:beidou_d2), do: "BeidouD2"
  defp nav_message_debug(:navic_lnav), do: "NavicLnav"

  defp encode_seed(%PostEventSeed{} = seed) do
    issue =
      case seed.issue_of_data do
        nil -> nil
        %Issue{issue: i, message: m} -> %{"issue" => i, "message" => nav_message_debug(m)}
      end

    %{
      "satellite" => seed.satellite,
      "epoch_j2000_s" => float_hex(seed.epoch_j2000_s),
      "position_ecef_m" => vec3_hex(seed.position_ecef_m),
      "velocity_ecef_m_s" => vec3_hex(seed.velocity_ecef_m_s),
      "clock_s" => float_hex(seed.clock_s),
      "clock_drift_s_s" => float_hex(seed.clock_drift_s_s),
      "toe_j2000_s" => float_hex(seed.toe_j2000_s),
      "transmitted_j2000_s" => float_hex(seed.transmitted_j2000_s),
      "post_event_j2000_s" => float_hex(seed.post_event_j2000_s),
      "issue_of_data" => issue,
      "sv_accuracy_m" => opt_float_hex(seed.sv_accuracy_m),
      "broadcast_history_s" => float_hex(seed.broadcast_history_s)
    }
  end

  defp load_golden, do: @golden_path |> File.read!() |> Jason.decode!()

  describe "option defaults" do
    test "match core defaults bit-for-bit" do
      exp = load_golden()["defaults"]
      orbit = Sp3OrbitEventOptions.default()
      gap = GapFitOptions.default()
      clock = ClockJumpOptions.default()
      bcast = BroadcastEventOptions.default()

      assert opt_float_hex(orbit.product_disagreement_bound_m) == exp["sp3_orbit"]["product_disagreement_bound_m"]
      assert opt_float_hex(orbit.hold_out_tolerance_m) == exp["sp3_orbit"]["hold_out_tolerance_m"]
      assert orbit.orbit_residual_tolerance == :default
      assert orbit.gap_fit == gap
      assert float_hex(gap.side_s) == exp["sp3_orbit"]["gap_fit"]["side_s"]
      assert gap.min_side_samples == exp["sp3_orbit"]["gap_fit"]["min_side_samples"]
      assert float_hex(gap.max_gap_s) == exp["sp3_orbit"]["gap_fit"]["max_gap_s"]
      assert float_hex(gap.bound_m) == exp["sp3_orbit"]["gap_fit"]["bound_m"]
      assert gap.validity == :permissive

      assert float_hex(clock.threshold_sigmas) == exp["clock_jump"]["threshold_sigmas"]
      assert float_hex(clock.min_step_s) == exp["clock_jump"]["min_step_s"]
      assert clock.min_differences == exp["clock_jump"]["min_differences"]
      assert float_hex(clock.gap_factor) == exp["clock_jump"]["gap_factor"]

      assert float_hex(bcast.orbit_step_bound_m) == exp["broadcast"]["orbit_step_bound_m"]
      assert float_hex(bcast.clock_step_bound_s) == exp["broadcast"]["clock_step_bound_s"]
      assert float_hex(bcast.max_extrapolation_s) == exp["broadcast"]["max_extrapolation_s"]
    end
  end

  describe "G03 maneuver of 2024-01-05 bit-exact golden verification" do
    setup do
      sp3_004 = SP3.load!(@sp3_004)
      sp3_005 = SP3.load!(@sp3_005)
      sp3_006 = SP3.load!(@sp3_006)
      nav_005 = Broadcast.load!(@nav_005)
      {:ok, sp3s: [sp3_004, sp3_005, sp3_006], sp3_005: sp3_005, nav: nav_005, golden: load_golden()}
    end

    test "sp3_orbit_events, sp3_clock_events, broadcast_events, combine, and post_event_broadcast_seed match core bit-for-bit",
         %{sp3s: [s4, s5, s6] = sp3s, nav: nav, golden: g} do
      assert {:ok, orbit} = SatelliteEvents.sp3_orbit_events(sp3s)
      assert encode_report(orbit) == g["sp3_orbit"]

      # Product order does not change the report
      assert {:ok, orbit_reordered} = SatelliteEvents.sp3_orbit_events([s6, s4, s5])
      assert orbit_reordered == orbit

      # Selection filter narrows the report to G03 alone
      assert {:ok, g03_only} = SatelliteEvents.sp3_orbit_events(sp3s, satellites: {:satellites, ["G03"]})
      assert Map.keys(g03_only.satellites) == ["G03"]
      assert SatelliteEvents.timeline(g03_only, "G03") == SatelliteEvents.timeline(orbit, "G03")

      # Disabling gap_fit, product_disagreement, and hold_out yields no events on G03
      assert {:ok, disabled} =
               SatelliteEvents.sp3_orbit_events(sp3s,
                 satellites: {:satellites, ["G03"]},
                 product_disagreement_bound_m: nil,
                 hold_out_tolerance_m: nil,
                 gap_fit: nil
               )

      assert SatelliteEvents.timeline(disabled, "G03").events == []

      # The hold-out check alone, with each of its tolerances
      hold_out = fn opts ->
        opts = [satellites: {:satellites, ["G03"]}, product_disagreement_bound_m: nil, gap_fit: nil] ++ opts
        with {:ok, report} <- SatelliteEvents.sp3_orbit_events(sp3s, opts), do: SatelliteEvents.timeline(report, "G03")
      end

      # The maneuver lies in a gap, so this check alone finds it with no tolerance only.
      assert hold_out.([]).events == []
      assert hold_out.(hold_out_tolerance_m: 1.0).events == []
      assert hold_out.(orbit_residual_tolerance: [base_m: 0.2]) == hold_out.([])
      assert hold_out.(orbit_residual_tolerance: :default) == hold_out.([])
      assert [%SatelliteEvent{evidence: evidence} | _] = hold_out.(hold_out_tolerance_m: 0.0).events
      assert [{:hold_out_residual, %{tolerance_m: +0.0}}] = evidence
      follows = hold_out.(orbit_residual_tolerance: [base_m: 0.0, bound_factor: 0.0])
      assert [%SatelliteEvent{evidence: [{:hold_out_residual, %{tolerance_m: +0.0}}]} | _] = follows.events
      assert hold_out.(orbit_residual_tolerance: nil) == hold_out.(hold_out_tolerance_m: nil)
      assert hold_out.(orbit_residual_tolerance: nil).events == []

      without_limits = hold_out.(orbit_residual_tolerance: [built_in_limits: false])
      assert without_limits.events == []
      assert Enum.any?(without_limits.untested, &(&1.reason == :no_orbit_limits))

      # The struct has the same defaults
      assert {:ok, _} = SatelliteEvents.sp3_orbit_events(sp3s, %Sp3OrbitEventOptions{gap_fit: nil})

      for refused <- [
            [orbit_residual_tolerance: [base_m: 0.2], hold_out_tolerance_m: 1.0],
            [orbit_residual_tolerance: [base: 0.2]],
            [orbit_residual_tolerance: 1.0]
          ] do
        assert {:error, %SatelliteEventError{kind: :invalid_option, detail: %{field: "orbit_residual_tolerance"}}} =
                 hold_out.(refused)
      end

      assert {:error, %SatelliteEventError{kind: :continuity, detail: %{reason: :negative}}} =
               hold_out.(orbit_residual_tolerance: [base_m: -0.1])

      # Custom GapFitOptions with body-fixed force model under :permissive succeeds
      assert {:ok, custom_gap} =
               SatelliteEvents.sp3_orbit_events(sp3s,
                 satellites: {:satellites, ["G03"]},
                 gap_fit: [fit: [forces: [:earth_phase_b]], validity: :permissive]
               )

      assert [%SatelliteEvent{kind: :maneuver}] = SatelliteEvents.timeline(custom_gap, "G03").events

      # Top-level delegates agree with struct module functions
      g03_tl = SatelliteEvents.timeline(orbit, "G03")
      assert SatelliteEvents.events(orbit) == SatelliteEventReport.events(orbit)
      assert SatelliteEvents.events_of(g03_tl, :maneuver) == g03_tl.events
      assert SatelliteEvents.events_of(g03_tl, :clock_jump) == []
      assert SatelliteEvents.event_size(hd(g03_tl.events)) == SatelliteEvent.size(hd(g03_tl.events))
      assert SatelliteEvents.clean_history_after_s(g03_tl, 0) == SatelliteTimeline.clean_history_after_s(g03_tl, 0)
      assert SatelliteEvents.event_free_arcs(g03_tl, :orbit) == SatelliteTimeline.event_free_arcs(g03_tl, :orbit)
      assert SatelliteEvents.event_free_arcs(orbit, :orbit) == SatelliteEventReport.event_free_arcs(orbit, :orbit)

      # SP3 clock events across all 3 days and on day 5 alone (G03 has no clocks on day 5)
      assert {:ok, clock} = SatelliteEvents.sp3_clock_events(sp3s)
      assert encode_report(clock) == g["sp3_clock"]

      assert {:ok, clock_day5} = SatelliteEvents.sp3_clock_events([s5])
      assert encode_report(clock_day5) == g["sp3_clock_day5"]
      assert SatelliteEventReport.timeline(clock_day5, "G03") == nil

      # Broadcast events: default and max_extrapolation_s: 0.0
      assert {:ok, bcast} = SatelliteEvents.broadcast_events(nav)
      assert encode_report(bcast) == g["broadcast_default"]

      assert {:ok, bcast_no_extrap} =
               SatelliteEvents.broadcast_events(nav, max_extrapolation_s: 0.0, satellites: {:system, :gps})

      assert encode_report(bcast_no_extrap) == g["broadcast_no_extrap"]

      # Combining SP3 orbit + broadcast, and SP3 orbit + SP3 clock
      assert {:ok, combined_ob} = SatelliteEvents.combine(orbit, bcast)
      assert encode_report(combined_ob) == g["combined_orbit_broadcast"]

      assert {:ok, combined_oc} = SatelliteEventReport.combine(orbit, clock)
      assert encode_report(combined_oc) == g["combined_orbit_clock"]

      # Post-event broadcast seed against all 4 RTKLIB oracle epochs
      oracle = @oracle_path |> File.read!() |> Jason.decode!()
      bcast_maneuver = hd(SatelliteEventReport.timeline(bcast, "G03").events)

      for {{case_arr, exp_seed}, idx} <- Enum.zip(oracle["cases"], g["post_event_seeds_broadcast"]) |> Enum.with_index() do
        epoch_s = Enum.at(case_arr, 0) + hex_float(Enum.at(case_arr, 1))
        requested = if idx != 0, do: epoch_s

        assert {:ok, %PostEventSeed{} = seed} =
                 SatelliteEvents.post_event_broadcast_seed(nav, bcast_maneuver, requested)

        assert encode_seed(seed) == exp_seed

        # Direct bit-for-bit verification against RTKLIB demo5 ephpos oracle
        {px, py, pz} = seed.position_ecef_m
        {vx, vy, vz} = seed.velocity_ecef_m_s

        actual_bits =
          Enum.map([px, py, pz, vx, vy, vz, seed.clock_s, seed.clock_drift_s_s], fn v ->
            <<bits::unsigned-64>> = <<v::float-64>>
            bits
          end)

        oracle_bits =
          case_arr
          |> Enum.slice(3, 8)
          |> Enum.map(&String.to_integer(&1, 16))

        assert actual_bits == oracle_bits
        assert %Issue{issue: 46, message: :gps_lnav} = seed.issue_of_data
        assert seed.sv_accuracy_m == 2.8
        assert PostEventSeed.history_s_at(seed, seed.post_event_j2000_s + 21_600.0) == 21_600.0
        assert PostEventSeed.history_s_at(seed, seed.post_event_j2000_s - 600.0) == 0.0
      end

      # Seed from the wider SP3 gap event resolves to the earlier broadcast end
      sp3_maneuver = hd(g03_tl.events)
      assert {:ok, sp3_seed} = SatelliteEvents.post_event_broadcast_seed(nav, sp3_maneuver)
      assert encode_seed(sp3_seed) == g["post_event_seed_from_sp3"]
    end

    test "clock_series_jumps matches core bit-for-bit and reports clock gaps", %{golden: g} do
      samples =
        for i <- 0..39 do
          elapsed_s = 30.0 * i
          step_s = if i > 20, do: 5.0e-9, else: 0.0
          ClockSample.new(7.5e8 + elapsed_s, 1.0e-4 + 1.0e-11 * elapsed_s + step_s)
        end

      assert {:ok, %SatelliteTimeline{} = tl} = SatelliteEvents.clock_series_jumps("G03", samples)
      assert encode_timeline(tl) == g["clock_series_5ns"]

      # Series with an explicit gap reports UntestedInterval reason :clock_gap
      gapped =
        for i <- 0..19 do
          offset = if i >= 10, do: 300.0, else: 0.0
          ClockSample.new(7.5e8 + 30.0 * i + offset, 1.0e-4 + 1.0e-11 * (30.0 * i + offset))
        end

      assert {:ok, gapped_tl} = SatelliteEvents.clock_series_jumps("G03", gapped)
      assert Enum.any?(gapped_tl.untested, &(&1.reason == :clock_gap))
    end
  end

  describe "open-ended events remain distinct from ended events" do
    test "truncated broadcast outage has end_j2000_s: nil, closes arcs, and stays open on combine" do
      # Truncate the 2024-01-05 broadcast file before G03's post-maneuver 12:30 healthy upload
      lines = @nav_005 |> File.read!() |> String.split("\n")
      header_end = Enum.find_index(lines, &String.contains?(&1, "END OF HEADER"))
      header = Enum.take(lines, header_end + 1)
      body_chunks = lines |> Enum.drop(header_end + 1) |> Enum.chunk_every(8)

      truncated_body =
        Enum.reject(body_chunks, fn
          [<<"G03 2024 01 05 ", hour::binary-size(2), _::binary>> | _] ->
            String.to_integer(hour) >= 13

          [<<"G03 2024 01 06", _::binary>> | _] ->
            true

          _ ->
            false
        end)

      {:ok, truncated_nav} = Broadcast.parse(Enum.join(header ++ List.flatten(truncated_body), "\n"))
      assert {:ok, report} = SatelliteEvents.broadcast_events(truncated_nav)
      g03 = SatelliteEventReport.timeline(report, "G03")
      assert [%SatelliteEvent{kind: :outage, start_j2000_s: start_s, end_j2000_s: nil} = open_ev] = g03.events
      assert is_float(start_s)
      assert SatelliteTimeline.clean_history_after_s(g03, 0) == nil

      # Open-ended event closes event-free arcs (only pre-outage arc remains)
      arcs = SatelliteTimeline.event_free_arcs(g03, :orbit)
      assert length(arcs) == 1
      assert hd(arcs).end_j2000_s == start_s

      # Combining with an overlapping ended event keeps end_j2000_s: nil
      ended_report = %SatelliteEventReport{
        time_scale: "GPST",
        satellites: %{
          "G03" => %SatelliteTimeline{
            satellite: "G03",
            first_j2000_s: g03.first_j2000_s,
            last_j2000_s: start_s + 7200.0,
            events: [
              %SatelliteEvent{
                satellite: "G03",
                kind: :maneuver,
                start_j2000_s: start_s - 600.0,
                end_j2000_s: start_s + 3600.0,
                evidence: [{:sp3_maneuver_flag, %{records: 1}}]
              }
            ],
            untested: []
          }
        }
      }

      assert {:ok, combined} = SatelliteEventReport.combine(report, ended_report)

      assert [%SatelliteEvent{kind: :maneuver, end_j2000_s: nil}] =
               SatelliteEventReport.timeline(combined, "G03").events

      # Ended vs open-ended remain structurally distinct
      ended_ev = %{open_ev | end_j2000_s: start_s + 3600.0}
      assert open_ev.end_j2000_s == nil
      assert is_float(ended_ev.end_j2000_s)
    end
  end

  describe "typed SatelliteEventError coverage" do
    setup do
      sp3_004 = SP3.load!(@sp3_004)
      nav_005 = Broadcast.load!(@nav_005)
      {:ok, sp3: sp3_004, nav: nav_005}
    end

    test "surfaces every SatelliteEventError variant", %{sp3: sp3, nav: nav} do
      # :no_products
      assert {:error, %SatelliteEventError{kind: :no_products}} = SatelliteEvents.sp3_orbit_events([])
      assert {:error, %SatelliteEventError{kind: :no_products}} = SatelliteEvents.sp3_clock_events([])

      # :empty_series
      assert {:error, %SatelliteEventError{kind: :empty_series}} = SatelliteEvents.clock_series_jumps("G03", [])

      # :mixed_time_scales
      r_gpst = %SatelliteEventReport{time_scale: "GPST", satellites: %{}}
      r_utc = %SatelliteEventReport{time_scale: "UTC", satellites: %{}}

      assert {:error, %SatelliteEventError{kind: :mixed_time_scales, detail: %{first: "GPST", other: "UTC"}}} =
               SatelliteEventReport.combine(r_gpst, r_utc)

      # :invalid_option
      assert {:error, %SatelliteEventError{kind: :invalid_option, detail: %{field: "product_disagreement_bound_m"}}} =
               SatelliteEvents.sp3_orbit_events([sp3], product_disagreement_bound_m: :nan)

      assert {:error, %SatelliteEventError{kind: :invalid_option, detail: %{field: "gap_fit.min_side_samples"}}} =
               SatelliteEvents.sp3_orbit_events([sp3], gap_fit: [min_side_samples: 1])

      assert {:error, %SatelliteEventError{kind: :invalid_option, detail: %{field: "max_extrapolation_s"}}} =
               SatelliteEvents.broadcast_events(nav, max_extrapolation_s: -1.0)

      # :continuity (including negative and non-finite bounds)
      assert {:error,
              %SatelliteEventError{
                kind: :continuity,
                detail: %{field: "residual_tolerance_m", value: -1.0, reason: :negative}
              }} = SatelliteEvents.sp3_orbit_events([sp3], hold_out_tolerance_m: -1.0)

      assert {:error,
              %SatelliteEventError{
                kind: :continuity,
                detail: %{field: "residual_tolerance_m", value: :nan, reason: :not_finite}
              }} = SatelliteEvents.sp3_orbit_events([sp3], hold_out_tolerance_m: :nan)

      # :invalid_sample (non-finite and duplicate epoch)
      assert {:error, %SatelliteEventError{kind: :invalid_sample, detail: %{index: 0}}} =
               SatelliteEvents.clock_series_jumps("G03", [ClockSample.new(:nan, 0.0)])

      assert {:error, %SatelliteEventError{kind: :invalid_sample, detail: %{index: 1}}} =
               SatelliteEvents.clock_series_jumps("G03", [ClockSample.new(10.0, 0.0), ClockSample.new(10.0, 1.0)])

      # :event_not_ended
      open_g04 = %SatelliteEvent{satellite: "G04", kind: :maneuver, start_j2000_s: 757_700_000.0, end_j2000_s: nil}

      assert {:error, %SatelliteEventError{kind: :event_not_ended, detail: %{satellite: "G04"}}} =
               SatelliteEvents.post_event_broadcast_seed(nav, open_g04)

      # :no_post_event_ephemeris
      missing_g09 = %SatelliteEvent{
        satellite: "G09",
        kind: :maneuver,
        start_j2000_s: 757_700_000.0,
        end_j2000_s: 757_703_600.0
      }

      assert {:error, %SatelliteEventError{kind: :no_post_event_ephemeris, detail: %{satellite: "G09"}}} =
               SatelliteEvents.post_event_broadcast_seed(nav, missing_g09)

      # :seed_epoch_outside_ephemeris (finite out-of-range and :nan)
      {:ok, bcast} = SatelliteEvents.broadcast_events(nav)
      g03_maneuver = hd(SatelliteEventReport.timeline(bcast, "G03").events)
      {:ok, seed0} = SatelliteEvents.post_event_broadcast_seed(nav, g03_maneuver)

      assert {:error, %SatelliteEventError{kind: :seed_epoch_outside_ephemeris, detail: %{limit_s: 7201.0}}} =
               SatelliteEvents.post_event_broadcast_seed(nav, g03_maneuver, seed0.toe_j2000_s + 7202.0)

      assert {:error,
              %SatelliteEventError{
                kind: :seed_epoch_outside_ephemeris,
                detail: %{epoch_j2000_s: :nan, distance_s: :nan, limit_s: 7201.0}
              }} = SatelliteEvents.post_event_broadcast_seed(nav, g03_maneuver, :nan)

      # :unsupported_system
      glonass_ev = %SatelliteEvent{
        satellite: "R01",
        kind: :maneuver,
        start_j2000_s: 757_700_000.0,
        end_j2000_s: 757_703_600.0
      }

      assert {:error, %SatelliteEventError{kind: :unsupported_system, detail: %{system: :glonass}}} =
               SatelliteEvents.post_event_broadcast_seed(nav, glonass_ev)

      # :seed_state_unavailable (post-event record with zero sqrt_a)
      zero_sqrt_a_nav =
        @nav_005
        |> File.read!()
        |> String.replace("5.153802404404E+03", "0.000000000000E+00")
        |> Broadcast.parse()
        |> elem(1)

      assert {:error, %SatelliteEventError{kind: :seed_state_unavailable, detail: %{satellite: "G03"}}} =
               SatelliteEvents.post_event_broadcast_seed(zero_sqrt_a_nav, g03_maneuver)

      # :invalid_event (start > end, non-finite evidence)
      bad_bounds = %SatelliteEvent{satellite: "G04", kind: :maneuver, start_j2000_s: 200.0, end_j2000_s: 100.0}

      assert {:error, %SatelliteEventError{kind: :invalid_event, detail: %{satellite: "G04"}}} =
               SatelliteEvents.post_event_broadcast_seed(nav, bad_bounds)

      bad_evidence = %SatelliteEvent{
        satellite: "G04",
        kind: :clock_jump,
        start_j2000_s: 100.0,
        end_j2000_s: 200.0,
        evidence: [{:broadcast_clock_step, %{step_s: :nan, bound_s: 1.0e-6}}]
      }

      assert {:error, %SatelliteEventError{kind: :invalid_event, detail: %{satellite: "G04"}}} =
               SatelliteEvents.post_event_broadcast_seed(nav, bad_evidence)

      # :invalid_timeline (mismatched map key and inverted bounds)
      bad_tl_report = %SatelliteEventReport{
        time_scale: "GPST",
        satellites: %{
          "G03" => %SatelliteTimeline{
            satellite: "G04",
            first_j2000_s: 0.0,
            last_j2000_s: 100.0
          }
        }
      }

      assert {:error, %SatelliteEventError{kind: :invalid_timeline, detail: %{satellite: "G03"}}} =
               SatelliteEventReport.combine(bad_tl_report, r_gpst)

      inverted_tl_report = %SatelliteEventReport{
        time_scale: "GPST",
        satellites: %{
          "G03" => %SatelliteTimeline{
            satellite: "G03",
            first_j2000_s: 200.0,
            last_j2000_s: 100.0
          }
        }
      }

      assert {:error, %SatelliteEventError{kind: :invalid_timeline, detail: %{satellite: "G03"}}} =
               SatelliteEventReport.combine(inverted_tl_report, r_gpst)

      # :numeric_overflow
      huge_step =
        for i <- 0..19 do
          clock = if i < 10, do: -1.0e308, else: 1.0e308
          ClockSample.new(30.0 * i, clock)
        end

      assert {:error,
              %SatelliteEventError{kind: :numeric_overflow, detail: %{satellite: "G01", quantity: "clock_step_s"}}} =
               SatelliteEvents.clock_series_jumps("G01", huge_step)
    end

    test "raises ArgumentError for malformed structs in event_free_arcs, size, and clean_history_after_s" do
      bad_event = %SatelliteEvent{satellite: "BAD", kind: :maneuver, start_j2000_s: 0.0, end_j2000_s: 100.0}
      bad_tl = %SatelliteTimeline{satellite: "BAD", first_j2000_s: 0.0, last_j2000_s: 100.0}
      bad_report_scale = %SatelliteEventReport{time_scale: "BAD", satellites: %{}}
      bad_report_sat = %SatelliteEventReport{time_scale: "GPST", satellites: %{"BAD" => bad_tl}}

      assert_raise ArgumentError, fn -> SatelliteEvent.size(bad_event) end
      assert_raise ArgumentError, fn -> SatelliteTimeline.clean_history_after_s(bad_tl, 0) end
      assert_raise ArgumentError, fn -> SatelliteTimeline.event_free_arcs(bad_tl, :orbit) end
      assert_raise ArgumentError, fn -> SatelliteEventReport.event_free_arcs(bad_report_scale, :orbit) end
      assert_raise ArgumentError, fn -> SatelliteEventReport.event_free_arcs(bad_report_sat, :orbit) end
    end
  end

  describe "GapFitOptions.fit full OrbitFitOptions and geometry_thresholds" do
    # Gap fits with several force models take 5 to 45 s, more on a busy host.
    @describetag timeout: 600_000

    setup do
      sp3_004 = SP3.load!(@sp3_004)
      sp3_005 = SP3.load!(@sp3_005)
      sp3_006 = SP3.load!(@sp3_006)
      {:ok, sp3s: [sp3_004, sp3_005, sp3_006], sp3_004: sp3_004}
    end

    test "every GapFitOptions.fit field can be configured and changes the gap-fit residual", %{
      sp3s: sp3s,
      sp3_004: sp3_004
    } do
      {:ok, srp} = SolarRadiationPressure.new(1.2, 0.02)
      {:ok, erp} = EarthRadiationPressure.new(1.0, 0.02)
      {:ok, drag} = Drag.from_area_mass(2.2, 20.0, 1500.0)
      fixed_sw = %Drag.SpaceWeather{f107: 160.0, f107a: 155.0, ap: 12.0}
      ctx = PropagationContext.new()
      int_opts = %{IntegratorOptions.default() | max_step: 600.0, method: :dormand_prince_54}

      full_fit = %OrbitFitOptions{
        estimator: :trust_region,
        linear_solve: :owned_gaussian_first_tie,
        forces: [:earth_phase_a, srp, erp],
        integrator: :dp54,
        integrator_options: int_opts,
        gtol: 1.0e-10,
        ftol: 1.0e-10,
        xtol: 1.0e-10,
        max_nfev: 120,
        min_ledger_samples: 4,
        geometry_thresholds: Thresholds.new(1.0e6, 8.0),
        drag: drag,
        space_weather: fixed_sw,
        propagation_context: ctx
      }

      assert {:ok, full_report} =
               SatelliteEvents.sp3_orbit_events(sp3s,
                 satellites: {:satellites, ["G03"]},
                 product_disagreement_bound_m: nil,
                 hold_out_tolerance_m: nil,
                 gap_fit: %GapFitOptions{fit: full_fit, validity: :permissive}
               )

      assert {:ok, twobody_report} =
               SatelliteEvents.sp3_orbit_events(sp3s,
                 satellites: {:satellites, ["G03"]},
                 product_disagreement_bound_m: nil,
                 hold_out_tolerance_m: nil,
                 gap_fit: [
                   fit: [
                     forces: [:twobody],
                     geometry_thresholds: {1.0, 1.0}
                   ],
                   validity: :permissive
                 ]
               )

      [{:arc_fit_residual, %{rms_3d_m: full_rms}}] =
        hd(SatelliteEvents.timeline(full_report, "G03").events).evidence

      [{:arc_fit_residual, %{rms_3d_m: twobody_rms}}] =
        hd(SatelliteEvents.timeline(twobody_report, "G03").events).evidence

      assert is_float(full_rms) and is_float(twobody_rms)
      assert full_rms != twobody_rms

      # Confirm geometry_thresholds directly changes the fit's geometry_quality tier
      assert {:ok, {loose_fit, _}} =
               OrbitDetermination.fit_sp3_precise_orbit_with_validity(
                 sp3_004,
                 "G04",
                 [forces: [:twobody], geometry_thresholds: {1.0e12, 1.0e6}],
                 :permissive
               )

      assert {:ok, {tight_fit, _}} =
               OrbitDetermination.fit_sp3_precise_orbit_with_validity(
                 sp3_004,
                 "G04",
                 [forces: [:twobody], geometry_thresholds: {1.0, 1.0e-6}],
                 :permissive
               )

      assert hd(loose_fit.fits).geometry_quality.tier == "nominal"
      assert hd(tight_fit.fits).geometry_quality.tier == "weak"
    end

    test "refuses invalid geometry_thresholds and invalid GapFitOptions.fit options with typed errors", %{
      sp3_004: sp3_004
    } do
      invalid_thresholds = [
        {0.0, 10.0},
        {-1.0, 10.0},
        {100.0, 0.0},
        {100.0, -5.0},
        {:nan, 10.0},
        {:infinity, 10.0},
        {:neg_infinity, 10.0},
        {100.0, :nan},
        {100.0, :infinity},
        Thresholds.new(0.0, 10.0),
        Thresholds.new(:nan, 10.0),
        %{cond_cutoff: 100.0, gdop_cutoff: -1.0},
        %{cond_cutoff: 100.0, gdop_cutoff: 10.0, bogus: 1.0},
        :bad_thresholds
      ]

      for bad <- invalid_thresholds do
        assert {:error, %SatelliteEventError{kind: :invalid_option, detail: %{field: field}}} =
                 SatelliteEvents.sp3_orbit_events([sp3_004],
                   satellites: {:satellites, ["G04"]},
                   gap_fit: [fit: [geometry_thresholds: bad]]
                 )

        assert String.starts_with?(field, "gap_fit.fit.geometry_thresholds")

        assert {:error, :invalid_option} =
                 OrbitDetermination.fit_sp3_precise_orbit_with_validity(
                   sp3_004,
                   "G04",
                   [forces: [:twobody], geometry_thresholds: bad],
                   :permissive
                 )
      end

      # Unknown keys, unknown force tokens, policy without table, and unsupported orientation_provider
      assert {:error, %SatelliteEventError{kind: :invalid_option, detail: %{field: "gap_fit.fit.bogus"}}} =
               SatelliteEvents.sp3_orbit_events([sp3_004], gap_fit: [fit: [bogus: 1]])

      assert {:error, %SatelliteEventError{kind: :invalid_option, detail: %{field: "gap_fit.bogus"}}} =
               SatelliteEvents.sp3_orbit_events([sp3_004], gap_fit: [bogus: 1])

      assert {:error, %SatelliteEventError{kind: :invalid_option, detail: %{field: "bogus"}}} =
               SatelliteEvents.sp3_orbit_events([sp3_004], bogus: 1)

      assert {:error, %SatelliteEventError{kind: :invalid_option, detail: %{field: "gap_fit.fit"}}} =
               SatelliteEvents.sp3_orbit_events([sp3_004], gap_fit: [fit: [forces: [:not_a_force]]])

      assert {:error, :invalid_option} =
               OrbitDetermination.fit_sp3_precise_orbit_with_validity(
                 sp3_004,
                 "G04",
                 [forces: [:not_a_force]],
                 :permissive
               )

      assert {:error, %SatelliteEventError{kind: :invalid_option, detail: %{field: "gap_fit.fit.space_weather_policy"}}} =
               SatelliteEvents.sp3_orbit_events([sp3_004],
                 gap_fit: [fit: [space_weather_policy: [allow_monthly_predicted: true]]]
               )

      {:ok, sw_table} = @space_weather_csv |> File.read!() |> SpaceWeather.parse()
      {:ok, drag} = Drag.from_area_mass(2.2, 20.0, 1500.0)

      # Unknown keys and non-boolean values in space_weather_policy must be refused, not dropped or leaked
      for {bad_policy, expected_field} <- [
            {[typo: true], "gap_fit.fit.space_weather_policy.typo"},
            {[allow_interpolated: :yes], "gap_fit.fit.space_weather_policy.allow_interpolated"},
            {%SpaceWeather.Policy{allow_interpolated: :yes}, "gap_fit.fit.space_weather_policy.allow_interpolated"}
          ] do
        assert {:error, %SatelliteEventError{kind: :invalid_option, detail: %{field: ^expected_field}}} =
                 SatelliteEvents.sp3_orbit_events([sp3_004],
                   satellites: {:satellites, ["G04"]},
                   gap_fit: [fit: [space_weather: sw_table, space_weather_policy: bad_policy]]
                 )

        assert {:error, :invalid_option} =
                 OrbitDetermination.fit_sp3_precise_orbit_with_validity(
                   sp3_004,
                   "G04",
                   [forces: [:twobody], space_weather: sw_table, space_weather_policy: bad_policy],
                   :permissive
                 )
      end

      assert {:ok, _} =
               SatelliteEvents.sp3_orbit_events([sp3_004],
                 satellites: {:satellites, ["G04"]},
                 gap_fit: [fit: [drag: drag, space_weather: sw_table, space_weather_policy: [allow_interpolated: true]]]
               )

      # Malformed IntegratorOptions wire types must return typed errors rather than raw NIF decode strings
      base_int = IntegratorOptions.default()

      for {bad_int, expected_field} <- [
            {%{base_int | method: :bogus}, "gap_fit.fit.integrator_options.method"},
            {%{base_int | max_steps: -1}, "gap_fit.fit.integrator_options.max_steps"},
            {%{base_int | dense_output: :yes}, "gap_fit.fit.integrator_options.dense_output"},
            {%{base_int | abs_tol: :nan}, "gap_fit.fit.integrator_options.abs_tol"},
            {%{base_int | min_step: :infinity}, "gap_fit.fit.integrator_options.min_step"},
            {%{base_int | initial_step: :bad}, "gap_fit.fit.integrator_options.initial_step"}
          ] do
        assert {:error, %SatelliteEventError{kind: :invalid_option, detail: %{field: ^expected_field}}} =
                 SatelliteEvents.sp3_orbit_events([sp3_004],
                   satellites: {:satellites, ["G04"]},
                   gap_fit: [fit: [integrator_options: bad_int]]
                 )

        assert {:error, :invalid_option} =
                 OrbitDetermination.fit_sp3_precise_orbit_with_validity(
                   sp3_004,
                   "G04",
                   [forces: [:twobody], integrator_options: bad_int],
                   :permissive
                 )
      end

      # Malformed Drag.Parameters fields must return typed errors rather than raw NIF decode strings
      bad_drag = %Drag.Parameters{
        bc_factor_m2_kg: -1.0,
        space_weather: %Drag.SpaceWeather{f107: 150.0, f107a: 150.0, ap: 15.0},
        cutoff_altitude_km: 1000.0
      }

      assert {:error, %SatelliteEventError{kind: :invalid_option, detail: %{field: "gap_fit.fit"}}} =
               SatelliteEvents.sp3_orbit_events([sp3_004],
                 satellites: {:satellites, ["G04"]},
                 gap_fit: [fit: [drag: bad_drag]]
               )

      assert {:error, :invalid_option} =
               OrbitDetermination.fit_sp3_precise_orbit_with_validity(
                 sp3_004,
                 "G04",
                 [forces: [:twobody], drag: bad_drag],
                 :permissive
               )

      # Malformed GapFitOptions top-level fields must return typed SatelliteEventError
      for {bad_gap_fit, expected_field} <- [
            {[min_side_samples: -1], "gap_fit.min_side_samples"},
            {[min_side_samples: :bad], "gap_fit.min_side_samples"},
            {[validity: :bogus], "gap_fit.validity"},
            {[side_s: :bogus], "gap_fit.side_s"}
          ] do
        assert {:error, %SatelliteEventError{kind: :invalid_option, detail: %{field: ^expected_field}}} =
                 SatelliteEvents.sp3_orbit_events([sp3_004],
                   satellites: {:satellites, ["G04"]},
                   gap_fit: bad_gap_fit
                 )
      end

      {:ok, provider} = Sidereon.Iers2010EarthOrientationProvider.new([])

      assert {:error, %SatelliteEventError{kind: :invalid_option, detail: %{field: "gap_fit.fit.orientation_provider"}}} =
               SatelliteEvents.sp3_orbit_events([sp3_004],
                 gap_fit: [fit: [orientation_provider: provider]]
               )
    end

    test "returns the engine's refusal of gap-fit options that no samples can be fitted with", %{
      sp3s: sp3s,
      sp3_004: sp3_004
    } do
      refusals = CoreGolden.load("gap_fit_options_47.json")["refusals"]
      fixed = %Drag.SpaceWeather{f107: 150.0, f107a: 150.0, ap: 4.0}
      strict = PropagationContext.new() |> PropagationContext.with_body_fixed_frame_provider(:tdb)

      cases = [
        {"space_weather_without_drag", [space_weather: fixed], :propagation, %{kind: :invalid_input}},
        {"min_ledger_samples", [min_ledger_samples: 0], :invalid_option,
         %{field: "min_ledger_samples", reason: "not positive"}},
        {"max_steps", [integrator_options: %{IntegratorOptions.default() | max_steps: 0}], :propagation,
         %{kind: :max_steps_exceeded}},
        {"tide_without_provider", [forces: [:solid_earth_tide], propagation_context: PropagationContext.new()],
         :propagation, %{kind: :invalid_input}},
        {"strict_provider", [forces: [:solid_earth_tide], propagation_context: strict], :ut1_validity_mismatch,
         %{fit: :permissive, provider: :propagation, provider_mode: :strict}},
        {"solver_tolerance", [estimator: :trust_region, gtol: -1.0], :least_squares, nil}
      ]

      assert length(cases) == map_size(refusals)

      # The whole series has a gap; its first day has none.
      for products <- [sp3s, [sp3_004]], {name, fit, kind, expected} <- cases do
        assert {:error, %SatelliteEventError{kind: :gap_fit_options, message: message, detail: detail}} =
                 SatelliteEvents.sp3_orbit_events(products, gap_fit: [fit: fit])

        assert %{source: %{kind: ^kind, detail: source_detail, message: source_message}} = detail
        assert map_size(detail) == 1
        refute Map.has_key?(source_detail, :satellite)
        assert message == refusals[name]["message"], name
        assert source_message == refusals[name]["source"], name

        case kind do
          :propagation -> assert source_detail.source.kind == expected.kind
          :least_squares -> assert is_binary(source_detail.source)
          _ -> assert source_detail == expected
        end
      end
    end

    test "force models with Earth orientation use the built-in provider with the validity of the fit", %{sp3s: sp3s} do
      # The shortest arcs with enough samples: the test reads the provider's mode, not the fitted values.
      events = fn gap_fit ->
        SatelliteEvents.sp3_orbit_events(sp3s,
          satellites: {:satellites, ["G03"]},
          product_disagreement_bound_m: nil,
          hold_out_tolerance_m: nil,
          gap_fit: [side_s: 7200.0] ++ gap_fit
        )
      end

      tide = [forces: [:solid_earth_tide]]
      context = PropagationContext.with_body_fixed_frame_provider(PropagationContext.new(), :tdb, :permissive)

      # The default validity is the permissive one.
      assert GapFitOptions.default().validity == :permissive

      for gap_fit <- [
            [fit: tide],
            [fit: [forces: [{:earth_phase_b, 4, 4}]]],
            [fit: [forces: [:solid_earth_pole_tide]]],
            [fit: [forces: [{:geopotential, 4, 4}]]],
            [fit: tide, validity: :strict],
            [fit: tide ++ [propagation_context: context]]
          ] do
        assert {:ok, report} = events.(gap_fit)
        assert [{:arc_fit_residual, %{rms_3d_m: _}}] = hd(SatelliteEvents.timeline(report, "G03").events).evidence
      end
    end

    test "leaves fixed space weather to the fits that read it", %{sp3s: sp3s} do
      {:ok, drag} = Drag.from_area_mass(2.2, 20.0, 1500.0)
      negative = %Drag.SpaceWeather{f107: -1.0, f107a: 150.0, ap: 4.0}

      # The GPS satellites are above the atmosphere.
      assert {:ok, report} =
               SatelliteEvents.sp3_orbit_events(sp3s,
                 satellites: {:satellites, ["G03"]},
                 product_disagreement_bound_m: nil,
                 hold_out_tolerance_m: nil,
                 gap_fit: [fit: [drag: drag, space_weather: negative]]
               )

      assert [{:arc_fit_residual, _}] = hd(SatelliteEvents.timeline(report, "G03").events).evidence
    end

    test "accepts mode-specific IntegratorOptions in OrbitDetermination and GapFitOptions.fit", %{
      sp3s: sp3s,
      sp3_004: sp3_004
    } do
      base_int = IntegratorOptions.default()
      rk4 = %{base_int | method: :runge_kutta_4, initial_step: 30.0}

      assert {:ok, {fit_struct, _}} =
               OrbitDetermination.fit_sp3_precise_orbit_with_validity(
                 sp3_004,
                 "G04",
                 [forces: [:twobody], integrator: :rk4, integrator_options: rk4],
                 :permissive
               )

      assert {:ok, {fit_top, _}} =
               OrbitDetermination.fit_sp3_precise_orbit_with_validity(
                 sp3_004,
                 "G04",
                 [forces: [:twobody], integrator: :rk4, integrator_options: [initial_step: 30.0]],
                 :permissive
               )

      assert fit_struct == fit_top

      assert {:ok, gap_struct} =
               SatelliteEvents.sp3_orbit_events(sp3s,
                 satellites: {:satellites, ["G03"]},
                 product_disagreement_bound_m: nil,
                 hold_out_tolerance_m: nil,
                 gap_fit: [
                   fit: [forces: [:twobody], integrator: :rk4, integrator_options: rk4],
                   validity: :permissive
                 ]
               )

      assert {:ok, gap_top} =
               SatelliteEvents.sp3_orbit_events(sp3s,
                 satellites: {:satellites, ["G03"]},
                 product_disagreement_bound_m: nil,
                 hold_out_tolerance_m: nil,
                 gap_fit: [
                   fit: [forces: [:twobody], integrator: :rk4, integrator_options: [initial_step: 30.0]],
                   validity: :permissive
                 ]
               )

      assert gap_struct == gap_top

      # RK4 reads no tolerance and no step limit.
      assert {:error, {:invalid_input, "abs_tol: Runge-Kutta 4" <> _}} =
               OrbitDetermination.fit_sp3_precise_orbit_with_validity(
                 sp3_004,
                 "G04",
                 [forces: [:twobody], integrator: :rk4, abs_tol: 0.0],
                 :permissive
               )

      # DP54 does not require min_step <= max_step; DP853 does.
      for method <- [:dormand_prince_54] do
        inverted_steps = %{base_int | method: method, min_step: 100.0, max_step: 60.0}

        assert {:ok, _} =
                 OrbitDetermination.fit_sp3_precise_orbit_with_validity(
                   sp3_004,
                   "G04",
                   [forces: [:twobody], integrator_options: inverted_steps],
                   :permissive
                 )

        assert {:ok, _} =
                 SatelliteEvents.sp3_orbit_events(sp3s,
                   satellites: {:satellites, ["G03"]},
                   product_disagreement_bound_m: nil,
                   hold_out_tolerance_m: nil,
                   gap_fit: [fit: [forces: [:twobody], integrator_options: inverted_steps], validity: :permissive]
                 )
      end

      assert {:error, {:invalid_input, _reason}} =
               OrbitDetermination.fit_sp3_precise_orbit_with_validity(
                 sp3_004,
                 "G04",
                 [
                   forces: [:twobody],
                   estimator: :normalized_qr,
                   integrator_options: %{base_int | method: :dormand_prince_853, min_step: 100.0, max_step: 60.0}
                 ],
                 :permissive
               )

      # Adaptive negative tolerance reaches the engine and is refused, as at the top level
      assert {:error, {:invalid_input, _reason}} =
               OrbitDetermination.fit_sp3_precise_orbit_with_validity(
                 sp3_004,
                 "G04",
                 [forces: [:twobody], abs_tol: -1.0],
                 :permissive
               )

      assert {:error, {:invalid_input, _reason}} =
               OrbitDetermination.fit_sp3_precise_orbit_with_validity(
                 sp3_004,
                 "G04",
                 [forces: [:twobody], integrator_options: %{base_int | abs_tol: -1.0}],
                 :permissive
               )
    end

    test "refuses invalid satellites selections in sp3_orbit_events with typed SatelliteEventError", %{
      sp3_004: sp3_004
    } do
      invalid_selections = [
        :bogus,
        {:system, :bogus},
        {:system, "ZZ"},
        {:system, <<255>>},
        {:system, 123},
        {:satellites, ["Z99"]},
        {:satellites, [{:bogus, 1}]},
        {:satellites, [{:gps, 0}]},
        {:satellites, [<<255>>]},
        {:satellites, [{<<255>>, 1}]},
        {:satellites, ["G04" | "G05"]},
        {:satellites, :not_a_list}
      ]

      for bad_selection <- invalid_selections do
        assert {:error, %SatelliteEventError{kind: :invalid_option, detail: %{field: "satellites", reason: reason}}} =
                 SatelliteEvents.sp3_orbit_events([sp3_004], satellites: bad_selection)

        assert is_binary(reason)
      end

      for good_selection <- [
            :all,
            {:system, :gps},
            {:system, "GPS"},
            {:satellites, ["G04"]},
            {:satellites, [{:gps, 4}]}
          ] do
        assert {:ok, %SatelliteEventReport{}} =
                 SatelliteEvents.sp3_orbit_events([sp3_004], satellites: good_selection)
      end
    end
  end
end

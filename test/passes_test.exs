defmodule Sidereon.PassesTest do
  use ExUnit.Case, async: true

  alias Sidereon.Format.TLE
  alias Sidereon.SGP4
  alias Sidereon.Test.CoreGolden

  # ISS TLE (epoch 2024-12-19)
  @iss_line1 "1 25544U 98067A   24354.52609954  .00020888  00000+0  37042-3 0  9992"
  @iss_line2 "2 25544  51.6393 213.2584 0006955  37.7614  87.9783 15.49970085486016"

  # Ground station: London, UK
  @london %{latitude: 51.5074, longitude: -0.1278, altitude_m: 11.0}

  setup do
    {:ok, tle} = TLE.parse(@iss_line1, @iss_line2)
    %{tle: tle}
  end

  defp assert_pass(pass, expected) do
    assert DateTime.to_unix(pass.rise, :microsecond) == expected["rise"]
    assert DateTime.to_unix(pass.set, :microsecond) == expected["set"]
    assert DateTime.to_unix(pass.max_elevation_time, :microsecond) == expected["peak"]
    assert pass.max_elevation === CoreGolden.f(expected["maximum"])
  end

  describe "predict/5" do
    test "the default search finds a pass that ends before the window does" do
      # COSMOS 2476 is above the mask at every crest and at the window end, and dips
      # below it in between.
      {:ok, tle} =
        TLE.parse(
          "1 37867U 11064A   26356.28522569 -.00000020  00000+0  00000+0 0  9995",
          "2 37867  65.3846  66.5322 0025384 235.2461 232.4172  2.13103686117778"
        )

      station = %{latitude: 0.0, longitude: 0.0, altitude_m: 0.0}
      start_time = ~U[2026-12-23 00:00:00Z]
      end_time = ~U[2026-12-23 06:00:00Z]
      mask = [elevation_mask_deg: 10.0]
      fine = [step_seconds: 120, time_tolerance_seconds: 1.0e-3] ++ mask
      fleet = %Sidereon.Constellation{satellites: [tle]}

      assert {:ok, [pass]} = Sidereon.Passes.predict(tle, station, start_time, end_time, mask)
      assert {:ok, [scanned]} = Sidereon.Passes.predict(tle, station, start_time, end_time, fine)

      for found <- [pass, scanned] do
        assert_in_delta DateTime.diff(found.rise, start_time, :millisecond) / 1000, 1_935.8, 1.0
        assert_in_delta DateTime.diff(found.set, start_time, :millisecond) / 1000, 14_312.0, 1.0
      end

      assert {:ok, [exact]} = Sidereon.Passes.predict_exact(tle, station, start_time, end_time, mask)
      assert {:ok, ^pass} = Sidereon.ExactPass.to_utc_pass(exact)

      assert {:ok, [%{pass: ^pass}]} =
               Sidereon.Constellation.passes(fleet, station, start_time, end_time, mask)

      assert {:ok, [%{pass: ^exact}]} =
               Sidereon.Constellation.exact_passes(fleet, station, start_time, end_time, mask)
    end

    test "returns a list of Pass structs", %{tle: tle} do
      start_time = ~U[2024-12-19 00:00:00Z]
      end_time = ~U[2024-12-19 12:00:00Z]

      {:ok, passes} = Sidereon.Passes.predict(tle, @london, start_time, end_time)

      assert is_list(passes)

      for pass <- passes do
        assert %DateTime{} = pass.rise
        assert %DateTime{} = pass.set
        assert %DateTime{} = pass.max_elevation_time
        assert is_float(pass.max_elevation)

        # Set must be after rise
        assert DateTime.after?(pass.set, pass.rise)

        # Max elevation time must be between rise and set
        assert DateTime.compare(pass.max_elevation_time, pass.rise) in [:gt, :eq]
        assert DateTime.compare(pass.max_elevation_time, pass.set) in [:lt, :eq]

        # Max elevation must be non-negative (we default min_elevation to 0)
        assert pass.max_elevation >= 0.0

        # Duration must be positive and consistent with rise/set
      end
    end

    test "finds at least one ISS pass in a 12-hour window", %{tle: tle} do
      start_time = ~U[2024-12-19 00:00:00Z]
      end_time = ~U[2024-12-19 12:00:00Z]

      {:ok, passes} = Sidereon.Passes.predict(tle, @london, start_time, end_time)

      # ISS orbits ~15.5 times/day at 51.6 deg inclination.
      # Over 12 hours from a mid-latitude station, we should see several passes.
      refute Enum.empty?(passes)
    end

    test "matches the core pass oracle exactly", %{tle: tle} do
      start_time = ~U[2024-12-19 00:00:00Z]
      end_time = ~U[2024-12-19 12:00:00Z]

      assert {:ok, [pass]} = Sidereon.Passes.predict(tle, @london, start_time, end_time)
      [expected] = CoreGolden.load("defaults.json")["passes"]
      assert_pass(pass, expected)
    end

    test "min_elevation option filters out low passes", %{tle: tle} do
      start_time = ~U[2024-12-19 00:00:00Z]
      end_time = ~U[2024-12-19 12:00:00Z]

      {:ok, all_passes} =
        Sidereon.Passes.predict(tle, @london, start_time, end_time, min_elevation: 0.0)

      {:ok, high_passes} =
        Sidereon.Passes.predict(tle, @london, start_time, end_time, min_elevation: 30.0)

      assert length(high_passes) <= length(all_passes)

      for pass <- high_passes do
        assert pass.max_elevation >= 30.0
      end
    end

    test "min_elevation is a PEAK filter: excludes low-peak passes, leaves AOS/LOS on the horizon",
         %{tle: tle} do
      # 24-hour window yields ISS passes spanning a wide range of peak
      # elevations (~2 deg grazing up to ~87 deg overhead), so a 30 deg
      # threshold both keeps and drops passes.
      start_time = ~U[2024-12-19 00:00:00Z]
      end_time = ~U[2024-12-20 00:00:00Z]
      min_el = 30.0

      {:ok, all_passes} =
        Sidereon.Passes.predict(tle, @london, start_time, end_time, min_elevation: 0.0)

      {:ok, kept_passes} =
        Sidereon.Passes.predict(tle, @london, start_time, end_time, min_elevation: min_el)

      # There is at least one pass on each side of the threshold (the filter is
      # actually exercised, not a no-op or an empty result).
      assert Enum.any?(all_passes, &(&1.max_elevation < min_el))
      assert Enum.any?(all_passes, &(&1.max_elevation >= min_el))

      # The kept set is exactly the horizon passes whose PEAK clears the
      # threshold: low-peak passes are dropped, nothing else.
      expected_kept = Enum.filter(all_passes, &(&1.max_elevation >= min_el))
      assert length(kept_passes) == length(expected_kept)

      key = fn p -> DateTime.to_unix(p.max_elevation_time, :microsecond) end
      assert Enum.map(kept_passes, key) == Enum.map(expected_kept, key)

      # Critical: a nonzero :min_elevation must NOT move AOS/LOS to the threshold
      # crossing. Each kept pass keeps the SAME rise/set (and thus duration) it
      # had under min_elevation: 0.0, bit-for-bit, and its rise sits on the
      # 0-degree horizon, not on the 30-degree mask.
      by_key = Map.new(all_passes, &{key.(&1), &1})

      events = Map.new(CoreGolden.load("defaults.json")["day"], &{&1["peak"], &1})

      for kept <- kept_passes do
        event = Map.fetch!(events, key.(kept))
        assert_pass(kept, event)
        baseline = Map.fetch!(by_key, key.(kept))

        assert DateTime.to_unix(kept.rise, :microsecond) ==
                 DateTime.to_unix(baseline.rise, :microsecond)

        assert DateTime.to_unix(kept.set, :microsecond) ==
                 DateTime.to_unix(baseline.set, :microsecond)

        assert kept.duration_seconds == baseline.duration_seconds

        {:ok, aos} = Sidereon.look_angle(tle, kept.rise, @london)
        assert aos.elevation === CoreGolden.f(event["at_rise"])
        refute_in_delta aos.elevation, min_el, 1.0
      end
    end

    test "returns empty list for zero-length window", %{tle: tle} do
      t = ~U[2024-12-19 06:00:00Z]
      assert Sidereon.Passes.predict(tle, @london, t, t) == {:ok, []}
    end

    test "elements that SGP4 refuses are an error, not an empty list", %{tle: tle} do
      window = [@london, ~U[2024-12-19 00:00:00Z], ~U[2024-12-19 12:00:00Z]]

      refused = %{tle | epoch_jd: %{jd_whole: 9_000_000.0, jd_fraction: 0.0}}
      reason = {:invalid_input, :"element.epoch", :out_of_range}

      for search <- [:predict, :predict_exact, :predict_exact_with_validity] do
        assert apply(Sidereon.Passes, search, [refused | window]) == {:error, reason}
      end

      assert_raise ArgumentError, ~r/pass prediction failed/, fn ->
        apply(Sidereon.Passes, :predict!, [refused | window])
      end
    end

    test "elements that are out of range give the field and the reason", %{tle: tle} do
      window = [@london, ~U[2024-12-19 00:00:00Z], ~U[2024-12-19 12:00:00Z]]

      for {field, value, reason} <- [
            {:eccentricity, 1.2, "out of range"},
            {:mean_motion, 0.0, "not positive"},
            {:ephemeris_type, 4, "unsupported ephemeris type for SGP4"}
          ],
          search <- [:predict, :predict_exact, :predict_exact_with_validity] do
        assert apply(Sidereon.Passes, search, [Map.put(tle, field, value) | window]) ==
                 {:error, {:invalid_input, field, reason}}
      end
    end

    test "a satellite without a position fails the list of visible satellites", %{tle: tle} do
      {:ok, decayed} =
        TLE.parse(
          "1 28872U 05037B   05333.02012661  .25992681  00000-0  24476-3 0  1534",
          "2 28872  96.4736 157.9986 0303955 244.0492 110.6523 16.46015938 10708"
        )

      unusable = %{tle | epoch_jd: %{jd_whole: 9_000_000.0, jd_fraction: 0.0}}
      fleet = &Sidereon.Constellation.from_tles("fleet", &1)
      at = ~U[2024-12-19 06:00:00Z]
      all = [min_elevation: -90.0]
      list = &Sidereon.Constellation.visible_from(&1, @london, at, &2)
      detailed = &Sidereon.Constellation.visible_from_detailed(&1, @london, at, &2)

      assert {:ok, [first, second, third]} = detailed.(fleet.([tle, decayed, tle]), all)
      assert %{satellite_index: 1, value: nil, degraded: nil, error: {:sgp4, _code}} = second
      assert list.(fleet.([tle, decayed, tle]), all) == {:error, {:satellite, 1, second.error}}

      for {other, index} <- [{first, 0}, {third, 2}] do
        assert %{satellite_index: ^index, degraded: nil, error: nil} = other
        assert list.(fleet.([tle]), all) == {:ok, [other.value]}
      end

      # Elements that SGP4 refuses come before a satellite that decayed.
      refused = fleet.([tle, decayed, unusable])
      assert {:ok, [_, _, %{error: {:satellite_initialization, _} = reason}]} = detailed.(refused, all)
      assert list.(refused, all) == {:error, {:satellite, 2, reason}}

      # One below the elevation is neither visible nor an error.
      higher = [min_elevation: first.value.elevation + 0.1]
      assert {:ok, [%{value: nil, error: nil}]} = detailed.(fleet.([tle]), higher)
      assert list.(fleet.([tle]), higher) == {:ok, []}
    end

    test "an instant outside the UT1 table is refused unless the mode is stated", %{tle: tle} do
      station = %{latitude: 0.0, longitude: 0.0, altitude_m: 0.0}
      fleet = Sidereon.Constellation.from_tles("one", [tle])
      at = ~U[1961-01-01 00:00:00Z]
      search = &Sidereon.Constellation.visible_from_detailed(fleet, station, at, [min_elevation: -90.0] ++ &1)

      refused = {:error, {:ut1_outside_coverage, :before_coverage}}
      assert search.([]) == refused
      assert Sidereon.Constellation.visible_from(fleet, station, at) == refused
      assert {:ok, [%{degraded: degraded, value: value}]} = search.(validity: :permissive)
      assert value == nil or degraded == :before_coverage
      assert search.(validity: :sometimes) == {:error, {:invalid_option, :validity}}
    end

    test "a satellite that decayed before the window is an error, not an empty list", %{tle: tle} do
      {:ok, decayed} =
        TLE.parse(
          "1 28872U 05037B   05333.02012661  .25992681  00000-0  24476-3 0  1534",
          "2 28872  96.4736 157.9986 0303955 244.0492 110.6523 16.46015938 10708"
        )

      window = [@london, ~U[2005-12-05 00:00:00Z], ~U[2005-12-05 06:00:00Z]]

      for search <- [:predict, :predict_exact, :predict_exact_with_validity] do
        assert {:error, {:sgp4, code}} = apply(Sidereon.Passes, search, [decayed | window])
        assert code in 1..6
      end

      # The flat searches of a fleet name the satellite, and the detailed ones keep the others.
      unusable = %{tle | epoch_jd: %{jd_whole: 9_000_000.0, jd_fraction: 0.0}}
      fleet = Sidereon.Constellation.from_tles("three", [tle, decayed, tle])
      refused = Sidereon.Constellation.from_tles("refused", [tle, decayed, unusable])
      alone = Sidereon.Constellation.from_tles("one", [tle])
      window = [@london, ~U[2024-12-19 00:00:00Z], ~U[2024-12-19 12:00:00Z]]

      for {search, detailed} <- [passes: :passes_detailed, exact_passes: :exact_passes_detailed] do
        assert {:ok, [_ | _] = single} = apply(Sidereon.Constellation, search, [alone | window])
        assert {:ok, [first, second, third]} = apply(Sidereon.Constellation, detailed, [fleet | window])
        assert {:sgp4, _code} = second.error
        assert apply(Sidereon.Constellation, search, [fleet | window]) == {:error, {:satellite, 1, second.error}}

        for other <- [first, third] do
          assert other.error == nil
          assert other.value.passes == Enum.map(single, & &1.pass)
        end

        # Elements that SGP4 refuses come before a failed search.
        assert {:ok, outcomes} = apply(Sidereon.Constellation, detailed, [refused | window])
        assert {:satellite_initialization, _reason} = reason = List.last(outcomes).error
        assert apply(Sidereon.Constellation, search, [refused | window]) == {:error, {:satellite, 2, reason}}
      end
    end

    test "every search refuses a window that ends before it starts", %{tle: tle} do
      {earlier, later} = {~U[2024-12-19 00:00:00Z], ~U[2024-12-19 12:00:00Z]}
      refused = {:error, {:invalid_input, "end_time", "before start_time"}}

      for search <- [:predict, :predict_exact, :predict_exact_with_validity] do
        assert apply(Sidereon.Passes, search, [tle, @london, later, earlier]) == refused
        assert {:ok, _none} = apply(Sidereon.Passes, search, [tle, @london, later, later])
      end

      for fleet <- [Sidereon.Constellation.from_tles("one", [tle]), Sidereon.Constellation.from_tles("none", [])],
          search <- [:passes, :passes_detailed, :exact_passes, :exact_passes_detailed] do
        assert apply(Sidereon.Constellation, search, [fleet, @london, later, earlier]) == refused
        assert {:ok, _none} = apply(Sidereon.Constellation, search, [fleet, @london, later, later])
      end
    end

    test "refuses a search of more than 1.0e8 sampling steps", %{tle: tle} do
      start_time = ~U[2014-12-19 00:00:00Z]
      end_time = ~U[2024-12-19 00:00:00Z]
      window = [@london, start_time, end_time, [step_seconds: 1]]
      many = {:invalid_input, "coarse_step_seconds", "too many samples"}

      assert {:error, _} = apply(Sidereon.Passes, :predict, [tle | window])
      assert {:error, ^many} = apply(Sidereon.Passes, :predict_exact, [tle | window])

      fleet = Sidereon.Constellation.from_tles("one", [tle])

      for search <- [:passes, :exact_passes] do
        assert apply(Sidereon.Constellation, search, [fleet | window]) == {:error, {:satellite, 0, many}}
      end
    end

    test "refuses window endpoints outside years 0..9999", %{tle: tle} do
      in_range = ~U[2024-12-19 06:00:00Z]

      for outside <- [
            ~U[-0001-12-31 23:59:59Z],
            DateTime.new!(Date.new!(10_000, 1, 1), ~T[00:00:00])
          ] do
        assert Sidereon.Passes.predict(tle, @london, outside, in_range) ==
                 {:error, {:nif_error, "argument error"}}

        assert Sidereon.Passes.predict(tle, @london, in_range, outside) ==
                 {:error, {:nif_error, "argument error"}}
      end
    end

    test "passes are sorted by rise time", %{tle: tle} do
      start_time = ~U[2024-12-19 00:00:00Z]
      end_time = ~U[2024-12-20 00:00:00Z]

      {:ok, passes} = Sidereon.Passes.predict(tle, @london, start_time, end_time)

      rise_times = Enum.map(passes, & &1.rise)

      assert rise_times ==
               Enum.sort(rise_times, fn a, b -> DateTime.compare(a, b) != :gt end)
    end

    test "delegate from Sidereon module works", %{tle: tle} do
      start_time = ~U[2024-12-19 00:00:00Z]
      end_time = ~U[2024-12-19 06:00:00Z]

      {:ok, passes} = Sidereon.predict_passes(tle, @london, start_time, end_time)
      assert is_list(passes)
    end

    test "returns TLE marshal errors instead of empty passes", %{tle: tle} do
      start_time = ~U[2024-12-19 00:00:00Z]
      end_time = ~U[2024-12-19 06:00:00Z]

      assert {:error, {:missing_field, :mean_motion}} =
               tle
               |> Map.put(:mean_motion, nil)
               |> Sidereon.Passes.predict(@london, start_time, end_time)
    end

    test "returns errors for invalid station fields", %{tle: tle} do
      start_time = ~U[2024-12-19 00:00:00Z]
      end_time = ~U[2024-12-19 06:00:00Z]

      assert {:error, {:missing_field, :altitude_m}} =
               Sidereon.Passes.predict(
                 tle,
                 Map.delete(@london, :altitude_m),
                 start_time,
                 end_time
               )

      assert {:error, {:invalid_field, :latitude, "51.5"}} =
               Sidereon.Passes.predict(
                 tle,
                 Map.put(@london, :latitude, "51.5"),
                 start_time,
                 end_time
               )
    end

    test "returns errors for invalid options", %{tle: tle} do
      start_time = ~U[2024-12-19 00:00:00Z]
      end_time = ~U[2024-12-19 06:00:00Z]

      assert {:error, {:invalid_option, :step_seconds}} =
               Sidereon.Passes.predict(tle, @london, start_time, end_time, step_seconds: 0)

      assert {:error, {:invalid_option, :min_elevation}} =
               Sidereon.Passes.predict(tle, @london, start_time, end_time, min_elevation: "30")

      assert {:error, {:invalid_option, :unexpected}} =
               Sidereon.Passes.predict(tle, @london, start_time, end_time, unexpected: true)
    end

    test "predict!/5 raises on error", %{tle: tle} do
      assert_raise ArgumentError, ~r/pass prediction failed/, fn ->
        Sidereon.Passes.predict!(
          tle,
          @london,
          ~U[2024-12-19 00:00:00Z],
          ~U[2024-12-19 12:00:00Z],
          step_seconds: 0
        )
      end
    end
  end

  describe "opsmode is honored (regression)" do
    # ISS TLE specified by the task (epoch 2018-07-03). The ISS is a near-Earth
    # satellite, so the deep-space periodics never run and AFSPC vs Improved are
    # bit-identical in correct SGP4: opsmode only changes results through the
    # deep-space `dpper` negative-node branch. We therefore prove the
    # passes<->look_angle *consistency* with the ISS, and prove the AFSPC-vs-
    # Improved *difference* with a deep-space object (below), where opsmode
    # genuinely matters.
    @iss_2018_l1 "1 25544U 98067A   18184.80969102  .00001614  00000-0  31745-4 0  9993"
    @iss_2018_l2 "2 25544  51.6414 295.8524 0003435 262.6267 204.2868 15.54005638121106"

    # Deep-space object 23599 (period > 225 min). Its node goes negative within a
    # day of epoch, so the AFSPC-only branch in the core periodics fires and the
    # propagation, and thus look angle and passes, differs by opsmode.
    @ds_l1 "1 23599U 95029B   06171.76535463  .00085586  12891-6  12956-2 0  2905"
    @ds_l2 "2 23599   6.9327   0.2849 5782022 274.4436  25.2425  4.47796565123555"

    @equator %{latitude: 0.0, longitude: 0.0, altitude_m: 0.0}

    test "passes reject an invalid :opsmode" do
      {:ok, tle} = TLE.parse(@iss_2018_l1, @iss_2018_l2)

      assert {:error, {:invalid_option, :opsmode}} =
               Sidereon.Passes.predict(
                 tle,
                 @london,
                 ~U[2018-07-03 00:00:00Z],
                 ~U[2018-07-03 12:00:00Z],
                 opsmode: :bogus
               )
    end

    test "look_angle rejects an invalid :opsmode" do
      {:ok, tle} = TLE.parse(@iss_2018_l1, @iss_2018_l2)

      assert {:error, {:invalid_option, {:opsmode, :bogus}}} =
               Sidereon.look_angle(tle, ~U[2018-07-03 06:00:00Z], @london, opsmode: :bogus)
    end

    test "deep-space look_angle differs between :improved and :afspc" do
      {:ok, tle} = TLE.parse(@ds_l1, @ds_l2)
      # 12 hours past epoch, where the deep-space periodics have diverged.
      datetime = DateTime.add(tle.epoch, 720 * 60, :second)

      {:ok, afspc} = Sidereon.look_angle(tle, datetime, @equator, opsmode: :afspc)
      {:ok, improved} = Sidereon.look_angle(tle, datetime, @equator, opsmode: :improved)

      refute afspc == improved
      assert afspc.elevation != improved.elevation
      # A real, opsmode-sized difference (sub-degree but well above float noise).
      assert_in_delta afspc.elevation, improved.elevation, 0.01
      refute_in_delta afspc.elevation, improved.elevation, 1.0e-9
    end

    test "deep-space passes differ between :improved and :afspc" do
      {:ok, tle} = TLE.parse(@ds_l1, @ds_l2)
      start_time = ~U[2006-06-21 00:00:00Z]
      end_time = ~U[2006-06-22 00:00:00Z]

      {:ok, afspc} = Sidereon.Passes.predict(tle, @equator, start_time, end_time, opsmode: :afspc)

      {:ok, improved} =
        Sidereon.Passes.predict(tle, @equator, start_time, end_time, opsmode: :improved)

      expected = CoreGolden.load("defaults.json")["deep_space"]

      for {mode, passes} <- [{"afspc", afspc}, {"improved", improved}] do
        assert length(passes) == length(expected[mode])
        for {pass, event} <- Enum.zip(passes, expected[mode]), do: assert_pass(pass, event)
      end

      # Both crossings fall in the same half-second search interval.
      assert hd(afspc).rise == hd(improved).rise
      assert hd(afspc).max_elevation != hd(improved).max_elevation
    end

    test "a call without :opsmode runs the engine's default, :improved" do
      assert Sidereon.NIF.sgp4_default_opsmode() == :improved
      {:ok, tle} = TLE.parse(@ds_l1, @ds_l2)
      datetime = DateTime.add(tle.epoch, 720 * 60, :second)
      start_time = ~U[2006-06-21 00:00:00Z]
      end_time = ~U[2006-06-22 00:00:00Z]

      calls = [
        look_angle: &Sidereon.look_angle(tle, datetime, @equator, &1),
        ground_track: &Sidereon.ground_track(tle, [datetime], &1),
        predict: &Sidereon.Passes.predict(tle, @equator, start_time, end_time, &1),
        predict_exact: &Sidereon.Passes.predict_exact(tle, @equator, start_time, end_time, &1),
        propagate_batch: &SGP4.propagate_batch([tle], [720.0], &1),
        decay_latch: &SGP4.propagate_with_decay_latch(tle, [720.0], &1),
        arcs:
          &Sidereon.Constellation.look_angle_arcs(%Sidereon.Constellation{satellites: [tle]}, @equator, [datetime], &1),
        tracks: &Sidereon.Constellation.ground_tracks(%Sidereon.Constellation{satellites: [tle]}, [datetime], &1)
      ]

      for {name, call} <- calls do
        assert {:ok, _} = call.([])
        assert {name, call.([])} == {name, call.(opsmode: :improved)}
        refute {name, call.([])} == {name, call.(opsmode: :afspc)}
      end

      # propagate/2 and the coverage grid take no mode and run the default too.
      {:ok, [{:ok, [state]}]} = SGP4.propagate_batch([tle], [720.0])
      {:ok, at_datetime} = SGP4.propagate(tle, datetime)
      {:ok, [{:ok, [afspc]}]} = SGP4.propagate_batch([tle], [720.0], opsmode: :afspc)

      distance = fn a, b ->
        a.position
        |> Tuple.to_list()
        |> Enum.zip(Tuple.to_list(b.position))
        |> Enum.map(fn {x, y} -> abs(x - y) end)
        |> Enum.max()
      end

      assert distance.(state, at_datetime) < distance.(state, afspc) / 100

      {:ok, look} = Sidereon.look_angle(tle, datetime, @equator)
      [[{:ok, {_azimuth, elevation, _range}}]] = Sidereon.Coverage.look_angles([tle], [@equator], datetime)
      assert elevation == look.elevation
    end

    test "near-Earth ISS is opsmode-invariant (correct SGP4: no deep-space path)" do
      {:ok, tle} = TLE.parse(@iss_2018_l1, @iss_2018_l2)
      datetime = ~U[2018-07-03 06:00:00Z]

      assert Sidereon.look_angle(tle, datetime, @london, opsmode: :afspc) ==
               Sidereon.look_angle(tle, datetime, @london, opsmode: :improved)

      start_time = ~U[2018-07-03 00:00:00Z]
      end_time = ~U[2018-07-03 12:00:00Z]

      assert Sidereon.Passes.predict(tle, @london, start_time, end_time, opsmode: :afspc) ==
               Sidereon.Passes.predict(tle, @london, start_time, end_time, opsmode: :improved)
    end

    test "an improved satellite's passes are consistent with its improved look_angle" do
      {:ok, tle} = TLE.parse(@iss_2018_l1, @iss_2018_l2)
      start_time = ~U[2018-07-03 00:00:00Z]
      end_time = ~U[2018-07-03 12:00:00Z]

      {:ok, passes} =
        Sidereon.Passes.predict(tle, @london, start_time, end_time, opsmode: :improved)

      expected = CoreGolden.load("defaults.json")["improved"]
      assert length(passes) == length(expected)

      for {pass, event} <- Enum.zip(passes, expected) do
        assert_pass(pass, event)

        # The search evaluates the peak before its time is stored in microseconds.
        {:ok, peak} = Sidereon.look_angle(tle, pass.max_elevation_time, @london, opsmode: :improved)
        assert peak.elevation === CoreGolden.f(event["at_peak"])
        {:ok, aos} = Sidereon.look_angle(tle, pass.rise, @london, opsmode: :improved)
        assert aos.elevation === CoreGolden.f(event["at_rise"])
      end
    end
  end
end

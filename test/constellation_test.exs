defmodule Sidereon.ConstellationTest do
  use ExUnit.Case

  alias Sidereon.Format.TLE
  alias Sidereon.Test.CoreGolden

  @fixtures_dir Path.join(__DIR__, "fixtures/celestrak")

  setup do
    body = File.read!(Path.join(@fixtures_dir, "stations.tle"))

    tles =
      body
      |> String.trim()
      |> String.split("\n")
      |> Enum.map(&String.trim/1)
      |> Enum.reject(&(&1 == ""))
      |> Enum.chunk_every(2, 1, :discard)
      |> Enum.reduce([], fn
        ["1 " <> _ = l1, "2 " <> _ = l2], acc ->
          case TLE.parse(l1, l2) do
            {:ok, tle} -> [tle | acc]
            _ -> acc
          end

        _, acc ->
          acc
      end)
      |> Enum.reverse()

    constellation = Sidereon.Constellation.from_tles("stations", tles)
    %{constellation: constellation, epoch: hd(tles).epoch}
  end

  test "from_tles creates constellation", %{constellation: c} do
    assert c.name == "stations"
    assert c.count > 10
  end

  test "detailed fleet outcomes retain typed failures at their satellite indices", %{
    constellation: c,
    epoch: dt
  } do
    c = %{c | satellites: Enum.take(c.satellites, 2), count: 2}
    bad_station = %{latitude: 91.0, longitude: -75.0, altitude_m: 0.0}

    assert Sidereon.Constellation.look_angle_arcs(c, bad_station, [dt]) ==
             {:error, {:invalid_input, "ground_station.latitude_deg", "out of range"}}

    assert {:ok, angle_outcomes} =
             Sidereon.Constellation.look_angle_arcs_detailed(c, bad_station, [dt])

    assert Enum.map(angle_outcomes, & &1.satellite_index) == [0, 1]
    assert Enum.all?(angle_outcomes, &is_nil(&1.value))
    assert Enum.all?(angle_outcomes, &(&1.error == {:invalid_input, "ground_station.latitude_deg", "out of range"}))

    outside_ut1 = DateTime.from_unix!(-2_208_988_800, :second)

    assert Sidereon.Constellation.ground_tracks(c, [outside_ut1]) ==
             {:error, {:satellite, 0, {:frame_transform, {:ut1_outside_coverage, :before_coverage}}}}

    assert {:ok, track_outcomes} =
             Sidereon.Constellation.ground_tracks_detailed(c, [outside_ut1])

    assert Enum.map(track_outcomes, & &1.satellite_index) == [0, 1]
    assert Enum.all?(track_outcomes, &is_nil(&1.value))
    assert Enum.all?(track_outcomes, &(&1.error == {:frame_transform, {:ut1_outside_coverage, :before_coverage}}))

    assert {:error, {:invalid_input, "ground_station.latitude_deg", _reason}} =
             Sidereon.Constellation.passes(c, bad_station, dt, DateTime.add(dt, 3600, :second))

    assert {:ok, pass_outcomes} =
             Sidereon.Constellation.passes_detailed(c, bad_station, dt, DateTime.add(dt, 3600, :second))

    assert Enum.map(pass_outcomes, & &1.satellite_index) == [0, 1]
    assert Enum.all?(pass_outcomes, &is_nil(&1.value))
    assert Enum.all?(pass_outcomes, &(&1.error == {:invalid_input, "ground_station.latitude_deg", "out of range"}))
  end

  test "fleet detail keeps a failed second SGP4 initialization even for empty arcs", %{constellation: c} do
    [first, second | _] = c.satellites
    valid_fleet = %{c | satellites: [first, second], count: 2}
    station = %{latitude: 40.0, longitude: -75.0, altitude_m: 0.0}

    assert {:ok, empty_outcomes} =
             Sidereon.Constellation.look_angle_arcs_detailed(valid_fleet, station, [])

    assert Enum.map(empty_outcomes, & &1.satellite_index) == [0, 1]
    assert Enum.all?(empty_outcomes, &(&1.error == nil and &1.value == []))

    # This split epoch passes wrapper element validation and reaches the core,
    # whose SGP4 epoch validator rejects totals above 5,000,000 during init.
    invalid_second = %{second | epoch_jd: %{jd_whole: 9_000_000.0, jd_fraction: 0.0}}
    c = %{c | satellites: [first, invalid_second], count: 2}

    assert {:ok, outcomes} = Sidereon.Constellation.look_angle_arcs_detailed(c, station, [])
    assert Enum.map(outcomes, & &1.satellite_index) == [0, 1]
    assert is_nil(Enum.at(outcomes, 0).error)
    assert is_nil(Enum.at(outcomes, 1).value)

    assert Enum.at(outcomes, 1).error ==
             {:init, {:invalid_input, :"element.epoch", :out_of_range}}
  end

  test "a satellite with elements out of range fails alone in the detailed arcs and tracks", %{constellation: c} do
    [first, second | _] = c.satellites
    invalid_second = %{second | eccentricity: 1.2}
    c = %{c | satellites: [first, invalid_second], count: 2}
    station = %{latitude: 40.0, longitude: -75.0, altitude_m: 0.0}

    reason = {:invalid_input, :eccentricity, "out of range"}

    expected = [
      %{satellite_index: 0, value: [], error: nil, degraded: nil},
      %{satellite_index: 1, value: nil, error: reason, degraded: nil}
    ]

    assert Sidereon.Constellation.look_angle_arcs_detailed(c, station, []) == {:ok, expected}
    assert Sidereon.Constellation.ground_tracks_detailed(c, []) == {:ok, expected}
    assert Sidereon.Constellation.look_angle_arcs(c, station, []) == {:error, {:satellite, 1, reason}}
    assert Sidereon.Constellation.ground_tracks(c, []) == {:error, {:satellite, 1, reason}}
  end

  test "an incomplete satellite fails alone in the detailed functions", %{constellation: c, epoch: dt} do
    [first, second, third | _] = c.satellites
    c = %{c | satellites: [first, %{second | mean_motion: nil}, third], count: 3}
    station = %{latitude: 40.0, longitude: -75.0, altitude_m: 0.0}
    reason = {:missing_field, :mean_motion}

    assert {:ok, arcs} = Sidereon.Constellation.look_angle_arcs_detailed(c, station, [dt])
    assert {:ok, tracks} = Sidereon.Constellation.ground_tracks_detailed(c, [dt])
    assert {:ok, visible} = Sidereon.Constellation.visible_from_detailed(c, station, dt)

    for outcomes <- [arcs, tracks, visible] do
      assert [%{error: nil}, %{error: ^reason}, %{error: nil}] = outcomes
    end
  end

  test "the relaxed rule gives the tracks outside the table of UT1 and names the side" do
    {:ok, navstar} =
      Sidereon.parse_tle(
        "1 24876U 97035A   26167.20443871 -.00000012  00000+0  00000+0 0  9994",
        "2 24876  55.9944  98.6138 0102442  56.9091 304.0464  2.00563771211931"
      )

    c = Sidereon.Constellation.from_tles("gps", [navstar])
    outside_ut1 = ~U[2045-01-01 00:00:00Z]

    assert {:ok, [%{degraded: nil, value: nil, error: {:frame_transform, {:ut1_outside_coverage, :after_coverage}}}]} =
             Sidereon.Constellation.ground_tracks_detailed(c, [outside_ut1])

    assert {:ok, [%{degraded: :after_coverage, error: nil, value: [%Sidereon.Geodetic{}]}]} =
             Sidereon.Constellation.ground_tracks_detailed(c, [outside_ut1], validity: :permissive)

    assert Sidereon.Constellation.ground_tracks_detailed(c, [outside_ut1], validity: :lenient) ==
             {:error, {:invalid_option, :validity}}
  end

  test "a satellite with elements out of range fails alone in the detailed pass searches", %{
    constellation: c,
    epoch: dt
  } do
    [first, second, third | _] = c.satellites
    c = %{c | satellites: [first, %{second | eccentricity: 1.2}, third], count: 3}
    window = [%{latitude: 40.0, longitude: -75.0, altitude_m: 0.0}, dt, DateTime.add(dt, 3600, :second)]

    for {search, detailed, opts} <- [
          {:passes, :passes_detailed, []},
          {:exact_passes, :exact_passes_detailed, [parallel: true]},
          {:exact_passes, :exact_passes_detailed, [parallel: false]}
        ] do
      assert apply(Sidereon.Constellation, search, [c | window] ++ [opts]) ==
               {:error, {:satellite, 1, {:invalid_input, :eccentricity, "out of range"}}}

      assert {:ok, outcomes} = apply(Sidereon.Constellation, detailed, [c | window] ++ [opts])
      assert Enum.map(outcomes, & &1.error) == [nil, {:invalid_input, :eccentricity, "out of range"}, nil]
      assert Enum.map(outcomes, &is_nil(&1.value)) == [false, true, false]
    end
  end

  test "propagate_all propagates all satellites", %{constellation: c, epoch: dt} do
    results = Sidereon.Constellation.propagate_all(c, dt)
    assert length(results) == c.count

    ok_count = Enum.count(results, fn {_, r} -> match?({:ok, _}, r) end)
    assert ok_count == c.count

    # All positions should be in valid orbit range
    for {_id, {:ok, teme}} <- results do
      {x, y, z} = teme.position
      radius = :math.sqrt(x * x + y * y + z * z)
      assert radius > 6300 and radius < 50_000
    end
  end

  test "propagate_all returns per-satellite errors for invalid elements", %{
    constellation: c,
    epoch: dt
  } do
    bad_tle = hd(c.satellites) |> Map.put(:mean_motion, nil)
    constellation = %{c | satellites: [bad_tle], count: 1}

    assert [
             {bad_tle.catalog_number, {:error, {:missing_field, :mean_motion}}}
           ] == Sidereon.Constellation.propagate_all(constellation, dt)
  end

  test "propagate_all gives the refused time for every satellite", %{constellation: c} do
    tle = hd(c.satellites)
    catalog_number = tle.catalog_number
    constellation = %{c | satellites: [tle], count: 1}

    assert Sidereon.Constellation.propagate_all(constellation, :bad_datetime) ==
             [{catalog_number, {:error, {:invalid_field, :datetime, :bad_datetime}}}]
  end

  test "visible_from returns core-sorted visible rows", %{constellation: c, epoch: dt} do
    # The core's own visibility of the same ten satellites from the same station
    # at the same instant (test/generators/core_goldens).
    golden = CoreGolden.load("constellation_visibility.json")
    assert DateTime.from_iso8601(golden["instant"]) == {:ok, dt, 0}

    constellation = %{c | satellites: Enum.take(c.satellites, 10), count: 10}
    station = %{latitude: 51.5074, longitude: -0.1278, altitude_m: 11.0}

    {:ok, visible} =
      Sidereon.Constellation.visible_from(constellation, station, dt, min_elevation: golden["min_elevation_deg"])

    assert Enum.map(visible, & &1.catalog_number) == Enum.map(golden["visible"], & &1["catalog_number"])

    # The binding hands the core the same element sets, instant and station,
    # and the core's results are bit-identical across x86_64 and arm64, so every
    # row is the core's own, bit for bit.
    for {row, expected} <- Enum.zip(visible, golden["visible"]) do
      assert row.elevation == CoreGolden.f(expected["elevation_deg"])
      assert row.azimuth == CoreGolden.f(expected["azimuth_deg"])
      assert row.range_km == CoreGolden.f(expected["range_km"])
      assert Tuple.to_list(row.position) == CoreGolden.f(expected["position_km"])
    end
  end

  test "visible_from returns invalid satellite errors before calling the NIF", %{
    constellation: c,
    epoch: dt
  } do
    bad_tle = hd(c.satellites) |> Map.put(:mean_motion, nil)
    constellation = %{c | satellites: [bad_tle], count: 1}
    station = %{latitude: 51.5074, longitude: -0.1278, altitude_m: 11.0}

    assert {:error, {:satellite, 0, {:missing_field, :mean_motion}}} =
             Sidereon.Constellation.visible_from(
               constellation,
               station,
               dt,
               min_elevation: -50.0
             )
  end

  describe "look_angle_arcs/4" do
    test "returns fleet-ordered arcs, bit-identical to per-satellite look angles", %{
      constellation: c,
      epoch: dt
    } do
      constellation = %{c | satellites: Enum.take(c.satellites, 5), count: 5}
      station = %{latitude: 51.5074, longitude: -0.1278, altitude_m: 11.0}
      times = for s <- 0..600//120, do: DateTime.add(dt, s, :second)

      {:ok, arcs} = Sidereon.Constellation.look_angle_arcs(constellation, station, times)

      # One arc per satellite, fleet order; one look angle per datetime.
      assert length(arcs) == 5
      assert Enum.all?(arcs, &(length(&1) == length(times)))

      # Each satellite's batched arc equals the per-satellite look angle at each
      # epoch, sample for sample (same core kernel -> bit-exact).
      for {tle, arc} <- Enum.zip(constellation.satellites, arcs) do
        for {datetime, look} <- Enum.zip(times, arc) do
          {:ok, single} = Sidereon.look_angle(tle, datetime, station, opsmode: :afspc)
          assert look == single
        end
      end
    end

    test "rejects a non-DateTime grid entry", %{constellation: c} do
      station = %{latitude: 51.5074, longitude: -0.1278, altitude_m: 11.0}

      assert {:error, {:invalid_field, :datetimes, :nope}} =
               Sidereon.Constellation.look_angle_arcs(c, station, [:nope])
    end

    test "rejects an invalid opsmode", %{constellation: c, epoch: dt} do
      station = %{latitude: 51.5074, longitude: -0.1278, altitude_m: 11.0}

      assert {:error, {:invalid_option, {:opsmode, :bogus}}} =
               Sidereon.Constellation.look_angle_arcs(c, station, [dt], opsmode: :bogus)
    end
  end

  describe "ground_tracks/3" do
    test "returns fleet-ordered tracks, bit-identical to per-satellite ground tracks", %{
      constellation: c,
      epoch: dt
    } do
      constellation = %{c | satellites: Enum.take(c.satellites, 5), count: 5}
      times = for s <- 0..600//120, do: DateTime.add(dt, s, :second)

      {:ok, tracks} = Sidereon.Constellation.ground_tracks(constellation, times)

      assert length(tracks) == 5
      assert Enum.all?(tracks, &(length(&1) == length(times)))

      for {tle, track} <- Enum.zip(constellation.satellites, tracks) do
        {:ok, single} = Sidereon.ground_track(tle, times, opsmode: :afspc)
        assert track == single
      end
    end

    test "honors the opsmode option", %{constellation: c, epoch: dt} do
      constellation = %{c | satellites: Enum.take(c.satellites, 1), count: 1}
      times = for s <- 0..120//60, do: DateTime.add(dt, s, :second)
      tle = hd(constellation.satellites)

      {:ok, [improved_track]} =
        Sidereon.Constellation.ground_tracks(constellation, times, opsmode: :improved)

      {:ok, single} = Sidereon.ground_track(tle, times, opsmode: :improved)
      assert improved_track == single
    end

    test "ground_tracks_detailed matches per-satellite ground_track and preserves init errors", %{
      constellation: c,
      epoch: dt
    } do
      [first, second | _] = c.satellites
      invalid_second = %{second | epoch_jd: %{jd_whole: 9_000_000.0, jd_fraction: 0.0}}
      fleet = %{c | satellites: [first, invalid_second], count: 2}
      times = for s <- 0..240//120, do: DateTime.add(dt, s, :second)

      assert {:ok, [first_outcome, second_outcome]} =
               Sidereon.Constellation.ground_tracks_detailed(fleet, times)

      assert {:ok, single} = Sidereon.ground_track(first, times, opsmode: :afspc)
      assert first_outcome == %{satellite_index: 0, value: single, error: nil, degraded: nil}

      assert second_outcome == %{
               satellite_index: 1,
               value: nil,
               error: {:init, {:invalid_input, :"element.epoch", :out_of_range}},
               degraded: nil
             }

      assert Sidereon.Constellation.ground_tracks(fleet, times) ==
               {:error, {:satellite, 1, {:init, {:invalid_input, :"element.epoch", :out_of_range}}}}
    end

    test "ground_tracks and look_angle_arcs refuse datetimes outside years 0..9999", %{
      constellation: c
    } do
      c = %{c | satellites: Enum.take(c.satellites, 2), count: 2}
      station = %{latitude: 51.5074, longitude: -0.1278, altitude_m: 11.0}

      for outside <- [
            ~U[-0001-12-31 23:59:59Z],
            DateTime.new!(Date.new!(10_000, 1, 1), ~T[00:00:00])
          ] do
        assert Sidereon.Constellation.ground_tracks(c, [outside]) ==
                 {:error, {:nif_error, "argument error"}}

        assert Sidereon.Constellation.look_angle_arcs(c, station, [outside]) ==
                 {:error, {:nif_error, "argument error"}}
      end
    end
  end

  describe "passes/5" do
    test "tags each pass with its fleet index and catalog number, parity with predict/5", %{
      constellation: c,
      epoch: dt
    } do
      constellation = %{c | satellites: Enum.take(c.satellites, 5), count: 5}
      station = %{latitude: 51.5074, longitude: -0.1278, altitude_m: 11.0}
      start_dt = dt
      end_dt = DateTime.add(dt, 86_400, :second)

      {:ok, passes} =
        Sidereon.Constellation.passes(constellation, station, start_dt, end_dt,
          min_elevation: 5.0,
          step_seconds: 60
        )

      # At least one LEO satellite passes over London within a day.
      assert passes != []

      # Indices stay inside the fleet and each row carries the matching catalog.
      for entry <- passes do
        assert entry.satellite_index in 0..4
        sat = Enum.at(constellation.satellites, entry.satellite_index)
        assert entry.catalog_number == sat.catalog_number
        assert %Sidereon.Pass{} = entry.pass
      end

      # Per satellite, the constellation passes equal the single-satellite
      # predictor over the same window/options (same core finder -> identical).
      for {tle, index} <- Enum.with_index(constellation.satellites) do
        {:ok, expected} =
          Sidereon.Passes.predict(tle, station, start_dt, end_dt,
            min_elevation: 5.0,
            step_seconds: 60,
            opsmode: :afspc
          )

        got =
          passes
          |> Enum.filter(&(&1.satellite_index == index))
          |> Enum.map(& &1.pass)

        assert got == expected
      end
    end

    test "rejects an invalid option", %{constellation: c, epoch: dt} do
      station = %{latitude: 51.5074, longitude: -0.1278, altitude_m: 11.0}
      end_dt = DateTime.add(dt, 3600, :second)

      assert {:error, {:invalid_option, :nonsense}} =
               Sidereon.Constellation.passes(c, station, dt, end_dt, nonsense: 1)
    end

    test "rejects a non-DateTime window bound", %{constellation: c, epoch: dt} do
      station = %{latitude: 51.5074, longitude: -0.1278, altitude_m: 11.0}

      assert {:error, {:invalid_field, :end_dt, :later}} =
               Sidereon.Constellation.passes(c, station, dt, :later)
    end
  end
end

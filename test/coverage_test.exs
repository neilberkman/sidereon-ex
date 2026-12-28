defmodule Sidereon.CoverageTest do
  use ExUnit.Case, async: true

  alias Sidereon.Coverage
  alias Sidereon.Format.TLE

  @iss_line1 "1 25544U 98067A   24001.50000000  .00016717  00000-0  10270-3 0  9009"
  @iss_line2 "2 25544  51.6400 208.8657 0002644 250.3037 109.7782 15.49560812999990"

  setup_all do
    {:ok, tle} = TLE.parse(@iss_line1, @iss_line2)
    {:ok, tle: tle}
  end

  test "look angle grid delegates to the native core", %{tle: tle} do
    stations = [
      %{latitude: 51.5, longitude: -0.1, altitude_m: 11.0},
      {40.7, -74.0, 10.0}
    ]

    datetime = ~U[2024-01-01 12:00:00Z]

    look = Coverage.look_angles([tle], stations, datetime)

    assert length(look) == 1
    assert length(hd(look)) == length(stations)

    look
    |> hd()
    |> Enum.each(fn
      {:ok, {azimuth_deg, elevation_deg, range_km}} ->
        assert is_float(azimuth_deg)
        assert is_float(elevation_deg)
        assert is_float(range_km)

      :error ->
        assert true
    end)
  end

  test "detailed cells retain indexed invalid station diagnostics", %{tle: tle} do
    stations = [{51.5, -0.1, 11.0}, {91.0, 0.0, 0.0}]
    datetime = ~U[2024-01-01 12:00:00Z]

    rows = Coverage.look_angles_detailed([tle], stations, datetime)
    assert length(rows) == 1
    assert length(hd(rows)) == 2
    assert {:error, {:invalid_input, "ground_station.latitude_deg", "out of range"}} = Enum.at(hd(rows), 1)
  end

  test "detailed cells retain the strict UT1 refusal", %{tle: tle} do
    rows = Coverage.look_angles_detailed([tle], [{51.5, -0.1, 11.0}], ~U[1900-01-01 00:00:00Z])
    assert [[{:error, {:frame_transform, {:ut1_outside_coverage, :before_coverage}}}]] = rows
  end

  @navstar_line1 "1 24876U 97035A   26167.20443871 -.00000012  00000+0  00000+0 0  9994"
  @navstar_line2 "2 24876  55.9944  98.6138 0102442  56.9091 304.0464  2.00563771211931"

  test "look_angles_with_validity names the side outside the table of UT1" do
    {:ok, tle} = TLE.parse(@navstar_line1, @navstar_line2)
    stations = [{51.5, -0.1, 11.0}]
    inside = ~U[2024-01-01 12:00:00Z]
    outside = ~U[2045-01-01 00:00:00Z]

    assert Coverage.look_angles_with_validity([tle], stations, inside) ==
             {:ok, %{look_angles: Coverage.look_angles_detailed([tle], stations, inside), degraded: nil}}

    assert {:ok, %{look_angles: [[{:error, _reason}]], degraded: nil}} =
             Coverage.look_angles_with_validity([tle], stations, outside)

    assert {:ok, %{look_angles: [[{:ok, _look}]], degraded: :after_coverage}} =
             Coverage.look_angles_with_validity([tle], stations, outside, validity: :permissive)
  end

  test "look_angles refuses datetimes outside years 0..9999", %{tle: tle} do
    stations = [{51.5, -0.1, 11.0}]

    for outside <- [
          ~U[-0001-12-31 23:59:59Z],
          DateTime.new!(Date.new!(10_000, 1, 1), ~T[00:00:00])
        ] do
      assert_raise ArgumentError, "argument error", fn ->
        Coverage.look_angles([tle], stations, outside)
      end
    end
  end

  test "invalid satellite initialization preserves detailed row and refuses legacy grid", %{tle: tle} do
    invalid = %{tle | epoch_jd: %{jd_whole: 1.0e99, jd_fraction: 0.0}}
    stations = [{51.5, -0.1, 11.0}, {40.7, -74.0, 10.0}]
    datetime = ~U[2024-01-01 12:00:00Z]

    rows = Coverage.look_angles_detailed([tle, invalid], stations, datetime)
    assert length(rows) == 2
    assert length(Enum.at(rows, 1)) == length(stations)

    assert Enum.all?(Enum.at(rows, 1), fn
             {:error, {:init, {:invalid_input, :"element.epoch", :out_of_range}}} -> true
             _ -> false
           end)

    error = assert_raise ErlangError, fn -> Coverage.look_angles([tle, invalid], stations, datetime) end
    assert error.original == {:invalid_input, :"element.epoch", :out_of_range}
  end

  test "failed initialization with no stations remains observable", %{tle: tle} do
    invalid = %{tle | epoch_jd: %{jd_whole: 1.0e99, jd_fraction: 0.0}}

    error =
      assert_raise ErlangError, fn ->
        Coverage.look_angles_detailed([tle, invalid], [], ~U[2024-01-01 12:00:00Z])
      end

    assert error.original == {:satellite_initialization, 1, {:invalid_input, :"element.epoch", :out_of_range}}
  end

  test "checked mask and counts use inclusive elevations and reject ragged counts" do
    grid = [
      [{:ok, {10.0, 5.0, 100.0}}, {:ok, {15.0, -3.0, 150.0}}],
      [{:ok, {20.0, 4.0, 200.0}}, {:ok, {30.0, 6.0, 300.0}}]
    ]

    assert {:ok, [[true, false], [false, true]]} = Sidereon.Coverage.try_visible_mask(grid, 5.0)
    assert {:ok, [1, 1]} = Sidereon.Coverage.try_access_counts(grid, 5.0)

    assert {:error, {:invalid_input, "grid", "rows must have equal length"}} =
             Sidereon.Coverage.try_access_counts([hd(grid), []], 5.0)

    assert {:ok, [[true, false], []]} = Sidereon.Coverage.try_visible_mask([hd(grid), []], 5.0)
  end

  test "a cell without a look angle fails the mask and the counts" do
    refused = {:error, {:init, {:sgp4, 6}}}
    seen = {:ok, {10.0, 5.0, 100.0}}

    for call <- [&Sidereon.Coverage.try_visible_mask/2, &Sidereon.Coverage.try_access_counts/2] do
      assert {:error, {:invalid_input, "cell", "input cell is an error"}} = call.([[seen, :error]], 0.0)
      assert call.([[seen], [refused]], 0.0) == refused
    end
  end

  test "station coverage keeps the satellites beside one that fails" do
    refused = {:error, {:init, {:sgp4, 6}}}
    low = {:ok, {15.0, -3.0, 150.0}}
    seen = {:ok, {10.0, 5.0, 100.0}}
    high = {:ok, {30.0, 60.0, 300.0}}

    assert Coverage.station_coverage([[seen, low, :error], [high, refused, refused]], 5.0) ==
             {:ok,
              [
                %{visible: 2, max_elevation_deg: 60.0, failed: []},
                %{visible: 0, max_elevation_deg: -3.0, failed: [{1, {:init, {:sgp4, 6}}}]},
                %{visible: 0, max_elevation_deg: nil, failed: [{0, nil}, {1, {:init, {:sgp4, 6}}}]}
              ]}

    assert Coverage.station_coverage([], 5.0) == {:ok, []}

    assert {:error, {:invalid_input, "grid", "rows must have equal length"}} =
             Coverage.station_coverage([[seen, low], []], 5.0)
  end
end

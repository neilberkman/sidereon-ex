defmodule Sidereon.PublicTidesBodiesTest do
  use ExUnit.Case, async: true

  alias Sidereon.Tides.OceanLoading
  alias Sidereon.Tides.StationDisplacement
  alias Sidereon.Tides.StationTideConstants
  alias Sidereon.Tides.TideSystem

  @station {4_075_578.385, 931_852.890, 4_801_570.154}
  @epoch_us DateTime.to_unix(~U[2026-05-13 00:00:00Z], :microsecond)

  test "public Sun/Moon vector helpers return one vector per epoch" do
    assert {:ok, eci} = Sidereon.sun_moon_eci([@epoch_us])
    assert {:ok, ecef} = Sidereon.sun_moon_ecef([@epoch_us])

    assert [sun_eci] = eci.sun
    assert [moon_eci] = eci.moon
    assert [sun_ecef] = ecef.sun
    assert [moon_ecef] = ecef.moon

    assert finite_vec3?(sun_eci)
    assert finite_vec3?(moon_eci)
    assert finite_vec3?(sun_ecef)
    assert finite_vec3?(moon_ecef)
    assert norm(sun_eci) > norm(moon_eci)
    assert norm(sun_ecef) > norm(moon_ecef)
  end

  test "public station tide helpers delegate to core kernels" do
    assert {:ok, %{sun: [sun], moon: [moon]}} = Sidereon.sun_moon_ecef([@epoch_us])

    assert {:ok, solid} =
             Sidereon.solid_earth_tide(@station, 2026, 5, 13, 0.0, sun, moon)

    assert finite_vec3?(solid)
    assert norm(solid) < 1.0

    assert {:ok, ^solid} =
             Sidereon.solid_earth_tide(@station, 2026, 5, 13, 0.0, sun, moon, constants: :conventions)

    assert {:ok, routine} =
             Sidereon.solid_earth_tide(@station, 2026, 5, 13, 0.0, sun, moon, constants: :iers_routine)

    assert finite_vec3?(routine)
    assert routine != solid

    assert {:error, {:invalid_option, :constants}} =
             Sidereon.solid_earth_tide(@station, 2026, 5, 13, 0.0, sun, moon, constants: :other)

    assert {:ok, pole} =
             Sidereon.solid_earth_pole_tide(@station, 2026, 5, 13, 0.0, 0.05, -0.12)

    assert finite_vec3?(pole)
    assert norm(pole) < 0.1

    zeros = for _ <- 1..3, do: List.duplicate(0.0, 11)

    assert {:ok, ocean} =
             Sidereon.ocean_tide_loading(@station, 2026, 5, 13, 0.0, zeros, zeros)

    assert finite_vec3?(ocean)
    assert norm(ocean) == 0.0
  end

  test "station displacement exposes components, constants, and UT1 validity" do
    position = %{position_ecef_m: @station}
    epoch = %{year: 2026, month: 5, day: 13, hour: 0, minute: 0, second: 0.0}

    assert {:ok, conventions} =
             Sidereon.Tides.station_tide_displacement(position, epoch,
               solid_earth_tide_constants: StationTideConstants.conventions()
             )

    assert conventions.valid
    assert is_nil(conventions.degraded)
    assert length(conventions.ecef_m) == 3
    assert length(conventions.solid_earth_tide_ecef_m) == 3

    assert {:ok, routine} =
             Sidereon.Tides.station_displacement_with_validity(position, epoch, :strict,
               solid_earth_tide_constants: :iers_routine
             )

    assert routine.valid
    assert length(routine.ecef_m) == 3
  end

  test "station displacement batch preserves row-local typed tide refusals" do
    position = %{position_ecef_m: @station}
    valid_epoch = %{year: 2026, month: 5, day: 13, hour: 0, minute: 0, second: 0.0}
    invalid_epoch = %{valid_epoch | month: 13}

    assert {:ok, [valid, error]} =
             Sidereon.Tides.station_displacement_batch(position, [valid_epoch, invalid_epoch])

    assert %StationDisplacement{valid: true} = valid
    # Core validates the civil date and time as one field.
    assert {:error, {:station_tide, %{variant: "invalid_input", field: "civil datetime", kind: "invalid_civil_date"}}} =
             error
  end

  test "station displacement batch preserves permissive UT1 degradation per row" do
    position = %{position_ecef_m: @station}
    covered_epoch = %{year: 2026, month: 5, day: 13, hour: 0, minute: 0, second: 0.0}
    future_epoch = %{year: 2035, month: 1, day: 1, hour: 0, minute: 0, second: 0.0}

    assert {:ok, [covered, degraded]} =
             Sidereon.Tides.station_displacement_batch_with_validity(
               position,
               [covered_epoch, future_epoch],
               :permissive
             )

    assert %StationDisplacement{valid: true, degraded: nil} = covered
    assert %StationDisplacement{valid: false, degraded: :after_coverage} = degraded
  end

  test "tide-system values are stable public selectors" do
    assert Sidereon.Tides.tide_system(TideSystem.zero_tide()) == :zero_tide
    assert TideSystem.tide_free() == :tide_free
    assert TideSystem.mean_tide() == :mean_tide
  end

  defp finite_vec3?({x, y, z}), do: finite_number?(x) and finite_number?(y) and finite_number?(z)

  defp finite_number?(value) when is_float(value), do: value - value == 0.0
  defp finite_number?(value) when is_integer(value), do: true
  defp finite_number?(_value), do: false

  defp norm({x, y, z}), do: :math.sqrt(x * x + y * y + z * z)

  describe "ocean loading blocks" do
    alias Sidereon.Tides

    # The coefficients differ from each other, so that a changed place shows.
    defp block(station) do
      row = fn start -> for column <- 0..10, do: Float.round(start + column / 100_000, 5) end

      %OceanLoading{
        station: station,
        amplitude_m: Enum.map([0.001, 0.002, 0.003], row),
        phase_deg: [List.duplicate(-12.5, 11), List.duplicate(90.0, 11), List.duplicate(179.9, 11)],
        comments: [{:before_station, "$$ made up"}, {{:before_row, 0}, "$$ at the first row"}]
      }
    end

    test "read back as they were written" do
      blocks = [block("ONSALA"), %{block("WTZR 1001") | comments: [{:after_rows, "$$ END"}]}]
      assert {:ok, text} = OceanLoading.write_blq(blocks)
      assert OceanLoading.parse_blq(text) == {:ok, blocks}
      assert {:ok, one} = OceanLoading.write_blq(block("ONSALA"))
      assert OceanLoading.parse_blq_block(one) == {:ok, block("ONSALA")}

      assert {:error, {:station_tide, %{detail_variant: "multiple_blocks", found: 2}}} =
               OceanLoading.parse_blq_block(text)
    end

    test "are the coefficients of a station displacement" do
      epoch = %{year: 2026, month: 5, day: 13, hour: 3, minute: 0, second: 0.0}
      position = %{position_ecef_m: @station}
      opts = [solid_earth_tide: false, ocean_loading: block("ONSALA")]
      assert {:ok, displacement} = Tides.station_displacement(position, epoch, opts)
      assert displacement.ecef_m == displacement.ocean_loading_ecef_m
      assert Enum.any?(displacement.ecef_m, &(&1 != 0.0))
    end

    test "are refused where they would not read back" do
      block = block("ONSALA")

      for {change, detail} <- [
            {%{station: ""}, "empty_station"},
            {%{station: "$$ X"}, "station_reads_as_comment"},
            {%{comments: [{:before_station, "no comment"}]}, "not_a_comment_line"}
          ] do
        assert {:error, {:station_tide, %{variant: "blq_write", detail_variant: ^detail}}} =
                 OceanLoading.write_blq(struct!(block, change))
      end

      for {key, value} <- [
            station: nil,
            amplitude_m: [[1.0]],
            phase_deg: List.duplicate(List.duplicate("1", 11), 3),
            comments: [{{:before_row, 6}, "$$"}]
          ] do
        assert OceanLoading.write_blq(Map.replace!(block, key, value)) == {:error, {:invalid_field, key}}
      end

      assert OceanLoading.write_blq([nil]) == {:error, {:invalid_field, :blocks}}
      assert OceanLoading.parse_blq(<<255>>) == {:error, {:invalid_field, :text}}
      assert {:error, {:station_tide, %{variant: "blq_parse"}}} = OceanLoading.parse_blq("$$ nothing\n")
    end
  end
end

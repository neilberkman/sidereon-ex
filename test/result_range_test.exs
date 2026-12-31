defmodule Sidereon.ResultRangeTest do
  use ExUnit.Case, async: true

  alias Sidereon.GNSS.ARAIM.SatelliteIsmModel
  alias Sidereon.GNSS.Attitude
  alias Sidereon.GNSS.Geometry
  alias Sidereon.Reliability
  alias Sidereon.Reliability.RangeReliabilityRow
  alias Sidereon.Tides

  test "a DOP beyond the range is zero" do
    low = fn elevation -> for q <- 0..3, do: {q * :math.pi() / 2, elevation * (1 + rem(q, 2))} end

    assert Geometry.dop_rtklib(low.(1.2e-308), 0).gdop > 7.0e307
    zero = %{gdop: 0.0, pdop: 0.0, hdop: 0.0, vdop: 0.0, tdop: 0.0}
    assert Geometry.dop_rtklib(low.(5.0e-309), 0) == zero
    assert {:error, :singular_geometry} = Geometry.try_dop_rtklib(low.(5.0e-309), 0)
  end

  test "the ADD model refuses values outside its limits" do
    model = fn ura, ure, bias, p_sat -> SatelliteIsmModel.add_v3_0(:gps, :math.pi() / 2, ura, ure, bias, p_sat) end

    assert {:ok, %{effective_sigma_int_m: 1.0e30}} = model.(1.0e30, 1.0e30, 1.0e30, 0)

    for {ura, ure, bias, p_sat} <- [
          {1.1e30, 0.5, 0.5, 1.0e-5},
          {0.75, 1.1e30, 0.5, 1.0e-5},
          {-1, 0.5, 0.5, 1.0e-5},
          {0.75, 0.5, 1.1e30, 1.0e-5},
          {0.75, 0.5, -1, 1.0e-5},
          {0.75, 0.5, 0.5, 1.0e-101},
          {0.75, 0.5, 0.5, 1}
        ] do
      assert model.(ura, ure, bias, p_sat) == {:error, :invalid_ism}
    end
  end

  test "a reliability beyond the range is refused" do
    report = fn sigma_m ->
      rows = for id <- ["a", "b"], do: RangeReliabilityRow.new(id, [1.0], sigma_m)
      Reliability.reliability_design(rows, lambda0_override: 1.797e308)
    end

    assert {:ok, _report} = report.(1.0)
    assert report.(1.0e154) == {:error, :invalid_reliability_parameter}
  end

  test "a station displacement beyond the range is refused" do
    table = fn value -> [List.duplicate(0.0, 11), List.duplicate(0.0, 11), [value | List.duplicate(0.0, 10)]] end
    epoch = %{year: 2020, month: 1, day: 1, hour: 12, minute: 0, second: 0.0}

    displacement = fn pole_tide ->
      Tides.station_displacement(%{position_ecef_m: {6_378_137.0, 1.0, 1000.0}}, epoch,
        solid_earth_tide: false,
        pole_tide: pole_tide,
        ocean_loading: %{amplitude_m: table.(1.79e308), phase_deg: table.(24.0)},
        polar_motion_arcsec: {-1.79e308, 0.0}
      )
    end

    assert {:ok, _displacement} = displacement.(false)
    assert {:error, {:station_tide, fields}} = displacement.(true)
    assert %{variant: "invalid_input", field: "displacement"} = fields
  end

  test "Sun-fixed axes exist beside the radial direction" do
    position = {3_427_801.6978253075, -25_034_173.14672099, -8_183_761.383396977}
    sun = {20_315_911_228.613575, -148_372_655_178.15408, -48_503_555_467.263214}
    assert {:ok, %{d: d, y: y, b: b}} = Attitude.dyb_axes(position, sun)

    for {a, i} <- Enum.with_index([d, y, b]), {c, j} <- Enum.with_index([d, y, b]) do
      product = Enum.zip_with(vector(a), vector(c), &(&1 * &2)) |> Enum.sum()
      assert_in_delta product, if(i == j, do: 1.0, else: 0.0), 1.0e-12
    end

    {x, y, z} = position
    assert {:error, _reason} = Attitude.dyb_axes(position, {8192 * x, 8192 * y, 8192 * z})
  end

  defp vector(axis) when is_tuple(axis), do: Tuple.to_list(axis)
  defp vector(axis) when is_list(axis), do: axis
end

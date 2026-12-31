defmodule Sidereon.SbasDegradationTest do
  use ExUnit.Case, async: true

  alias Sidereon.GNSS.SBAS

  alias Sidereon.GNSS.SBAS.{
    AirborneModel,
    DegradationParams,
    IonoGrid,
    ProtectionGeometry,
    ProtectionRow,
    SbasErrorModel
  }

  # The variance of UDREI 5 is 0.8315 m2, its root 0.911866218257919674 m.
  @none 0.9118662182579197
  @default 8.91186621825792

  # G01 with UDREI 5 and four grid points in the mask: PRN mask, fast corrections, IGP mask
  # and delays as 226-bit messages. The points are 20 N 0 E with GIVEI 15, 20 N 5 E with 5,
  # 25 N 0 E with 7 and 25 N 5 E with 9, and their delays 0.625, 1.5, 2.375 and 3.25 m.
  @unequal_grid [
    "5306000000000000000000000000000000000000000000000000000040",
    "5308400000000000000000000000000000000000000155555555555540",
    "5348500000000000000000000000000000060000018000000000000000",
    "5369000be13706286a4000000000000000000000000000000000000000"
  ]

  test "the default adds eight metres and none adds nothing" do
    zeros = %{
      delta_udre: 1.0,
      eps_fc_m: 0.0,
      eps_rrc_m: 0.0,
      eps_ltc_m: 0.0,
      eps_er_m: 0.0,
      eps_iono_m: 0.0,
      rss_udre: false
    }

    assert Map.from_struct(DegradationParams.none()) == zeros
    assert Map.from_struct(DegradationParams.new()) == %{zeros | eps_fc_m: 8.0}
    assert DegradationParams.new([]) == DegradationParams.new()
    assert_in_delta SBAS.sigma_flt_m(5, DegradationParams.none()), @none, 1.0e-12
    assert_in_delta SBAS.sigma_flt_m(5, DegradationParams.new()), @default, 1.0e-12
  end

  test "degradation terms are added or squared" do
    terms = [delta_udre: 3, eps_fc_m: 0.5, eps_rrc_m: 0.25, eps_ltc_m: 1, eps_er_m: 2]

    for {opts, expected} <- [
          {terms, 6.485598654773759},
          {[rss_udre: true] ++ terms, 3.5771497033252606},
          {[delta_udre: 3, eps_fc_m: 0], 2.735598654773759}
        ] do
      assert_in_delta SBAS.sigma_flt_m(5, DegradationParams.new(opts)), expected, 1.0e-12
    end
  end

  test "invalid terms are an error and an unmonitored satellite has no sigma" do
    store = unequal_grid_store()
    refused = {:error, {:invalid_field, :degradation}}
    fields = [:delta_udre, :eps_fc_m, :eps_rrc_m, :eps_ltc_m, :eps_er_m, :eps_iono_m]

    for value <- [0, -1, :nan], field <- fields, value != 0 or field == :delta_udre do
      params = %{DegradationParams.new() | field => value}
      assert SBAS.sigma_flt_m(5, params) == refused
      assert SBAS.sigma_flt_m(14, params) == refused
      assert zenith_model(store, 23.75, 3.5, params) == refused
    end

    assert SBAS.sigma_flt_m(5, %{DegradationParams.new() | rss_udre: nil}) == refused
    assert SBAS.sigma_flt_m(5, DegradationParams.new(delta_udre: 0)) == refused

    for params <- [DegradationParams.new(), DegradationParams.none()], udrei <- [14, 15] do
      assert SBAS.sigma_flt_m(udrei, params) == nil
    end
  end

  test "the degradation can be left out" do
    assert SBAS.sigma_flt_m(5) == SBAS.sigma_flt_m(5, DegradationParams.new())
    assert_in_delta SBAS.sigma_flt_m(5), @default, 1.0e-12
    assert SBAS.sigma_flt_m(14) == nil

    [store, geo, geometry, airborne, epoch] = zenith_inputs(unequal_grid_store(), 23.75, 3.5)
    assert {:ok, %SbasErrorModel{rows: [row]}} = SbasErrorModel.from_store(store, geo, geometry, airborne, epoch)
    assert_in_delta row.sigma_flt_m, @default, 1.0e-12
  end

  test "a sigma is given up to the range of a double" do
    for rss_udre <- [false, true] do
      params = DegradationParams.new(eps_fc_m: 1.0e200, rss_udre: rss_udre)
      assert_in_delta SBAS.sigma_flt_m(5, params) / 1.0e200, 1.0, 1.0e-15
    end

    beyond = DegradationParams.new(eps_fc_m: 1.7e308, eps_ltc_m: 1.7e308)
    assert SBAS.sigma_flt_m(5, beyond) == {:error, :numerical_failure}
    assert SBAS.sigma_flt_m(14, beyond) == nil
  end

  test "a store gives the ionospheric sigma of its grid points" do
    store = unequal_grid_store()

    # 23.75 N 3.5 E is inside the triangle of the three monitored points.
    for {degradation, flt, uire} <- [
          {DegradationParams.new(), @default, 0.780182670917523},
          {DegradationParams.none(), @none, 0.780182670917523},
          {DegradationParams.new(eps_fc_m: 0, eps_iono_m: 0.75), @none, 1.5232102065393907}
        ] do
      assert {:ok, %SbasErrorModel{rows: [row]}} = zenith_model(store, 23.75, 3.5, degradation)
      assert_in_delta row.sigma_flt_m, flt, 1.0e-12
      assert_in_delta row.sigma_uire_m, uire, 1.0e-12
    end
  end

  test "a pierce point outside the monitored triangle is refused" do
    store = unequal_grid_store()
    {:ok, grid} = IonoGrid.from_store(store, "S20")
    delay = fn lat, lon -> IonoGrid.slant_delay_m(grid, {lat, lon, 0}, 90, 0, 1_575_420_000) end

    assert {:ok, delay_m} = delay.(23.75, 3.5)
    assert_in_delta delay_m, 2.55, 1.0e-12
    assert {:ok, variance_m2} = IonoGrid.variance_at_ipp(grid, 23.75, 3.5)
    assert_in_delta variance_m2, 0.608685, 1.0e-12

    assert {:ok, nil} = delay.(21.40625, 1.40625)
    assert {:ok, nil} = IonoGrid.variance_at_ipp(grid, 21.40625, 1.40625)

    for degradation <- [DegradationParams.new(), DegradationParams.new(eps_fc_m: 0, eps_iono_m: 0.75)] do
      assert {:error, :invalid_error_model} = zenith_model(store, 21.40625, 1.40625, degradation)
    end
  end

  defp unequal_grid_store do
    @unequal_grid
    |> Enum.map(fn message ->
      bytes = message |> Base.decode16!(case: :lower) |> :binary.bin_to_list()
      {bytes, :body_226, "S20", :gpst, 2400, 10}
    end)
    |> SBAS.store_from_messages!()
  end

  defp zenith_model(store, lat_deg, lon_deg, degradation) do
    apply(SbasErrorModel, :from_store, zenith_inputs(store, lat_deg, lon_deg) ++ [degradation])
  end

  defp zenith_inputs(store, lat_deg, lon_deg) do
    {lat, lon} = {lat_deg * :math.pi() / 180, lon_deg * :math.pi() / 180}
    up = {:math.cos(lat) * :math.cos(lon), :math.cos(lat) * :math.sin(lon), :math.sin(lat)}
    geometry = ProtectionGeometry.new([ProtectionRow.new("G01", up, :math.pi() / 2)], {lat, lon, 0}, [:gps])
    epoch = 2400 * 604_800 + 12 - 630_763_200
    [store, "S20", geometry, AirborneModel.aad_a(), epoch]
  end
end

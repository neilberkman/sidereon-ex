defmodule Sidereon.AraimGeometryTest do
  @moduledoc "The ARAIM geometry of a position solution and the fault modes of a geometry."
  use ExUnit.Case, async: true

  alias Sidereon.GNSS.ARAIM
  alias Sidereon.GNSS.ARAIM.ConstellationIsm
  alias Sidereon.GNSS.ARAIM.Geometry
  alias Sidereon.GNSS.ARAIM.IntegrityAllocation
  alias Sidereon.GNSS.ARAIM.Ism
  alias Sidereon.GNSS.ARAIM.SatelliteIsmModel
  alias Sidereon.GNSS.Broadcast
  alias Sidereon.GNSS.EphemerisSource
  alias Sidereon.GNSS.Frequencies
  alias Sidereon.GNSS.Positioning
  alias Sidereon.GNSS.RINEX.Observations
  alias Sidereon.GNSS.SPP
  alias Sidereon.GNSS.SPP.RinexSppSource

  @fixtures Path.join(__DIR__, "fixtures")

  setup_all do
    nav = Broadcast.load!(Path.join(@fixtures, "nav/ESBC00DNK_R_20201770000_01D_MN.rnx"))
    obs = Observations.load!(Path.join(@fixtures, "obs/ESBC00DNK_R_20201770000_01D_30S_MO_trim.rnx"))

    {:ok, [first | _]} =
      SPP.spp_inputs_from_rinex_obs(nav, obs, codes: %{"G" => ["C1C"], "E" => ["C1C"], "C" => ["C2I"]})

    epoch = ~N[2020-06-25 00:00:00]
    opts = [initial_guess: first.initial_guess, ionosphere: false, troposphere: false]
    {:ok, solution} = Positioning.solve(nav, first.observations, epoch, opts)
    {:ok, nav: nav, epoch: epoch, solution: solution}
  end

  defp ism(p_const) do
    model = SatelliteIsmModel.new(1.0, 0.75, 0.5, 1.0e-5)
    Ism.new(for system <- ["C", "E", "G"], do: ConstellationIsm.new(system, p_const, model))
  end

  test "a geometry holds the satellites of the solution as seen from it", ctx do
    assert {:ok, geometry} = Geometry.from_solution(ctx.solution, ctx.nav, ctx.epoch)
    assert Enum.map(geometry.rows, & &1.id) == ctx.solution.used_sats
    assert Enum.sort(geometry.clock_systems) == ["C", "E", "G"]

    assert geometry.receiver ==
             {ctx.solution.geodetic.lat_rad, ctx.solution.geodetic.lon_rad, ctx.solution.geodetic.height_m}

    %{x_m: x, y_m: y, z_m: z} = ctx.solution.position
    t = NaiveDateTime.diff(ctx.epoch, ~N[2000-01-01 12:00:00]) / 1.0

    for row <- geometry.rows do
      {:ok, %{position_m: {sx, sy, sz}}} =
        EphemerisSource.try_position_optional_clock_selected_at_j2000_s(ctx.nav, row.id, t, t)

      {dx, dy, dz} = {sx - x, sy - y, sz - z}
      range = :math.sqrt(dx * dx + dy * dy + dz * dz)
      assert row.line_of_sight == {dx / range, dy / range, dz / range}
      assert row.elevation_rad > 0.0 and row.elevation_rad < 1.6
      assert row.system == String.first(row.id)
    end

    assert Geometry.from_solution(ctx.solution, RinexSppSource.new(ctx.nav), ctx.epoch) == {:ok, geometry}
    assert {:ok, projected} = Geometry.from_solution(%{ctx.solution | geodetic: nil}, ctx.nav, ctx.epoch)

    for {a, b} <- Enum.zip(Tuple.to_list(projected.receiver), Tuple.to_list(geometry.receiver)),
        do: assert_in_delta(a, b, 1.0e-6)

    assert {:ok, %ARAIM.Result{available: true}} = ARAIM.araim(geometry, ism(1.0e-4), IntegrityAllocation.lpv_200())
  end

  test "a geometry that cannot be formed is refused", ctx do
    short = %{ctx.solution | used_sats: Enum.take(ctx.solution.used_sats, 4)}
    assert Geometry.from_solution(short, ctx.nav, ctx.epoch) == {:error, :insufficient_geometry}
    assert Geometry.from_solution(ctx.solution, ctx.nav, ~N[2021-06-25 00:00:00]) == {:error, :insufficient_geometry}
    assert Geometry.from_solution(ctx.solution, :nav, ctx.epoch) == {:error, :invalid_source}
    assert Geometry.from_solution(ctx.solution, ctx.nav, 0.0) == {:error, {:invalid_field, :epoch}}
    assert Geometry.from_solution(%{}, ctx.nav, ctx.epoch) == {:error, {:invalid_field, :solution}}
  end

  test "the fault modes are those of a whole run", ctx do
    {:ok, geometry} = Geometry.from_solution(ctx.solution, ctx.nav, ctx.epoch)
    allocation = IntegrityAllocation.lpv_200()

    for p_const <- [0.0, 1.0e-4] do
      assert {:ok, [first | _] = modes} = ARAIM.fault_modes(geometry, ism(p_const), allocation)
      assert %{excluded: [], excluded_constellation: nil} = first
      assert {:ok, result} = ARAIM.araim(geometry, ism(p_const), allocation)
      assert modes == Enum.map(result.fault_modes, &Map.take(&1, [:excluded, :excluded_constellation, :prior]))
    end

    assert ARAIM.fault_modes(geometry, ism(2.0), allocation) == {:error, :invalid_ism}

    assert ARAIM.fault_modes(geometry, ism(1.0e-4), %{allocation | p_threshold_unmonitored: 2.0}) ==
             {:error, :invalid_allocation}
  end

  test "the carrier that single-frequency positioning assumes" do
    for {system, band, frequency_hz} <- [
          {"G", :l1, 1_575_420_000.0},
          {"J", :l1, 1_575_420_000.0},
          {"E", :e1, 1_575_420_000.0},
          {"C", :b1i, 1_561_098_000.0},
          {"I", :l5, 1_176_450_000.0}
        ] do
      assert Frequencies.default_spp_carrier(system) == {:ok, {band, frequency_hz}}
      assert Frequencies.carrier_frequency_hz(system, band) == {:ok, frequency_hz}
    end

    for system <- ["R", "S"],
        do: assert(Frequencies.default_spp_carrier(system) == {:error, {:no_default_carrier, system}})

    assert Frequencies.default_spp_carrier("X") == {:error, {:unknown_system, "X"}}
    assert Frequencies.default_spp_carrier(:gps) == {:error, {:unknown_system, :gps}}
  end
end

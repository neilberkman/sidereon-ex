defmodule Sidereon.GNSS.StaticPositioningTest do
  use ExUnit.Case, async: true

  alias Sidereon.Coordinates
  alias Sidereon.GNSS.Geometry
  alias Sidereon.GNSS.SP3
  alias Sidereon.GNSS.StaticPositioning
  alias Sidereon.Test.CoreGolden

  @sp3_path Path.join(__DIR__, "fixtures/sp3/GRG0MGXFIN_20201760000_01D_15M_ORB.SP3")
  @c 299_792_458.0

  @earth_polar_radius_m 6_356_752.314245

  # The pseudoranges are formed by the SPP model at the truth receiver with a
  # zero clock, so the solve returns the truth to within its convergence
  # tolerance; a millimetre bounds that.
  @truth_recovery_m 1.0e-3

  setup_all do
    golden = CoreGolden.load("static_solve.json")

    requests =
      Enum.map(golden["epochs"], fn epoch ->
        {CoreGolden.observations(epoch["observations"]), NaiveDateTime.from_iso8601!(epoch["epoch"])}
      end)

    {:ok, sp3: SP3.load!(@sp3_path), golden: golden, requests: requests}
  end

  test "static positioning retains non-positive observation rejections", ctx do
    requests =
      Enum.map(ctx.requests, fn {[{id, _} | _] = observations, epoch} ->
        {[{id, 0.0} | observations], epoch}
      end)

    initial = CoreGolden.tuple3(ctx.golden["initial_position_m"])

    assert {:ok, solution} =
             StaticPositioning.solve(ctx.sp3, requests,
               ionosphere: false,
               troposphere: false,
               initial_position: initial
             )

    for {{[{id, 0.0} | _], _}, rejections} <- Enum.zip(requests, solution.rejected_sats) do
      assert {id, :non_positive_pseudorange} in rejections
    end
  end

  test "the golden's satellites are the visible GPS satellites the solve would select", ctx do
    receiver = CoreGolden.tuple3(ctx.golden["receiver_truth_m"])

    for {observations, epoch} <- ctx.requests do
      visible =
        ctx.sp3
        |> Geometry.visible(receiver, epoch, systems: ["G"], elevation_mask_deg: 5.0)
        |> Enum.map(& &1.satellite_id)
        |> Enum.take(7)

      assert observations |> Enum.map(&elem(&1, 0)) |> Enum.sort() == Enum.sort(visible)
    end
  end

  test "matches the core static solve of the same epochs", ctx do
    initial = CoreGolden.tuple3(ctx.golden["initial_position_m"])
    expected = ctx.golden["solution"]

    assert {:ok, %StaticPositioning.Solution{} = sol} =
             StaticPositioning.solve(ctx.sp3, ctx.requests,
               ionosphere: false,
               troposphere: false,
               initial_position: initial
             )

    assert [sol.position.x_m, sol.position.y_m, sol.position.z_m] === CoreGolden.f(expected["position_m"])

    geodetic = expected["geodetic"]
    assert sol.geodetic.lat_rad === CoreGolden.f(geodetic["lat_rad"])
    assert sol.geodetic.lon_rad === CoreGolden.f(geodetic["lon_rad"])
    assert sol.geodetic.height_m === CoreGolden.f(geodetic["height_m"])

    assert Enum.map(sol.per_epoch_clock, & &1.epoch_index) == Enum.map(expected["per_epoch_clock"], & &1["epoch_index"])
    assert Enum.map(sol.per_epoch_clock, & &1.system) == Enum.map(expected["per_epoch_clock"], & &1["system"])

    for {clock, expected_clock} <- Enum.zip(sol.per_epoch_clock, expected["per_epoch_clock"]) do
      assert clock.clock_s === CoreGolden.f(expected_clock["clock_s"])
    end

    assert sol.metadata == %{
             status: CoreGolden.status_atom(expected["status"]),
             iterations: expected["iterations"],
             converged: expected["converged"],
             outer_iterations: 0,
             final_robust_scale_m: nil,
             ut1_degraded: nil,
             used_measurements: expected["used_measurements"],
             n_parameters: expected["n_parameters"],
             redundancy: expected["redundancy"]
           }

    assert sol.residual_rms_m === CoreGolden.f(expected["residual_rms_m"])
    assert sol.geometry_quality.tier == :nominal
    assert sol.geometry_quality.redundancy == expected["redundancy"]
    assert sol.geometry_quality.rank == expected["n_parameters"]

    assert sol.covariance.position_ecef_m2 === CoreGolden.f(expected["covariance_position_ecef_m2"])

    assert Enum.map(sol.per_epoch_influence, & &1.status) == [:solved, :solved, :solved]
    assert length(sol.per_satellite_influence) == 21
    assert length(sol.per_satellite_batch_influence) == 7
    assert Enum.all?(sol.rejected_sats, &(&1 == []))
  end

  test "recovers the truth receiver the pseudoranges were formed at", ctx do
    initial = CoreGolden.tuple3(ctx.golden["initial_position_m"])
    {tx, ty, tz} = truth = CoreGolden.tuple3(ctx.golden["receiver_truth_m"])

    assert {:ok, sol} =
             StaticPositioning.solve(ctx.sp3, ctx.requests,
               ionosphere: false,
               troposphere: false,
               initial_position: initial
             )

    assert_in_delta sol.position.x_m, tx, @truth_recovery_m
    assert_in_delta sol.position.y_m, ty, @truth_recovery_m
    assert_in_delta sol.position.z_m, tz, @truth_recovery_m

    # The truth receiver's geodetic position, through the binding's own
    # ECEF-to-geodetic conversion (kilometres and degrees).
    truth_geodetic =
      truth |> then(fn {x, y, z} -> {x / 1000.0, y / 1000.0, z / 1000.0} end) |> Coordinates.to_geodetic()

    angle_bound = @truth_recovery_m / @earth_polar_radius_m
    assert_in_delta sol.geodetic.lat_rad, truth_geodetic.latitude * :math.pi() / 180.0, angle_bound
    assert_in_delta sol.geodetic.lon_rad, truth_geodetic.longitude * :math.pi() / 180.0, angle_bound
    assert_in_delta sol.geodetic.height_m, truth_geodetic.altitude_km * 1000.0, @truth_recovery_m
    assert Enum.all?(sol.per_epoch_clock, &(abs(&1.clock_s) < @truth_recovery_m / @c))
  end

  test "returns typed static solve and option errors", ctx do
    initial = CoreGolden.tuple3(ctx.golden["initial_position_m"])

    assert {:error, :empty_epochs} =
             StaticPositioning.solve(ctx.sp3, [], ionosphere: false, troposphere: false, initial_position: initial)

    good = {[{"G01", 2.2e7}], ~N[2020-06-25 00:00:00]}

    for {bad, reason} <- [
          {{[{"G01", :far}], ~N[2020-06-25 00:00:00]}, :invalid_input},
          {{[{:g01, 2.2e7}], ~N[2020-06-25 00:00:00]}, :invalid_input},
          {:epoch, :invalid_epoch}
        ] do
      assert StaticPositioning.solve(ctx.sp3, [good, bad], ionosphere: false) == {:error, {:epoch_input, 1, reason}}
    end

    assert {:error, {:invalid_option, :huber}} =
             StaticPositioning.solve(ctx.sp3, ctx.requests,
               ionosphere: false,
               troposphere: false,
               initial_position: initial,
               huber: :yes
             )

    assert {:error, {:invalid_option, :qzss_clock}} =
             StaticPositioning.solve(ctx.sp3, ctx.requests,
               ionosphere: false,
               troposphere: false,
               initial_position: initial,
               qzss_clock: :unknown
             )
  end
end

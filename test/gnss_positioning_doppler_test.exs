defmodule Sidereon.GNSS.PositioningDopplerTest do
  use ExUnit.Case, async: true

  alias Sidereon.GNSS.Positioning
  alias Sidereon.GNSS.SP3
  alias Sidereon.Test.CoreGolden

  @sp3_path Path.join(__DIR__, "fixtures/sp3/GRG0MGXFIN_20201760000_01D_15M_ORB.SP3")
  @c 299_792_458.0

  setup_all do
    golden = CoreGolden.load("doppler_solve.json")

    doppler_rows =
      Enum.map(golden["doppler"], fn [sat, doppler_hz, carrier_hz, drift] ->
        {sat, CoreGolden.f(doppler_hz), CoreGolden.f(carrier_hz), CoreGolden.f(drift)}
      end)

    {:ok,
     sp3: SP3.load!(@sp3_path),
     golden: golden,
     epoch: NaiveDateTime.from_iso8601!(golden["epoch"]),
     pseudoranges: CoreGolden.observations(golden["observations"]),
     doppler_rows: doppler_rows}
  end

  test "matches the core Doppler solve of the same pseudoranges and Doppler rows", ctx do
    assert {:ok, %Positioning.DopplerSolution{} = solution} =
             Positioning.solve_with_doppler(ctx.sp3, ctx.pseudoranges, ctx.doppler_rows, ctx.epoch,
               initial_guess: ctx.golden["initial_guess"] |> CoreGolden.f() |> List.to_tuple(),
               earth_rotation: :rtklib_resdop,
               ionosphere: false,
               troposphere: false
             )

    receiver = solution.receiver
    expected = ctx.golden["receiver"]

    assert [receiver.position.x_m, receiver.position.y_m, receiver.position.z_m] ===
             CoreGolden.f(expected["position_m"])

    assert receiver.rx_clock_s === CoreGolden.f(expected["rx_clock_s"])
    assert receiver.rx_clock_drift_s_s === CoreGolden.f(expected["rx_clock_drift_s_s"])

    assert receiver.used_sats == expected["used_sats"]
    assert receiver.metadata.status == CoreGolden.status_atom(expected["status"])
    assert receiver.metadata.iterations == expected["iterations"]

    assert receiver.position_covariance.ecef_m2 === CoreGolden.f(expected["position_covariance_ecef_m2"])
    assert receiver.position_covariance.enu_m2 === CoreGolden.f(expected["position_covariance_enu_m2"])
    assert receiver.system_clocks_s == %{"G" => receiver.rx_clock_s}
    assert receiver.system_tdops == %{"G" => receiver.dop.tdop}

    velocity = ctx.golden["velocity"]
    assert solution.velocity_error == nil
    assert solution.velocity.n_satellites == length(velocity["used_sats"])
    assert solution.velocity.used_sats == velocity["used_sats"]

    assert solution.velocity.velocity_m_s === CoreGolden.tuple3(velocity["velocity_m_s"])
    assert solution.velocity.clock_drift_s_s === CoreGolden.f(velocity["clock_drift_s_s"])
    assert solution.velocity.speed_m_s === CoreGolden.f(velocity["speed_m_s"])
    assert solution.velocity.state_covariance === CoreGolden.f(velocity["state_covariance"])
  end

  test "recovers the receiver, velocity and clock drift the rows were formed at", ctx do
    assert {:ok, solution} =
             Positioning.solve_with_doppler(ctx.sp3, ctx.pseudoranges, ctx.doppler_rows, ctx.epoch,
               initial_guess: {4_400_000.0, 400_000.0, 4_400_000.0, 0.0},
               ionosphere: false,
               troposphere: false
             )

    {tx, ty, tz} = CoreGolden.tuple3(ctx.golden["receiver_truth_m"])
    assert_in_delta solution.receiver.position.x_m, tx, 1.0e-3
    assert_in_delta solution.receiver.position.y_m, ty, 1.0e-3
    assert_in_delta solution.receiver.position.z_m, tz, 1.0e-3

    # The forward model uses the 1 ms SP3 velocity. The solve uses RTKLIB
    # estvel with single-precision Doppler and the Earth rotation range-rate
    # term at the SPP position. Their difference here is a few mm/s.
    {vx, vy, vz} = solution.velocity.velocity_m_s
    [tvx, tvy, tvz] = CoreGolden.f(ctx.golden["velocity_truth_m_s"])
    assert_in_delta vx, tvx, 1.0e-2
    assert_in_delta vy, tvy, 1.0e-2
    assert_in_delta vz, tvz, 1.0e-2
    assert_in_delta solution.velocity.clock_drift_s_s, CoreGolden.f(ctx.golden["clock_drift_truth_s_s"]), 1.0e-2 / @c
  end

  test "a Doppler row without its carrier is refused", ctx do
    [{sat, doppler_hz, carrier_hz, _drift} | rest] = ctx.doppler_rows
    off = [ionosphere: false, troposphere: false]
    solve = &Positioning.solve_with_doppler(ctx.sp3, ctx.pseudoranges, [&1 | rest], ctx.epoch, off)

    assert solve.({sat, doppler_hz}) == {:error, {:missing_carrier, sat}}
    assert solve.({sat, doppler_hz, nil}) == {:error, {:missing_carrier, sat}}
    assert solve.({sat, doppler_hz, nil, 0.0}) == {:error, {:missing_carrier, sat}}
    assert {:ok, _} = solve.({sat, doppler_hz, carrier_hz})
  end
end

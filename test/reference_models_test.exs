defmodule Sidereon.ReferenceModelsTest do
  use ExUnit.Case, async: true

  alias Sidereon.Coordinates
  alias Sidereon.Eclipse
  alias Sidereon.Eclipse.EclipseError
  alias Sidereon.Forces.IcgemGravityField
  alias Sidereon.Forces.PropagationError
  alias Sidereon.Forces.SolarRadiationPressure
  alias Sidereon.Forces.SphericalHarmonicGravity
  alias Sidereon.Geodetic
  alias Sidereon.GNSS.ARAIM
  alias Sidereon.GNSS.ARAIM.AraimAlgorithm
  alias Sidereon.GNSS.ARAIM.AraimDetailedResult
  alias Sidereon.GNSS.Attitude
  alias Sidereon.GNSS.Attitude.DybAxes
  alias Sidereon.GNSS.Attitude.GnssAttitudeError
  alias Sidereon.GNSS.Attitude.GnssAttitudeEvaluation
  alias Sidereon.GNSS.Attitude.GnssAttitudeLaw
  alias Sidereon.GNSS.Attitude.OrbitAttitudeTrajectory
  alias Sidereon.GNSS.Attitude.OrekitGnssAttitudeProvider
  alias Sidereon.GNSS.Attitude.TurnTiming
  alias Sidereon.GNSS.Broadcast
  alias Sidereon.GNSS.Geometry
  alias Sidereon.GNSS.Positioning
  alias Sidereon.GNSS.Positioning.RtklibSppError
  alias Sidereon.GNSS.Positioning.RtklibSppOptions
  alias Sidereon.GNSS.Positioning.RtklibSppSolution
  alias Sidereon.GNSS.QC
  alias Sidereon.GNSS.ReducedOrbit
  alias Sidereon.GNSS.ReducedOrbit.ReducedOrbitElements
  alias Sidereon.GNSS.SP3
  alias Sidereon.GNSS.Time.RtklibEpoch
  alias Sidereon.Iau2006Rotation
  alias Sidereon.Iers2010EarthOrientationProvider, as: Iers
  alias Sidereon.Iers2010EarthOrientationProvider.EarthOrientationHandle
  alias Sidereon.Iers2010EarthOrientationProvider.FrameTransformError
  alias Sidereon.Iers2010EarthOrientationProvider.Iers2010EopSample
  alias Sidereon.LookAngle
  alias Sidereon.OrbitDetermination.Parameters
  alias Sidereon.OrbitDetermination.Parameters.FormalOrbitParameterCovariance
  alias Sidereon.OrbitDetermination.Parameters.FormalOrbitParameterFit
  alias Sidereon.OrbitDetermination.Parameters.InertialPositionSample
  alias Sidereon.OrbitDetermination.Parameters.NormalizedQrOptions
  alias Sidereon.OrbitDetermination.Parameters.OrbitParameterEstimator
  alias Sidereon.OrbitDetermination.Parameters.OrbitParameterFitError
  alias Sidereon.OrbitDetermination.Parameters.OrbitParameterFitOptions
  alias Sidereon.OrbitScoring
  alias Sidereon.OrbitScoring.OrbitScoreError
  alias Sidereon.OrbitScoring.OrbitScoreOptions
  alias Sidereon.OrbitScoring.OrbitTrajectory
  alias Sidereon.OrbitScoring.TrajectorySample
  alias Sidereon.Propagator
  alias Sidereon.Propagator.Analytic
  alias Sidereon.Propagator.Analytic.AnalyticPropagationError
  alias Sidereon.Propagator.Analytic.BrouwerLyddanePropagator
  alias Sidereon.Propagator.Analytic.CircularElements
  alias Sidereon.Propagator.Analytic.EcksteinHechlerPropagator
  alias Sidereon.Propagator.Analytic.KeplerianElements
  alias Sidereon.Propagator.Analytic.MeanConversionOptions
  alias Sidereon.Propagator.Analytic.MeanElements
  alias Sidereon.Propagator.Analytic.ZonalHarmonics
  alias Sidereon.Propagator.IntegratorOptions
  alias Sidereon.Reliability
  alias Sidereon.Reliability.ReliabilityReport
  alias Sidereon.Test.CoreGolden

  @sp3_2026 Path.expand("fixtures/sp3/IGS0OPSFIN_20261200945_02H30M_15M_ORB.SP3", __DIR__)
  @nav_2020 Path.expand("fixtures/nav/ESBC00DNK_R_20201770000_01D_MN.rnx", __DIR__)

  setup_all do
    {:ok, golden: CoreGolden.load("reference_models.json")}
  end

  describe "RTKLIB epoch, SP3, geometry, ocean tide loading, and broadcast SPP" do
    test "RtklibEpoch arithmetic, value equality, and refusals", %{golden: golden} do
      fx = golden["rtklib"]["epoch"]

      assert {:ok, e0} = RtklibEpoch.new(646_272_000, 0.25)
      refute function_exported?(RtklibEpoch, :new, 1)
      assert {:ok, e0_same} = RtklibEpoch.new(646_272_000, 0.25)
      assert RtklibEpoch.equal?(e0, e0_same)
      assert RtklibEpoch.parts(e0) === {Enum.at(fx["e0_parts"], 0), CoreGolden.f(Enum.at(fx["e0_parts"], 1))}

      assert {:ok, e1} = RtklibEpoch.checked_add_seconds(e0, 1.875)
      refute RtklibEpoch.equal?(e0, e1)
      assert RtklibEpoch.parts(e1) === {Enum.at(fx["e1_parts"], 0), CoreGolden.f(Enum.at(fx["e1_parts"], 1))}
      assert RtklibEpoch.seconds_since(e1, e0) === CoreGolden.f(fx["seconds_since"])

      assert {:ok, e_civil} = RtklibEpoch.from_civil(2020, 6, 25, 0, 0, 12.5)

      assert RtklibEpoch.parts(e_civil) ===
               {Enum.at(fx["e_civil_parts"], 0), CoreGolden.f(Enum.at(fx["e_civil_parts"], 1))}

      assert {:error, :invalid_rtklib_epoch} = RtklibEpoch.new(0, -0.1)
      assert {:error, :invalid_rtklib_epoch} = RtklibEpoch.new(0, 1.0)
      assert {:error, :invalid_rtklib_epoch} = RtklibEpoch.new("bad", 0.0)
      assert {:error, :invalid_rtklib_epoch} = RtklibEpoch.from_civil(2020, 13, 1, 0, 0, 0.0)
      assert {:error, :invalid_rtklib_epoch} = RtklibEpoch.checked_add_seconds(e0, 1.0e300)
    end

    test "SP3 RTKLIB interpolation, transmit state, and refusals", %{golden: golden} do
      fx = golden["rtklib"]["sp3"]
      sp3 = SP3.load!(@sp3_2026)
      assert {:ok, epoch} = RtklibEpoch.from_civil(2026, 4, 30, 11, 0, 0.25)

      assert {:ok, state} = SP3.position_rtklib(sp3, "G01", epoch)
      assert {state.x_m, state.y_m, state.z_m} === CoreGolden.tuple3(fx["position_m"])
      assert state.velocity_m_s === CoreGolden.tuple3(fx["velocity_m_s"])
      assert state.clock_s === CoreGolden.f(fx["clock_s"])
      assert state.clock_rate_s_s === CoreGolden.f(fx["clock_rate_s_s"])

      assert {:ok, {tx_epoch, tx_state}} = SP3.transmit_state_rtklib(sp3, "G01", epoch, 21_500_000.0)

      assert RtklibEpoch.parts(tx_epoch) ===
               {Enum.at(fx["tx_epoch_parts"], 0), CoreGolden.f(Enum.at(fx["tx_epoch_parts"], 1))}

      assert {tx_state.x_m, tx_state.y_m, tx_state.z_m} === CoreGolden.tuple3(fx["tx_position_m"])
      assert tx_state.clock_s === CoreGolden.f(fx["tx_clock_s"])

      assert {:error, {:unknown_satellite, "G99"}} = SP3.position_rtklib(sp3, "G99", epoch)
      assert {:ok, out_of_range} = RtklibEpoch.from_civil(2020, 1, 1, 0, 0, 0.0)
      assert {:error, :epoch_out_of_range} = SP3.position_rtklib(sp3, "G01", out_of_range)

      assert {:error, "invalid input: pseudorange must be finite and positive"} =
               SP3.transmit_state_rtklib(sp3, "G01", epoch, -1.0)

      assert {:error, :invalid_rtklib_epoch} = SP3.position_rtklib(sp3, "G01", :not_an_epoch)
    end

    test "azimuth_elevation_rtklib, dop_rtklib, and ocean_tide_loading_rtklib", %{golden: golden} do
      fx = golden["rtklib"]
      receiver = {3_546_000.0, 527_000.0, 5_231_000.0}

      sat_positions = [
        {20_200_000.0, 13_000_000.0, 21_500_000.0},
        {-21_300_000.0, 14_500_000.0, 20_700_000.0},
        {15_200_000.0, -22_000_000.0, 19_500_000.0},
        {-18_200_000.0, -16_000_000.0, 21_000_000.0},
        {22_000_000.0, -12_000_000.0, 20_200_000.0},
        {-12_000_000.0, 23_000_000.0, 18_000_000.0}
      ]

      azels = Enum.map(sat_positions, &Geometry.azimuth_elevation_rtklib(receiver, &1))

      assert azels ===
               Enum.map(fx["azel"], fn [az, el] -> {CoreGolden.f(az), CoreGolden.f(el)} end)

      assert Enum.map(sat_positions, &Geometry.try_azimuth_elevation_rtklib(receiver, &1)) ===
               Enum.map(fx["checked_azel"], fn [az, el] -> {:ok, {CoreGolden.f(az), CoreGolden.f(el)}} end)

      assert {:error, {:invalid_input, field, reason}} = Geometry.try_azimuth_elevation_rtklib(receiver, receiver)
      assert %{"kind" => "invalid_input", "field" => field, "reason" => reason} === fx["coincident_azel"]
      assert {:error, :invalid_receiver} = Geometry.try_azimuth_elevation_rtklib(nil, receiver)
      assert {:error, :invalid_satellite} = Geometry.try_azimuth_elevation_rtklib(receiver, nil)

      dop_0 = Geometry.dop_rtklib(azels, 0.0)
      assert {:ok, ^dop_0} = Geometry.try_dop_rtklib(azels, 0.0)
      assert {:error, :too_few_satellites} = Geometry.try_dop_rtklib(Enum.take(azels, 3), 0.0)
      assert {:error, :singular_geometry} = Geometry.try_dop_rtklib(List.duplicate({0.0, 0.5}, 4), 0.0)
      assert [dop_0.gdop, dop_0.pdop, dop_0.hdop, dop_0.vdop, dop_0.tdop] === CoreGolden.f(fx["dop_0"])

      dop_10 = Geometry.dop_rtklib(azels, 10.0 * :math.pi() / 180.0)
      assert [dop_10.gdop, dop_10.pdop, dop_10.hdop, dop_10.vdop, dop_10.tdop] === CoreGolden.f(fx["dop_10"])

      dop_few = Geometry.dop_rtklib(Enum.take(azels, 3), 0.0)
      assert [dop_few.gdop, dop_few.pdop, dop_few.hdop, dop_few.vdop, dop_few.tdop] === [0.0, 0.0, 0.0, 0.0, 0.0]

      amplitudes = [
        [0.00462, 0.00171, 0.00105, 0.00046, 0.00208, 0.00109, 0.00068, 0.00029, 0.00051, 0.00028, 0.00026],
        [0.00148, 0.00046, 0.00033, 0.00013, 0.00055, 0.00044, 0.00018, 0.00011, 0.00017, 0.00009, 0.00008],
        [0.00112, 0.00039, 0.00024, 0.00011, 0.00035, 0.00022, 0.00011, 0.00006, 0.00010, 0.00005, 0.00004]
      ]

      phases = [
        [-63.7, -33.2, -85.2, -31.1, -67.3, -152.9, -69.5, 160.2, 6.0, 3.1, 1.5],
        [57.1, 86.2, 34.0, 88.5, 92.3, 12.1, 89.4, -27.5, -173.4, -176.2, -178.1],
        [64.2, 95.3, 41.6, 97.2, 54.8, -45.2, 51.3, -98.1, 15.2, 9.8, 4.1]
      ]

      assert {:ok, disp} = Sidereon.ocean_tide_loading_rtklib(receiver, 2024, 6, 15, 12.5, amplitudes, phases)
      assert disp === CoreGolden.tuple3(fx["ocean_tide_m"])
      assert {:ok, ^disp} = Sidereon.ocean_tide_loading(receiver, 2024, 6, 15, 12.5, amplitudes, phases)
      assert {:ok, arg2} = Sidereon.ocean_tide_loading_arg2(receiver, 2024, 6, 15, 12.5, amplitudes, phases)
      assert :erlang.term_to_binary(arg2) === :erlang.term_to_binary(CoreGolden.tuple3(fx["arg2_m"]))

      assert {:error, {:station_tide, %{variant: "invalid_input", field: "year", kind: "out_of_range"}}} =
               Sidereon.ocean_tide_loading_rtklib(receiver, 1969, 6, 15, 12.5, amplitudes, phases)
    end

    test "default ocean loading returns errors for undefined axes and overflow" do
      zeros = List.duplicate(List.duplicate(0.0, 11), 3)
      assert {:error, :invalid_input} = Sidereon.ocean_tide_loading({0, 0, 6_356_752}, 2024, 6, 15, 12.5, zeros, zeros)

      # Radial and westward S2 amplitudes from the core overflow case.
      s2 = List.replace_at(hd(zeros), 1, 1.7976931348623157e308)
      diagonal_m = 6_378_137.0 * :math.sqrt(0.5)

      assert {:error, :invalid_input} =
               Sidereon.ocean_tide_loading({diagonal_m, diagonal_m, 0}, 2026, 5, 13, 0.0, [s2, s2, hd(zeros)], zeros)
    end

    test "checked DOP rejects coplanar sight lines at a common elevation" do
      azels = Enum.map([0.01, 0.31, 0.61, 1.11, 2.01], &{&1, 0.1})
      assert {:error, :singular_geometry} = Geometry.try_dop_rtklib(azels, 0.0)
    end

    test "ARG2 returns zero loading for finite station geometry at large radius" do
      zeros = List.duplicate(List.duplicate(0.0, 11), 3)
      assert {:ok, displacement} = Sidereon.ocean_tide_loading_arg2({1.0e155, 0, 0}, 2024, 6, 15, 12.5, zeros, zeros)
      assert displacement === {0.0, 0.0, 0.0}
    end

    test "solve_rtklib nominal, fault exclusion, and all four RtklibSppError variants", %{golden: golden} do
      fx = golden["rtklib"]["spp"]
      nav = Broadcast.load!(@nav_2020)

      observations =
        Enum.map(fx["observations"], fn [sat, pr_hex] -> {sat, CoreGolden.f(pr_hex)} end)

      [rx_whole, rx_frac_hex] = fx["rx_epoch_parts"]
      assert {:ok, rx_epoch} = RtklibEpoch.new(rx_whole, CoreGolden.f(rx_frac_hex))

      defaults = RtklibSppOptions.default()

      assert defaults === %RtklibSppOptions{
               elevation_mask_rad: CoreGolden.f(fx["defaults"]["elevation_mask_rad"]),
               fault_exclusion: String.to_existing_atom(fx["defaults"]["fault_exclusion"])
             }

      base_opts = [
        initial_guess: {3_546_000.0, 527_000.0, 5_231_000.0},
        ionosphere: true,
        troposphere: true
      ]

      assert {:ok, %RtklibSppSolution{} = sol} = Positioning.solve_rtklib(nav, observations, rx_epoch, base_opts)

      for guess <- [
            {3_546_000.0, 527_000.0, 5_231_000.0, 1.0},
            [3_546_000.0, 527_000.0, 5_231_000.0, 1.0],
            [3_546_000.0, 527_000.0, 5_231_000.0]
          ] do
        assert {:error, %RtklibSppError{kind: :invalid_input, detail: %{}, message: "invalid initial_guess"}} =
                 Positioning.solve_rtklib(nav, observations, rx_epoch, Keyword.put(base_opts, :initial_guess, guess))
      end

      nom = fx["nominal"]
      assert sol.position_m === CoreGolden.tuple3(nom["position_m"])
      assert sol.gps_clock_s === CoreGolden.f(nom["gps_clock_s"])
      assert sol.inter_system_clock_s === CoreGolden.f(nom["inter_system_clock_s"])
      assert sol.iterations === nom["iterations"]
      assert sol.chi_square === CoreGolden.f(nom["chi_square"])
      assert sol.used_satellites === nom["used_satellites"]
      assert sol.residuals_m === CoreGolden.f(nom["residuals_m"])
      assert sol.variances_m2 === CoreGolden.f(nom["variances_m2"])
      assert sol.excluded === nom["excluded"]
      assert [sol.dop.gdop, sol.dop.pdop, sol.dop.hdop, sol.dop.vdop, sol.dop.tdop] === CoreGolden.f(nom["dop"])

      # Fault exclusion (:always) drops the 500 m faulted satellite.
      [{first_sat, first_pr} | rest_obs] = observations
      faulted_obs = [{first_sat, first_pr + 500.0} | rest_obs]

      assert {:ok, excl_sol} =
               Positioning.solve_rtklib(
                 nav,
                 faulted_obs,
                 rx_epoch,
                 base_opts ++ [options: %{defaults | fault_exclusion: :always}]
               )

      ex = fx["excluded_always"]
      assert excl_sol.position_m === CoreGolden.tuple3(ex["position_m"])
      assert excl_sol.excluded === ex["excluded"]
      refute is_nil(excl_sol.excluded)

      # Variant 1: :invalid_input
      assert {:error, %RtklibSppError{kind: :invalid_input, detail: %{}} = err} =
               Positioning.solve_rtklib(nav, observations, rx_epoch, base_opts ++ [pseudorange_code: :ionosphere_free])

      assert to_string(err) === "unsupported RTKLIB SPP input"

      assert {:error,
              %RtklibSppError{kind: :invalid_input, detail: %{}, message: "invalid RTKLIB fault exclusion mode"}} =
               Positioning.solve_rtklib(nav, observations, rx_epoch, base_opts ++ [fault_exclusion: :bogus])

      # Variant 2: :singular
      assert {:error, %RtklibSppError{kind: :singular, detail: %{}, message: "singular RTKLIB SPP geometry"}} =
               Positioning.solve_rtklib(nav, Enum.take(observations, 2), rx_epoch, base_opts)

      # Variant 3: :gdop
      obs_by_sat = Map.new(observations)
      poor_gdop = Enum.map(~w(G02 G05 G09 G30), &{&1, Map.fetch!(obs_by_sat, &1)})

      assert {:error, %RtklibSppError{kind: :gdop, detail: %{}, message: "RTKLIB SPP GDOP outside the accepted range"}} =
               Positioning.solve_rtklib(nav, poor_gdop, rx_epoch, base_opts ++ [elevation_mask_rad: 0.0])

      # Variant 4: :iteration_limit
      divergent_obs =
        observations
        |> Enum.with_index()
        |> Enum.map(fn {{sat, pr}, idx} ->
          delta = if rem(idx, 2) == 0, do: 2.0e6, else: -2.0e6
          {sat, pr + delta}
        end)

      assert {:error,
              %RtklibSppError{kind: :iteration_limit, detail: %{}, message: "RTKLIB SPP iteration limit reached"}} =
               Positioning.solve_rtklib(
                 nav,
                 divergent_obs,
                 rx_epoch,
                 initial_guess: {3_546_000.0, 527_000.0, 5_231_000.0},
                 ionosphere: false,
                 troposphere: false,
                 elevation_mask_rad: -:math.pi()
               )
    end
  end

  describe "ARAIM algorithm selection and detailed mode statuses" do
    test "araim_with_algorithm and araim_detailed match core outputs and refuse invalid algorithms", %{golden: golden} do
      fx = golden["araim"]
      assert AraimAlgorithm.default() == :conservative

      unit = fn x, y, z ->
        n = :math.sqrt(x * x + y * y + z * z)
        {x / n, y / n, z / n}
      end

      rows = [
        ARAIM.Row.new("G01", unit.(0.6, 0.3, 0.7), 0.7, "G"),
        ARAIM.Row.new("G02", unit.(-0.5, 0.5, 0.7), 0.65, "G"),
        ARAIM.Row.new("G03", unit.(0.2, -0.7, 0.68), 0.6, "G"),
        ARAIM.Row.new("G04", unit.(-0.6, -0.4, 0.68), 0.55, "G"),
        ARAIM.Row.new("G05", unit.(0.1, 0.1, 0.99), 1.2, "G"),
        ARAIM.Row.new("E01", unit.(0.7, -0.2, 0.68), 0.72, "E"),
        ARAIM.Row.new("E02", unit.(-0.3, 0.7, 0.65), 0.62, "E"),
        ARAIM.Row.new("E03", unit.(-0.7, -0.1, 0.7), 0.68, "E"),
        ARAIM.Row.new("E04", unit.(0.2, 0.65, 0.73), 0.75, "E"),
        ARAIM.Row.new("E05", unit.(-0.1, -0.7, 0.7), 0.66, "E")
      ]

      receiver = {0.85, 0.15, 100.0}
      geometry = ARAIM.Geometry.new(rows, receiver, ["G", "E"])

      sat_model =
        ARAIM.SatelliteIsmModel.new(1.0, 0.5, 0.75, 1.0e-5,
          effective_sigma_int_m: 1.0,
          effective_sigma_acc_m: 0.5
        )

      ism = %ARAIM.Ism{
        constellations: [
          ARAIM.ConstellationIsm.new("G", 1.0e-4, sat_model),
          ARAIM.ConstellationIsm.new("E", 1.0e-4, sat_model)
        ],
        satellites: []
      }

      allocation = %ARAIM.IntegrityAllocation{
        phmi_total: 1.0e-7,
        phmi_vert: 9.8e-8,
        phmi_hor: 2.0e-9,
        pfa_vert: 3.9e-6,
        pfa_hor: 9.0e-8,
        p_threshold_unmonitored: 8.0e-8,
        max_fault_order: 2,
        p_emt: 1.0e-5
      }

      for alg <- [:conservative, :maast_automatic, :add_first_pass] do
        expected = fx[Atom.to_string(alg)]
        assert {:ok, simple} = ARAIM.araim_with_algorithm(geometry, ism, allocation, alg)
        if alg == :conservative, do: assert(ARAIM.araim(geometry, ism, allocation) === {:ok, simple})
        assert {:ok, %AraimDetailedResult{} = detailed} = ARAIM.araim_detailed(geometry, ism, allocation, alg)
        assert detailed.result === simple
        assert detailed.result.hpl_m === CoreGolden.f(expected["hpl_m"])
        assert detailed.result.vpl_m === CoreGolden.f(expected["vpl_m"])
        assert detailed.result.emt_m === CoreGolden.f(expected["emt_m"])
        assert detailed.result.p_unmonitored === CoreGolden.f(expected["p_unmonitored"])
        assert detailed.result.available === expected["available"]
        assert detailed.mode_statuses === Enum.map(expected["mode_statuses"], &String.to_existing_atom/1)
      end

      capped_allocation = %{allocation | max_fault_order: 0}
      assert {:ok, capped} = ARAIM.araim(geometry, ism, capped_allocation)
      assert length(capped.fault_modes) === fx["capped_default"]["fault_modes"]
      assert capped.p_unmonitored === CoreGolden.f(fx["capped_default"]["p_unmonitored"])

      assert {:ok, automatic} = ARAIM.araim_with_algorithm(geometry, ism, capped_allocation, :maast_automatic)
      assert length(automatic.fault_modes) > length(capped.fault_modes)
      assert automatic.p_unmonitored === CoreGolden.f(fx["maast_automatic"]["p_unmonitored"])

      small_geometry = ARAIM.Geometry.new(Enum.take(rows, 5), receiver, ["G"])
      small_ism = %ARAIM.Ism{constellations: [hd(ism.constellations)], satellites: []}

      small_alloc = %ARAIM.IntegrityAllocation{
        phmi_total: 1.0e-4,
        phmi_vert: 9.0e-5,
        phmi_hor: 1.0e-5,
        pfa_vert: 3.9e-6,
        pfa_hor: 9.0e-8,
        p_threshold_unmonitored: 1.0e-12,
        max_fault_order: 2,
        p_emt: 1.0e-5
      }

      assert {:ok, small_detailed} = ARAIM.araim_detailed(small_geometry, small_ism, small_alloc, :conservative)
      assert small_detailed.mode_statuses === Enum.map(fx["small_statuses"], &String.to_existing_atom/1)
      assert :unmonitorable in small_detailed.mode_statuses

      assert {:error, :invalid_algorithm} = ARAIM.araim_with_algorithm(geometry, ism, allocation, :bogus)
      assert {:error, :invalid_algorithm} = ARAIM.araim_detailed(geometry, ism, allocation, :bogus)

      assert {:error, :insufficient_geometry} =
               ARAIM.araim_detailed(%{geometry | rows: []}, ism, allocation, :conservative)

      # Newly enforced ISM input limits: range errors, sigma ratios, nominal biases, fault probabilities
      too_small_sigma =
        ARAIM.SatelliteIsmModel.new(1.0, 0.5, 0.75, 1.0e-5, effective_sigma_int_m: 1.0e-31, effective_sigma_acc_m: 1.0)

      too_large_sigma =
        ARAIM.SatelliteIsmModel.new(1.0e31, 0.5, 0.75, 1.0e-5,
          effective_sigma_int_m: 1.0e31,
          effective_sigma_acc_m: 1.0
        )

      too_large_bias =
        ARAIM.SatelliteIsmModel.new(1.0, 0.5, 1.0e31, 1.0e-5, effective_sigma_int_m: 1.5, effective_sigma_acc_m: 1.0)

      too_small_psat =
        ARAIM.SatelliteIsmModel.new(1.0, 0.5, 0.75, 1.0e-101, effective_sigma_int_m: 1.5, effective_sigma_acc_m: 1.0)

      for bad_model <- [too_small_sigma, too_large_sigma, too_large_bias, too_small_psat] do
        bad_ism = %ARAIM.Ism{
          constellations: [
            ARAIM.ConstellationIsm.new("G", 1.0e-4, bad_model),
            ARAIM.ConstellationIsm.new("E", 1.0e-4, sat_model)
          ],
          satellites: []
        }

        assert {:error, :invalid_ism} = ARAIM.araim(geometry, bad_ism, allocation)
        assert {:error, :invalid_ism} = ARAIM.araim_with_algorithm(geometry, bad_ism, allocation, :maast_automatic)
        assert {:error, :invalid_ism} = ARAIM.araim_detailed(geometry, bad_ism, allocation, :add_first_pass)
      end

      bad_pconst_ism = %ARAIM.Ism{
        constellations: [
          ARAIM.ConstellationIsm.new("G", 1.0e-101, sat_model),
          ARAIM.ConstellationIsm.new("E", 1.0e-4, sat_model)
        ],
        satellites: []
      }

      assert {:error, :invalid_ism} = ARAIM.araim(geometry, bad_pconst_ism, allocation)

      ratio_ism = %ARAIM.Ism{
        constellations: ism.constellations,
        satellites: [
          ARAIM.SatelliteIsm.new("G01", 1.0, 0.5, 0.75, 1.0e-5,
            effective_sigma_int_m: 1.0e-8,
            effective_sigma_acc_m: 1.0
          ),
          ARAIM.SatelliteIsm.new("G02", 1.0, 0.5, 0.75, 1.0e-5,
            effective_sigma_int_m: 1.0e8,
            effective_sigma_acc_m: 1.0
          )
        ]
      }

      assert {:error, :invalid_ism} = ARAIM.araim(geometry, ratio_ism, allocation)

      # Newly enforced allocation limits: both phmi_vert and phmi_hor zero; tiny nonzero probabilities
      assert {:error, :invalid_allocation} =
               ARAIM.araim(geometry, ism, %{allocation | phmi_vert: 0.0, phmi_hor: 0.0})

      assert {:error, :invalid_allocation} =
               ARAIM.araim_detailed(geometry, ism, %{allocation | phmi_vert: 0, phmi_hor: 0}, :conservative)

      for bad_alloc <- [
            %{allocation | phmi_total: 1.0e-101},
            %{allocation | pfa_vert: 1.0e-101},
            %{allocation | pfa_hor: 1.0e-101},
            %{allocation | p_threshold_unmonitored: 1.0e-101},
            %{allocation | p_emt: 1.0e-101}
          ] do
        assert {:error, :invalid_allocation} = ARAIM.araim(geometry, ism, bad_alloc)
      end

      # Zero pfa_vert / pfa_hor accepted on an active axis when no fault modes are monitored
      no_modes_zero_pfa = %{allocation | max_fault_order: 0, pfa_vert: 0.0, pfa_hor: 0.0}
      assert {:ok, %ARAIM.Result{}} = ARAIM.araim(geometry, ism, no_modes_zero_pfa)

      # reliability_araim/3 enforces effective range-sigma bounds [1e-30, 1e30] m,
      # sigma_acc_m <= sigma_int_m, and positive finite elevation, and does not check
      # nominal biases, fault probabilities, or allocations.
      assert {:ok, %ReliabilityReport{}} = Reliability.reliability_araim(geometry, ism)

      rel_too_small_sigma =
        ARAIM.SatelliteIsmModel.new(1.0, 0.5, 0.75, 1.0e-5,
          effective_sigma_int_m: 1.0e-31,
          effective_sigma_acc_m: 1.0e-31
        )

      rel_too_large_sigma =
        ARAIM.SatelliteIsmModel.new(1.0e31, 0.5, 0.75, 1.0e-5,
          effective_sigma_int_m: 1.0e31,
          effective_sigma_acc_m: 1.0
        )

      rel_acc_gt_int =
        ARAIM.SatelliteIsmModel.new(1.0, 0.5, 0.75, 1.0e-5,
          effective_sigma_int_m: 1.0,
          effective_sigma_acc_m: 2.0
        )

      for bad_model <- [rel_too_small_sigma, rel_too_large_sigma, rel_acc_gt_int] do
        bad_ism = %ARAIM.Ism{
          constellations: [
            ARAIM.ConstellationIsm.new("G", 1.0e-4, bad_model),
            ARAIM.ConstellationIsm.new("E", 1.0e-4, sat_model)
          ],
          satellites: []
        }

        assert {:error, :invalid_ism} = Reliability.reliability_araim(geometry, bad_ism)
      end

      zero_elev_geometry = %{geometry | rows: [%{hd(rows) | elevation_rad: 0.0} | tl(rows)]}
      assert {:error, :invalid_ism} = Reliability.reliability_araim(zero_elev_geometry, ism)

      unconstrained_non_sigma_ism = %ARAIM.Ism{
        constellations: [
          ARAIM.ConstellationIsm.new(
            "G",
            1.0e-101,
            ARAIM.SatelliteIsmModel.new(1.0, 0.5, 1.0e31, 1.0e-101,
              effective_sigma_int_m: 1.5,
              effective_sigma_acc_m: 1.0
            )
          ),
          ARAIM.ConstellationIsm.new("E", 1.0e-4, sat_model)
        ],
        satellites: []
      }

      assert {:ok, %ReliabilityReport{}} = Reliability.reliability_araim(geometry, unconstrained_non_sigma_ism)
    end
  end

  describe "accurate and Cephes chi-square quantiles" do
    test "match core outputs, boundaries, and QualityError refusals", %{golden: golden} do
      fx = golden["chi2"]

      assert QC.chi2_inv_accurate(0.95, 4) === CoreGolden.f(fx["inv_acc_095_4"])
      assert QC.chi2_isf_accurate(0.05, 4) === CoreGolden.f(fx["isf_acc_005_4"])
      assert QC.chi2_inv_cephes(0.95, 4) === CoreGolden.f(fx["inv_ceph_095_4"])
      assert QC.chi2_isf_cephes(0.05, 4) === CoreGolden.f(fx["isf_ceph_005_4"])
      assert QC.chi2_isf_accurate(1.0e-300, 5) === CoreGolden.f(fx["isf_acc_tail"])
      assert QC.chi2_isf_cephes(1.0e-300, 5) === CoreGolden.f(fx["isf_ceph_tail"])
      assert QC.chi2_inv_accurate(1.0e-300, 5) === CoreGolden.f(fx["inv_acc_tail"])
      assert QC.chi2_inv_cephes(1.0e-300, 5) === CoreGolden.f(fx["inv_ceph_tail"])

      assert QC.chi2_inv_accurate(0.0, 4) === 0.0
      assert QC.chi2_inv_cephes(0.0, 4) === 0.0
      assert QC.chi2_isf_accurate(1.0, 4) === 0.0
      assert QC.chi2_isf_cephes(1.0, 4) === 0.0

      for fun <- [:chi2_inv_accurate, :chi2_inv_cephes] do
        assert %QC.QualityError{kind: :invalid_probability} =
                 assert_raise(QC.QualityError, fn -> apply(QC, fun, [1.0, 4]) end)

        assert %QC.QualityError{kind: :invalid_dof} =
                 assert_raise(QC.QualityError, fn -> apply(QC, fun, [0.95, 0]) end)
      end

      for fun <- [:chi2_isf_accurate, :chi2_isf_cephes] do
        assert %QC.QualityError{kind: :invalid_probability} =
                 assert_raise(QC.QualityError, fn -> apply(QC, fun, [0.0, 4]) end)

        assert %QC.QualityError{kind: :invalid_dof} =
                 assert_raise(QC.QualityError, fn -> apply(QC, fun, [0.05, 0]) end)
      end
    end
  end

  describe "GNSS attitude turn timing, Galileo IOV yaw rate, and stateful Orekit provider" do
    test "evaluations, sequential cache, concurrency, and refusal paths", %{golden: golden} do
      fx = golden["attitude"]
      assert TurnTiming.default() == :geometric

      gravity = ZonalHarmonics.earth()

      {:ok, eh} =
        EcksteinHechlerPropagator.from_mean_elements_with_terms(
          0.0,
          %CircularElements{
            a_km: 26_560.0,
            ex: 0.0,
            ey: 0.0,
            i_rad: 0.409,
            raan_rad: 0.0,
            mean_latitude_argument_rad: 4.9
          },
          gravity,
          :orekit
        )

      traj = OrbitAttitudeTrajectory.from_eckstein_hechler(eh)
      {:ok, gps_iir} = GnssAttitudeLaw.for_block(:gps_iir)
      galileo_rate = GnssAttitudeLaw.galileo_iov_yaw_rate(0.002)

      assert {:ok, geo} = Attitude.gnss_attitude_with_turn_timing(gps_iir, traj, 0.0, :geometric)
      assert_attitude_eval(geo, fx["geometric"])

      assert {:ok, single} = Attitude.gnss_attitude_with_turn_timing(gps_iir, traj, 0.0, :orekit_single_epoch)
      assert_attitude_eval(single, fx["orekit_single"])

      assert {:ok, gal_eval} = Attitude.gnss_attitude_with_turn_timing(galileo_rate, traj, 0.0, :orekit_single_epoch)
      assert_attitude_eval(gal_eval, fx["galileo_iov_yaw_rate"])

      # Sequential stateful provider calls reproduce Orekit's turn cache.
      epochs = CoreGolden.f(fx["seq_epochs"])
      provider = OrekitGnssAttitudeProvider.new(gps_iir)

      for {t, expected} <- Enum.zip(epochs, fx["seq_reused"]) do
        assert {:ok, eval} = OrekitGnssAttitudeProvider.attitude(provider, traj, t)
        assert_attitude_eval(eval, expected)
      end

      for {t, expected} <- Enum.zip(epochs, fx["seq_single"]) do
        assert {:ok, eval} = Attitude.gnss_attitude_with_turn_timing(gps_iir, traj, t, :orekit_single_epoch)
        assert_attitude_eval(eval, expected)
      end

      shared = OrekitGnssAttitudeProvider.new(gps_iir)
      sequential = OrekitGnssAttitudeProvider.new(gps_iir)
      {prime_epochs, [concurrent_epoch]} = Enum.split(epochs, -1)

      for t <- prime_epochs do
        assert OrekitGnssAttitudeProvider.attitude(shared, traj, t) ===
                 OrekitGnssAttitudeProvider.attitude(sequential, traj, t)
      end

      expected =
        Enum.map(1..16, fn _ -> OrekitGnssAttitudeProvider.attitude(sequential, traj, concurrent_epoch) end)

      results =
        1..16
        |> Task.async_stream(
          fn _ -> OrekitGnssAttitudeProvider.attitude(shared, traj, concurrent_epoch) end,
          max_concurrency: 8
        )
        |> Enum.map(fn {:ok, result} -> result end)

      # The first call updates the turn cache. Any task can acquire the provider
      # lock first, so compare the exact bytes and multiplicity of each result.
      assert Enum.frequencies_by(results, &:erlang.term_to_binary/1) ===
               Enum.frequencies_by(expected, &:erlang.term_to_binary/1)

      next = concurrent_epoch + 1.0
      assert {:ok, actual_next} = OrekitGnssAttitudeProvider.attitude(shared, traj, next)
      assert {:ok, expected_next} = OrekitGnssAttitudeProvider.attitude(sequential, traj, next)
      assert :erlang.term_to_binary(actual_next) === :erlang.term_to_binary(expected_next)

      # Radial Sun collinear geometry produces nil nominal_yaw_rad and nil dyb.
      r0_km = CoreGolden.tuple3(fx["radial_sun_r0_km"])
      v0_km_s = CoreGolden.tuple3(fx["radial_sun_v0_km_s"])
      dense_opts = %{IntegratorOptions.default() | dense_output: true, method: :dormand_prince_54}

      {:ok, prop_res} =
        Propagator.propagate_to_with_context({0.0, r0_km, v0_km_s}, 300.0, integration: dense_opts)

      radial_traj = OrbitAttitudeTrajectory.from_dense_output(prop_res.dense)

      assert {:ok, radial_eval} =
               Attitude.gnss_attitude_with_turn_timing(
                 GnssAttitudeLaw.orbit_normal(),
                 radial_traj,
                 0.0,
                 :orekit_single_epoch
               )

      assert_attitude_eval(radial_eval, fx["radial_sun_eval"])
      assert radial_eval.nominal_yaw_rad === nil
      assert radial_eval.dyb === nil

      # Refusal paths across GnssAttitudeError variants.
      assert {:error, %GnssAttitudeError{kind: :invalid_parameter, detail: %{field: "yaw_rate_rad_s", value: +0.0}}} =
               Attitude.gnss_attitude_with_turn_timing(
                 GnssAttitudeLaw.galileo_iov_yaw_rate(0.0),
                 traj,
                 0.0,
                 :orekit_single_epoch
               )

      assert {:error, %GnssAttitudeError{kind: :trajectory_unavailable, detail: %{t_s: 600.0}}} =
               OrekitGnssAttitudeProvider.attitude(OrekitGnssAttitudeProvider.new(gps_iir), radial_traj, 600.0)

      assert {:error, %GnssAttitudeError{kind: :beidou_manufacturer_required, detail: %{t_s: +0.0}}} =
               Attitude.gnss_attitude_with_turn_timing(
                 GnssAttitudeLaw.beidou3_meo_unknown_manufacturer(Attitude.beidou3_cast_meo_turn(), 1.5),
                 traj,
                 0.0,
                 :geometric
               )

      # Radial motion leaves the orbital plane undefined.
      {:ok, degenerate_prop} =
        Propagator.propagate_to_with_context(
          {0.0, {7000.0, 0.0, 0.0}, {-0.001, 0.0, 0.0}},
          60.0,
          integration: dense_opts
        )

      degenerate_traj = OrbitAttitudeTrajectory.from_dense_output(degenerate_prop.dense)

      assert {:error, %GnssAttitudeError{kind: :zero_length, detail: %{field: "position_m x velocity_m_s"}}} =
               Attitude.gnss_attitude_with_turn_timing(
                 GnssAttitudeLaw.orbit_normal(),
                 degenerate_traj,
                 0.0,
                 :geometric
               )

      assert {:error, %GnssAttitudeError{kind: :degenerate_geometry, detail: %{t_s: +0.0}}} =
               Attitude.gnss_attitude_with_turn_timing(gps_iir, radial_traj, 0.0, :orekit_single_epoch)

      assert {:error, %GnssAttitudeError{kind: :degenerate_geometry, detail: %{t_s: +0.0}}} =
               OrekitGnssAttitudeProvider.attitude(OrekitGnssAttitudeProvider.new(gps_iir), radial_traj, 0.0)

      assert {:error, %GnssAttitudeError{kind: :invalid_parameter, detail: %{field: "timing", value: ":bogus_timing"}}} =
               Attitude.gnss_attitude_with_turn_timing(gps_iir, traj, 0.0, :bogus_timing)
    end
  end

  describe "Orekit eclipse lighting ratios and SRP spacecraft constructor" do
    test "eclipse ratios, SRP acceleration, and refusal paths", %{golden: golden} do
      fx = golden["eclipse_srp"]
      sun = {149_597_870_700.0, 0.0, 0.0}
      sat_umbra = {-7_000_000.0, 0.0, 0.0}
      sat_penumbra = {-10_000_000.0, 6_410_000.0, 0.0}
      sat_sunlit = {7_000_000.0, 0.0, 0.0}
      moon_eclipse = {384_400_000.0, 0.0, 0.0}
      sat_lunar = {380_000_000.0, 1_500_000.0, 0.0}
      moon_overlap = {-7_000_000.0 + 384_400_000.0, 6_410_000.0, 0.0}

      assert Eclipse.orekit_earth_lighting_ratio_m(sat_umbra, sun, :spherical) ===
               {:ok, CoreGolden.f(fx["earth_umbra_sph"])}

      assert Eclipse.orekit_earth_lighting_ratio_m(sat_penumbra, sun, :wgs84_oblate) ===
               {:ok, CoreGolden.f(fx["earth_penumbra_wgs84"])}

      assert Eclipse.orekit_earth_lighting_ratio_m(sat_sunlit, sun, :spherical) ===
               {:ok, CoreGolden.f(fx["earth_sunlit_sph"])}

      assert Eclipse.orekit_moon_lighting_ratio_m(sat_lunar, sun, moon_eclipse) ===
               {:ok, CoreGolden.f(fx["moon_partial"])}

      assert Eclipse.orekit_earth_moon_lighting_ratio_m(sat_penumbra, sun, moon_overlap, :wgs84_oblate) ===
               {:ok, CoreGolden.f(fx["earth_moon_lighting"])}

      assert Eclipse.orekit_earth_moon_shadow_fraction_m(sat_penumbra, sun, moon_overlap, :wgs84_oblate) ===
               {:ok, CoreGolden.f(fx["earth_moon_shadow"])}

      assert {:ok, srp_moon} =
               SolarRadiationPressure.with_pressure_and_spacecraft(1.25, 15.0, 1200.0, 4.56e-6, 149_597_870_700.0)

      assert SolarRadiationPressure.au_km(srp_moon) === {:ok, 149_597_870.7}
      srp_no_moon = SolarRadiationPressure.with_moon_eclipse(srp_moon, false)

      refute function_exported?(SolarRadiationPressure, :acceleration_with_orekit_eclipse_m, 3)

      assert SolarRadiationPressure.acceleration_with_orekit_eclipse_m(srp_moon, sat_penumbra, sun, moon_overlap) ===
               {:ok, CoreGolden.tuple3(fx["srp_acc_moon"])}

      assert SolarRadiationPressure.acceleration_with_orekit_eclipse_m(srp_no_moon, sat_penumbra, sun, moon_overlap) ===
               {:ok, CoreGolden.tuple3(fx["srp_acc_no_moon"])}

      assert {:error, %EclipseError{}} = Eclipse.orekit_earth_lighting_ratio_m({0.0, 0.0, 0.0}, sun, :spherical)

      assert {:error, %EclipseError{}} =
               Eclipse.orekit_moon_lighting_ratio_m(moon_eclipse, sun, moon_eclipse)

      assert {:error, %PropagationError{}} =
               SolarRadiationPressure.with_pressure_and_spacecraft(1.25, 0.0, 1200.0, 4.56e-6, 149_597_870_700.0)

      assert {:error, %PropagationError{}} =
               SolarRadiationPressure.with_pressure_and_spacecraft(1.25, 15.0, -1.0, 4.56e-6, 149_597_870_700.0)
    end
  end

  describe "frames: MOD vectors, Skyfield topocentric, Iau2006Rotation, and EarthOrientation" do
    test "transforms, equality, and FrameTransformError refusals", %{golden: golden} do
      fx = golden["frames"]
      dt = {{2020, 6, 24}, {12, 0, 0}}
      vec = {7000.0, -1200.0, 3400.0}

      assert {:ok, to_mod} = Coordinates.gcrs_to_mean_of_date_vector(vec, dt)
      assert to_mod === CoreGolden.tuple3(fx["gcrs_to_mod"])
      assert Coordinates.mean_of_date_to_gcrs_vector(to_mod, dt) === {:ok, CoreGolden.tuple3(fx["mod_to_gcrs"])}

      station = %Geodetic{latitude: 51.4769, longitude: -0.0005, altitude_km: 0.05}
      [az, el, rng] = CoreGolden.f(fx["topocentric_skyfield"])
      expected_look = %LookAngle{azimuth: az, elevation: el, range_km: rng}

      assert Coordinates.itrs_to_topocentric_skyfield({4200.0, 1200.0, 5100.0}, station) === {:ok, expected_look}

      assert Coordinates.itrs_to_topocentric_skyfield(
               {4200.0, 1200.0, 5100.0},
               {51.4769, -0.0005, 0.05}
             ) === {:ok, expected_look}

      assert {:ok, rot_new} =
               Iau2006Rotation.new({2_459_024.5, 0.5}, {2_459_024.5, 0.499_998}, {1.0e-6, 1.5e-6})

      iau_fx = fx["iau_new"]
      assert Iau2006Rotation.gcrs_to_cirs_matrix(rot_new) === Enum.map(iau_fx["gcrs_to_cirs"], &CoreGolden.tuple3/1)
      assert Iau2006Rotation.cirs_to_itrs_matrix(rot_new) === Enum.map(iau_fx["cirs_to_itrs"], &CoreGolden.tuple3/1)
      assert Iau2006Rotation.to_itrs(rot_new, vec) === CoreGolden.tuple3(iau_fx["to_itrs"])
      assert Iau2006Rotation.to_gcrs(rot_new, vec) === CoreGolden.tuple3(iau_fx["to_gcrs"])

      # A component of a rotated vector can be longer than those of the vector
      signs = [-1.79e308, 1.79e308]

      for rotate <- [&Iau2006Rotation.to_itrs/2, &Iau2006Rotation.to_gcrs/2] do
        messages =
          for x <- signs, y <- signs do
            try do
              {_, _, _} = rotate.(rot_new, {x, y, 0.0})
              nil
            rescue
              e in ArgumentError -> e.message
            end
          end

        assert "the rotated vector is not finite" in messages
        assert Enum.all?(messages, &(&1 in [nil, "the rotated vector is not finite"]))
      end

      before = %Iers2010EopSample{
        mjd_utc: 59_024,
        xp_arcsec: 0.12,
        yp_arcsec: 0.34,
        ut1_minus_utc_s: -0.21,
        lod_s: 0.0005,
        dx_arcsec: 0.0,
        dy_arcsec: 0.0
      }

      after_sample = %Iers2010EopSample{
        mjd_utc: 59_025,
        xp_arcsec: 0.13,
        yp_arcsec: 0.35,
        ut1_minus_utc_s: -0.211,
        lod_s: 0.0005,
        dx_arcsec: 0.0,
        dy_arcsec: 0.0
      }

      assert {:ok, rot_utc} = Iau2006Rotation.from_utc({2_459_024.5, 0.5}, before, after_sample)
      assert Iau2006Rotation.to_itrs(rot_utc, vec) === CoreGolden.tuple3(fx["iau_utc_to_itrs"])

      assert {:ok, rot_upper} = Iau2006Rotation.from_utc({2_459_025.5, 0.0}, before, after_sample)
      assert Iau2006Rotation.to_gcrs(rot_upper, vec) === CoreGolden.tuple3(fx["iau_upper_to_gcrs"])

      pre72_lo = %Iers2010EopSample{
        mjd_utc: 38_761,
        xp_arcsec: 0.05,
        yp_arcsec: 0.15,
        ut1_minus_utc_s: 0.01,
        lod_s: 0.0,
        dx_arcsec: 0.0,
        dy_arcsec: 0.0
      }

      pre72_hi = %Iers2010EopSample{
        mjd_utc: 38_762,
        xp_arcsec: 0.06,
        yp_arcsec: 0.16,
        ut1_minus_utc_s: 0.008,
        lod_s: 0.0,
        dx_arcsec: 0.0,
        dy_arcsec: 0.0
      }

      assert {:ok, rot_pre72} = Iau2006Rotation.from_utc({2_438_761.5, 0.25}, pre72_lo, pre72_hi)
      assert Iau2006Rotation.to_itrs(rot_pre72, vec) === CoreGolden.tuple3(fx["iau_pre72_to_itrs"])

      assert {:ok, eop} = Iers.new([before, after_sample])
      assert {:ok, orient} = Iers.orientation_at_utc_mjd(eop, 59_024, 43_200.0)
      assert {:ok, orient_same} = Iers.orientation_at_utc_mjd(eop, 59_024, 43_200.0)
      assert {:ok, orient_other} = Iers.orientation_at_utc_mjd(eop, 59_024, 43_201.0)
      assert orient === orient_same
      refute orient === orient_other
      refute Map.has_key?(orient, :handle)

      assert {:ok, handle} = Iers.orientation_handle_at_utc_mjd(eop, 59_024, 43_200.0)
      assert {:ok, same} = Iers.orientation_handle_at_utc_mjd(eop, 59_024, 43_200.0)
      assert {:ok, other} = Iers.orientation_handle_at_utc_mjd(eop, 59_024, 43_201.0)
      assert EarthOrientationHandle.equal?(handle, same)
      refute EarthOrientationHandle.equal?(handle, other)

      position = {4_500_000.0, 500_000.0, 4_500_000.0}

      assert EarthOrientationHandle.itrf_to_gcrf_position_m(handle, position) ===
               {:ok, CoreGolden.tuple3(fx["itrf_to_gcrf_position_m"])}

      assert {:ok, tdb_handle} = Iers.orientation_handle_at_tdb_seconds(eop, 646_272_000.0)

      assert EarthOrientationHandle.itrf_to_gcrf_position_m(tdb_handle, position) ===
               {:ok, CoreGolden.tuple3(fx["itrf_to_gcrf_position_at_tdb_m"])}

      assert {:error, %FrameTransformError{kind: :ut1_outside_coverage, detail: %{reason: :before_coverage}}} =
               Iers.orientation_handle_at_utc_mjd(eop, 59_023, 0.0)

      assert {:error, %FrameTransformError{kind: :ut1_outside_coverage, detail: %{reason: :before_coverage}}} =
               Iers.orientation_handle_at_tdb_seconds(eop, 0.0)

      # FrameTransformError refusals.
      assert {:error, %FrameTransformError{kind: :invalid_input}} =
               Coordinates.itrs_to_topocentric_skyfield({4200.0, 1200.0, 5100.0}, {95.0, 0.0, 0.0})

      assert {:error, %FrameTransformError{kind: :invalid_input}} =
               Iau2006Rotation.from_utc({2_459_024.5, 0.5}, after_sample, before)

      assert {:error, %FrameTransformError{kind: :invalid_input}} =
               Coordinates.gcrs_to_mean_of_date_vector(vec, {{2020, 13, 1}, {0, 0, 0}})
    end
  end

  describe "Brouwer-Lyddane Orekit terms, gravity SI perturbation, TNW, and Hermite scoring" do
    test "exact outputs and refusal paths", %{golden: golden} do
      fx = golden["analytic_gravity_scoring"]
      bl_fx = fx["bl_orekit"]
      gravity = ZonalHarmonics.earth()

      mean_kep = %KeplerianElements{
        a_km: 7000.0,
        e: 0.03,
        i_rad: 0.7,
        arg_perigee_rad: 0.2,
        raan_rad: 0.3,
        mean_anomaly_rad: 0.4
      }

      assert {:ok, prop_from_mean} =
               BrouwerLyddanePropagator.from_mean_elements_with_orekit_terms(0.0, mean_kep, gravity, 1.0e-17)

      assert {:ok, s0} = BrouwerLyddanePropagator.propagate(prop_from_mean, 0.0)
      assert {:ok, s600} = BrouwerLyddanePropagator.propagate(prop_from_mean, 600.0)
      [s0_p, s0_v] = bl_fx["s0"]
      [s600_p, s600_v] = bl_fx["s600"]
      assert s0 === {0.0, CoreGolden.tuple3(s0_p), CoreGolden.tuple3(s0_v)}
      assert s600 === {600.0, CoreGolden.tuple3(s600_p), CoreGolden.tuple3(s600_v)}

      defaults = MeanConversionOptions.brouwer_lyddane_default()

      assert {:ok, prop_from_state} =
               BrouwerLyddanePropagator.new_with_orekit_terms(s0, gravity, 1.0e-17, defaults)

      assert kep_list(BrouwerLyddanePropagator.mean_elements(prop_from_state)) ===
               CoreGolden.f(bl_fx["from_state_mean"])

      assert {:ok, %MeanElements{elements: mean_el, iterations: iters}} =
               Analytic.brouwer_lyddane_mean_elements_with_orekit_terms(s0, gravity, defaults)

      assert iters === bl_fx["mean_iterations"]
      assert kep_list(mean_el) === CoreGolden.f(bl_fx["mean_elements"])

      assert {:ok, osc_el} = Analytic.brouwer_lyddane_osculating_elements_with_orekit_terms(mean_kep, gravity)
      assert kep_list(osc_el) === CoreGolden.f(bl_fx["osc_elements"])

      # AnalyticPropagationError refusals.
      assert {:error, %AnalyticPropagationError{kind: :not_elliptic}} =
               BrouwerLyddanePropagator.from_mean_elements_with_orekit_terms(
                 0.0,
                 %{mean_kep | e: 1.1},
                 gravity,
                 0.0
               )

      assert {:error, %AnalyticPropagationError{kind: :invalid_parameter, detail: %{field: "max_iterations"}}} =
               Analytic.brouwer_lyddane_mean_elements_with_orekit_terms(
                 s0,
                 gravity,
                 %{defaults | max_iterations: 0}
               )

      assert {:error, %AnalyticPropagationError{kind: :not_elliptic}} =
               Analytic.brouwer_lyddane_osculating_elements_with_orekit_terms(%{mean_kep | a_km: -7000.0}, gravity)

      # SphericalHarmonicGravity.body_fixed_perturbation_at_si/3
      gfc = """
      begin_of_head ================================================
      product_type               gravity_field
      modelname                  TEST_SI
      earth_gravity_constant     3.9860044150e+14
      radius                     6.3781363000e+06
      max_degree                 2
      errors                     no
      norm                       fully_normalized
      tide_system                tide_free
      end_of_head ==================================================
      gfc 0 0 1.0 0.0
      gfc 1 0 0.0 0.0
      gfc 1 1 0.0 0.0
      gfc 2 0 -4.84165371736e-04 0.0
      gfc 2 1 0.0 0.0
      gfc 2 2 2.43914352398e-06 -1.40016683654e-06
      """

      assert {:ok, field} = IcgemGravityField.parse(gfc)
      assert {:ok, shg} = IcgemGravityField.gravity(field, 2, 2)

      assert SphericalHarmonicGravity.body_fixed_perturbation_at_si(shg, {6_800_000.0, 1_200_000.0, 2_100_000.0}, 0.0) ===
               {:ok, {CoreGolden.f(fx["gravity_si"]["potential"]), CoreGolden.tuple3(fx["gravity_si"]["acceleration"])}}

      assert {:error, %PropagationError{}} =
               SphericalHarmonicGravity.body_fixed_perturbation_at_si(shg, {0.0, 0.0, 0.0}, 0.0)

      # OrbitScoring.tnw_components/3
      assert OrbitScoring.tnw_components(
               {1.5, -2.25, 0.75},
               {15_000_000.0, 20_000_000.0, 5_000_000.0},
               {-2_200.0, 1_900.0, 2_400.0}
             ) === {:ok, CoreGolden.tuple3(fx["tnw"])}

      assert {:error, %OrbitScoreError{kind: :invalid_input}} =
               OrbitScoring.tnw_components({1.0, 0.0, 0.0}, {0.0, 0.0, 0.0}, {0.0, 1.0, 0.0})

      # Orbit scoring with a supplied Earth orientation provider
      reference = SP3.load!(@sp3_2026)

      traj_samples =
        reference
        |> SP3.precise_ephemeris_samples()
        |> Enum.filter(&(&1.sat == "G01"))
        |> Enum.map(fn sample ->
          {x, y, z} = sample.position_ecef_m

          %TrajectorySample{
            satellite: "G01",
            epoch: sample.epoch,
            position_ecef_m: {x + 1.0, y - 0.5, z + 0.25},
            clock_s: sample.clock_s
          }
        end)

      origin = hd(traj_samples).epoch
      {:ok, source} = OrbitTrajectory.new("IGc20", origin, traj_samples)

      eop_base = %Iers2010EopSample{
        mjd_utc: 61_159,
        xp_arcsec: 0.0,
        yp_arcsec: 0.0,
        ut1_minus_utc_s: 0.0,
        lod_s: 0.0,
        dx_arcsec: 0.0,
        dy_arcsec: 0.0
      }

      {:ok, zero_eop} = Iers.new([eop_base, %{eop_base | mjd_utc: 61_161}])

      {:ok, eop} =
        fx["eop_rows"]
        |> Enum.map(fn row ->
          %Iers2010EopSample{
            mjd_utc: row["mjd_utc"],
            xp_arcsec: CoreGolden.f(row["xp_arcsec"]),
            yp_arcsec: CoreGolden.f(row["yp_arcsec"]),
            ut1_minus_utc_s: CoreGolden.f(row["ut1_minus_utc_s"]),
            lod_s: CoreGolden.f(row["lod_s"]),
            dx_arcsec: CoreGolden.f(row["dx_arcsec"]),
            dy_arcsec: CoreGolden.f(row["dy_arcsec"])
          }
        end)
        |> Iers.new()

      opts_inertial = %OrbitScoreOptions{horizon_bin_edges_s: [-1.0, 9000.0]}

      assert {:ok, default_report} = OrbitScoring.score_orbit(source, reference, ["G01"], opts_inertial)

      assert {:ok, zero_eop_report} =
               OrbitScoring.score_orbit_with_earth_orientation(source, reference, ["G01"], opts_inertial, zero_eop)

      assert :erlang.term_to_binary(zero_eop_report) === :erlang.term_to_binary(default_report)

      assert {:ok, report_inertial} =
               OrbitScoring.score_orbit_with_earth_orientation(source, reference, ["G01"], opts_inertial, eop)

      bin_i = report_inertial.per_satellite |> hd() |> Map.fetch!(:bins) |> hd()
      assert bin_i.radial.rms_m === CoreGolden.f(fx["hermite_inertial_bin"]["radial_rms"])
      assert bin_i.transverse.rms_m === CoreGolden.f(fx["hermite_inertial_bin"]["transverse_rms"])
      assert bin_i.normal.rms_m === CoreGolden.f(fx["hermite_inertial_bin"]["normal_rms"])
      assert bin_i.orbit_3d.rms_m === CoreGolden.f(fx["hermite_inertial_bin"]["rms_3d"])

      opts_ef = %OrbitScoreOptions{horizon_bin_edges_s: [-1.0, 9000.0], triad: :earth_fixed}

      assert {:ok, report_ef} =
               OrbitScoring.score_orbit_with_hermite_reference(source, reference, ["G01"], opts_ef)

      bin_ef = report_ef.per_satellite |> hd() |> Map.fetch!(:bins) |> hd()
      assert bin_ef.radial.rms_m === CoreGolden.f(fx["hermite_ef_bin"]["radial_rms"])
      assert bin_ef.transverse.rms_m === CoreGolden.f(fx["hermite_ef_bin"]["transverse_rms"])
      assert bin_ef.normal.rms_m === CoreGolden.f(fx["hermite_ef_bin"]["normal_rms"])

      # Refusal: missing orientation for inertial triad.
      assert {:error,
              %OrbitScoreError{
                kind: :invalid_input,
                detail: %{field: "orientation_at", reason: "required for an inertial frame"}
              }} =
               OrbitScoring.score_orbit_with_hermite_reference(source, reference, ["G01"], opts_inertial)

      # Refusal: OrbitScoreError::EarthOrientation from out-of-coverage strict EOP provider.
      old_eop_base = %{eop_base | mjd_utc: 59_020}
      {:ok, old_eop} = Iers.new([old_eop_base, %{old_eop_base | mjd_utc: 59_021}])

      assert {:ok, finite_difference} = OrbitScoring.score_orbit(source, reference, ["G01"], opts_ef)

      assert {:ok, finite_difference_with_provider} =
               OrbitScoring.score_orbit_with_earth_orientation(source, reference, ["G01"], opts_ef, old_eop)

      assert :erlang.term_to_binary(finite_difference_with_provider) === :erlang.term_to_binary(finite_difference)

      assert {:error,
              %OrbitScoreError{
                kind: :earth_orientation,
                detail: %{error: %{kind: :ut1_outside_coverage, detail: %{reason: :after_coverage}}}
              }} =
               OrbitScoring.score_orbit_with_earth_orientation(source, reference, ["G01"], opts_inertial, old_eop)
    end
  end

  describe "DP853 integration, formal orbit parameter covariance, and reduced-orbit GCRS fit" do
    test "DP853 propagation, NormalizedQr formal fits, and reduced-orbit GCRS trust region", %{golden: golden} do
      fx = golden["fits_and_reduced_orbit"]

      # DP853 via IntegratorOptions.method
      dp853_opts = %{IntegratorOptions.default() | method: :dormand_prince_853}
      initial = {0.0, {7000.0, 0.0, 0.0}, {0.0, 7.5, 0.5}}

      assert {:ok, prop_res} =
               Propagator.propagate_to_with_context(initial, 300.0, forces: [:twobody], integration: dp853_opts)

      [dp_p, dp_v] = fx["dp853_state"]
      assert prop_res.final_state === {300.0, CoreGolden.tuple3(dp_p), CoreGolden.tuple3(dp_v)}

      assert %IntegratorOptions{method: :automatic} = automatic = IntegratorOptions.default()

      assert {:ok, auto_result} =
               Propagator.propagate_to_with_context(initial, 300.0, forces: [:twobody], integration: automatic)

      assert :erlang.term_to_binary(auto_result.final_state) === :erlang.term_to_binary(prop_res.final_state)

      # Formal covariance inertial fit + zero-DOF formal covariance
      qr_defaults = NormalizedQrOptions.default()
      qr = fx["normalized_qr_defaults"]

      assert qr_defaults === %NormalizedQrOptions{
               position_scale_m: CoreGolden.f(qr["position_scale_m"]),
               position_tolerance_m: optional_hex(qr["position_tolerance_m"]),
               qr_threshold: CoreGolden.f(qr["qr_threshold"]),
               covariance_threshold: CoreGolden.f(qr["covariance_threshold"]),
               max_evaluations: qr["max_evaluations"],
               force_parameter_scales:
                 Map.new(qr["force_parameter_scales"], fn {name, scale} ->
                   {name, CoreGolden.f(scale)}
                 end)
             }

      assert OrbitParameterEstimator.default() == {:normalized_qr, qr_defaults}
      assert OrbitParameterEstimator.column_scaled() == :column_scaled
      assert OrbitParameterEstimator.normalized_qr() == {:normalized_qr, qr_defaults}

      samples =
        fx["inertial_samples"]
        |> Enum.zip([0, 120, 240, 360, 480])
        |> Enum.map(fn {pos_hex, sec} ->
          %InertialPositionSample{
            epoch: %{time_scale: "TDB", nanos_since_j2000: sec * 1_000_000_000},
            position_gcrf_m: CoreGolden.tuple3(pos_hex)
          }
        end)

      qr_opts = %{qr_defaults | position_tolerance_m: 1.0e-6}

      fit_opts = %OrbitParameterFitOptions{
        forces: [:twobody],
        estimator: OrbitParameterEstimator.normalized_qr(qr_opts)
      }

      assert {:ok, %FormalOrbitParameterFit{formal_covariance: %FormalOrbitParameterCovariance{} = cov} = formal} =
               Parameters.fit_inertial_orbit_parameters_with_formal_covariance(samples, "G01", options: fit_opts)

      expected_in = fx["inertial_formal"]
      assert formal.evaluations === expected_in["evaluations"]
      assert cov.matrix === CoreGolden.f(expected_in["matrix"])
      assert cov.correlation === CoreGolden.f(expected_in["correlation"])
      assert cov.variance_factor === CoreGolden.f(expected_in["variance_factor"])
      assert cov.degrees_of_freedom === expected_in["degrees_of_freedom"]
      assert FormalOrbitParameterFit.sigma(formal, "x_km") === CoreGolden.f(expected_in["sigma_x_km"])
      assert FormalOrbitParameterFit.correlation(formal, "x_km", "vx_km_s") === CoreGolden.f(expected_in["corr_x_vx"])
      assert FormalOrbitParameterFit.sigma(formal, "missing") === nil

      assert {:ok, {formal_valid, nil}} =
               Parameters.fit_inertial_orbit_parameters_with_formal_covariance_and_validity(
                 samples,
                 "G01",
                 :strict,
                 options: fit_opts
               )

      assert formal_valid === formal

      # Zero-DOF formal covariance has variance_factor: nil and degrees_of_freedom: 0, but finite formal sigma.
      assert {:ok, %FormalOrbitParameterFit{formal_covariance: zero_cov} = zero_dof} =
               Parameters.fit_inertial_orbit_parameters_with_formal_covariance(
                 Enum.take(samples, 2),
                 "G01",
                 options: fit_opts
               )

      assert zero_cov.degrees_of_freedom === fx["zero_dof"]["degrees_of_freedom"]
      assert zero_dof.evaluations === fx["zero_dof"]["evaluations"]
      assert zero_cov.variance_factor === nil
      assert FormalOrbitParameterFit.sigma(zero_dof, "x_km") === CoreGolden.f(fx["zero_dof"]["sigma_x_km"])

      # SP3 ECEF formal covariance fit
      sp3 = SP3.load!(@sp3_2026)

      eop_base = %Iers2010EopSample{
        mjd_utc: 61_159,
        xp_arcsec: 0.0,
        yp_arcsec: 0.0,
        ut1_minus_utc_s: 0.0,
        lod_s: 0.0,
        dx_arcsec: 0.0,
        dy_arcsec: 0.0
      }

      {:ok, eop} = Iers.new([eop_base, %{eop_base | mjd_utc: 61_161}])
      sp3_opts = %OrbitParameterFitOptions{forces: [:twobody]}

      assert {:ok, %FormalOrbitParameterFit{formal_covariance: sp3_cov} = sp3_formal} =
               Parameters.fit_sp3_ecef_orbit_parameters_with_formal_covariance(
                 sp3,
                 "G01",
                 options: sp3_opts,
                 orientation_provider: eop
               )

      assert sp3_cov.degrees_of_freedom === fx["sp3_formal"]["degrees_of_freedom"]
      assert sp3_formal.evaluations === fx["sp3_formal"]["evaluations"]
      assert sp3_cov.variance_factor === CoreGolden.f(fx["sp3_formal"]["variance_factor"])
      assert FormalOrbitParameterFit.sigma(sp3_formal, "x_km") === CoreGolden.f(fx["sp3_formal"]["sigma_x_km"])

      assert FormalOrbitParameterFit.correlation(sp3_formal, "x_km", "y_km") ===
               CoreGolden.f(fx["sp3_formal"]["corr_x_y"])

      assert {:ok, {sp3_valid, nil}} =
               Parameters.fit_sp3_ecef_orbit_parameters_with_formal_covariance_and_validity(
                 sp3,
                 "G01",
                 :strict,
                 options: sp3_opts,
                 orientation_provider: eop
               )

      assert sp3_valid === sp3_formal

      # OrbitParameterFitError refusals for invalid NormalizedQrOptions.
      assert {:error,
              %OrbitParameterFitError{
                kind: :fit,
                detail: %{error: %{kind: :propagation, detail: %{source: %{kind: :invalid_input}}}}
              }} =
               Parameters.fit_inertial_orbit_parameters_with_formal_covariance(
                 samples,
                 "G01",
                 options: %{
                   fit_opts
                   | estimator: OrbitParameterEstimator.normalized_qr(%{qr_opts | position_scale_m: 0.0})
                 }
               )

      assert {:error, %OrbitParameterFitError{kind: :invalid_input}} =
               Parameters.fit_inertial_orbit_parameters_with_formal_covariance(
                 samples,
                 "G01",
                 options: %{fit_opts | estimator: :not_an_estimator}
               )

      for expected <- fx["orbit_parameter_fit_integrators"] do
        estimator =
          case expected["estimator"] do
            "normalized_qr" -> OrbitParameterEstimator.normalized_qr()
            "column_scaled" -> :column_scaled
          end

        {integrator, integration} =
          case expected["method"] do
            "default" -> {nil, nil}
            "legacy_rk4" -> {:rk4, nil}
            "runge_kutta_4" -> {:dp54, %{IntegratorOptions.default() | method: :runge_kutta_4}}
            explicit -> {:rk4, %{IntegratorOptions.default() | method: String.to_existing_atom(explicit)}}
          end

        options = %OrbitParameterFitOptions{
          forces: [:twobody],
          estimator: estimator,
          integrator: integrator,
          integrator_options: integration
        }

        assert {:ok, %FormalOrbitParameterFit{fit: fit, evaluations: evaluations}} =
                 Parameters.fit_inertial_orbit_parameters_with_formal_covariance(samples, "G01", options: options)

        assert fit.iterations === expected["iterations"]
        assert evaluations === expected["evaluations"]

        assert fit.initial_state ===
                 {CoreGolden.f(expected["initial_epoch_tdb_seconds"]),
                  CoreGolden.tuple3(expected["initial_position_km"]),
                  CoreGolden.tuple3(expected["initial_velocity_km_s"])}
      end

      # Reduced-orbit GCRS trust-region fit & position_velocity_gcrs_at_offset
      ref_epoch = ~N[2026-04-30 10:00:00]

      truth_elements = %ReducedOrbitElements{
        model: :eccentric_secular,
        epoch: ref_epoch,
        a_m: 26_560_000.0,
        e: 0.01,
        i_rad: 0.96,
        raan_rad: 1.2,
        raan_rate_rad_s: -1.4e-8,
        raan_rate_j2_rad_s: 0.0,
        arg_lat_rad: 0.4,
        mean_motion_rad_s: 1.4585e-4,
        h: 0.006,
        k: 0.008,
        arg_perigee_rad: :math.atan2(0.006, 0.008)
      }

      for field <- [:e, :h, :k, :arg_perigee_rad] do
        incomplete = truth_elements |> Map.from_struct() |> Map.delete(field)
        exception = assert_raise ArgumentError, fn -> struct!(ReducedOrbitElements, incomplete) end
        assert Exception.message(exception) =~ inspect([field])
      end

      offsets = [0.0, 900.0, 1800.0, 2700.0, 3600.0, 4500.0, 5400.0, 6300.0]

      gcrs_samples =
        Enum.map(offsets, fn dt ->
          {:ok, %{position: %{x_m: x, y_m: y, z_m: z}}} =
            ReducedOrbit.position_velocity_gcrs_at_offset(truth_elements, dt, time_scale: "UTC")

          {dt, {x, y, z}}
        end)

      perturbed = %{
        truth_elements
        | a_m: truth_elements.a_m + 200.0,
          i_rad: truth_elements.i_rad + 1.0e-5,
          h: truth_elements.h + 1.0e-5
      }

      scales = [1.0e5, 1.0e-3, 1.0e-3, 1.0e-9, 1.0e-3, 1.0e-3, 1.0e-3, 1.0e-7]

      assert {:ok, fitted_gcrs} =
               ReducedOrbit.fit_gcrs_trust_region(gcrs_samples, perturbed, scales, time_scale: "UTC", max_nfev: 200)

      ro_fx = fx["reduced_orbit_gcrs"]

      assert [
               fitted_gcrs.a_m,
               fitted_gcrs.i_rad,
               fitted_gcrs.raan_rad,
               fitted_gcrs.raan_rate_rad_s,
               fitted_gcrs.h,
               fitted_gcrs.k,
               fitted_gcrs.arg_lat_rad,
               fitted_gcrs.mean_motion_rad_s,
               fitted_gcrs.fit.rms_m,
               fitted_gcrs.fit.max_m
             ] === CoreGolden.f(ro_fx["fitted"])

      extracted = ReducedOrbit.elements(fitted_gcrs)
      assert %ReducedOrbitElements{} = extracted

      assert {:ok, %{position: eval_pos, velocity: eval_vel}} =
               ReducedOrbit.position_velocity_gcrs_at_offset(extracted, 1234.5, time_scale: "UTC")

      assert {eval_pos.x_m, eval_pos.y_m, eval_pos.z_m} === CoreGolden.tuple3(ro_fx["eval_pos_m"])
      assert {eval_vel.vx_m_s, eval_vel.vy_m_s, eval_vel.vz_m_s} === CoreGolden.tuple3(ro_fx["eval_vel_m_s"])

      utc = [time_scale: "UTC"]

      for {function, args} <- [
            fit_gcrs_trust_region: [gcrs_samples, fitted_gcrs, scales, utc],
            position_velocity_gcrs_at_offset: [fitted_gcrs, 0.0, utc]
          ] do
        assert_raise FunctionClauseError, fn -> apply(ReducedOrbit, function, args) end
      end

      assert {:error, {:too_few_samples, 1, 4}} =
               ReducedOrbit.fit_gcrs_trust_region(Enum.take(gcrs_samples, 1), perturbed, scales, utc)

      assert {:error, :invalid_window} =
               ReducedOrbit.fit_gcrs_trust_region(
                 Enum.map(gcrs_samples, fn {_offset, position} -> {0.0, position} end),
                 perturbed,
                 scales,
                 utc
               )

      assert {:error, :fit_did_not_converge} =
               ReducedOrbit.fit_gcrs_trust_region(gcrs_samples, perturbed, scales, max_nfev: 1, time_scale: "UTC")

      for option <- [:gtol, :ftol, :xtol, :max_nfev] do
        field = Atom.to_string(option)

        assert {:error, {:singular, {:invalid_input, ^field, "not positive"}}} =
                 ReducedOrbit.fit_gcrs_trust_region(gcrs_samples, perturbed, scales, Keyword.put(utc, option, 0))
      end

      assert {:error, {:invalid_input, "gtol", "expected a number"}} =
               ReducedOrbit.fit_gcrs_trust_region(gcrs_samples, perturbed, scales, gtol: :bad, time_scale: "UTC")

      assert {:error, {:invalid_input, "xtol", "outside the float range"}} =
               ReducedOrbit.fit_gcrs_trust_region(
                 gcrs_samples,
                 perturbed,
                 scales,
                 xtol: Integer.pow(10, 400),
                 time_scale: "UTC"
               )

      assert {:error, {:invalid_input, "max_nfev", "expected an unsigned 64-bit integer"}} =
               ReducedOrbit.fit_gcrs_trust_region(gcrs_samples, perturbed, scales, max_nfev: 1.5, time_scale: "UTC")

      assert {:error, {:invalid_input, "parameter scales", "length mismatch"}} =
               ReducedOrbit.fit_gcrs_trust_region(gcrs_samples, perturbed, [], utc)

      assert {:error, {:invalid_input, "elements.e", "must be in [0, 1)"}} =
               ReducedOrbit.position_velocity_gcrs_at_offset(%{extracted | e: 1.0}, 0.0, utc)

      assert {:error, {:invalid_input, "time_scale", "required"}} =
               ReducedOrbit.fit_gcrs_trust_region(gcrs_samples, perturbed, scales, [])

      assert {:error, {:invalid_input, "time_scale", "required"}} =
               ReducedOrbit.position_velocity_gcrs_at_offset(extracted, 0.0, [])

      assert {:error, {:unsupported_time_scale, "BAD"}} =
               ReducedOrbit.position_velocity_gcrs_at_offset(extracted, 0.0, time_scale: "BAD")

      assert {:error, {:unsupported_model, "bad_model"}} =
               ReducedOrbit.position_velocity_gcrs_at_offset(%{extracted | model: "bad_model"}, 0.0, utc)
    end
  end

  defp assert_attitude_eval(%GnssAttitudeEvaluation{} = actual, expected) do
    assert actual.mode === String.to_existing_atom(expected["mode"])
    assert actual.yaw_rad === CoreGolden.f(expected["yaw_rad"])
    assert actual.nominal_yaw_rad === optional_hex(expected["nominal_yaw_rad"])
    assert actual.beta_rad === CoreGolden.f(expected["beta_rad"])
    assert actual.orbit_angle_rad === optional_hex(expected["orbit_angle_rad"])
    assert actual.body_x === CoreGolden.tuple3(expected["body_x"])
    assert actual.body_y === CoreGolden.tuple3(expected["body_y"])
    assert actual.body_z === CoreGolden.tuple3(expected["body_z"])

    case expected["dyb"] do
      nil ->
        assert actual.dyb === nil

      dyb ->
        assert actual.dyb === %DybAxes{
                 d: CoreGolden.tuple3(dyb["d"]),
                 y: CoreGolden.tuple3(dyb["y"]),
                 b: CoreGolden.tuple3(dyb["b"])
               }
    end
  end

  defp optional_hex(nil), do: nil
  defp optional_hex(value), do: CoreGolden.f(value)

  defp kep_list(%KeplerianElements{} = k) do
    [k.a_km, k.e, k.i_rad, k.arg_perigee_rad, k.raan_rad, k.mean_anomaly_rad]
  end
end

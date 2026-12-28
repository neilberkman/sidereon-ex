defmodule Sidereon.PositioningModelsTest do
  use ExUnit.Case, async: true

  alias Sidereon.Geodesic.GeodesicError
  alias Sidereon.GNSS.Broadcast
  alias Sidereon.GNSS.Geometry
  alias Sidereon.GNSS.Positioning
  alias Sidereon.GNSS.PrecisePositioning
  alias Sidereon.GNSS.RINEX.Observations
  alias Sidereon.GNSS.RTK.{RelposEpoch, RelposObservation, RelposOptions, RelposRoverFix, RelposStatus, RtklibRelpos}
  alias Sidereon.GNSS.SBAS
  alias Sidereon.GNSS.SP3
  alias Sidereon.GNSS.SPP
  alias Sidereon.GNSS.SSR
  alias Sidereon.GNSS.StaticPositioning
  alias Sidereon.GNSS.Time.ExactEpoch
  alias Sidereon.GNSS.Time.RtklibEpoch
  alias Sidereon.Test.CoreGolden

  @nav Path.join(__DIR__, "fixtures/nav/ESBC00DNK_R_20201770000_01D_MN.rnx")
  @obs Path.join(__DIR__, "fixtures/obs/ESBC00DNK_R_20201770000_01D_30S_MO_trim.rnx")
  @orbit Path.join(__DIR__, "fixtures/sp3/COD0MGXFIN_20201770000_01D_05M_ORB.SP3")

  setup_all do
    {:ok, golden: CoreGolden.load("positioning_models.json")}
  end

  defp assert_bits(actual, expected) do
    assert :erlang.term_to_binary(actual) == :erlang.term_to_binary(CoreGolden.f(expected))
  end

  test "WGS84 differential quantities across the date line and near the antipode", %{golden: g} do
    assert {:ok, d} = Sidereon.geodesic_direct_detailed(47.5, 179.4, 80, 1_200_000)
    assert_bits([d.lat2_deg, d.lon2_deg, d.azi2_deg, d.s12_m, d.a12_deg, d.m12_m, d.scale12, d.scale21], g["direct"])
    assert {:ok, i} = Sidereon.geodesic_inverse_detailed(-17, 2, 17.001, -177.999)
    assert_bits([i.s12_m, i.azi1_deg, i.azi2_deg, i.a12_deg, i.m12_m, i.scale12, i.scale21], g["inverse"])
    assert {:error, %GeodesicError{}} = Sidereon.geodesic_direct_detailed(91, 0, 0, 1)
    assert {:error, %GeodesicError{}} = Sidereon.geodesic_inverse_detailed(0, 0, -91, 1)
  end

  test "TAI drift, split dates during a leap second and UTC coverage", %{golden: g} do
    assert {:ok, offset} = Sidereon.try_find_leap_seconds(2_439_000.75)
    assert_bits(offset, g["offset"])
    assert {:ok, tai} = Sidereon.utc_to_tai_jd(List.to_tuple(CoreGolden.f(g["utc"])))
    assert_bits(Tuple.to_list(tai), g["tai"])
    assert {:ok, utc} = Sidereon.tai_to_utc_jd(tai)
    assert_bits(Tuple.to_list(utc), g["recovered_utc"])

    for result <- [
          Sidereon.try_find_leap_seconds(2_430_000),
          Sidereon.utc_to_tai_jd({2_430_000, 0}),
          Sidereon.tai_to_utc_jd({0, 2_430_000})
        ] do
      assert {:error, %{kind: :invalid_input, detail: %{reason: "out_of_range"}}} = result
    end
  end

  test "checked dates name the input outside the floating-point range" do
    huge = Integer.pow(2, 1024)

    for {field, result} <- [
          {"jd_utc", Sidereon.try_find_leap_seconds(huge)},
          {"utc_jd", Sidereon.utc_to_tai_jd({0, -huge})},
          {"tai_jd", Sidereon.tai_to_utc_jd({huge, 0})}
        ] do
      assert {:error, %{kind: :invalid_input, detail: %{field: ^field, reason: "out_of_range"}}} = result
    end
  end

  test "two-part time conversions return an error for malformed dates" do
    for {field, convert} <- [
          {"utc_jd", &Sidereon.utc_to_tai_jd/1},
          {"tai_jd", &Sidereon.tai_to_utc_jd/1}
        ],
        date <- [{2_457_753.5}, {2_457_753.5, 0, 0}, [2_457_753.5, 0], nil] do
      assert {:error, %{kind: :invalid_input, detail: %{field: ^field, reason: "invalid_parts"}}} = convert.(date)
    end
  end

  test "geodesics name the argument outside the floating-point range" do
    huge = Integer.pow(2, 1024)

    for {field, result} <- [
          {"lat1_deg", Sidereon.geodesic_direct_detailed(huge, 0, 0, 1)},
          {"lon2_deg", Sidereon.geodesic_inverse_detailed(0, 0, 0, -huge)},
          {"s12_m", Sidereon.geodesic_direct(0, 0, 0, huge)},
          {"lat2_deg", Sidereon.geodesic_inverse(0, 0, huge, 0)}
        ] do
      assert {:error, %GeodesicError{field: ^field, reason: "out_of_range"}} = result
    end
  end

  test "checked DOP reports angles and masks outside the floating-point range" do
    huge = Integer.pow(2, 1024)
    assert {:error, {:invalid_input, "elevation_mask_rad", "out_of_range"}} = Geometry.try_dop_rtklib([], huge)
    assert {:error, {:invalid_input, "azimuth_rad", "out_of_range"}} = Geometry.try_dop_rtklib([{-huge, 1}], 0)
    assert {:error, {:invalid_input, "elevation_rad", "out_of_range"}} = Geometry.try_dop_rtklib([[1, huge]], 0)
  end

  test "PPP reports unrepresentable entries in every input buffer" do
    for index <- 0..4, value <- [Integer.pow(2, 1024), -Integer.pow(2, 1024)] do
      args = List.replace_at(List.duplicate([1], 5), index, [value])
      assert {:error, :non_finite_input} = apply(PrecisePositioning, :ppp_filter_update, args)
    end
  end

  test "PPP rejects an exactly singular innovation despite rounded pivots" do
    assert {:error, :singular_innovation} =
             PrecisePositioning.ppp_filter_update([1], [1], [3, 41], [1, 0], [0, 0, 0, 0])
  end

  test "PPP identifies the state with negative posterior variance" do
    <<smallest_positive::float-64>> = <<1::64>>

    assert {:error, {:negative_posterior_variance, 0}} =
             PrecisePositioning.ppp_filter_update([1], [1], [3, 17], [1, 1], [0, 0, 0, smallest_positive])
  end

  test "PPP updates the active block and retains the inactive state's correlations", %{golden: g} do
    assert {:ok, state, covariance} =
             PrecisePositioning.ppp_filter_update(
               [5.1, 0, -1.8],
               [4, 0.1, 0.2, 0.1, 1, 0.3, 0.2, 0.3, 3],
               [0.7, 2, -0.2, 0.6, -0.4, 1.5],
               [0.03, -1.1],
               [0.2, 0.07, 0.07, 0.8]
             )

    assert_bits(state, g["ppp_state"])
    assert_bits(covariance, g["ppp_covariance"])
    assert {:error, :invalid_dimensions} = PrecisePositioning.ppp_filter_update([1], [], [], [], [])
    assert {:error, :singular_innovation} = PrecisePositioning.ppp_filter_update([0], [1], [0], [1], [0])
  end

  test "Galileo model governs assembly and solution of mixed RINEX epochs", %{golden: g} do
    # Recorded with the record selection and the troposphere of RTKLIB.
    nav = Broadcast.load!(@nav, selection_policy: :rtklib_nearest_reference)
    obs = Observations.load!(@obs)
    expected = g["galileo"]

    assert {:ok, [%{galileo_nequick: nil} | _]} =
             SPP.spp_inputs_from_rinex_obs(nav, obs, galileo_ionosphere: :gps_klobuchar)

    # The model of the product is the default.
    assert {:ok, [%{galileo_nequick: %{}, galileo_ionosphere: :broadcast} | _]} =
             SPP.spp_inputs_from_rinex_obs(nav, obs)

    assert {:ok, [%{galileo_nequick: gal} | _]} =
             SPP.spp_inputs_from_rinex_obs(nav, obs, galileo_ionosphere: :nequick_g)

    assert_bits([gal.ai0, gal.ai1, gal.ai2], expected["coefficients"])

    for model <- [:gps_klobuchar, :nequick_g] do
      assert {:ok, [%{solution: {:ok, sol}} | _]} =
               SPP.solve_spp_from_rinex_obs(nav, obs, galileo_ionosphere: model, troposphere_model: :rtklib)

      want = expected[Atom.to_string(model)]
      assert_bits([sol.position.x_m, sol.position.y_m, sol.position.z_m], want["position"])
      assert_bits(sol.rx_clock_s, want["clock"])
    end

    assert {:ok, no_gal} = @nav |> File.read!() |> String.replace(~r/^GAL .*\n/m, "") |> Broadcast.parse()

    for fun <- [&SPP.spp_inputs_from_rinex_obs/3, &SPP.solve_spp_from_rinex_obs/3] do
      assert {:error, {:missing_galileo_nequick_coefficients, 0}} = fun.(no_gal, obs, galileo_ionosphere: :nequick_g)
      assert {:error, {:invalid_option, :galileo_ionosphere}} = fun.(nav, obs, galileo_ionosphere: :unknown)
    end

    assert {:ok, [_ | _]} = SPP.spp_inputs_from_rinex_obs(no_gal, obs, ionosphere: false)

    assert {:ok, [_ | _]} =
             SPP.spp_inputs_from_rinex_obs(no_gal, obs, ionosphere: false, galileo_ionosphere: :nequick_g)
  end

  test "broadcast solves retain the Galileo model of the assembled epoch", %{golden: g} do
    # Recorded with the record selection and the troposphere of RTKLIB.
    nav = Broadcast.load!(@nav, selection_policy: :rtklib_nearest_reference)
    obs = Observations.load!(@obs)

    for selection <- [[], [galileo_ionosphere: :gps_klobuchar], [galileo_ionosphere: :nequick_g]] do
      {:ok, [input | _]} = SPP.spp_inputs_from_rinex_obs(nav, obs, selection)
      {{y, m, d}, {h, min, s}} = input.epoch
      {:ok, exact} = ExactEpoch.from_civil(y, m, d, h, min, s)

      opts = selection ++ mixed_options(nav, input)

      assert input.galileo_ionosphere == Keyword.get(selection, :galileo_ionosphere, :broadcast)
      model = if input.galileo_ionosphere == :gps_klobuchar, do: "gps_klobuchar", else: "nequick_g"
      expected = g["galileo"][model]
      assert {:ok, direct} = Positioning.solve_broadcast(nav, input.observations, input.epoch, opts)
      assert {:ok, precise_time} = Positioning.solve_at_exact_epoch(nav, input.observations, input.epoch, exact, opts)
      assert {:ok, fallback} = Positioning.solve_with_fallback([], nav, input.observations, input.epoch, opts)

      for sol <- [direct, precise_time, fallback.solution] do
        assert_bits([sol.position.x_m, sol.position.y_m, sol.position.z_m], expected["position"])
        assert_bits(sol.rx_clock_s, expected["clock"])
      end
    end
  end

  defp mixed_epoch do
    nav = Broadcast.load!(@nav, selection_policy: :rtklib_nearest_reference)
    {:ok, no_gal} = @nav |> File.read!() |> String.replace(~r/^GAL .*\n/m, "") |> Broadcast.parse()
    {:ok, [input | _]} = SPP.spp_inputs_from_rinex_obs(nav, Observations.load!(@obs))
    {nav, no_gal, input, mixed_options(nav, input)}
  end

  defp mixed_options(nav, input) do
    gps = Broadcast.iono_corrections(nav).gps

    [
      ionosphere: true,
      troposphere: true,
      troposphere_model: :rtklib,
      klobuchar_alpha: gps.alpha,
      klobuchar_beta: gps.beta,
      glonass_channels: input.glonass_channels,
      initial_guess: input.initial_guess
    ]
  end

  test "SBAS broadcast solves use the selected Galileo correction at civil and exact epochs", %{golden: g} do
    {nav, no_gal, input, opts} = mixed_epoch()
    {{y, m, d}, {h, min, s}} = input.epoch
    {:ok, exact} = ExactEpoch.from_civil(y, m, d, h, min, s)
    store = SBAS.new()

    for solve <- [
          &SBAS.solve_broadcast(&1, store, "S120", input.observations, input.epoch, &2),
          &SBAS.solve_broadcast_at_exact_epoch(&1, store, "S120", input.observations, input.epoch, exact, &2)
        ] do
      for model <- [:gps_klobuchar, :nequick_g] do
        assert {:ok, sol} = solve.(nav, [galileo_ionosphere: model] ++ opts)
        expected = g["galileo"]["sbas_" <> Atom.to_string(model)]
        assert_bits([sol.position.x_m, sol.position.y_m, sol.position.z_m], expected["position"])
        assert_bits(sol.rx_clock_s, expected["clock"])
      end

      nequick = [galileo_ionosphere: :nequick_g] ++ opts
      assert {:error, {:missing_galileo_nequick_coefficients, 0}} = solve.(no_gal, nequick)
      plain = Keyword.drop(opts, [:ionosphere, :klobuchar_alpha, :klobuchar_beta])
      assert {:ok, _} = solve.(no_gal, [ionosphere: false] ++ plain)

      # The model may stay in place where the correction is stated to be off.
      off = [ionosphere: false] ++ plain
      assert solve.(no_gal, [galileo_ionosphere: :nequick_g] ++ off) == solve.(no_gal, off)
    end
  end

  test "the precise solve of a fallback takes the coefficients of the second source" do
    {nav, no_gal, input, opts} = mixed_epoch()
    {:ok, sp3} = SP3.load(@orbit)
    solve = &Positioning.solve(sp3, input.observations, input.epoch, &1 ++ opts)
    fallback = &Positioning.solve_with_fallback(&1, &2, input.observations, input.epoch, &3 ++ opts)
    nequick = [galileo_ionosphere: :nequick_g]

    # The precise product alone has no coefficients for the model.
    assert solve.(nequick) == {:error, {:missing_galileo_nequick_coefficients, 0}}
    assert {:ok, stated} = solve.(galileo_nequick: Broadcast.iono_corrections(nav).galileo)
    assert stated.metadata.ionosphere_models["E"] == :nequick_g

    for selection <- [[], nequick] do
      assert {:ok, %{solution: solution, source: {:precise, %{kind: :exact}}}} = fallback.([sp3], nav, selection)
      assert solution.metadata.ionosphere_models["E"] == :nequick_g
    end

    assert {:ok, %{solution: gps_set}} = fallback.([sp3], no_gal, [])
    assert gps_set.metadata.ionosphere_models["E"] == :gps_klobuchar

    for precise <- [[], [sp3]] do
      assert fallback.(precise, no_gal, nequick) == {:error, {:missing_galileo_nequick_coefficients, 0}}
    end
  end

  test "the second solve of a fallback takes options of its own" do
    {nav, _no_gal, input, opts} = mixed_epoch()
    solve = &Positioning.solve_with_fallback([], nav, input.observations, input.epoch, &1 ++ opts)
    {:ok, plain} = Positioning.solve(nav, input.observations, input.epoch, Keyword.put(opts, :troposphere, false))

    assert {:ok, %{solution: ^plain}} = solve.(broadcast_options: [troposphere: false])
    refute match?({:ok, %{solution: ^plain}}, solve.([]))

    for wrong <- [[huber: true], [nequick_g_arithmetic: :fast], [unknown: 1], :all] do
      assert solve.(broadcast_options: wrong) == {:error, {:invalid_option, :broadcast_options}}
    end
  end

  test "NeQuick-G requires GAL data only at corrected Galileo epochs" do
    {:ok, nav} = @nav |> File.read!() |> String.replace(~r/^GAL .*\n/m, "") |> Broadcast.parse()
    {:ok, [first, second | _]} = SPP.spp_inputs_from_rinex_obs(nav, Observations.load!(@obs))
    opts = [ionosphere: true, galileo_ionosphere: :nequick_g]

    assert {:error, {:missing_galileo_nequick_coefficients, 0}} =
             Positioning.solve(nav, first.observations, first.epoch, opts)

    assert {:error, {:missing_galileo_nequick_coefficients, 0}} =
             Positioning.solve_with_doppler(nav, first.observations, [], first.epoch, opts)

    {{y, m, d}, {h, min, s}} = first.epoch
    {:ok, exact} = ExactEpoch.from_civil(y, m, d, h, min, s)

    assert {:error, {:missing_galileo_nequick_coefficients, 0}} =
             Positioning.solve_ssr_at_exact_epoch(nav, SSR.new(), first.observations, first.epoch, exact, opts)

    assert {:error, {:missing_galileo_nequick_coefficients, 0}} =
             Positioning.solve(nav, first.observations, first.epoch, [robust: true, unsafe_unit_weights: true] ++ opts)

    assert {:error, {:missing_galileo_nequick_coefficients, 1}} =
             StaticPositioning.solve(
               nav,
               [
                 {first.observations, first.epoch, galileo_ionosphere: :gps_klobuchar},
                 {second.observations, second.epoch}
               ],
               opts
             )

    assert {:error, {:invalid_option, :galileo_ionosphere}} =
             Positioning.solve(nav, first.observations, first.epoch, galileo_ionosphere: :unknown)

    assert {:error, {:missing_galileo_nequick_coefficients, 0}} =
             Positioning.solve(nav, first.observations, first.epoch, galileo_ionosphere: :nequick_g)

    assert {:ok, _} = Positioning.solve(nav, first.observations, first.epoch, galileo_ionosphere: :gps_klobuchar)

    gps = Enum.filter(first.observations, fn {id, _} -> String.starts_with?(id, "G") end)
    assert {:ok, _} = Positioning.solve(nav, gps, first.epoch, [initial_guess: first.initial_guess] ++ opts)
  end

  test "RTKLIB numbering includes QZSS and SBAS broadcast PRNs", %{golden: g} do
    numbers = g["relpos"]["satellites"]
    assert RtklibRelpos.rtklib_maxsat() == length(numbers)

    for [system, prn, sat] <- numbers do
      assert RtklibRelpos.rtklib_satellite_number(system, prn) == sat
      assert RtklibRelpos.rtklib_satellite_system(sat) == {system, prn}
    end

    assert is_nil(RtklibRelpos.rtklib_satellite_system(0))
    assert is_nil(RtklibRelpos.rtklib_satellite_number("G", 33))
    assert is_nil(RelposStatus.from_rtklib_code(3))

    for status <- [:none, :fixed, :float, :differential, :single] do
      assert status == status |> RelposStatus.rtklib_code() |> RelposStatus.from_rtklib_code()
    end
  end

  test "relative filters reject option integers outside the native range" do
    assert {:error, {:invalid_options, _}} = RtklibRelpos.new(%{RelposOptions.default() | max_outage: 4_294_967_296})
  end

  defp relative_filter(g) do
    defaults = RelposOptions.default()
    assert {:ok, _filter} = RtklibRelpos.new(defaults)
    data = g["relpos"]
    base = CoreGolden.tuple3(data["base"])

    options = %{
      defaults
      | dynamics: false,
        mode: :static,
        systems: ["G"],
        frequencies: 1,
        ambiguity_mode: :off,
        base_ecef_m: base
    }

    assert {:ok, initial} = RtklibRelpos.new(options)
    {initial, data, base}
  end

  test "relative observations reject PRNs, codes and loss-of-lock indicators outside their integer widths", %{golden: g} do
    {filter, data, _} = relative_filter(g)
    {:ok, time} = RtklibEpoch.new(hd(data["epochs"])["time"], 0.25)
    row = RelposObservation.new("G", 1, :rover, time)
    fix = %{RelposRoverFix.new(true, time, CoreGolden.tuple3(data["rover"])) | azimuth_elevation_rad: [{1.0, 0.9}]}

    for invalid <- [
          %{row | prn: 65_537},
          %{row | codes: {257, 0, 0}},
          %{row | lli: {0, 256, 0}},
          %{row | codes: {0, 0, -1}},
          %{row | satellite_health: Integer.pow(2, 31)}
        ] do
      assert {:error, :invalid_epoch} = RtklibRelpos.update(filter, RelposEpoch.new([invalid], fix))
    end

    assert {:error, :invalid_epoch} = RtklibRelpos.update(filter, RelposEpoch.new([row], %{fix | satellites: 256}))
    assert RtklibRelpos.relative_epochs(filter) == 0
  end

  test "relative updates return an error for PRNs beyond unsigned 32-bit range", %{golden: g} do
    {filter, data, _} = relative_filter(g)
    {:ok, time} = RtklibEpoch.new(hd(data["epochs"])["time"], 0.25)
    fix = RelposRoverFix.new(false, time, CoreGolden.tuple3(data["rover"]))

    for prn <- [4_294_967_297, Integer.pow(2, 1024)] do
      row = RelposObservation.new("G", prn, :rover, time)
      assert {:error, :invalid_epoch} = RtklibRelpos.update(filter, RelposEpoch.new([row], fix))
    end
  end

  test "relative epochs retain the float and fixed state and full covariance", %{golden: g} do
    {initial, data, base} = relative_filter(g)

    Enum.reduce(data["epochs"], initial, fn expected, filter ->
      {:ok, time} = RtklibEpoch.new(expected["time"], 0.25)

      rows =
        for receiver <- [:rover, :base], {pos, prn} <- Enum.with_index(data["positions"], 1) do
          %{
            RelposObservation.new("G", prn, receiver, time)
            | codes: {1, 0, 0},
              frequency_hz: {1_575_420_000.0, 0.0, 0.0},
              carrier_phase_cycles: {110_000_000.5, 0.0, 0.0},
              pseudorange_m: {21_000_000.0, 0.0, 0.0},
              satellite_position_m: CoreGolden.tuple3(pos),
              satellite_health: 0
          }
        end

      fix = RelposRoverFix.new(true, time, CoreGolden.tuple3(data["rover"]))
      count = length(data["positions"])
      assert {:error, {:rover_angles, ^count, 0}} = RtklibRelpos.update(filter, RelposEpoch.new(rows, fix))
      epoch = RelposEpoch.new(rows, %{fix | azimuth_elevation_rad: List.duplicate({1.0, 0.9}, count)})
      assert {:ok, next, solved} = RtklibRelpos.update(filter, epoch)
      assert solved == expected["solved"]
      assert RtklibRelpos.relative_epochs(next) == expected["count"]
      assert RtklibRelpos.relative_epochs(filter) == expected["count"] - 1
      assert RtklibRelpos.base_ecef_m(next) === base
      assert_bits(Tuple.to_list(RtklibRelpos.position_ecef_m(next)), expected["position"])
      assert_sparse(RtklibRelpos.state(next), expected["state"])
      assert_sparse(RtklibRelpos.covariance(next), expected["covariance"])
      assert_bits(RtklibRelpos.fixed_state(next), expected["fixed_state"])
      assert_bits(RtklibRelpos.fixed_covariance(next), expected["fixed_covariance"])
      assert_bits(RtklibRelpos.ratio(next), expected["ratio"])
      assert RtklibRelpos.status(next) == RelposStatus.from_rtklib_code(expected["status"])
      assert RtklibRelpos.fix_count(next) == expected["fix_count"]
      assert RtklibRelpos.satellites(next) == expected["satellites"]

      assert Enum.filter(1..RtklibRelpos.rtklib_maxsat(), &RtklibRelpos.valid_satellite(next, &1, 0)) ==
               expected["valid"]

      next
    end)
  end

  defp assert_sparse(values, expected) do
    assert length(values) == expected["length"]
    entries = Map.new(expected["entries"], fn [i, bits] -> {i, CoreGolden.f(bits)} end)

    for {value, index} <- Enum.with_index(values) do
      assert <<value::float-64>> == <<Map.get(entries, index, 0.0)::float-64>>
    end
  end
end

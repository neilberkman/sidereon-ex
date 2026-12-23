defmodule Sidereon.IdleOptionsTest do
  @moduledoc """
  An option that a function knows but that cannot apply with the others stated is
  refused by its name. A value that agrees with what happens anyway is accepted.
  """
  use ExUnit.Case, async: true

  alias Sidereon.Astro.Observe
  alias Sidereon.GeodeticTimeSeries
  alias Sidereon.GeodeticTimeSeries.TrajectoryModel
  alias Sidereon.GNSS.Broadcast
  alias Sidereon.GNSS.Ntrip
  alias Sidereon.GNSS.Observables
  alias Sidereon.GNSS.Positioning
  alias Sidereon.GNSS.Positioning.RtklibSppError
  alias Sidereon.GNSS.QC
  alias Sidereon.GNSS.RINEX.Observations
  alias Sidereon.GNSS.SBAS
  alias Sidereon.GNSS.SP3
  alias Sidereon.GNSS.SPP
  alias Sidereon.GNSS.StaticPositioning
  alias Sidereon.GNSS.Time.RtklibEpoch
  alias Sidereon.LeastSquares
  alias Sidereon.SGP4
  alias Sidereon.SourceLocalization

  @fixtures Path.join(__DIR__, "fixtures")
  @epoch ~N[2020-06-25 00:00:00]
  @alpha {1.0e-8, 0.0, 0.0, 0.0}

  setup_all do
    nav = Broadcast.load!(Path.join(@fixtures, "nav/ESBC00DNK_R_20201770000_01D_MN.rnx"))
    obs = Observations.load!(Path.join(@fixtures, "obs/ESBC00DNK_R_20201770000_01D_30S_MO_trim.rnx"))
    {:ok, [first | _]} = SPP.spp_inputs_from_rinex_obs(nav, obs, codes: %{"G" => ["C1C"]})

    {:ok,
     nav: nav,
     obs: obs,
     sp3: SP3.load!(Path.join(@fixtures, "sp3/COD0MGXFIN_20201770000_01D_05M_ORB.SP3")),
     rows: first.observations,
     opts: [initial_guess: first.initial_guess]}
  end

  describe "the atmosphere of the pseudorange solves" do
    @ionosphere [
      klobuchar_alpha: @alpha,
      klobuchar_beta: @alpha,
      glonass_channels: %{1 => 1},
      galileo_ionosphere: :nequick_g
    ]
    @surface [pressure_hpa: 900.0, temperature_k: 280.0, relative_humidity: 0.2]

    test "settings need their correction", ctx do
      off = [ionosphere: false, troposphere: false]
      {x, y, z, _} = ctx.opts[:initial_guess]

      solves = [
        {ctx.opts, &Positioning.solve(ctx.nav, ctx.rows, @epoch, &1)},
        {ctx.opts, &Positioning.solve_with_fallback([], ctx.nav, ctx.rows, @epoch, &1)},
        {ctx.opts, &QC.fde(ctx.nav, ctx.rows, @epoch, &1)},
        {off, &SPP.solve_spp_from_rinex_obs(ctx.nav, ctx.obs, &1)},
        {ctx.opts ++ off, &SBAS.solve_broadcast(ctx.nav, SBAS.new(), "S120", ctx.rows, @epoch, &1)},
        {[initial_position: {x, y, z}], &StaticPositioning.solve(ctx.nav, [{ctx.rows, @epoch}], &1)}
      ]

      for {base, solve} <- solves do
        assert {:ok, _} = solve.(base)

        for {key, _} = option <- @ionosphere ++ @surface do
          assert solve.([option | base]) == {:error, {:invalid_option, key}}
        end

        assert {:ok, _} = solve.([galileo_ionosphere: :gps_klobuchar, nequick_g_arithmetic: :exact] ++ base)

        assert solve.([troposphere_model: :rtklib] ++ base) in [
                 {:error, {:invalid_option, :troposphere_model}},
                 solve.(base)
               ]
      end
    end

    test "an empty channel map states nothing", ctx do
      solve = &Positioning.solve(ctx.nav, ctx.rows, @epoch, &1 ++ ctx.opts)
      assert solve.(glonass_channels: %{}) == solve.([])
    end

    test "the RTKLIB troposphere takes no surface values", ctx do
      solve = &Positioning.solve(ctx.nav, ctx.rows, @epoch, [troposphere: true] ++ &1 ++ ctx.opts)
      assert {:ok, _} = solve.(troposphere_model: :rtklib)
      assert {:ok, _} = solve.([troposphere_model: :saastamoinen_niell] ++ @surface)

      for {key, _} = option <- @surface do
        assert solve.([option, troposphere_model: :rtklib]) == {:error, {:invalid_option, key}}
      end
    end

    test "an epoch that switches a correction off drops the settings of the whole call", ctx do
      on = [ionosphere: true, klobuchar_alpha: @alpha, troposphere: true, pressure_hpa: 900.0]
      off = [ionosphere: false, troposphere: false]
      batch = &Positioning.solve_batch(ctx.sp3, &1, &2 ++ ctx.opts)
      {:ok, [with_both]} = batch.([{ctx.rows, @epoch}], on)
      {:ok, [without]} = batch.([{ctx.rows, @epoch}], [])

      assert batch.([{ctx.rows, @epoch}, {ctx.rows, @epoch, off}], on) == {:ok, [with_both, without]}

      # The settings of the call hold for the epoch that switches the corrections on.
      settings = Keyword.drop(on, [:ionosphere, :troposphere])
      switch = [ionosphere: true, troposphere: true]
      assert batch.([{ctx.rows, @epoch, switch}, {ctx.rows, @epoch}], settings) == {:ok, [with_both, without]}
      assert batch.([{ctx.rows, @epoch}], settings) == {:error, {:invalid_option, :klobuchar_alpha}}

      assert {:error, {:invalid_option, :pressure_hpa}} =
               batch.([{ctx.rows, @epoch, off ++ [pressure_hpa: 900.0]}], on)

      {x, y, z, _} = ctx.opts[:initial_guess]
      static = &StaticPositioning.solve(ctx.sp3, &1, [initial_position: {x, y, z}] ++ &2)
      assert {:ok, _} = static.([{ctx.rows, @epoch}, {ctx.rows, @epoch, off}], on)
      assert {:ok, _} = static.([{ctx.rows, @epoch, switch}, {ctx.rows, @epoch}], settings)
      assert static.([{ctx.rows, @epoch}], settings) == {:error, {:invalid_option, :klobuchar_alpha}}
    end

    test "the SBAS variance model needs the ionosphere", ctx do
      solve = &SBAS.solve_broadcast(ctx.nav, SBAS.new(), "S120", ctx.rows, @epoch, &1 ++ ctx.opts)
      assert {:ok, _} = solve.(sbas_iono_variance_model: :do229)

      assert solve.(sbas_iono_variance_model: :do229, ionosphere: false) ==
               {:error, {:invalid_option, :sbas_iono_variance_model}}
    end

    test "the RTKLIB solve takes coefficients with the ionosphere only", ctx do
      {:ok, epoch} = RtklibEpoch.from_civil(2020, 6, 25, 0, 0, 0.0)

      assert {:error, %RtklibSppError{kind: :invalid_input, message: message}} =
               Positioning.solve_rtklib(ctx.nav, ctx.rows, epoch, klobuchar_alpha: @alpha)

      assert message =~ "klobuchar_alpha"
    end
  end

  test "the variance model needs weight entries, and its CN0 the CN0 model", ctx do
    for weights <- [:solution, :unit, Map.new(ctx.rows, fn {sat, _} -> {sat, 1.0} end)] do
      assert QC.fde(ctx.nav, ctx.rows, @epoch, [weights: weights, a: 2.0] ++ ctx.opts) ==
               {:error, {:invalid_option, :a}}
    end

    input = QC.RaimInput.new(["G01", "G02", "G03", "G04", "G05"], [0.1, 0.2, 0.0, 0.1, 0.1])
    entries = for {sat, _} <- Enum.zip(input.used_sats, 1..5), do: {sat, 50.0}
    refute QC.raim(input, weights: entries, a: 2.0, n_systems: 1) == QC.raim(input, weights: entries, n_systems: 1)
    assert_raise ArgumentError, ~r/:a/, fn -> QC.raim(input, weights: :unit, a: 2.0, n_systems: 1) end

    assert_raise ArgumentError, ~r/:cn0/, fn -> QC.sigmas(entries, cn0: 40.0) end
    assert %{} = QC.sigmas(entries, model: :elevation_cn0, cn0: 40.0)
  end

  test "media settings need their correction", ctx do
    {x, y, z, _} = ctx.opts[:initial_guess]
    {sat, _} = hd(ctx.rows)
    j2000_s = 646_315_200.0
    predict = &Observables.emission_media_batch(ctx.sp3, [{sat, j2000_s}], {x, y, z}, &1)
    assert {:ok, _} = predict.([])

    for option <- [pressure_hpa: 900.0, temperature_k: 280.0, relative_humidity: 0.2, mapping: :niell] do
      {key, _} = option
      assert predict.([option]) == {:error, {:invalid_option, key}}
      assert {:ok, _} = predict.([option, troposphere: true])
      assert predict.([option, troposphere: [pressure_hpa: 950.0]]) == {:error, {:invalid_option, key}}
    end

    klobuchar = {:klobuchar, @alpha, @alpha}
    refute predict.(ionosphere: klobuchar, carrier_hz: 1.2e9) == predict.(ionosphere: klobuchar)
    assert predict.(carrier_hz: 1.2e9) == {:error, {:invalid_option, :carrier_hz}}
  end

  test "a loss scale needs a loss that has one" do
    problem = %{kind: :linear, a: [[1.0, 1.0], [1.0, 2.0], [1.0, 3.0]], b: [3.0, 5.0, 7.5]}
    assert LeastSquares.least_squares(problem, f_scale: 0.1) == {:error, {:invalid_option, :f_scale}}
    assert {:ok, _} = LeastSquares.least_squares(problem, f_scale: 1.0)
    assert {:ok, _} = LeastSquares.least_squares(problem, f_scale: 0.1, loss: :soft_l1)

    assert SGP4.fit_tle([], f_scale: 0.1) == {:error, {:invalid_option, :f_scale}}

    assert SGP4.fit_tle([], use_velocity: false, velocity_weight_s: 10.0) ==
             {:error, {:invalid_option, :velocity_weight_s}}

    samples = for year <- 0..9, do: {2020.0 + year / 10, {0.01 * year, 0.0, 0.002 * year}}
    model = %TrajectoryModel{}

    assert GeodeticTimeSeries.fit_trajectory(samples, model, f_scale_m: 0.1) ==
             {:error, {:invalid_option, :f_scale_m}}

    refute match?(
             {:error, {:invalid_option, _}},
             GeodeticTimeSeries.fit_trajectory(samples, model, f_scale_m: 0.1, loss: :soft_l1)
           )

    sensors =
      Enum.map(
        [[0.0, 0.0, 0.0], [1200.0, 0.0, 0.0], [0.0, 900.0, 0.0], [0.0, 0.0, 700.0], [1100.0, 800.0, 600.0]],
        &SourceLocalization.sensor/1
      )

    times = [1.3, 2.7, 2.1, 1.9, 2.9]
    locate = &SourceLocalization.locate_source(sensors, times, 343.0, &1)
    assert locate.(f_scale_s: 0.1) == {:error, {:invalid_option, :f_scale_s}}
    refute match?({:error, {:invalid_option, _}}, locate.(f_scale_s: 1.0))
    refute match?({:error, {:invalid_option, _}}, locate.(f_scale_s: 0.1, loss: :soft_l1))
  end

  test "the analytic Sun and Moon take only the refraction" do
    observe = &Observe.observe({40.0, -105.0, 1.6}, ~U[2025-03-20 12:00:00Z], :sun, &1)
    assert {:ok, plain} = observe.([])
    assert observe.(deflection: false, aberration: false) == {:ok, plain}

    for {key, _} = option <- [polar_motion: {0.1, 0.2}, deflection: true, aberration: true] do
      assert observe.([option]) == {:error, {:unsupported_option, key}}
    end
  end

  test "a scope of the precedence needs the precedence", ctx do
    merge = &SP3.merge([ctx.sp3, ctx.sp3], &1)
    assert merge.(precedence_scope: :satellite_arc) == {:error, {:invalid_merge_policy, :precedence_scope}}
    assert {:ok, _, _} = merge.(precedence_scope: :satellite_arc, combine: :precedence)
    assert {:ok, _, _} = merge.(precedence_scope: :cell)
  end

  test "caster options need the connection that reads them" do
    authorities = [cacertfile: "authorities.pem"]
    assert Ntrip.sourcetable("caster.invalid", authorities) == {:error, {:invalid_option, :cacertfile}}
    assert Ntrip.sourcetable("caster.invalid", mountpoint: "MOUNT") == {:error, {:unsupported_option, :mountpoint}}

    assert Ntrip.sourcetable("caster.invalid", version: :rev1, http_client: __MODULE__) ==
             {:error, {:invalid_option, :http_client}}

    stream = [host: "caster.invalid", mountpoint: "MOUNT"] ++ authorities
    assert Ntrip.Stream.start_link(stream) == {:error, {:invalid_option, :cacertfile}}
    assert_raise ArgumentError, ~r/:cacertfile/, fn -> Ntrip.stream(stream) end
  end
end

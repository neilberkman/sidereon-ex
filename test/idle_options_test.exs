defmodule Sidereon.IdleOptionsTest do
  @moduledoc """
  An option that a function knows but that cannot apply with the others stated is
  refused by its name. Its default, a value that agrees with what happens anyway
  and `nil`, which states nothing, are accepted. So are the data and the model of a
  correction that the caller states to be off.
  """
  use ExUnit.Case, async: true

  alias Sidereon.Astro.Observe
  alias Sidereon.CoreDefaults
  alias Sidereon.GeodeticTimeSeries
  alias Sidereon.GeodeticTimeSeries.TrajectoryModel
  alias Sidereon.GNSS.Broadcast
  alias Sidereon.GNSS.DGNSS
  alias Sidereon.GNSS.Ntrip
  alias Sidereon.GNSS.Observables
  alias Sidereon.GNSS.Positioning
  alias Sidereon.GNSS.Positioning.RtklibSppError
  alias Sidereon.GNSS.QC
  alias Sidereon.GNSS.RINEX.Observations
  alias Sidereon.GNSS.SBAS
  alias Sidereon.GNSS.SBAS.IonoGrid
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
  @klobuchar [klobuchar_alpha: @alpha, klobuchar_beta: @alpha]
  @off [ionosphere: false, troposphere: false]

  setup_all do
    nav = Broadcast.load!(Path.join(@fixtures, "nav/ESBC00DNK_R_20201770000_01D_MN.rnx"))
    obs = Observations.load!(Path.join(@fixtures, "obs/ESBC00DNK_R_20201770000_01D_30S_MO_trim.rnx"))
    {:ok, [first | _]} = SPP.spp_inputs_from_rinex_obs(nav, obs, codes: %{"G" => ["C1C"]})

    {:ok,
     nav: nav,
     obs: obs,
     sp3: SP3.load!(Path.join(@fixtures, "sp3/COD0MGXFIN_20201770000_01D_05M_ORB.SP3")),
     rows: Enum.filter(first.observations, &match?({"G" <> _, _}, &1)),
     guess: [initial_guess: first.initial_guess],
     opts: [initial_guess: first.initial_guess] ++ @off}
  end

  describe "the atmosphere of the pseudorange solves" do
    @ionosphere [
      klobuchar_alpha: @alpha,
      klobuchar_beta: @alpha,
      galileo_ionosphere: :nequick_g
    ]
    @surface [pressure_hpa: 900.0, temperature_k: 280.0, relative_humidity: 0.2]

    test "the settings of a correction that is off may stay in place, and defaults may be stated", ctx do
      {x, y, z, _} = ctx.opts[:initial_guess]

      solves = [
        {ctx.guess, &Positioning.solve(ctx.nav, ctx.rows, @epoch, &1)},
        {@klobuchar ++ ctx.guess, &Positioning.solve(ctx.sp3, ctx.rows, @epoch, &1)},
        {@klobuchar ++ ctx.guess, &Positioning.solve_batch(ctx.sp3, [{ctx.rows, @epoch}], &1)},
        {@klobuchar, &Positioning.solve_batch(ctx.sp3, [{ctx.rows, @epoch, &1}], ctx.guess)},
        {ctx.guess, &Positioning.solve_with_doppler(ctx.nav, ctx.rows, [], @epoch, &1)},
        {ctx.guess, &Positioning.solve_with_fallback([], ctx.nav, ctx.rows, @epoch, &1)},
        {ctx.guess, &QC.fde(ctx.nav, ctx.rows, @epoch, &1)},
        {ctx.guess, &QC.robust_fde(ctx.nav, ctx.rows, @epoch, &1)},
        {[], &SPP.solve_spp_from_rinex_obs(ctx.nav, ctx.obs, &1)},
        {ctx.guess, &SBAS.solve_broadcast(ctx.nav, SBAS.new(), "S120", ctx.rows, @epoch, &1)},
        {[initial_position: {x, y, z}], &StaticPositioning.solve(ctx.nav, [{ctx.rows, @epoch}], &1)}
      ]

      for {base, solve} <- solves do
        assert {:ok, _} = on = solve.(base)
        assert {:ok, _} = off = solve.(@off ++ base)
        refute on == off
        assert solve.([ionosphere: true, troposphere: true] ++ base) == on

        # The solve over RINEX observations reads the coefficients from the navigation file.
        known = Enum.reject(@ionosphere ++ @surface, fn {key, _} -> refused?(solve, base, key) end)
        assert length(known) in [4, 6]
        for option <- known, do: assert(solve.([option | @off ++ base]) == off)

        defaults = [
          galileo_ionosphere: :broadcast,
          nequick_g_arithmetic: :exact,
          troposphere_model: CoreDefaults.get(:positioning, :troposphere_model),
          pressure_hpa: nil
        ]

        for {key, _} = option <- defaults do
          assert solve.([option | base]) == on
          assert solve.([{key, nil} | base]) == on
        end

        if base[:klobuchar_alpha] == nil and not refused?(solve, base, :klobuchar_alpha) do
          assert solve.([klobuchar_alpha: {0.0, 0.0, 0.0, 0.0}, klobuchar_beta: [0, 0, 0, 0]] ++ base) == on
          assert solve.([klobuchar_alpha: @alpha] ++ base) == {:error, {:missing_field, :klobuchar_beta}}
          assert solve.([klobuchar_beta: @alpha] ++ base) == {:error, {:missing_field, :klobuchar_alpha}}
        end

        for switch <- [:ionosphere, :troposphere], value <- [1, "yes"] do
          assert solve.([{switch, value} | base]) == {:error, {:invalid_option, switch}}
        end
      end
    end

    defp refused?(solve, base, key), do: solve.([{key, nil} | base]) == {:error, {:invalid_option, key}}

    test "a precise product without coefficients is refused, and Galileo states one model", ctx do
      solve = &Positioning.solve(ctx.sp3, ctx.rows, @epoch, &1 ++ ctx.guess)
      assert solve.([]) == {:error, :missing_klobuchar_coefficients}
      assert {:ok, _} = solve.(ionosphere: false)
      assert {:ok, fix} = solve.(@klobuchar)
      assert fix.metadata.ionosphere_models == %{"G" => :gps_klobuchar}

      both = [galileo_ionosphere: :gps_klobuchar, galileo_nequick: {120.0, 0.4, 0.01}]

      assert solve.(both ++ @klobuchar) ==
               {:error, {:incompatible_options, [:galileo_ionosphere, :galileo_nequick]}}

      assert solve.([pseudorange_code: :ionosphere_free] ++ @klobuchar) ==
               {:error, {:incompatible_options, [:pseudorange_code, :ionosphere]}}

      assert {:ok, _} = solve.(pseudorange_code: :ionosphere_free, ionosphere: false)
    end

    test "the GLONASS channels give the carrier of the variance without the ionosphere", ctx do
      codes = %{"G" => ["C1C"], "R" => ["C1C"], "E" => ["C1C"], "C" => ["C2I"]}
      {:ok, [%{observations: rows} | _]} = SPP.spp_inputs_from_rinex_obs(ctx.nav, ctx.obs, codes: codes)
      channels = [glonass_channels: Map.new(1..24, &{&1, rem(&1, 7) - 2})]
      {x, y, z, _} = ctx.opts[:initial_guess]
      static = &StaticPositioning.solve(ctx.sp3, &1, [initial_position: {x, y, z}] ++ &2 ++ @off)

      for solve <- [
            &Positioning.solve(ctx.sp3, rows, @epoch, &1 ++ ctx.opts),
            &Positioning.solve_with_fallback([ctx.sp3], ctx.nav, rows, @epoch, &1 ++ ctx.opts),
            &QC.fde(ctx.sp3, rows, @epoch, &1 ++ ctx.opts),
            &QC.robust_fde(ctx.sp3, rows, @epoch, &1 ++ ctx.opts),
            &static.([{rows, @epoch}], &1)
          ] do
        assert {:ok, plain} = solve.([])
        assert {:ok, weighted} = solve.(channels)
        refute weighted == plain
        assert solve.(glonass_channels: %{}) == {:ok, plain}
        assert solve.(glonass_channels: %{1 => :a}) == {:error, {:invalid_option, :glonass_channels}}
      end

      # An epoch without the ionosphere takes the channels of the whole call.
      on = [ionosphere: true] ++ @klobuchar ++ channels
      {:ok, alone} = Positioning.solve(ctx.sp3, rows, @epoch, channels ++ ctx.opts)

      assert {:ok, [_, {:ok, ^alone}]} =
               Positioning.solve_batch(
                 ctx.sp3,
                 [{rows, @epoch}, {rows, @epoch, ionosphere: false}],
                 on ++ ctx.opts
               )

      assert {:ok, one} = static.([{rows, @epoch, ionosphere: false}], on)
      assert static.([{rows, @epoch}], channels) == {:ok, one}
    end

    test "an assembled epoch solves as it is, with each correction on and off", ctx do
      gps = Broadcast.iono_corrections(ctx.nav).gps

      for source <- [ctx.nav, ctx.sp3],
          ionosphere <- [true, false],
          troposphere <- [true, false],
          model <- [:gps_klobuchar, :nequick_g],
          surface <- [[troposphere_model: :rtklib], [troposphere_model: :saastamoinen_niell] ++ @surface],
          # The precise product has no coefficients of its own.
          source == ctx.nav or not ionosphere do
        stated = [ionosphere: ionosphere, troposphere: troposphere, galileo_ionosphere: model] ++ surface
        assert {:ok, [input | _]} = SPP.spp_inputs_from_rinex_obs(source, ctx.obs, stated)
        assert {:ok, [%{solution: {:ok, solution}} | _]} = SPP.solve_spp_from_rinex_obs(source, ctx.obs, stated)
        assert input.corrections == %{ionosphere: ionosphere, troposphere: troposphere}
        {x, y, z, _} = input.initial_guess
        guess = [initial_guess: input.initial_guess]
        position = [initial_position: {x, y, z}]
        {rows, epoch} = {input.observations, input.epoch}

        opts =
          [
            galileo_ionosphere: input.galileo_ionosphere,
            troposphere_model: input.troposphere_model,
            qzss_clock: input.qzss_clock,
            glonass_channels: input.glonass_channels,
            klobuchar_alpha: gps.alpha,
            klobuchar_beta: gps.beta
          ] ++ Map.to_list(input.corrections) ++ Keyword.delete(surface, :troposphere_model)

        precise = if source == ctx.sp3, do: [ctx.sp3], else: []
        assert Positioning.solve(source, rows, epoch, opts ++ guess) == {:ok, solution}
        assert {:ok, fallback} = Positioning.solve_with_fallback(precise, ctx.nav, rows, epoch, opts ++ guess)
        assert fallback.solution == solution
        assert {:ok, _} = QC.fde(source, rows, epoch, opts ++ guess)
        assert {:ok, static} = StaticPositioning.solve(source, [{rows, epoch}], opts ++ position)
        # The static solve takes the model for all its epochs, and an epoch may repeat it.
        whole = [troposphere_model: input.troposphere_model] ++ position
        assert StaticPositioning.solve(source, [{rows, epoch, opts}], whole) == {:ok, static}

        if source == ctx.sp3 do
          assert Positioning.solve_batch(source, [{rows, epoch}], opts ++ guess) == {:ok, [{:ok, solution}]}
          assert Positioning.solve_batch(source, [{rows, epoch, opts}], guess) == {:ok, [{:ok, solution}]}
        else
          assert {:ok, _} = SBAS.solve_broadcast(source, SBAS.new(), "S120", rows, epoch, opts ++ guess)
        end
      end
    end

    test "the solves of the primitives take the data of a correction stated off", ctx do
      data = [
        klobuchar_alpha: @alpha,
        galileo_nequick: {120.0, 0.4, 0.01},
        galileo_ionosphere: :nequick_g
      ]

      for source <- [ctx.nav, ctx.sp3],
          solve <- [
            &Positioning.solve_with_doppler(source, ctx.rows, [], @epoch, &1 ++ ctx.opts),
            &Positioning.solve_with_placement_pseudoranges(source, ctx.rows, Map.new(ctx.rows), @epoch, &1 ++ ctx.opts)
          ],
          {key, _} = option <- data do
        plain = solve.([])
        assert solve.([option, ionosphere: false]) == plain
        assert {:ok, _} = plain
        assert {:error, {:invalid_option, ^key}} = solve.([{key, :malformed}])
      end
    end

    test "the coefficients of BeiDou are refused without the ionosphere, stated off or not", ctx do
      beidou = [beidou_klobuchar: %{alpha: @alpha, beta: @alpha}]
      off = beidou ++ [ionosphere: false]
      refused = {:error, {:option_requires, :beidou_klobuchar, :ionosphere}}
      {x, y, z, _} = ctx.opts[:initial_guess]

      for source <- [ctx.nav, ctx.sp3], opts <- [off] do
        for solve <- [&Positioning.solve/4, &QC.fde/4] do
          assert solve.(source, ctx.rows, @epoch, opts ++ ctx.opts) == refused
        end

        assert Positioning.solve_with_doppler(source, ctx.rows, [], @epoch, opts ++ ctx.opts) == refused
        static = &StaticPositioning.solve(source, &1, &2 ++ [initial_position: {x, y, z}])
        assert static.([{ctx.rows, @epoch}], opts) == refused
        assert static.([{ctx.rows, @epoch, opts}], []) == refused
      end

      batch = &Positioning.solve_batch(ctx.sp3, &1, &2 ++ ctx.opts)
      assert batch.([{ctx.rows, @epoch}], beidou) == refused
      assert batch.([{ctx.rows, @epoch}], off) == refused
      for opts <- [beidou, off], do: assert(batch.([{ctx.rows, @epoch, opts}], []) == refused)

      # Another epoch of the call uses them.
      on = {ctx.rows, @epoch, [ionosphere: true, klobuchar_alpha: @alpha, klobuchar_beta: @alpha]}
      assert {:ok, [{:ok, _}, plain]} = batch.([on, {ctx.rows, @epoch}], off)
      assert plain == Positioning.solve(ctx.sp3, ctx.rows, @epoch, ctx.opts)
    end

    test "a stated SBAS grid takes no other ionosphere", ctx do
      {:ok, t} = Sidereon.GNSS.Time.epoch_to_j2000_seconds(@epoch)

      igps =
        for lat <- 25..80//5,
            lon <- -40..60//if(lat <= 55, do: 5, else: 10),
            do: {lat * 1.0, lon * 1.0, 2.5, 1.0, t - 60.0}

      {:ok, grid} = IonoGrid.new(igps, 1)
      on = [ionosphere: true, troposphere: false, sbas_iono_grid: grid]
      {x, y, z, _} = ctx.opts[:initial_guess]
      coefficients = [klobuchar_alpha: @alpha, klobuchar_beta: @alpha]
      sp3 = [beidou_klobuchar: %{alpha: @alpha, beta: @alpha}, galileo_nequick: {120.0, 0.4, 0.01}]

      for {solve, options} <- [
            {&Positioning.solve(ctx.sp3, ctx.rows, @epoch, &1 ++ ctx.opts), coefficients ++ sp3},
            {&QC.fde(ctx.sp3, ctx.rows, @epoch, &1 ++ ctx.opts), coefficients ++ sp3},
            {&StaticPositioning.solve(ctx.sp3, [{ctx.rows, @epoch}], &1 ++ [initial_position: {x, y, z}]),
             coefficients ++ sp3},
            {&SBAS.solve_broadcast(ctx.nav, SBAS.new(), "S120", ctx.rows, @epoch, &1 ++ ctx.opts),
             coefficients ++ [beidou_klobuchar: %{alpha: @alpha, beta: @alpha}, galileo_ionosphere: :nequick_g]}
          ] do
        assert {:ok, _} = solve.(on)

        for {key, _} = option <- options ++ [nequick_g_arithmetic: :fast] do
          assert solve.([option | on]) == {:error, {:invalid_option, key}}
          off = Keyword.put(on, :ionosphere, false)

          if key == :beidou_klobuchar,
            do: assert(solve.([option | off]) == {:error, {:option_requires, key, :ionosphere}}),
            else: assert(solve.([option | off]) == solve.(off))
        end
      end
    end

    test "an empty list of channels is not stated", ctx do
      for source <- [ctx.nav, ctx.sp3] do
        solve = &Positioning.solve(source, ctx.rows, @epoch, &1 ++ ctx.opts)
        assert {:ok, _} = plain = solve.([])
        assert solve.(glonass_channels: []) == plain
      end

      channels = [ionosphere: true, glonass_channels: Map.new(1..24, &{&1, 0})] ++ @klobuchar
      batch = &Positioning.solve_batch(ctx.sp3, [{ctx.rows, @epoch, &1}], channels ++ ctx.opts)
      assert {:ok, [{:ok, _}]} = plain = batch.([])
      assert batch.(glonass_channels: []) == plain
    end

    test "the RTKLIB troposphere takes no surface values", ctx do
      solve = &Positioning.solve(ctx.nav, ctx.rows, @epoch, [troposphere: true] ++ &1 ++ ctx.opts)
      assert {:ok, _} = solve.(troposphere_model: :rtklib)
      assert {:ok, _} = solve.([troposphere_model: :saastamoinen_niell] ++ @surface)

      for {key, _} = option <- @surface do
        assert solve.([option, troposphere_model: :rtklib]) == {:error, {:invalid_option, key}}
      end

      # The surface values have no default that a caller could state.
      assert solve.(pressure_hpa: 1013.25, troposphere_model: :rtklib) == {:error, {:invalid_option, :pressure_hpa}}
      assert solve.(pressure_hpa: nil, troposphere_model: :rtklib) == solve.(troposphere_model: :rtklib)
    end

    test "an epoch that switches a correction off drops the settings of the whole call", ctx do
      on = [ionosphere: true, troposphere: true] ++ @klobuchar ++ @surface
      off = [ionosphere: false, troposphere: false]
      batch = &Positioning.solve_batch(ctx.sp3, &1, &2 ++ ctx.opts)
      {:ok, [with_both]} = batch.([{ctx.rows, @epoch}], on)
      {:ok, [without]} = batch.([{ctx.rows, @epoch}], [])

      assert batch.([{ctx.rows, @epoch}, {ctx.rows, @epoch, off}], on) == {:ok, [with_both, without]}

      # The settings of the call hold for the epoch that switches the corrections on.
      settings = Keyword.drop(on, [:ionosphere, :troposphere])
      switch = [ionosphere: true, troposphere: true]
      assert batch.([{ctx.rows, @epoch, switch}, {ctx.rows, @epoch}], settings) == {:ok, [with_both, without]}

      # The epoch states that they are off, for itself and beside settings of the call.
      assert batch.([{ctx.rows, @epoch, off ++ [pressure_hpa: 900.0]}], on) == {:ok, [without]}
      assert batch.([{ctx.rows, @epoch, off}], settings) == {:ok, [without]}
      assert batch.([{ctx.rows, @epoch}], off ++ settings) == {:ok, [without]}

      {x, y, z, _} = ctx.opts[:initial_guess]
      static = &StaticPositioning.solve(ctx.sp3, &1, [initial_position: {x, y, z}] ++ &2 ++ off)
      assert {:ok, _} = static.([{ctx.rows, @epoch}, {ctx.rows, @epoch, off}], on)
      assert {:ok, _} = static.([{ctx.rows, @epoch, switch}, {ctx.rows, @epoch}], settings)
      assert {:ok, _} = plain = static.([{ctx.rows, @epoch}], [])
      assert static.([{ctx.rows, @epoch, off}], settings) == plain
      assert static.([{ctx.rows, @epoch, off ++ settings}], []) == plain
      assert static.([{ctx.rows, @epoch}], off ++ settings) == plain
    end

    test "an option of an epoch that is nil keeps the value of the whole call", ctx do
      weights = Map.new(ctx.rows, fn {sat, _} -> {sat, 0.5 + rem(:erlang.phash2(sat), 5)} end)
      channels = Map.new(1..24, &{&1, rem(&1, 7) - 2})

      for {key, call} <- [
            ionosphere: [ionosphere: true] ++ @klobuchar,
            klobuchar_alpha: [ionosphere: true] ++ @klobuchar,
            troposphere: [troposphere: true] ++ @surface,
            pressure_hpa: [troposphere: true] ++ @surface,
            glonass_channels: [glonass_channels: channels],
            huber: [huber: true, huber_k: 0.5],
            huber_k: [huber: true, huber_k: 0.5],
            max_pdop: [max_pdop: 0.5],
            coarse_search: [coarse_search: 4],
            robust: [robust: true, unsafe_unit_weights: true],
            weights: [robust: true, weights: weights],
            initial_guess: [initial_guess: {3.5e6, 5.3e5, 5.2e6, 0.0}]
          ] do
        batch = &Positioning.solve_batch(ctx.sp3, [{ctx.rows, @epoch, &1}], call ++ ctx.opts)
        assert {:ok, [_]} = plain = batch.([])
        assert batch.([{key, nil}]) == plain, inspect(key)
      end

      {x, y, z, _} = ctx.opts[:initial_guess]

      for {key, call} <- [
            ionosphere: [ionosphere: true] ++ @klobuchar,
            troposphere: [troposphere: true] ++ @surface,
            pressure_hpa: [troposphere: true] ++ @surface,
            glonass_channels: [glonass_channels: channels],
            huber: [huber: true, huber_k: 0.5]
          ] do
        static = &StaticPositioning.solve(ctx.sp3, &1, [initial_position: {x, y, z}] ++ call ++ @off)
        assert {:ok, _} = plain = static.([{ctx.rows, @epoch}])
        assert static.([{ctx.rows, @epoch, [{key, nil}]}]) == plain, inspect(key)
        assert static.([%{observations: ctx.rows, epoch: @epoch, opts: [{key, nil}]}]) == plain
      end

      assert Positioning.solve_batch(ctx.sp3, [{ctx.rows, @epoch, [hubr: nil]}], ctx.opts) ==
               {:error, {:invalid_option, :hubr}}
    end

    test "the SBAS variance model needs a grid", ctx do
      solve = &SBAS.solve_broadcast(ctx.nav, SBAS.new(), "S120", ctx.rows, @epoch, &1 ++ ctx.guess)
      assert solve.(sbas_iono_variance_model: :do229) == {:error, {:invalid_option, :sbas_iono_variance_model}}
      assert solve.(sbas_iono_variance_model: :other) == {:error, {:invalid_option, :sbas_iono_variance_model}}

      # It may stay in place where the correction is stated to be off.
      assert solve.(sbas_iono_variance_model: :do229, ionosphere: false) == solve.(ionosphere: false)
    end

    test "the RTKLIB solve takes the coefficients of the product where none are stated", ctx do
      {:ok, epoch} = RtklibEpoch.from_civil(2020, 6, 25, 0, 0, 0.0)
      solve = &Positioning.solve_rtklib(ctx.nav, ctx.rows, epoch, &1)
      gps = Broadcast.iono_corrections(ctx.nav).gps

      assert {:ok, _} = product = solve.([])
      assert solve.(klobuchar_alpha: gps.alpha, klobuchar_beta: gps.beta) == product
      # A period this long has its day at midnight too.
      assert {:ok, _} = stated = solve.(klobuchar_alpha: @alpha, klobuchar_beta: {4.0e5, 0.0, 0.0, 0.0})
      refute stated == product

      assert {:error, %RtklibSppError{kind: :invalid_input, message: message}} = solve.(klobuchar_alpha: @alpha)
      assert message =~ "klobuchar_beta"
      assert solve.(klobuchar_alpha: @alpha, ionosphere: false) == solve.(ionosphere: false)
    end
  end

  describe "the reweighting and the exclusion of the pseudorange solves" do
    test "take nil and their defaults without their switch", ctx do
      variance = CoreDefaults.group(:variance)

      stated =
        CoreDefaults.settings(:robust) ++
          CoreDefaults.settings(:fde) ++
          [unsafe_unit_weights: false, model: :elevation, a: variance.a_m, b: variance.b_m] ++
          [cn0_scale: variance.cn0_scale_m2, weights: nil, cn0: nil, n_systems: nil]

      for solve <- [
            &Positioning.solve(ctx.sp3, ctx.rows, @epoch, &1 ++ ctx.opts),
            &Positioning.solve_batch(ctx.sp3, [{ctx.rows, @epoch}], &1 ++ ctx.opts),
            &Positioning.solve_batch(ctx.sp3, [{ctx.rows, @epoch, &1}], ctx.opts)
          ] do
        assert {:ok, _} = plain = solve.([])
        assert solve.(stated) == plain
        assert solve.(Enum.map(stated, fn {key, _} -> {key, nil} end)) == plain
        assert solve.(unsafe_unit_weights: true) == {:error, {:invalid_option, :unsafe_unit_weights}}
      end

      tuning = CoreDefaults.settings(:robust)
      {x, y, z, _} = ctx.opts[:initial_guess]

      for solve <- [
            &QC.fde(ctx.nav, ctx.rows, @epoch, &1 ++ ctx.opts),
            &Positioning.solve_with_fallback([], ctx.nav, ctx.rows, @epoch, &1 ++ ctx.opts),
            &Positioning.solve_with_doppler(ctx.nav, ctx.rows, [], @epoch, &1 ++ ctx.opts),
            &SBAS.solve_broadcast(ctx.nav, SBAS.new(), "S120", ctx.rows, @epoch, &1 ++ ctx.opts),
            &StaticPositioning.solve(ctx.nav, [{ctx.rows, @epoch}], [initial_position: {x, y, z}] ++ &1 ++ @off)
          ] do
        assert {:ok, _} = plain = solve.([])
        assert solve.([robust: nil, coarse_search: nil] ++ tuning) == plain
        assert solve.(Enum.map(tuning, fn {key, _} -> {key, nil} end)) == plain
        assert {:error, {_, :huber_k}} = solve.(huber_k: 2.0)
      end
    end

    test "nil in the options of an active switch is the default", ctx do
      solve = &Positioning.solve(ctx.sp3, ctx.rows, @epoch, &1 ++ ctx.opts)
      assert {:ok, _} = plain = solve.(huber: true)
      assert solve.(huber: true, huber_k: nil) == plain
    end

    test "an epoch cannot state a setting that it does not use", ctx do
      batch = &Positioning.solve_batch(ctx.sp3, [{ctx.rows, @epoch, &1}, {ctx.rows, @epoch}], &2 ++ ctx.opts)
      assert batch.([huber_k: 2.0], []) == {:error, {:invalid_option, :huber_k}}
      assert batch.([huber: false, huber_k: 2.0], huber: true) == {:error, {:invalid_option, :huber_k}}
      assert batch.([p_fa: 0.01], []) == {:error, {:invalid_option, :p_fa}}
      assert {:ok, _} = batch.([huber: true, huber_k: 2.0], [])
      assert {:ok, _} = batch.([huber_k: 2.0], huber: true)

      assert {:ok, _} = batch.([parallel: true], [])
      assert batch.([parallel: false], []) == {:error, {:unsupported_option, :parallel}}
    end

    test "the reweighted exclusion runs over broadcast orbits too", ctx do
      fde = &QC.fde(ctx.nav, ctx.rows, @epoch, &1 ++ ctx.opts)
      assert {:ok, _} = robust = fde.(robust: true)
      assert robust == QC.robust_fde(ctx.nav, ctx.rows, @epoch, ctx.opts)
      refute robust == fde.([])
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
    assert QC.sigmas(entries, cn0: nil, cn0_scale: CoreDefaults.get(:variance, :cn0_scale_m2)) == QC.sigmas(entries)
    assert_raise ArgumentError, ~r/:cn0/, fn -> QC.raim(input, weights: entries, cn0: 40.0, n_systems: 1) end

    # An entry with a C/N0 of its own takes the C/N0 model, and so the scale.
    [{sat, elevation} | rest] = entries
    measured = [{sat, elevation, 40.0} | rest]
    scale = [cn0_scale: 2500.0]

    for weigh <- [&QC.sigmas/2, &QC.weight_vector/2] do
      assert {scaled, others} = measured |> weigh.(scale) |> Map.pop!(sat)
      assert scaled == weigh.([hd(measured)], [model: :elevation_cn0] ++ scale)[sat]
      refute scaled == weigh.(measured, [])[sat]
      assert others == weigh.(rest, [])
      assert_raise ArgumentError, ~r/:cn0_scale/, fn -> weigh.(entries, scale) end
      assert_raise ArgumentError, ~r/:cn0"?/, fn -> weigh.(measured, cn0: 40.0) end
    end

    refute QC.raim(input, [weights: measured, n_systems: 1] ++ scale) == QC.raim(input, weights: measured, n_systems: 1)
    assert_raise ArgumentError, ~r/:cn0_scale/, fn -> QC.raim(input, [weights: entries, n_systems: 1] ++ scale) end

    # Variances of the measurements are data beside any weights.
    variances = QC.RaimInput.new(input.used_sats, input.residuals_m, [1.0, 2.0, 1.0, 3.0, 1.0])

    for weights <- [:unit, Map.new(input.used_sats, &{&1, 1.0}), entries, measured] do
      assert QC.raim(variances, weights: weights, n_systems: 1) == QC.raim(input, weights: weights, n_systems: 1)
    end

    assert QC.RaimInput.new(input.used_sats, input.residuals_m, []) == input

    measured = for {sat, _} <- ctx.rows, do: {sat, 50.0, 40.0}
    assert {:ok, _} = QC.fde(ctx.nav, ctx.rows, @epoch, [weights: measured, cn0_scale: 4.0] ++ ctx.opts)

    # The solves have an error result.
    weights = for {sat, _} <- ctx.rows, do: {sat, 50.0}

    for {key, _} = option <- [cn0: 40.0, cn0_scale: 4.0],
        solve <- [&QC.fde/4, &QC.robust_fde/4, &Positioning.solve(&1, &2, &3, [robust: true] ++ &4)] do
      assert solve.(ctx.nav, ctx.rows, @epoch, [option, weights: weights] ++ ctx.opts) ==
               {:error, {:invalid_option, key}}
    end
  end

  test "media settings need their correction", ctx do
    {x, y, z, _} = ctx.opts[:initial_guess]
    {sat, _} = hd(ctx.rows)
    j2000_s = 646_315_200.0
    predict = &Observables.emission_media_batch(ctx.sp3, [{sat, j2000_s}], {x, y, z}, &1)
    assert {:ok, _} = predict.([])

    for {key, _} = option <- @surface do
      assert predict.([option]) == {:error, {:option_requires, key, :troposphere}}
      assert predict.([option, troposphere: false]) == predict.([])
      assert {:error, {:missing_field, _}} = predict.([option, troposphere: true])
      assert predict.([option, troposphere: @surface]) == {:error, {:invalid_option, key}}
    end

    assert {:ok, _} = predict.([troposphere: true] ++ @surface)
    defaults = [carrier_hz: CoreDefaults.get(:predict, :carrier_hz), mapping: :niell]
    assert predict.(defaults) == predict.([])
    assert predict.(Enum.map(defaults, fn {key, _} -> {key, nil} end)) == predict.([])

    klobuchar = {:klobuchar, @alpha, @alpha}
    refute predict.(ionosphere: klobuchar, carrier_hz: 1.2e9) == predict.(ionosphere: klobuchar)
    assert predict.(carrier_hz: 1.2e9) == {:error, {:option_requires, :carrier_hz, :ionosphere}}
    assert predict.(carrier_hz: 1.2e9, ionosphere: false) == predict.([])
  end

  test "options of a solve without them may state the default", ctx do
    {x, y, z, _} = ctx.opts[:initial_guess]
    base = Enum.map(ctx.rows, fn {sat, range} -> {sat, range + 3.0} end)
    dgnss = &DGNSS.position(ctx.sp3, {x, y, z}, base, ctx.rows, @epoch, &1 ++ ctx.guess)
    assert {:ok, _} = plain = dgnss.([])

    defaults = [
      ionosphere: false,
      troposphere_model: CoreDefaults.get(:positioning, :troposphere_model),
      klobuchar_alpha: {0.0, 0.0, 0.0, 0.0},
      nequick_g_arithmetic: :exact,
      coarse_search: false,
      beidou_klobuchar: nil,
      max_pdop: nil
    ]

    assert dgnss.(defaults) == plain
    assert dgnss.(pressure_hpa: 900.0) == {:error, {:unsupported_option, :pressure_hpa}}
    off = [ionosphere: false, troposphere: false]
    assert dgnss.(off ++ [klobuchar_alpha: @alpha, galileo_ionosphere: :nequick_g] ++ @surface) == plain
    assert dgnss.(ionosphere: true) == {:error, {:unsupported_option, :ionosphere}}
    assert dgnss.(troposphere: true) == {:error, {:unsupported_option, :troposphere}}
    assert dgnss.(max_pdop: 50.0) == plain

    static = &StaticPositioning.solve(ctx.nav, [{ctx.rows, @epoch, &1}], [initial_position: {x, y, z}] ++ &2)
    assert {:ok, _} = plain = static.([], [])
    assert static.([initial_position: [x, y, z], huber_k: nil, nequick_g_arithmetic: :exact], []) == plain

    # Nothing evaluates NeQuick-G without the coefficients of Galileo or with those of GPS.
    precise = &StaticPositioning.solve(ctx.sp3, [{ctx.rows, @epoch, &1}], [initial_position: {x, y, z}] ++ @klobuchar)
    assert {:ok, _} = precise.([])
    assert precise.(nequick_g_arithmetic: :fast) == {:error, {:invalid_option, :nequick_g_arithmetic}}

    assert static.([nequick_g_arithmetic: :fast], galileo_ionosphere: :gps_klobuchar) ==
             {:error, {:invalid_option, :nequick_g_arithmetic}}
  end

  @tag timeout: 300_000
  test "a static solve takes a setting from the epochs that state it", ctx do
    {:ok, [first, second | _]} = SPP.spp_inputs_from_rinex_obs(ctx.nav, ctx.obs, [])
    # GPS, and for the ionosphere of Galileo one of its satellites in the first epoch.
    pick = fn epoch, sats -> Enum.filter(epoch.observations, fn {sat, _} -> String.starts_with?(sat, sats) end) end
    galileo = first |> pick.("E") |> Enum.take(1)
    {x, y, z, _} = first.initial_guess
    position = [initial_position: {x, y, z}]
    on = [troposphere: true, ionosphere: true]

    solve = fn one, other, opts ->
      rows = pick.(first, "G") ++ if one[:galileo_ionosphere] || opts[:galileo_ionosphere], do: galileo, else: []
      epochs = [{rows, first.epoch, one}, {pick.(second, "G"), second.epoch, other}]
      StaticPositioning.solve(ctx.nav, epochs, opts)
    end

    nequick = [galileo_ionosphere: :nequick_g]

    for {option, other, base} <- [
          {[troposphere_model: :saastamoinen_niell], [troposphere_model: :rtklib], on},
          {[troposphere_model: :rtklib], [troposphere_model: :saastamoinen_niell], on},
          {[qzss_clock: :separate], [qzss_clock: :gps], on},
          {[with_geodetic: false], [with_geodetic: true], on},
          {[huber: true], [huber: false], on},
          {[huber_k: 0.5], [huber_k: 1.5], [huber: true] ++ on},
          {[nequick_g_arithmetic: :fast], [nequick_g_arithmetic: :exact], nequick ++ on}
        ] do
      [{key, _}] = option
      base = base ++ position
      refused = {:error, {:unsupported_option, key}}
      assert {:ok, _} = whole = solve.([], [], option ++ base)
      assert solve.(option, option, base) == whole
      assert solve.(option, [], base) == whole
      assert solve.([], option, base) == whole
      assert solve.(option, option, option ++ base) == whole
      assert solve.(option, other, base) == refused
      if key != :qzss_clock, do: refute(solve.(other, other, base) == whole, inspect(option))
      assert solve.(other, [], option ++ base) == refused
    end

    start = [initial_position: [x, y, z]]
    assert solve.(start, position, on) == solve.([], [], position ++ on)
    assert solve.(start, [initial_position: {x + 1.0, y, z}], on) == {:error, {:unsupported_option, :initial_position}}

    # The model of a correction that an epoch does not apply does not count.
    off = [troposphere: false, ionosphere: false] ++ nequick
    base = nequick ++ position

    for {model, other} <- [
          {[troposphere_model: :saastamoinen_niell], [troposphere_model: :rtklib]},
          {[nequick_g_arithmetic: :fast], [nequick_g_arithmetic: :exact]}
        ] do
      assert {:ok, _} = whole = solve.(on, off, model ++ base)
      assert solve.(on, off ++ other, model ++ base) == whole
      assert solve.(on ++ model, off ++ other, base) == whole
      assert solve.(off ++ other, on ++ model, base) == solve.(off, on, model ++ base)
    end

    assert solve.(on, off ++ [troposphere_model: :other], base) == {:error, {:invalid_option, :troposphere_model}}

    weights =
      &StaticPositioning.solve(
        ctx.nav,
        [%{observations: first.observations, epoch: first.epoch, weights: &1}],
        position
      )

    assert {:ok, _} = weights.(nil)
    assert weights.([]) == {:error, {:invalid_option, :weights}}
  end

  test "a loss scale needs a loss that has one" do
    problem = %{kind: :linear, a: [[1.0, 1.0], [1.0, 2.0], [1.0, 3.0]], b: [3.0, 5.0, 7.5]}
    assert LeastSquares.least_squares(problem, f_scale: 0.1) == {:error, {:invalid_option, :f_scale}}
    assert {:ok, _} = LeastSquares.least_squares(problem, f_scale: 1.0)
    assert LeastSquares.least_squares(problem, f_scale: 1) == LeastSquares.least_squares(problem, [])
    assert LeastSquares.least_squares(problem, f_scale: nil) == LeastSquares.least_squares(problem, [])
    assert {:ok, _} = LeastSquares.least_squares(problem, f_scale: 0.1, loss: :soft_l1)

    assert SGP4.fit_tle([], f_scale: 0.1) == {:error, {:invalid_option, :f_scale}}

    assert SGP4.fit_tle([], use_velocity: false, velocity_weight_s: 10.0) ==
             {:error, {:invalid_option, :velocity_weight_s}}

    refute match?({:error, {:invalid_option, _}}, SGP4.fit_tle([], f_scale: 1, velocity_weight_s: nil))
    assert SGP4.fit_tle([], metadata: [catalog_nr: 5]) == {:error, {:invalid_option, :catalog_nr}}
    assert SGP4.fit_tle([], metadata: %{catalog_nr: 5}) == {:error, {:invalid_option, :catalog_nr}}

    refute match?(
             {:error, {:invalid_option, _}},
             SGP4.fit_tle([], metadata: %{catalog_number: 5, object_name: nil})
           )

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
    assert observe.(deflection: true, aberration: true, polar_motion: nil) == {:ok, plain}
    assert observe.(polar_motion: {0.1, 0.2}) == {:error, {:unsupported_option, :polar_motion}}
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

    for {reconnect, key} <- [{%{max_reconnect: 3}, :max_reconnect}, {[cap: 3], :cap}, {3, :reconnect}] do
      stream = [host: "caster.invalid", mountpoint: "MOUNT", reconnect: reconnect]
      assert Ntrip.Stream.start_link(stream) == {:error, {:invalid_option, key}}
      assert_raise ArgumentError, ~r/:#{key}/, fn -> Ntrip.stream(stream) end
    end
  end
end

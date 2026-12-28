defmodule Sidereon.SourceIonosphereTest do
  @moduledoc """
  The ionosphere that a solve takes from its source: the grid of the GEO of an SBAS-corrected
  source, and the sets of QZSS and NavIC without one of GPS.
  """
  use ExUnit.Case, async: true

  alias Sidereon.GNSS.Broadcast
  alias Sidereon.GNSS.EphemerisSource.WithIonosphere
  alias Sidereon.GNSS.Observables
  alias Sidereon.GNSS.Positioning
  alias Sidereon.GNSS.QC
  alias Sidereon.GNSS.RINEX.Observations
  alias Sidereon.GNSS.SBAS
  alias Sidereon.GNSS.SBAS.IonoGrid
  alias Sidereon.GNSS.SP3
  alias Sidereon.GNSS.SPP
  alias Sidereon.GNSS.StaticPositioning

  @fixtures Path.join(__DIR__, "fixtures")
  @geo "S120"
  @epoch ~N[2020-06-25 00:00:00]
  # Thursday 2020-06-25 00:00:00 GPS time.
  @week 2111
  @tow_s 345_600.0
  @light_m_s 299_792_458.0

  setup_all do
    nav = Broadcast.load!(Path.join(@fixtures, "nav/ESBC00DNK_R_20201770000_01D_MN.rnx"))
    obs = Observations.load!(Path.join(@fixtures, "obs/ESBC00DNK_R_20201770000_01D_30S_MO_trim.rnx"))
    {:ok, [first | _]} = SPP.spp_inputs_from_rinex_obs(nav, obs, codes: %{"G" => ["C1C"], "E" => ["C1C"]})
    store = SBAS.store_from_messages!(grid_messages(@tow_s - 60.0))
    {:ok, grid} = IonoGrid.from_store(store, @geo)

    {:ok,
     nav: nav,
     obs: obs,
     store: store,
     grid: grid,
     source: SBAS.CorrectedEphemeris.new(nav, store, @geo),
     rows: first.observations,
     guess: [initial_guess: first.initial_guess]}
  end

  # The masks of the bands from 60 W to 55 E with every point, and a delay of 1.5 m with
  # GIVEI 5 at each of them.
  defp grid_messages(tow_s) do
    bands = [3, 4, 5]
    ones = Bitwise.bsl(1, 201) - 1
    points = for _ <- 1..15, into: <<>>, do: <<12::9, 5::4>>

    masks = for band <- bands, do: <<0x53, 18::6, 3::4, band::4, 1::2, ones::201, 0::1>>
    delays = for band <- bands, block <- 0..13, do: <<0x53, 26::6, band::4, block::4, points::bitstring, 1::2, 0::7>>

    for bits <- masks ++ delays do
      padding = 8 - rem(bit_size(bits), 8)
      {:binary.bin_to_list(<<bits::bitstring, 0::size(padding)>>), :body_226, @geo, :gpst, @week, tow_s}
    end
  end

  defp single({:ok, [result]}), do: result

  defp models(%{metadata: %{ionosphere_models: models}}), do: models |> Map.values() |> Enum.uniq()

  describe "the grid of the GEO" do
    test "is that of the store, for every solve over the source", ctx do
      stated = [sbas_iono_grid: ctx.grid] ++ ctx.guess
      {x, y, z, _} = ctx.guess[:initial_guess]

      for solve <- [
            &Positioning.solve(ctx.source, ctx.rows, @epoch, &1),
            &single(Positioning.solve_batch(ctx.source, [{ctx.rows, @epoch}], &1)),
            &Positioning.solve_with_doppler(ctx.source, ctx.rows, [], @epoch, &1),
            &SBAS.solve_broadcast(ctx.nav, ctx.store, @geo, ctx.rows, @epoch, &1)
          ] do
        assert {:ok, _} = own = solve.(ctx.guess)
        assert own == solve.(stated)
      end

      assert {:ok, solution} = Positioning.solve(ctx.source, ctx.rows, @epoch, ctx.guess)
      assert models(solution) == [:sbas_grid]

      static = &StaticPositioning.solve(ctx.source, [{ctx.rows, @epoch}], [initial_position: {x, y, z}] ++ &1)
      assert {:ok, _} = own = static.([])
      assert own == static.(sbas_iono_grid: ctx.grid)

      assert {:ok, _} = own = QC.fde(ctx.source, ctx.rows, @epoch, ctx.guess)
      assert own == QC.fde(ctx.source, ctx.rows, @epoch, stated)
    end

    test "gives way to coefficients and models of the caller", ctx do
      solve = &Positioning.solve(ctx.source, ctx.rows, @epoch, &1 ++ ctx.guess)
      gps = Broadcast.iono_corrections(ctx.nav).gps
      klobuchar = [klobuchar_alpha: gps.alpha, klobuchar_beta: gps.beta]

      # The store has no other corrections, so these are solves over the product.
      over_product = &Positioning.solve(ctx.nav, ctx.rows, @epoch, &1 ++ ctx.guess)

      for {opts, expected} <- [
            {klobuchar, [:gps_klobuchar, :nequick_g]},
            {[galileo_ionosphere: :gps_klobuchar], [:gps_klobuchar]},
            {[galileo_ionosphere: :nequick_g], [:gps_klobuchar, :nequick_g]}
          ] do
        assert {:ok, solution} = solve.(opts)
        assert Enum.sort(models(solution)) == expected, inspect(opts)
        assert {:ok, over_product} = over_product.(opts)
        assert solution.position == over_product.position
      end

      {:ok, sets} = WithIonosphere.new(ctx.source, gps: gps)
      assert {:ok, solution} = Positioning.solve(sets, ctx.rows, @epoch, ctx.guess)
      assert models(solution) == [:gps_klobuchar]

      # Without the correction there is no grid either.
      assert solve.(ionosphere: false) == solve.(ionosphere: false, sbas_iono_grid: ctx.grid)
    end

    test "that is too old is left for the coefficients of the product", ctx do
      old = SBAS.store_from_messages!(grid_messages(@tow_s - 600.0))
      source = SBAS.CorrectedEphemeris.new(ctx.nav, old, @geo)
      assert {:ok, solution} = Positioning.solve(source, ctx.rows, @epoch, ctx.guess)
      assert Enum.sort(models(solution)) == [:gps_klobuchar, :nequick_g]
    end

    test "leaves the fast arithmetic of NeQuick-G without use", ctx do
      fast = [nequick_g_arithmetic: :fast]
      unused = {:error, {:invalid_option, :nequick_g_arithmetic}}
      assert Positioning.solve(ctx.source, ctx.rows, @epoch, fast ++ ctx.guess) == unused
      assert SPP.solve_spp_from_rinex_obs(ctx.source, ctx.obs, fast) == unused
      assert SPP.spp_inputs_from_rinex_obs(ctx.source, ctx.obs, fast) == unused
      assert {:ok, _} = Positioning.solve(ctx.nav, ctx.rows, @epoch, fast ++ ctx.guess)
    end

    test "takes the variance model of the caller", ctx do
      model = [sbas_iono_variance_model: :do229]
      {:ok, grid} = IonoGrid.with_variance_model(ctx.grid, :do229)
      assert {:ok, _} = own = Positioning.solve(ctx.source, ctx.rows, @epoch, model ++ ctx.guess)
      assert own == Positioning.solve(ctx.source, ctx.rows, @epoch, [sbas_iono_grid: grid] ++ ctx.guess)
    end

    test "is that of assembled epochs and of the solves of a file", ctx do
      codes = [codes: %{"G" => ["C1C"], "E" => ["C1C"]}]
      assert {:ok, [first | _] = epochs} = SPP.spp_inputs_from_rinex_obs(ctx.source, ctx.obs, codes)
      assert IonoGrid.info(first.sbas_iono_grid) == IonoGrid.info(ctx.grid)

      assert {:ok, [solved | _] = solutions} = SPP.solve_spp_from_rinex_obs(ctx.source, ctx.obs, codes)
      assert length(solutions) == length(epochs)
      assert {:ok, solution} = solved.solution
      assert models(solution) == [:sbas_grid]
      assert {:ok, direct} = Positioning.solve(ctx.source, ctx.rows, @epoch, ctx.guess)
      assert solution.position == direct.position

      # A model for Galileo keeps the coefficients of the product.
      kept = [galileo_ionosphere: :nequick_g] ++ codes
      assert {:ok, [first | _]} = SPP.spp_inputs_from_rinex_obs(ctx.source, ctx.obs, kept)
      assert first.sbas_iono_grid == nil
      assert first.galileo_nequick != nil
    end

    test "belongs to the second solve of a fallback alone", ctx do
      sp3 = SP3.load!(Path.join(@fixtures, "sp3/COD0MGXFIN_20201770000_01D_05M_ORB.SP3"))
      solve = &Positioning.solve_with_fallback(&1, ctx.source, ctx.rows, @epoch, &2 ++ ctx.guess)
      fast = [nequick_g_arithmetic: :fast]

      assert {:ok, %{source: {:broadcast, _}, solution: second}} = solve.([], [])
      assert models(second) == [:sbas_grid]
      assert {:ok, %{source: {:precise, _}, solution: precise}} = solve.([sp3], [])
      assert Enum.sort(models(precise)) == [:gps_klobuchar, :nequick_g]

      # The first solve evaluates NeQuick-G, whatever the second one takes.
      assert {:ok, %{source: {:precise, _}}} = solve.([sp3], fast)
      assert {:ok, %{source: {:precise, _}}} = solve.([sp3], [broadcast_options: [ionosphere: false]] ++ fast)
      both_off = [galileo_nequick: nil, ionosphere: false]
      assert solve.([sp3], both_off ++ fast) == solve.([sp3], both_off)

      # The grid of the second solve is what the variance model needs.
      assert {:ok, _} = solve.([sp3], sbas_iono_variance_model: :do229)

      assert solve.([sp3], sbas_iono_variance_model: :do229, broadcast_options: [ionosphere: false]) ==
               {:error, {:invalid_option, :sbas_iono_variance_model}}
    end
  end

  describe "QZSS and NavIC without GPS" do
    setup do
      text = File.read!(Path.join(@fixtures, "nav/BRDC00WRD_R_20261200800_06H_MN.rnx"))
      # The product without the set of GPS.
      lines = text |> String.split("\n") |> Enum.reject(&String.starts_with?(&1, ["GPSA", "GPSB"]))
      {:ok, nav} = Broadcast.parse(Enum.join(lines, "\n"))
      %{nav: nav}
    end

    # The ranges to the visible satellites of `systems`, for a receiver whose clock is right.
    defp ranges(nav, systems, receiver, epoch) do
      for system <- systems,
          prn <- 1..60,
          satellite = system <> String.pad_leading("#{prn}", 2, "0"),
          {:ok, seen} <- [Observables.predict(nav, satellite, receiver, epoch, carrier_hz: 1_575_420_000.0)],
          seen.elevation_deg > 5.0,
          is_number(seen.sat_clock_s),
          do: {satellite, seen.geometric_range_m - @light_m_s * seen.sat_clock_s}
    end

    test "are solved inside the area of their set, and refused outside", ctx do
      epoch = ~N[2026-04-30 10:30:00]
      bangalore = {1_337_936.0, 6_070_317.0, 1_427_877.0}
      tokyo = {-3_957_199.0, 3_310_199.0, 3_737_911.0}
      prague = {3_979_316.0, 1_050_312.0, 4_857_067.0}
      solve = &Positioning.solve(&3, &1, epoch, initial_guess: &2, troposphere: false)

      # A set in a header of RINEX 3 does not say which area of QZSS it is for.
      broadcast = Broadcast.iono_corrections(ctx.nav)
      areas = [qzss_wide_area: broadcast.qzss, qzss_japan_area: broadcast.qzss]
      sets = [beidou: broadcast.beidou, navic: broadcast.navic] ++ areas
      {:ok, source} = WithIonosphere.new(ctx.nav, sets)

      # Few satellites of either system are in view. BeiDou has a set of its own.
      for {systems, {x, y, z} = receiver, model} <- [
            {["I", "C"], bangalore, %{"I" => :navic_klobuchar, "C" => :beidou_klobuchar}},
            {["J", "C"], tokyo, %{"J" => :qzss_japan_area_klobuchar, "C" => :beidou_klobuchar}}
          ] do
        rows = ranges(ctx.nav, systems, receiver, epoch)
        assert {:ok, solution} = solve.(rows, {x, y, z, 0.0}, source)
        assert solution.metadata.ionosphere_models == model
      end

      {x, y, z} = prague
      rows = ranges(ctx.nav, ["I", "C"], prague, epoch)
      assert Enum.any?(rows, &match?({"I" <> _, _}, &1))
      assert solve.(rows, {x, y, z, 0.0}, source) == {:error, :missing_klobuchar_coefficients}
    end
  end
end

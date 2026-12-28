defmodule Sidereon.RequestBoundary47Test do
  use ExUnit.Case, async: true

  alias Sidereon.Astro.Relative.State
  alias Sidereon.{Conjunction, Constellation, Drag, Passes, Propagator, SGP4}

  alias Sidereon.GNSS.{
    Antex,
    Bias,
    Broadcast,
    DGNSS,
    Ionosphere,
    Observables,
    Positioning,
    PPPCorrections,
    PrecisePositioning,
    QC,
    RTK,
    SP3,
    SPP,
    StaticPositioning,
    Time,
    Troposphere
  }

  alias Sidereon.GNSS.Ionosphere.SlantPolicy
  alias Sidereon.GNSS.Positioning.SppPlacementOptions
  alias Sidereon.GNSS.PrecisePositioning.{Kinematic, RAIM}
  alias Sidereon.GNSS.RINEX.Observations
  alias Sidereon.GNSS.SBAS
  alias Sidereon.GNSS.SBAS.IonoGrid
  alias Sidereon.GNSS.Time.{Ccsds, ExactEpoch, RtklibEpoch}
  alias Sidereon.Propagator.PropagationContext
  alias Sidereon.SpaceWeather
  alias Sidereon.Test.CoreGolden

  @fixtures Path.expand("fixtures", __DIR__)
  @grg_sp3 Path.join(@fixtures, "sp3/GRG0MGXFIN_20201760000_01D_15M_ORB.SP3")
  @cod_sp3 Path.join(@fixtures, "sp3/COD0MGXFIN_20201770000_01D_05M_ORB.SP3")
  @esbc_obs Path.join(@fixtures, "obs/ESBC00DNK_R_20201770000_01D_30S_MO_trim.rnx")
  @esbc_nav Path.join(@fixtures, "nav/ESBC00DNK_R_20201770000_01D_MN.rnx")
  @ionex_path Path.join(@fixtures, "synthetic_2map_7x7.20i")

  @iss_l1 "1 25544U 98067A   24354.52609954  .00020888  00000-0  37042-3 0  9993"
  @iss_l2 "2 25544  51.6393 213.2584 0006955  37.7614  87.9783 15.49970085000007"
  # Same ISS TLE with ephemeris_type set to 4 (SGP4-XP) and recomputed checksum (3+4=7).
  @iss_xp_l1 "1 25544U 98067A   24354.52609954  .00020888  00000-0  37042-3 4  9997"

  @iridium_l1 "1 24946U 97051C   09040.78448243 +.00000153 +00000-0 +47668-4 0  9994"
  @iridium_l2 "2 24946 086.3994 121.7028 0002288 085.1644 274.9812 14.34219863597336"
  @cosmos_l1 "1 22675U 93036A   09040.49834364 -.00000001  00000-0  95251-5 0  9996"
  @cosmos_l2 "2 22675 074.0355 019.4646 0016027 098.7014 261.5952 14.31135643817415"

  @f_l1 1_575_420_000.0

  setup_all do
    golden = CoreGolden.load("request_boundary_47.json")
    sp3_grg = SP3.load!(@grg_sp3)
    sp3_cod = SP3.load!(@cod_sp3)
    nav = Broadcast.load!(@esbc_nav)
    obs = Observations.load!(@esbc_obs)
    {:ok, ionex} = Ionosphere.parse_ionex(File.read!(@ionex_path))
    {:ok, iss_tle} = Sidereon.parse_tle(@iss_l1, @iss_l2)
    {:ok, iss_xp_tle} = Sidereon.parse_tle(@iss_xp_l1, @iss_l2)

    %{
      golden: golden,
      sp3_grg: sp3_grg,
      sp3_cod: sp3_cod,
      nav: nav,
      obs: obs,
      ionex: ionex,
      iss_tle: iss_tle,
      iss_xp_tle: iss_xp_tle
    }
  end

  defp decode_obs(list), do: Enum.map(list, fn [sat, hex] -> {sat, CoreGolden.f(hex)} end)

  defp assert_pos_bits(pos, expected_hex_list) do
    assert [CoreGolden.bits(pos.x_m), CoreGolden.bits(pos.y_m), CoreGolden.bits(pos.z_m)] ===
             Enum.map(expected_hex_list, &CoreGolden.bits/1)
  end

  # The positions of the robust solves were recorded with the trust-region step of
  # SciPy. The step of MINPACK goes another way to the same minimum, up to 0.6 mm
  # from there in the measurements of sidereon-core and less than 0.4 mm in these cases;
  # the solves have no option for it.
  defp assert_robust_pos(pos, expected_hex_list) do
    for {actual, expected} <- Enum.zip([pos.x_m, pos.y_m, pos.z_m], CoreGolden.f(expected_hex_list)) do
      assert_in_delta actual, expected, 4.0e-4
    end
  end

  defp assert_opt_bits(nil, nil), do: :ok
  defp assert_opt_bits(got, exp), do: assert(CoreGolden.bits(got) === CoreGolden.bits(exp))

  defp split(dt) do
    {:ok, split_jd} = Time.epoch_to_split_jd(dt)
    split_jd
  end

  describe "SGP4-XP ephemeris_type: 4 refusal across element-set bridges" do
    test "parsed SGP4-XP TLE carries ephemeris_type 4 and is refused across SGP4, Passes, Constellation, and look_angle",
         ctx do
      assert ctx.iss_xp_tle.ephemeris_type == 4
      gs = %{latitude: 51.5074, longitude: -0.1278, altitude_m: 11.0}
      start_dt = ~U[2024-12-19 10:00:00Z]
      end_dt = ~U[2024-12-19 12:00:00Z]
      inst = {:julian_date, "TT", 2_460_664.0, 0.0}
      constellation = Constellation.from_tles("xp", [ctx.iss_xp_tle])

      assert {:error, :invalid_input} = SGP4.propagate(ctx.iss_xp_tle, start_dt)
      assert {:error, {:invalid_input, :ephemeris_type, reason}} = Passes.predict(ctx.iss_xp_tle, gs, start_dt, end_dt)
      assert reason == "unsupported ephemeris type for SGP4"
      refused = {:invalid_input, :ephemeris_type, reason}
      assert {:error, ^refused} = Passes.predict_exact(ctx.iss_xp_tle, gs, start_dt, end_dt)
      assert {:error, :invalid_input} = Passes.look_angle_at_instant(ctx.iss_xp_tle, inst, gs)
      assert {:error, :invalid_input} = Sidereon.look_angle(ctx.iss_xp_tle, start_dt, gs)
      assert {:error, {:satellite, 0, ^refused}} = Constellation.passes(constellation, gs, start_dt, end_dt)
      assert {:error, {:satellite, 0, ^refused}} = Constellation.exact_passes(constellation, gs, start_dt, end_dt)

      assert {:error, {:satellite, 0, ^refused}} =
               Constellation.exact_passes(constellation, gs, start_dt, end_dt, parallel: true)
    end
  end

  describe "IONEX receiver height_m forwarding" do
    test "non-zero receiver height changes slant delay and matches core bit-for-bit", ctx do
      g = ctx.golden["ionex_height"]
      epoch = ~N[2020-06-24 01:00:00]
      {:ok, rtk_epoch} = RtklibEpoch.from_civil(2020, 6, 24, 1, 0, 0.0)

      assert {:ok, d0} = Ionosphere.ionex_slant_delay(ctx.ionex, 40.0, 0.0, 0.0, 10.0, epoch, @f_l1, 0.0)
      assert {:ok, d3} = Ionosphere.ionex_slant_delay(ctx.ionex, 40.0, 0.0, 0.0, 10.0, epoch, @f_l1, 3000.0)
      assert {:ok, d10} = Ionosphere.ionex_slant_delay(ctx.ionex, 40.0, 0.0, 0.0, 10.0, epoch, @f_l1, 10_000.0)

      assert {:ok, eval3} =
               Ionosphere.ionex_slant_evaluation(
                 ctx.ionex,
                 40.0,
                 0.0,
                 0.0,
                 10.0,
                 epoch,
                 @f_l1,
                 SlantPolicy.strict(),
                 3000.0
               )

      assert {:ok, rtk3} =
               Ionosphere.ionex_slant_delay_at_rtklib_epoch(ctx.ionex, 40.0, 0.0, 0.0, 10.0, rtk_epoch, @f_l1, 3000.0)

      assert CoreGolden.bits(d0) === CoreGolden.bits(g["delay_0m"])
      assert CoreGolden.bits(d3) === CoreGolden.bits(g["delay_3000m"])
      assert CoreGolden.bits(d10) === CoreGolden.bits(g["delay_10000m"])
      assert CoreGolden.bits(eval3.delay_m) === CoreGolden.bits(g["eval_3000m"])
      assert CoreGolden.bits(rtk3) === CoreGolden.bits(g["rtk_3000m"])
      assert d0 != d3 and d3 != d10
    end
  end

  describe "Observables.emission_media_batch VMF1, NeQuick-G, and IonexWithPolicy" do
    test "matches core bit-for-bit for VMF1 + Galileo NeQuick-G and IonexWithPolicy Hold", ctx do
      g = ctx.golden["emission_media"]
      rx = CoreGolden.tuple3(g["rx"])
      t_in = CoreGolden.f(g["t_in"])
      t_hold = CoreGolden.f(g["t_hold"])
      sats = g["sats"]
      reqs_in = Enum.map(sats, &{&1, t_in})
      reqs_hold = Enum.map(sats, &{&1, t_hold})

      opts_vmf_nq = [
        carrier_hz: @f_l1,
        troposphere: %{
          pressure_hpa: 795.0,
          temperature_k: 275.0,
          relative_humidity: 0.20,
          mapping: {:vmf1, 0.00123, 0.00056}
        },
        ionosphere: {:galileo_nequick_g, 120.0, 0.4, 0.01}
      ]

      for fun <- [&Observables.emission_media_batch/4, &Observables.emission_media_batch_detailed/4] do
        assert {:ok, batch} = fun.(ctx.sp3_grg, reqs_in, rx, opts_vmf_nq)

        for {got, exp} <- Enum.zip(batch.troposphere_delays_m, g["vmf1_nequick"]["tropo"]) do
          assert_opt_bits(got, exp)
        end

        for {got, exp} <- Enum.zip(batch.ionosphere_slant_delays_m, g["vmf1_nequick"]["iono"]) do
          assert_opt_bits(got, exp)
        end

        assert {:ok, held} =
                 fun.(ctx.sp3_grg, reqs_hold, rx,
                   carrier_hz: @f_l1,
                   ionosphere: {:ionex_with_policy, ctx.ionex, SlantPolicy.hold()}
                 )

        for {got, exp} <- Enum.zip(held.ionosphere_slant_delays_m, g["ionex_hold"]["iono"]) do
          assert_opt_bits(got, exp)
        end
      end

      assert {:error, {:invalid_option, :ionosphere}} =
               Observables.emission_media_batch(ctx.sp3_grg, reqs_in, rx, ionosphere: :bogus)

      assert {:error, {:invalid_option, :troposphere}} =
               Observables.emission_media_batch(ctx.sp3_grg, reqs_in, rx,
                 troposphere: %{pressure_hpa: 1013.25, temperature_k: 288.15, relative_humidity: 0.5, mapping: :bogus}
               )
    end
  end

  describe "Direct SP3 extra ionosphere models and DGNSS robust/code/QZSS controls" do
    test "direct SP3 positioning forwards beidou_klobuchar, galileo_nequick, and sbas_iono_grid bit-for-bit", ctx do
      g = ctx.golden["spp_and_dgnss"]
      epoch = ~N[2020-06-25 12:00:00]
      [gx, gy, gz, gc] = CoreGolden.f(g["initial_guess"])
      guess = {gx, gy, gz, gc}

      gps_alpha = {1.0e-8, 2.2e-8, -6.0e-8, -1.2e-7}
      gps_beta = {96_256.0, 131_072.0, -65_536.0, -589_824.0}
      bds_klob = %{alpha: {2.5e-8, -1.0e-8, -8.0e-8, 1.5e-7}, beta: {110_592.0, -98_304.0, 131_072.0, -262_144.0}}
      gal_nq = %{ai0: 120.0, ai1: 0.4, ai2: 0.01}

      base_opts = [
        initial_guess: guess,
        ionosphere: true,
        troposphere: false,
        klobuchar_alpha: gps_alpha,
        klobuchar_beta: gps_beta
      ]

      mixed_bds = decode_obs(g["mixed_bds_obs"])
      assert {:ok, sol_bds_none} = Positioning.solve(ctx.sp3_cod, mixed_bds, epoch, base_opts)

      assert {:ok, sol_bds_some} =
               Positioning.solve(ctx.sp3_cod, mixed_bds, epoch, base_opts ++ [beidou_klobuchar: bds_klob])

      assert_pos_bits(sol_bds_none.position, g["sol_bds_none"]["position_m"])
      assert_pos_bits(sol_bds_some.position, g["sol_bds_some"]["position_m"])
      assert sol_bds_none.position != sol_bds_some.position

      mixed_gal = decode_obs(g["mixed_gal_obs"])
      assert {:ok, sol_gal_none} = Positioning.solve(ctx.sp3_cod, mixed_gal, epoch, base_opts)

      assert {:ok, sol_gal_some} =
               Positioning.solve(ctx.sp3_cod, mixed_gal, epoch, base_opts ++ [galileo_nequick: gal_nq])

      assert_pos_bits(sol_gal_none.position, g["sol_gal_none"]["position_m"])
      assert_pos_bits(sol_gal_some.position, g["sol_gal_some"]["position_m"])
      assert sol_gal_none.position != sol_gal_some.position

      # Verify solve_batch forwards extra iono options identically
      assert {:ok, [{:ok, batch_gal}]} =
               Positioning.solve_batch(ctx.sp3_cod, [{mixed_gal, epoch}], base_opts ++ [galileo_nequick: gal_nq])

      assert_pos_bits(batch_gal.position, g["sol_gal_some"]["position_m"])

      # SBAS IonoGrid on SP3 solve
      give_5 = SBAS.give_variance_m2_for_givei(5)
      {:ok, t_rx} = Time.epoch_to_j2000_seconds(epoch)

      igps =
        for lat <- Enum.take_every(25..80, 5),
            lon_step = if(lat <= 55, do: 5, else: 10),
            lon <- Enum.take_every(-40..60, lon_step) do
          {lat * 1.0, lon * 1.0, 2.5, give_5, t_rx - 60.0}
        end

      {:ok, sbas_grid} = IonoGrid.new(igps, 1, variance_model: :rtklib_age_scaled)
      gps_obs = decode_obs(g["gps_obs"])

      assert {:ok, sol_sbas_none} = Positioning.solve(ctx.sp3_cod, gps_obs, epoch, base_opts)

      assert {:ok, sol_sbas_some} =
               Positioning.solve(
                 ctx.sp3_cod,
                 gps_obs,
                 epoch,
                 Keyword.drop(base_opts, [:klobuchar_alpha, :klobuchar_beta]) ++ [sbas_iono_grid: sbas_grid]
               )

      assert_pos_bits(sol_sbas_none.position, g["sol_sbas_none"]["position_m"])
      assert_pos_bits(sol_sbas_some.position, g["sol_sbas_some"]["position_m"])
      assert sol_sbas_none.position != sol_sbas_some.position

      # Also verify solve_with_placement_pseudoranges accepts SP3 extra iono
      placement = SppPlacementOptions.new(gps_obs)

      assert {:ok, placement_sol} =
               Positioning.solve_with_placement_pseudoranges(
                 ctx.sp3_cod,
                 gps_obs,
                 placement,
                 epoch,
                 Keyword.drop(base_opts, [:klobuchar_alpha, :klobuchar_beta]) ++ [sbas_iono_grid: sbas_grid]
               )

      assert_pos_bits(placement_sol.position, g["sol_sbas_some"]["position_m"])
    end

    test "DGNSS.position/6 forwards huber, pseudorange_code, and qzss_clock bit-for-bit", ctx do
      dg = ctx.golden["spp_and_dgnss"]["dgnss"]
      epoch = ~N[2020-06-24 01:00:00]
      base_rx = CoreGolden.tuple3(dg["base_rx"])
      {bx, by, bz} = base_rx
      guess = {bx, by, bz, 0.0}
      base_obs = decode_obs(dg["base_obs"])
      rover_clean = decode_obs(dg["rover_clean"])
      rover_faulted = decode_obs(dg["rover_faulted"])

      assert {:ok, plain} =
               DGNSS.position(ctx.sp3_grg, base_rx, base_obs, rover_faulted, epoch, initial_guess: guess)

      assert {:ok, robust} =
               DGNSS.position(ctx.sp3_grg, base_rx, base_obs, rover_faulted, epoch,
                 initial_guess: guess,
                 huber: true
               )

      assert {:ok, if_sep} =
               DGNSS.position(ctx.sp3_grg, base_rx, base_obs, rover_clean, epoch,
                 initial_guess: guess,
                 pseudorange_code: :ionosphere_free,
                 qzss_clock: :separate
               )

      assert_pos_bits(plain.solution.position, dg["plain_pos"])
      assert_robust_pos(robust.solution.position, dg["robust_pos"])
      assert_in_delta robust.baseline_m, CoreGolden.f(dg["robust_baseline_m"]), 7.0e-4
      assert_pos_bits(if_sep.solution.position, dg["if_sep_pos"])
      assert plain.solution.position != robust.solution.position
    end

    test "DGNSS.position/6 refuses unsupported atmosphere selectors and inactive Huber keys", ctx do
      dg = ctx.golden["spp_and_dgnss"]["dgnss"]
      epoch = ~N[2020-06-24 01:00:00]
      base_rx = CoreGolden.tuple3(dg["base_rx"])
      {bx, by, bz} = base_rx
      guess = {bx, by, bz, 0.0}
      base_obs = decode_obs(dg["base_obs"])
      rover_obs = decode_obs(dg["rover_clean"])
      default_model = Sidereon.CoreDefaults.get(:positioning, :troposphere_model)
      [other_model] = [:rtklib, :saastamoinen_niell] -- [default_model]

      for {opts, expected} <- [
            {[troposphere_model: other_model], {:unsupported_option, :troposphere_model}},
            {[troposphere_model: :bogus], {:unsupported_option, :troposphere_model}},
            {[galileo_ionosphere: :nequick_g], {:unsupported_option, :galileo_ionosphere}},
            {[galileo_ionosphere: :bogus], {:unsupported_option, :galileo_ionosphere}},
            {[beidou_klobuchar: :bad], {:unsupported_option, :beidou_klobuchar}},
            {[galileo_nequick: :bad], {:unsupported_option, :galileo_nequick}},
            {[sbas_iono_grid: :bad], {:unsupported_option, :sbas_iono_grid}},
            {[huber_k: 2.0], {:invalid_option, :huber_k}},
            {[huber: false, huber_k: 2.0], {:invalid_option, :huber_k}},
            {[huber: false, huber_k: :bad], {:invalid_option, :huber_k}},
            {[huber: false, huber_sigma: 1.5], {:invalid_option, :huber_sigma}},
            {[huber: false, huber_max_iter: 10], {:invalid_option, :huber_max_iter}},
            {[huber: false, huber_outer_tol_m: 1.0e-3], {:invalid_option, :huber_outer_tol_m}},
            {[huber: false, huber_outer_tol_m: -1.0], {:invalid_option, :huber_outer_tol_m}},
            {[huber: :bad], {:invalid_option, :huber}},
            {[huber: true, huber_k: :bad], {:invalid_option, :huber_k}},
            {[huber: true, huber_outer_tol_m: -1.0], {:invalid_option, :huber_outer_tol_m}},
            {[qzss_clock: :bogus], {:invalid_option, :qzss_clock}},
            {[pseudorange_code: :bogus], {:invalid_option, :pseudorange_code}},
            {[initial_guess: :bad], {:invalid_option, :initial_guess}},
            {[with_geodetic: :bad], {:invalid_option, :with_geodetic}}
          ] do
        assert {:error, ^expected} =
                 DGNSS.position(
                   ctx.sp3_grg,
                   base_rx,
                   base_obs,
                   rover_obs,
                   epoch,
                   Keyword.merge([initial_guess: guess], opts)
                 )
      end

      assert {:error, {:invalid_option, :opts}} =
               DGNSS.position(ctx.sp3_grg, base_rx, base_obs, rover_obs, epoch, :not_a_list)

      # Valid sibling calls succeed, including active Huber tuning.
      assert {:ok, _} =
               DGNSS.position(ctx.sp3_grg, base_rx, base_obs, rover_obs, epoch,
                 initial_guess: guess,
                 huber: true,
                 huber_k: 2.0,
                 huber_sigma: 1.5,
                 huber_max_iter: 40,
                 huber_outer_tol_m: 1.0e-3
               )

      assert {:ok, _} =
               DGNSS.position(ctx.sp3_grg, base_rx, base_obs, rover_obs, epoch,
                 initial_guess: guess,
                 huber: false,
                 qzss_clock: :separate,
                 pseudorange_code: :ionosphere_free
               )

      # The solve has no atmosphere terms, so what belongs to them is refused too.
      for {key, _value} = option <- [
            pressure_hpa: 1000.0,
            temperature_k: 290.0,
            relative_humidity: 0.4,
            klobuchar_alpha: {1.0e-8, 0.0, 0.0, 0.0},
            klobuchar_beta: {1.0e-8, 0.0, 0.0, 0.0},
            ionosphere: true,
            troposphere: true
          ] do
        assert DGNSS.position(ctx.sp3_grg, base_rx, base_obs, rover_obs, epoch, [option, initial_guess: guess]) ==
                 {:error, {:unsupported_option, key}}
      end

      assert {:ok, _} =
               DGNSS.position(ctx.sp3_grg, base_rx, base_obs, rover_obs, epoch,
                 initial_guess: guess,
                 ionosphere: false,
                 troposphere: false
               )
    end
  end

  describe "SolvePolicy plausibility radius and residual RMS bounds" do
    test "spaceborne receiver at r=8_500_000 m is refused by default and solved with max_plausible_radius_m", ctx do
      g = ctx.golden["solve_policy"]
      epoch = ~N[2020-06-24 01:00:00]
      [gx, gy, gz, gc] = CoreGolden.f(g["initial_guess"])
      guess = {gx, gy, gz, gc}
      obs = decode_obs(g["space_obs"])

      base_opts = [initial_guess: guess, ionosphere: false, troposphere: false, with_geodetic: false]

      assert {:error, {:implausible_position, _}} = Positioning.solve(ctx.sp3_grg, obs, epoch, base_opts)

      assert {:ok, sol} =
               Positioning.solve(ctx.sp3_grg, obs, epoch, base_opts ++ [max_plausible_radius_m: 10_000_000.0])

      assert_pos_bits(sol.position, g["space_solution"]["position_m"])

      assert {:ok, [{:ok, batch_sol}]} =
               Positioning.solve_batch(
                 ctx.sp3_grg,
                 [{obs, epoch}],
                 base_opts ++ [max_plausible_radius_m: 10_000_000.0]
               )

      assert_pos_bits(batch_sol.position, g["space_solution"]["position_m"])

      # Tight min_plausible_radius_m refuses the same spaceborne fix
      assert {:error, {:implausible_position, _}} =
               Positioning.solve(
                 ctx.sp3_grg,
                 obs,
                 epoch,
                 base_opts ++ [min_plausible_radius_m: 9_000_000.0, max_plausible_radius_m: 10_000_000.0]
               )

      # Tight max_converged_residual_rms_m refuses a noisy solution (Decode maps ResidualRmsTooLarge -> {:no_convergence, rms_m})
      [{s0, p0} | rest] = obs
      noisy = [{s0, p0 + 50.0} | rest]

      assert {:error, {:no_convergence, rms_m}} =
               Positioning.solve(
                 ctx.sp3_grg,
                 noisy,
                 epoch,
                 base_opts ++ [max_plausible_radius_m: 10_000_000.0, max_converged_residual_rms_m: 1.0]
               )

      assert rms_m > 1.0

      # With a loose residual RMS ceiling, the exact same noisy solve succeeds
      assert {:ok, _} =
               Positioning.solve(
                 ctx.sp3_grg,
                 noisy,
                 epoch,
                 base_opts ++ [max_plausible_radius_m: 10_000_000.0, max_converged_residual_rms_m: 100.0]
               )
    end
  end

  describe "RobustConfig default max_outer=100, outer_tol_m, and robust_fde tuning" do
    test "default huber converges on +300 m fault (>5 iterations), huber_max_iter: 5 exhausts, custom outer_tol_m & robust_fde match core bit-for-bit",
         ctx do
      g = ctx.golden["robust_and_fde"]
      epoch = ~N[2020-06-24 01:00:00]
      [gx, gy, gz, gc] = CoreGolden.f(g["initial_guess"])
      guess = {gx, gy, gz, gc}
      faulted = decode_obs(g["faulted_obs"])
      base = [initial_guess: guess, ionosphere: false, troposphere: false]

      assert {:ok, sol_default} = Positioning.solve(ctx.sp3_grg, faulted, epoch, base ++ [huber: true])
      assert sol_default.metadata.converged
      assert sol_default.metadata.huber.outer_iterations == g["sol_default_100"]["outer_iterations"]
      assert sol_default.metadata.huber.outer_iterations > 5
      assert_robust_pos(sol_default.position, g["sol_default_100"]["position_m"])

      assert {:ok, sol_5} = Positioning.solve(ctx.sp3_grg, faulted, epoch, base ++ [huber: true, huber_max_iter: 5])
      refute sol_5.metadata.converged
      assert sol_5.metadata.huber.outer_iterations == g["sol_max_outer_5"]["outer_iterations"]
      assert_robust_pos(sol_5.position, g["sol_max_outer_5"]["position_m"])

      assert {:ok, sol_custom} =
               Positioning.solve(
                 ctx.sp3_grg,
                 faulted,
                 epoch,
                 base ++ [huber: true, huber_k: 0.9, huber_sigma: 2.5, huber_max_iter: 150, huber_outer_tol_m: 1.0e-2]
               )

      assert sol_custom.metadata.huber.outer_iterations == g["sol_custom_tol"]["outer_iterations"]
      assert_robust_pos(sol_custom.position, g["sol_custom_tol"]["position_m"])

      # QC.robust_fde/4 forwards custom Huber controls bit-for-bit
      fde_base = base ++ [p_fa: 1.0e-3, max_exclusions: 2, weights: :unit]
      assert {:ok, fde_def} = QC.robust_fde(ctx.sp3_grg, faulted, epoch, fde_base)
      assert Enum.map(fde_def.excluded, &elem(&1, 0)) == g["fde_default_excluded"]
      assert_robust_pos(fde_def.solution.position, g["fde_default"]["position_m"])

      assert {:ok, fde_cust} =
               QC.robust_fde(
                 ctx.sp3_grg,
                 faulted,
                 epoch,
                 fde_base ++ [huber_k: 0.8, huber_sigma: 3.0, huber_max_iter: 40, huber_outer_tol_m: 1.0e-2]
               )

      assert Enum.map(fde_cust.excluded, &elem(&1, 0)) == g["fde_custom_excluded"]
      assert_robust_pos(fde_cust.solution.position, g["fde_custom"]["position_m"])
    end
  end

  describe "Troposphere ZWD, VMF1, and sub-horizon input validation" do
    test "zenith ZWD, mapping VMF1, zwd_zenith_wet_delay, and zwd_slant_delay_xyz match core bit-for-bit", ctx do
      g = ctx.golden["tropo_models"]
      met = %{pressure_hpa: 850.0, temperature_k: 280.0, relative_humidity: 0.45}
      epoch = ~N[2020-06-24 01:00:00]

      profile = [
        min_m: -200.0,
        max_m: 8000.0,
        sea_level_zenith_wet_delay_m: 0.30,
        wet_scale_height_m: 2200.0
      ]

      for fun <- [&Troposphere.zenith_delay/4, &Troposphere.zenith_delay_detailed/4] do
        assert {:ok, z} = fun.(45.0, 1500.0, met, model: {:zwd_altitude_scaled, profile})
        assert CoreGolden.bits(z.dry_m) === CoreGolden.bits(g["zenith_zwd"]["dry_m"])
        assert CoreGolden.bits(z.wet_m) === CoreGolden.bits(g["zenith_zwd"]["wet_m"])
      end

      for fun <- [&Troposphere.mapping/5, &Troposphere.mapping_detailed/5] do
        assert {:ok, m} = fun.(15.0, 45.0, 1500.0, epoch, model: {:vmf1, 0.00123, 0.00056})
        assert CoreGolden.bits(m.dry) === CoreGolden.bits(g["mapping_vmf1"]["dry"])
        assert CoreGolden.bits(m.wet) === CoreGolden.bits(g["mapping_vmf1"]["wet"])
      end

      for fun <- [&Troposphere.zwd_zenith_wet_delay/2, &Troposphere.zwd_zenith_wet_delay_detailed/2] do
        assert {:ok, wet} = fun.(1500.0, profile)
        assert CoreGolden.bits(wet) === CoreGolden.bits(g["zwd_wet_1500m"])
      end

      sat_xyz = CoreGolden.tuple3(g["sat_xyz"])
      rx_xyz = CoreGolden.tuple3(g["rx_xyz"])

      for fun <- [&Troposphere.zwd_slant_delay_xyz/4, &Troposphere.zwd_slant_delay_xyz_detailed/4] do
        assert {:ok, d_auto} = fun.(sat_xyz, rx_xyz, 176, profile: profile)
        assert CoreGolden.bits(d_auto) === CoreGolden.bits(g["xyz_auto"])

        assert {:ok, d_explicit} =
                 fun.(sat_xyz, rx_xyz, 176, profile: Map.new(profile), receiver_lla: {10.0, 45.0, 1500.0})

        assert CoreGolden.bits(d_explicit) === CoreGolden.bits(g["xyz_explicit"])
      end
    end

    test "slant_delay/6 and slant_delay_detailed/6 validate lat, met, and epoch before sub-horizon zero return", ctx do
      g = ctx.golden["tropo_models"]
      met = %{pressure_hpa: 850.0, temperature_k: 280.0, relative_humidity: 0.45}
      bad_met = %{pressure_hpa: -10.0, temperature_k: 280.0, relative_humidity: 0.45}
      epoch = ~N[2020-06-24 01:00:00]

      assert {:ok, d_sub} = Troposphere.slant_delay(-5.0, 45.0, 10.0, 1500.0, met, epoch)
      assert CoreGolden.bits(d_sub) === CoreGolden.bits(g["slant_sub_horizon"])
      assert {:ok, d_sub_det} = Troposphere.slant_delay_detailed(-5.0, 45.0, 10.0, 1500.0, met, epoch)
      assert CoreGolden.bits(d_sub_det) === CoreGolden.bits(g["slant_sub_horizon"])

      # Invalid inputs MUST be refused even when elevation_deg <= 0
      assert {:error, _} = Troposphere.slant_delay(-5.0, 95.0, 10.0, 1500.0, met, epoch)
      assert {:error, {:invalid_input, _}} = Troposphere.slant_delay_detailed(-5.0, 95.0, 10.0, 1500.0, met, epoch)
      assert {:error, _} = Troposphere.slant_delay(-5.0, 45.0, 10.0, 1500.0, bad_met, epoch)
      assert {:error, {:invalid_input, _}} = Troposphere.slant_delay_detailed(-5.0, 45.0, 10.0, 1500.0, bad_met, epoch)
      assert {:error, :bad_epoch} = Troposphere.slant_delay(-5.0, 45.0, 10.0, 1500.0, met, :not_an_epoch)
      assert {:error, :bad_epoch} = Troposphere.slant_delay_detailed(-5.0, 45.0, 10.0, 1500.0, met, :not_an_epoch)
    end
  end

  describe "Covariance propagation DP54 matches core DormandPrince54 bit-for-bit" do
    test "propagate_covariance with integrator: :dp54 and non-default step controls matches core", ctx do
      expected = ctx.golden["covariance_dp54"]["final_covariance"]
      diag = [1.0e-6, 2.0e-6, 3.0e-6, 1.0e-8, 2.0e-8, 3.0e-8]

      cov =
        for {v, i} <- Enum.with_index(diag) do
          for j <- 0..5, do: if(i == j, do: v, else: 0.0)
        end

      assert {:ok, [node]} =
               Propagator.propagate_covariance(
                 {{7000.0, 0.0, 0.0}, {0.0, 7.546049108166282, 0.0}},
                 cov,
                 [120.0],
                 epoch_tdb_seconds: 0.0,
                 forces: [:twobody],
                 integrator: :dp54,
                 abs_tol: 1.0e-7,
                 rel_tol: 1.0e-8,
                 min_step: 1.0e-4,
                 max_step: 30.0,
                 initial_step: 15.0
               )

      for {row, exp_row} <- Enum.zip(node.covariance, expected) do
        assert Enum.map(row, &CoreGolden.bits/1) === Enum.map(exp_row, &CoreGolden.bits/1)
      end
    end
  end

  describe "TCA single-side covariance defaults the omitted side independently" do
    test "primary-only and secondary-only covariances match core bit-for-bit", ctx do
      g = ctx.golden["tca_single_side_cov"]
      w0 = split(~N[2009-02-10 16:50:00])
      w1 = split(~N[2009-02-10 17:02:00])
      cov_small = [[0.01, 0.0, 0.0], [0.0, 0.01, 0.0], [0.0, 0.0, 0.01]]
      cov_large = [[100.0, 0.0, 0.0], [0.0, 100.0, 0.0], [0.0, 0.0, 100.0]]

      assert {:ok, c_def_list} =
               Conjunction.find_tca_conjunctions(@iridium_l1, @iridium_l2, @cosmos_l1, @cosmos_l2, w0, w1, 0.01,
                 coarse_step_seconds: 10.0,
                 method: :equal_area
               )

      assert {:ok, c_pri_list} =
               Conjunction.find_tca_conjunctions(@iridium_l1, @iridium_l2, @cosmos_l1, @cosmos_l2, w0, w1, 0.01,
                 coarse_step_seconds: 10.0,
                 method: :equal_area,
                 primary_covariance_km2: cov_small
               )

      assert {:ok, c_sec_list} =
               Conjunction.find_tca_conjunctions(@iridium_l1, @iridium_l2, @cosmos_l1, @cosmos_l2, w0, w1, 0.01,
                 coarse_step_seconds: 10.0,
                 method: :equal_area,
                 secondary_covariance_km2: cov_large
               )

      c_def = Enum.min_by(c_def_list, & &1.candidate.miss_distance_km)
      c_pri = Enum.min_by(c_pri_list, & &1.candidate.miss_distance_km)
      c_sec = Enum.min_by(c_sec_list, & &1.candidate.miss_distance_km)

      for {got, exp} <- [{c_def, g["both_default"]}, {c_pri, g["primary_only"]}, {c_sec, g["secondary_only"]}] do
        assert CoreGolden.bits(got.pc) === CoreGolden.bits(exp["pc"])
        assert CoreGolden.bits(got.sigma_x_km) === CoreGolden.bits(exp["sigma_x_km"])
        assert CoreGolden.bits(got.sigma_z_km) === CoreGolden.bits(exp["sigma_z_km"])
      end

      assert c_pri.pc != c_def.pc and c_sec.pc != c_def.pc
    end
  end

  describe "Drag.estimate_decay exposes mu_km3_s2, integrator, and full IntegratorOptions" do
    test "custom mu_km3_s2 + RK4, explicit DP54, and default automatic DP853 match core bit-for-bit", ctx do
      g = ctx.golden["decay_config"]
      state = %State{epoch_tdb_seconds: 0.0, position_km: {6_530.0, 0.0, 0.0}, velocity_km_s: {0.0, 7.81, 0.0}}
      {:ok, drag} = Drag.from_bc_factor(2.0, cutoff_altitude_km: 120.0)
      context = PropagationContext.new()

      rk4_opts = [
        force_model: :twobody,
        mu_km3_s2: 398_600.0,
        integrator: :rk4,
        method: :runge_kutta_4,
        initial_step: 5.0,
        max_steps: 500_000,
        reentry_altitude_km: 140.0,
        scan_step_s: 30.0,
        crossing_tolerance_s: 0.5,
        max_duration_s: 10_000.0,
        max_scan_samples: 1_000
      ]

      dp54_opts = [
        force_model: :j2,
        integrator: :dp54,
        method: :dormand_prince_54,
        abs_tol: 1.0e-7,
        rel_tol: 1.0e-9,
        min_step: 1.0e-4,
        max_step: 120.0,
        initial_step: 10.0,
        reentry_altitude_km: 140.0,
        scan_step_s: 30.0,
        crossing_tolerance_s: 0.5,
        max_duration_s: 10_000.0,
        max_scan_samples: 1_000
      ]

      # DP853 has no relative tolerance and no first step.
      auto_opts = dp54_opts |> Keyword.put(:method, :automatic) |> Keyword.drop([:rel_tol, :initial_step])

      for {opts, exp} <- [
            {rk4_opts, g["rk4_custom_mu"]},
            {dp54_opts, g["dp54_explicit"]},
            {auto_opts, g["auto_dp853"]}
          ] do
        assert {:ok, est} = Drag.estimate_decay(state, drag, opts)
        assert {:ok, est_ctx} = Drag.estimate_decay_with_context(state, drag, context, opts)

        for e <- [est, est_ctx] do
          assert CoreGolden.bits(e.time_to_decay_s) === CoreGolden.bits(exp["time_to_decay_s"])
          assert CoreGolden.bits(e.reentry_altitude_km) === CoreGolden.bits(exp["reentry_altitude_km"])
          {px, py, pz} = e.reentry_state.position_km

          assert [CoreGolden.bits(px), CoreGolden.bits(py), CoreGolden.bits(pz)] ===
                   Enum.map(exp["position_km"], &CoreGolden.bits/1)
        end
      end
    end
  end

  describe "RINEX SPP signal codes, satellite allowlist, and outer_tol_m" do
    test "solve_spp_from_rinex_obs matches core bit-for-bit with codes, satellites, and huber_outer_tol_m", ctx do
      g = ctx.golden["rinex_spp"]["first_epoch"]
      {:ok, nav} = Broadcast.with_selection_policy(ctx.nav, :rtklib_nearest_reference)

      assert {:ok, [first | _]} =
               SPP.solve_spp_from_rinex_obs(nav, ctx.obs,
                 codes: %{"G" => ["C1C"]},
                 satellites: ["G02", "G05", "G06", "G07", "G09", "G13", "G30"],
                 troposphere_model: :rtklib,
                 huber: true,
                 huber_outer_tol_m: 1.0e-2
               )

      assert {:ok, sol} = first.solution
      assert_robust_pos(sol.position, g["position_m"])
      assert sol.used_sats == g["used_sats"]
    end
  end

  describe "Time scale TCG/TCB acceptance and CUC agency_reserved_bits" do
    test "Time.timescale_offset and timescale_offset_at recognize :tcg and :tcb as valid scales (unsupported by core offset)" do
      assert {:error, {:unsupported, "TCG"}} = Time.timescale_offset(:tcg, :tt)
      assert {:error, {:unsupported, "TCB"}} = Time.timescale_offset(:tcb, :tt)
      assert {:error, {:unsupported, "TCG"}} = Time.timescale_offset_at(:tcg, :tt, 2_459_024.5)
      assert {:error, {:unsupported, "TCB"}} = Time.timescale_offset_at(:tcb, :tt, 2_459_024.5)
      assert {:error, {:unknown_time_scale, :bogus}} = Time.timescale_offset(:bogus, :tt)

      assert {:ok, pf_0} = Ccsds.cuc_p_field_new(false, 4, 2, agency_reserved_bits: 0)
      assert {:ok, pf_1} = Ccsds.cuc_p_field_new(false, 4, 2, agency_reserved_bits: 1)
      assert {:ok, b0} = Ccsds.cuc_p_field_to_bytes(pf_0)
      assert {:ok, b1} = Ccsds.cuc_p_field_to_bytes(pf_1)
      assert b0 != b1
    end
  end

  describe "Passes.predict and Constellation.passes expose elevation_mask_deg and time_tolerance_seconds" do
    test "elevation_mask_deg and time_tolerance_seconds match core bit-for-bit and shift AOS/LOS vs min_elevation",
         ctx do
      g = ctx.golden["passes_mask_tol"]
      gs = %{latitude: 51.5074, longitude: -0.1278, altitude_m: 11.0}
      start_dt = ~U[2024-12-19 10:00:00Z]
      end_dt = ~U[2024-12-19 16:00:00Z]
      constellation = Constellation.from_tles("iss", [ctx.iss_tle])

      opts = [elevation_mask_deg: 10.0, step_seconds: 60, time_tolerance_seconds: 0.05]
      assert {:ok, passes_afspc} = Passes.predict(ctx.iss_tle, gs, start_dt, end_dt, opts)
      assert {:ok, passes_imp} = Passes.predict(ctx.iss_tle, gs, start_dt, end_dt, opts ++ [opsmode: :improved])
      assert {:ok, c_passes} = Constellation.passes(constellation, gs, start_dt, end_dt, opts)
      assert {:ok, [c_det]} = Constellation.passes_detailed(constellation, gs, start_dt, end_dt, opts)

      assert Enum.map(c_passes, & &1.pass) == passes_afspc
      assert c_det.value.passes == passes_afspc

      for {got_list, exp_list} <- [{passes_afspc, g["afspc_masked"]}, {passes_imp, g["improved_masked"]}] do
        assert length(got_list) == length(exp_list)

        for {got, exp} <- Enum.zip(got_list, exp_list) do
          assert DateTime.to_unix(got.rise, :microsecond) == exp["aos_us"]
          assert DateTime.to_unix(got.set, :microsecond) == exp["los_us"]
          assert DateTime.to_unix(got.max_elevation_time, :microsecond) == exp["culmination_us"]
          assert CoreGolden.bits(got.max_elevation) === CoreGolden.bits(exp["max_elevation_deg"])
        end
      end

      # Compare against peak-only min_elevation: 10.0 (AOS/LOS stay at 0 deg horizon, so pass duration is longer)
      assert {:ok, peak_only} = Passes.predict(ctx.iss_tle, gs, start_dt, end_dt, min_elevation: 10.0, step_seconds: 60)
      assert DateTime.after?(hd(passes_afspc).rise, hd(peak_only).rise)
      assert DateTime.before?(hd(passes_afspc).set, hd(peak_only).set)
    end
  end

  describe "Observables.predict light_time and sagnac toggles" do
    test "default true/true vs light_time: false and sagnac: false match core bit-for-bit", ctx do
      g = ctx.golden["predict_options"]
      rx = CoreGolden.tuple3(g["rx"])
      epoch = ~N[2020-06-24 01:00:00]

      assert {:ok, p_def} = Observables.predict(ctx.sp3_grg, "G05", rx, epoch)
      assert {:ok, p_no_lt} = Observables.predict(ctx.sp3_grg, "G05", rx, epoch, light_time: false)
      assert {:ok, p_no_sag} = Observables.predict(ctx.sp3_grg, "G05", rx, epoch, sagnac: false)

      assert CoreGolden.bits(p_def.geometric_range_m) === CoreGolden.bits(g["default_range_m"])
      assert CoreGolden.bits(p_no_lt.geometric_range_m) === CoreGolden.bits(g["no_lt_range_m"])
      assert CoreGolden.bits(p_no_sag.geometric_range_m) === CoreGolden.bits(g["no_sagnac_range_m"])
      assert p_def.geometric_range_m != p_no_lt.geometric_range_m
      assert p_def.geometric_range_m != p_no_sag.geometric_range_m
    end
  end

  describe "RTK receiver antenna calibration refuses empty PCV grid" do
    test "solve_rtk_float refuses receiver antenna with empty pcv_samples with {:receiver_antenna, :missing_pcv}" do
      freq = %Antex.Frequency{
        frequency: "G01",
        pco_m: {0.0, 0.0, 0.08},
        pcv_samples: [],
        rms: nil
      }

      empty_pcv_antenna = %Antex.Antenna{
        id: "TEST_EMPTY_PCV",
        kind: :receiver,
        type: "TEST_EMPTY_PCV",
        serial: "",
        frequencies: [freq]
      }

      base = {1_110_000.0, -4_840_000.0, 3_980_000.0}

      sat_pos = %{
        "G01" => {21_000_000.0, 14_000_000.0, 20_000_000.0},
        "G02" => {-18_000_000.0, 19_000_000.0, 18_500_000.0},
        "G03" => {15_000_000.0, -21_000_000.0, 17_000_000.0},
        "G04" => {-20_000_000.0, -12_000_000.0, 21_000_000.0},
        "G05" => {24_000_000.0, -5_000_000.0, 16_000_000.0}
      }

      mk_sat = fn id ->
        p = sat_pos[id]

        %{
          sat: id,
          sd_ambiguity_id: id,
          base_code_m: 22_000_000.0,
          base_phase_m: 22_000_000.0,
          rover_code_m: 22_000_001.0,
          rover_phase_m: 22_000_001.0,
          base_tx_pos: p,
          rover_tx_pos: p,
          pos: p
        }
      end

      epoch = %{
        references: [mk_sat.("G01")],
        nonref: Enum.map(["G02", "G03", "G04", "G05"], mk_sat),
        dt_s: 0.0
      }

      assert {:error, {:receiver_antenna, :missing_pcv}} =
               RTK.solve_rtk_float(%{
                 epochs: [epoch],
                 base: base,
                 ambiguity_ids: ["G02", "G03", "G04", "G05"],
                 model: %{
                   code_sigma_m: 0.3,
                   phase_sigma_m: 0.003,
                   stochastic_model: :simple,
                   elevation_weighting?: false,
                   sagnac?: true
                 },
                 initial_baseline_m: {0.0, 0.0, 0.0},
                 options: %{max_iterations: 10},
                 receiver_antenna_corrections: %{
                   base: %{antenna: empty_pcv_antenna, frequency: "G01"},
                   rover: %{antenna: empty_pcv_antenna, frequency: "G01"}
                 }
               })

      ambiguity_satellites = %{"G02" => "G02", "G03" => "G03", "G04" => "G04", "G05" => "G05"}
      wavelengths_m = %{"G02" => 0.19, "G03" => 0.19, "G04" => 0.19, "G05" => 0.19}
      offsets_m = %{"G02" => 0.0, "G03" => 0.0, "G04" => 0.0, "G05" => 0.0}

      assert {:error, {:receiver_antenna, :missing_pcv}} =
               RTK.solve_rtk_fixed(%{
                 epochs: [epoch],
                 base: base,
                 ambiguity_ids: ["G02", "G03", "G04", "G05"],
                 ambiguity_satellites: ambiguity_satellites,
                 model: %{
                   code_sigma_m: 0.3,
                   phase_sigma_m: 0.003,
                   stochastic_model: :simple,
                   elevation_weighting?: false,
                   sagnac?: true
                 },
                 initial_baseline_m: {0.0, 0.0, 0.0},
                 wavelengths_m: wavelengths_m,
                 offsets_m: offsets_m,
                 float_options: %{max_iterations: 10},
                 receiver_antenna_corrections: %{
                   base: %{antenna: empty_pcv_antenna, frequency: "G01"},
                   rover: %{antenna: empty_pcv_antenna, frequency: "G01"}
                 }
               })

      # Degenerate zero-norm receiver position triggers ReceiverAntennaError::InvalidGeometry
      # across float, fixed, and sequential update paths even with a valid PCV grid.
      valid_pcv_antenna = %Antex.Antenna{
        id: "TEST_VALID_PCV",
        kind: :receiver,
        type: "TEST_VALID_PCV",
        serial: "",
        frequencies: [
          %Antex.Frequency{
            frequency: "G01",
            pco_m: {0.0, 0.0, 0.08},
            pcv_samples: [
              %{grid: :noazi, azimuth_deg: nil, zenith_deg: 0.0, value_m: 0.0},
              %{grid: :noazi, azimuth_deg: nil, zenith_deg: 90.0, value_m: 0.0}
            ],
            rms: nil
          }
        ]
      }

      zero_base = {0.0, 0.0, 0.0}

      assert {:error, {:receiver_antenna, :invalid_geometry}} =
               RTK.solve_rtk_float(%{
                 epochs: [epoch],
                 base: zero_base,
                 ambiguity_ids: ["G02", "G03", "G04", "G05"],
                 model: %{
                   code_sigma_m: 0.3,
                   phase_sigma_m: 0.003,
                   stochastic_model: :simple,
                   elevation_weighting?: false,
                   sagnac?: true
                 },
                 initial_baseline_m: {0.0, 0.0, 0.0},
                 options: %{max_iterations: 10},
                 receiver_antenna_corrections: %{
                   base: %{antenna: valid_pcv_antenna, frequency: "G01"},
                   rover: %{antenna: valid_pcv_antenna, frequency: "G01"}
                 }
               })

      assert {:error, {:receiver_antenna, :invalid_geometry}} =
               RTK.solve_rtk_fixed(%{
                 epochs: [epoch],
                 base: zero_base,
                 ambiguity_ids: ["G02", "G03", "G04", "G05"],
                 ambiguity_satellites: ambiguity_satellites,
                 model: %{
                   code_sigma_m: 0.3,
                   phase_sigma_m: 0.003,
                   stochastic_model: :simple,
                   elevation_weighting?: false,
                   sagnac?: true
                 },
                 initial_baseline_m: {0.0, 0.0, 0.0},
                 wavelengths_m: wavelengths_m,
                 offsets_m: offsets_m,
                 float_options: %{max_iterations: 10},
                 receiver_antenna_corrections: %{
                   base: %{antenna: valid_pcv_antenna, frequency: "G01"},
                   rover: %{antenna: valid_pcv_antenna, frequency: "G01"}
                 }
               })

      arc_state = %RTK.ArcState{
        version: 1,
        references: %{"G" => "G01"},
        sd_ambiguity_ids: ["G02", "G03", "G04", "G05"],
        ambiguity_prior_sigma_m: 100.0,
        epoch_count: 1,
        baseline_m: {0.0, 0.0, 0.0},
        sd_ambiguities_m: [0.0, 0.0, 0.0, 0.0],
        information: for(i <- 0..6, j <- 0..6, do: if(i == j, do: 1.0e-4, else: 0.0)),
        fixed_cycles: %{},
        fixed_m: %{}
      }

      update_base_cfg = %{
        base_m: base,
        model: %{
          code_sigma_m: 0.3,
          phase_sigma_m: 0.003,
          stochastic_model: :simple,
          elevation_weighting?: false,
          sagnac?: true
        },
        wavelengths_m: wavelengths_m,
        offsets_m: offsets_m,
        update_opts: %{
          hold_sigma_m: 1.0e-4,
          position_tol_m: 1.0e-4,
          ambiguity_tol_m: 1.0e-4,
          max_iterations: 10,
          process_noise_baseline_sigma_m: 0.0,
          ratio_threshold: 3.0,
          dynamics_model: :constant_position,
          float_only_systems: [],
          ar_arming_sigma_m: nil,
          report_residuals?: false
        }
      }

      assert {:error, {:receiver_antenna, :missing_pcv}} =
               RTK.update_epoch(
                 arc_state,
                 epoch,
                 Map.put(update_base_cfg, :receiver_antenna_corrections, %{
                   base: %{antenna: empty_pcv_antenna, frequency: "G01"},
                   rover: %{antenna: empty_pcv_antenna, frequency: "G01"}
                 })
               )

      assert {:error, {:receiver_antenna, :invalid_geometry}} =
               RTK.update_epoch(
                 arc_state,
                 epoch,
                 update_base_cfg
                 |> Map.put(:base_m, zero_base)
                 |> Map.put(:receiver_antenna_corrections, %{
                   base: %{antenna: valid_pcv_antenna, frequency: "G01"},
                   rover: %{antenna: valid_pcv_antenna, frequency: "G01"}
                 })
               )
    end
  end

  describe "StaticPositioning with_geodetic and huber_outer_tol_m" do
    test "with_geodetic: false matches core bit-for-bit and default with_geodetic: true preserves geodetic", ctx do
      g = ctx.golden["static_options"]
      init = CoreGolden.tuple3(g["initial_position_m"])

      requests = [
        {decode_obs(g["obs0"]), ~N[2020-06-24 01:00:00]},
        {decode_obs(g["obs1"]), ~N[2020-06-24 01:15:00]}
      ]

      assert {:ok, sol_no_geo} =
               StaticPositioning.solve(ctx.sp3_grg, requests,
                 initial_position: init,
                 ionosphere: false,
                 troposphere: false,
                 with_geodetic: false,
                 huber: true,
                 huber_outer_tol_m: 1.0e-2
               )

      assert sol_no_geo.geodetic == nil
      assert_pos_bits(sol_no_geo.position, g["position_m"])
      assert CoreGolden.bits(sol_no_geo.residual_rms_m) === CoreGolden.bits(g["residual_rms_m"])

      assert {:ok, sol_geo} =
               StaticPositioning.solve(ctx.sp3_grg, requests,
                 initial_position: init,
                 ionosphere: false,
                 troposphere: false,
                 huber: true,
                 huber_outer_tol_m: 1.0e-2
               )

      assert sol_geo.geodetic != nil
      assert_pos_bits(sol_geo.position, g["position_m"])
    end
  end

  describe "SppPlacementOptions refuses duplicate satellites" do
    test "SppPlacementOptions.new raises ArgumentError on raw and parsed duplicate keys", ctx do
      obs = decode_obs(ctx.golden["spp_and_dgnss"]["gps_obs"])

      assert_raise ArgumentError, ~r/duplicate placement satellite/, fn ->
        SppPlacementOptions.new([{"G01", 21_000_000.0}, {"G01", 22_000_000.0}])
      end

      assert_raise ArgumentError, ~r/duplicate placement satellite/, fn ->
        SppPlacementOptions.new([{"G01", 21_000_000.0}, {"G1", 22_000_000.0}])
      end

      assert_raise ArgumentError, ~r/duplicate placement satellite/, fn ->
        SppPlacementOptions.new(%{"G01" => 21_000_000.0, "G1" => 22_000_000.0})
      end

      assert_raise ArgumentError, ~r/duplicate placement satellite/, fn ->
        SppPlacementOptions.new(%{"G01" => 21_000_000.0, "G 1" => 22_000_000.0})
      end

      assert_raise ArgumentError, ~r/duplicate placement satellite/, fn ->
        SppPlacementOptions.new([{"G01", 21_000_000.0}, {" G 1 ", 22_000_000.0}])
      end

      epoch = ~N[2020-06-25 12:00:00]

      assert {:error, {:duplicate_placement_satellite, "G01"}} =
               Positioning.solve_with_placement_pseudoranges(
                 ctx.sp3_cod,
                 obs,
                 [{"G01", 21_000_000.0}, {"G01", 22_000_000.0}],
                 epoch
               )

      assert {:error, {:duplicate_placement_satellite, "G01"}} =
               Positioning.solve_with_placement_pseudoranges(
                 ctx.sp3_cod,
                 obs,
                 %{"G01" => 21_000_000.0, "G1" => 22_000_000.0},
                 epoch
               )

      assert {:error, {:duplicate_placement_satellite, "G01"}} =
               Positioning.solve_with_placement_pseudoranges(
                 ctx.sp3_cod,
                 obs,
                 %SppPlacementOptions{pseudoranges_m: %{"G01" => 21_000_000.0, "G1" => 22_000_000.0}},
                 epoch
               )
    end
  end

  describe "PPP code_bias and glonass_channel on PPPCorrections and PrecisePositioning" do
    test "PPPCorrections.build and PrecisePositioning.solve_float match core bit-for-bit with code_bias", ctx do
      g = ctx.golden["ppp_code_bias"]
      assert {:ok, bias_set} = Bias.parse_bias_sinex(g["bias_sinex_text"])
      rx = CoreGolden.tuple3(g["rx"])
      init_pos = CoreGolden.tuple3(g["init_pos"])
      epoch = ~N[2020-06-24 01:00:00]
      f1 = 1_575_420_000.0
      f2 = 1_227_600_000.0
      gps_obs = decode_obs(g["gps_obs"])

      ppp_obs =
        Enum.map(gps_obs, fn {sat, _pr} -> %{satellite_id: sat, f1_hz: f1, f2_hz: f2} end) ++
          [
            %{
              satellite_id: "R01",
              f1_hz: CoreGolden.f(g["glo_f1_hz"]),
              f2_hz: CoreGolden.f(g["glo_f2_hz"]),
              glonass_channel: g["glo_channel"]
            },
            %{satellite_id: "E05", f1_hz: f1, f2_hz: 1_176_450_000.0}
          ]

      epochs = [%{epoch: epoch, observations: ppp_obs}]

      cb_default = %{
        bias_set: bias_set,
        used_observables_default: %{"G" => {"C1C", "C2W"}, :glonass => {"C1C", "C2C"}},
        used_observables_per_sat: %{g["first_gps"] => {"C1W", "C2W"}}
      }

      assert {:ok, corr_a} = PPPCorrections.build(ctx.sp3_grg, epochs, rx, %{code_bias: cb_default})
      assert map_size(corr_a.code_bias_m) == map_size(g["default_code_bias_m"])

      for {sat, expected_hex} <- g["default_code_bias_m"] do
        assert CoreGolden.bits(Map.fetch!(corr_a.code_bias_m, {sat, epoch})) === CoreGolden.bits(expected_hex)
      end

      assert length(corr_a.diagnostics.warnings) == g["default_warning_count"]
      assert [%{at: %{record_index: 0, satellite: warn_sat}, kind: "missing_metadata"}] = corr_a.diagnostics.warnings
      assert warn_sat == g["default_warning_sat"]

      cb_override =
        Map.put(cb_default, :clock_reference, %{
          :gps => {"C1W", "C2L"},
          "R" => {"C1P", "C2P"}
        })

      assert {:ok, corr_b} = PPPCorrections.build(ctx.sp3_grg, epochs, rx, code_bias: cb_override)

      for {sat, expected_hex} <- g["override_code_bias_m"] do
        assert CoreGolden.bits(Map.fetch!(corr_b.code_bias_m, {sat, epoch})) === CoreGolden.bits(expected_hex)
      end

      # PrecisePositioning.solve_float with and without code_bias matches core bit-for-bit.
      float_obs =
        Enum.map(gps_obs, fn {sat, pr} ->
          %{
            satellite_id: sat,
            code_m: pr,
            phase_m: pr + 10.0,
            f1_hz: f1,
            f2_hz: f2
          }
        end)

      {ix, iy, iz} = init_pos
      base_opts = [initial_guess: {ix, iy, iz, 0.0}]

      assert {:ok, base_sol} = PrecisePositioning.solve_float(ctx.sp3_grg, float_obs, epoch, base_opts)
      assert_pos_bits(base_sol.position, g["base_float_position_m"])
      assert CoreGolden.bits(base_sol.rx_clock_m) === CoreGolden.bits(g["base_float_clock_m"])

      cb_solve = %{
        bias_set: bias_set,
        used_observables_default: %{"G" => {"C1C", "C2W"}}
      }

      assert {:ok, biased_sol} =
               PrecisePositioning.solve_float(ctx.sp3_grg, float_obs, epoch, base_opts ++ [code_bias: cb_solve])

      assert_pos_bits(biased_sol.position, g["biased_float_position_m"])
      assert CoreGolden.bits(biased_sol.rx_clock_m) === CoreGolden.bits(g["biased_float_clock_m"])
      assert CoreGolden.bits(biased_sol.metadata.code_rms_m) === CoreGolden.bits(g["biased_float_code_rms_m"])
      assert biased_sol.position != base_sol.position

      # Error paths on both PPPCorrections and PrecisePositioning.
      assert {:error, {:invalid_option, :code_bias}} =
               PPPCorrections.build(ctx.sp3_grg, epochs, rx, %{code_bias: :bad})

      assert {:error, {:invalid_option, :code_bias}} =
               PPPCorrections.build(ctx.sp3_grg, epochs, rx, %{code_bias: %{bias_set: bias_set, unknown: 1}})

      assert {:error, {:invalid_option, :code_bias}} =
               PPPCorrections.build(ctx.sp3_grg, epochs, rx, %{
                 code_bias: %{
                   bias_set: bias_set,
                   used_observables_per_sat: %{"G01" => {"C1C", "C2W"}, "G 1" => {"C1W", "C2W"}}
                 }
               })

      assert {:error, {:invalid_option, :code_bias}} =
               PPPCorrections.build(ctx.sp3_grg, epochs, rx, %{
                 code_bias: %{
                   bias_set: bias_set,
                   used_observables_default: %{"G" => {"C1C", "C2W"}, :gps => {"C1W", "C2W"}}
                 }
               })

      assert {:error, {:invalid_option, :unknown_key}} =
               PPPCorrections.build(ctx.sp3_grg, epochs, rx, %{unknown_key: true})

      assert {:error, :missing_clock_reference} =
               PPPCorrections.build(ctx.sp3_grg, epochs, rx, %{
                 code_bias: Map.put(cb_default, :clock_reference, %{})
               })

      assert {:error, {:code_bias_observable, 0, _, _, "frequency mismatch"}} =
               PPPCorrections.build(
                 ctx.sp3_grg,
                 [%{epoch: epoch, observations: [%{satellite_id: g["first_gps"], f1_hz: f2, f2_hz: f1}]}],
                 rx,
                 %{code_bias: cb_default}
               )

      assert {:error, {:invalid_field, :glonass_channel, 200}} =
               PPPCorrections.build(
                 ctx.sp3_grg,
                 [%{epoch: epoch, observations: [%{satellite_id: "R01", f1_hz: f1, f2_hz: f2, glonass_channel: 200}]}],
                 rx,
                 %{code_bias: cb_default}
               )

      assert {:error, {:invalid_option, :code_bias}} =
               PrecisePositioning.solve_float(ctx.sp3_grg, float_obs, epoch, base_opts ++ [code_bias: :bad])

      assert {:error, :missing_clock_reference} =
               PrecisePositioning.solve_float(
                 ctx.sp3_grg,
                 float_obs,
                 epoch,
                 base_opts ++ [code_bias: Map.put(cb_solve, :clock_reference, %{})]
               )

      bad_chan_obs = [Map.put(hd(float_obs), :glonass_channel, :bad) | tl(float_obs)]

      assert {:error, {:invalid_field, :glonass_channel, :bad}} =
               PrecisePositioning.solve_float(ctx.sp3_grg, bad_chan_obs, epoch, base_opts)

      # Kinematic PPP surfaces typed code_bias_observable errors alongside valid code_bias calls.
      kine_base = Kinematic.config()

      kine_cfg = %{
        kine_base
        | initial_state: %{kine_base.initial_state | position_m: init_pos},
          initial_covariance_m2: Enum.map(0..4, fn i -> Enum.map(0..4, fn j -> if i == j, do: 100.0, else: 0.0 end) end)
      }

      ambiguity_ids = Enum.map(float_obs, & &1.satellite_id)

      assert {:ok, predicted} =
               Kinematic.predict_kinematic_state(
                 kine_cfg.initial_state,
                 kine_cfg.initial_covariance_m2,
                 0.0,
                 ambiguity_ids,
                 kine_cfg
               )

      assert {:ok, [_]} =
               Kinematic.solve_kinematic_ppp(ctx.sp3_grg, [{epoch, float_obs}], kine_cfg, code_bias: cb_solve)

      assert {:ok, %{state: _, covariance_m2: _, summary: _}} =
               Kinematic.correct_kinematic_state(
                 ctx.sp3_grg,
                 [{epoch, float_obs}],
                 0,
                 predicted.state,
                 predicted.covariance_m2,
                 kine_cfg,
                 code_bias: cb_solve
               )

      bad_freq_obs = [%{hd(float_obs) | f1_hz: f2, f2_hz: f1} | tl(float_obs)]
      first_sat = hd(float_obs).satellite_id

      assert {:error, {:code_bias_observable, 0, ^first_sat, "used observable 1", "frequency mismatch"}} =
               PrecisePositioning.solve_float(ctx.sp3_grg, bad_freq_obs, epoch, base_opts ++ [code_bias: cb_solve])

      assert {:error, {:code_bias_observable, 0, ^first_sat, "used observable 1", "frequency mismatch"}} =
               RAIM.solve_float_epoch_with_raim(ctx.sp3_grg, bad_freq_obs, epoch, base_opts ++ [code_bias: cb_solve])

      assert {:error, {:code_bias_observable, 0, ^first_sat, "used observable 1", "frequency mismatch"}} =
               Kinematic.solve_kinematic_ppp(ctx.sp3_grg, [{epoch, bad_freq_obs}], kine_cfg, code_bias: cb_solve)

      assert {:error, {:code_bias_observable, 0, ^first_sat, "used observable 1", "frequency mismatch"}} =
               Kinematic.correct_kinematic_state(
                 ctx.sp3_grg,
                 [{epoch, bad_freq_obs}],
                 0,
                 predicted.state,
                 predicted.covariance_m2,
                 kine_cfg,
                 code_bias: cb_solve
               )

      assert {:error, :missing_clock_reference} =
               Kinematic.solve_kinematic_ppp(
                 ctx.sp3_grg,
                 [{epoch, float_obs}],
                 kine_cfg,
                 code_bias: Map.put(cb_solve, :clock_reference, %{})
               )

      assert {:error, %Kinematic.Error{kind: :invalid_input}} =
               Kinematic.solve_kinematic_ppp(
                 ctx.sp3_grg,
                 [{epoch, float_obs}],
                 %{kine_cfg | initial_covariance_m2: [[1.0]]}
               )

      # Geocentric {0.0, 0.0, 0.0} cold starts succeed when no precomputed PPP options are enabled.
      assert {:ok, geo_sol} =
               PrecisePositioning.solve_float(ctx.sp3_grg, float_obs, epoch, initial_guess: {0.0, 0.0, 0.0, 0.0})

      assert_pos_bits(geo_sol.position, g["geocentric_float_position_m"])
      assert CoreGolden.bits(geo_sol.rx_clock_m) === CoreGolden.bits(g["geocentric_float_clock_m"])

      assert {:ok, %{solution: _}} =
               RAIM.solve_float_epoch_with_raim(ctx.sp3_grg, float_obs, epoch, initial_guess: {0.0, 0.0, 0.0, 0.0})

      assert {:ok, %{solution: _}} =
               RAIM.fde_float_epoch(ctx.sp3_grg, float_obs, epoch, initial_guess: {0.0, 0.0, 0.0, 0.0})

      # Cold-start auto-init on SP3 and Broadcast (default spp_initial_guess: {0.0, 0.0, 0.0, 0.0}).
      truth = {3_582_105.291, 532_589.7313, 5_232_754.8054}
      auto_epochs = [~N[2020-06-25 00:00:00], ~N[2020-06-25 00:05:00], ~N[2020-06-25 00:10:00]]
      c_m_s = 299_792_458.0
      l1_wl = c_m_s / f1

      build_auto_epochs = fn source ->
        sats =
          1..32
          |> Enum.map(&("G" <> String.pad_leading(Integer.to_string(&1), 2, "0")))
          |> Enum.filter(fn sat ->
            Enum.all?(auto_epochs, fn ep ->
              match?({:ok, %{elevation_deg: el}} when el > 10.0, Observables.predict(source, sat, truth, ep))
            end)
          end)
          |> Enum.take(7)

        Enum.with_index(auto_epochs)
        |> Enum.map(fn {ep, idx} ->
          clock_m = -10.0 + idx * 0.5

          obs =
            for sat <- sats,
                {:ok, pred} <- [Observables.predict(source, sat, truth, ep)] do
              range = pred.geometric_range_m + clock_m - c_m_s * pred.sat_clock_s
              %{satellite_id: sat, code_m: range, phase_m: range + 25 * l1_wl, f1_hz: f1, f2_hz: f2}
            end

          {ep, obs}
        end)
      end

      sp3_auto_epochs = build_auto_epochs.(ctx.sp3_cod)
      nav_auto_epochs = build_auto_epochs.(ctx.nav)

      assert {:ok, _} = PrecisePositioning.solve_ppp_auto_init_float(ctx.sp3_cod, sp3_auto_epochs)
      assert {:ok, _} = PrecisePositioning.solve_float_epochs(ctx.sp3_cod, sp3_auto_epochs)
      assert {:ok, _} = PrecisePositioning.solve_ppp_auto_init_float(ctx.nav, nav_auto_epochs)

      # Invalid Bias.Set handles return typed {:invalid_option, :code_bias} instead of raising ArgumentError.
      bad_cb = %{bias_set: %Bias.Set{handle: make_ref()}, used_observables_default: %{"G" => {"C1C", "C2W"}}}

      assert {:error, {:invalid_option, :code_bias}} =
               PPPCorrections.build(ctx.sp3_grg, epochs, rx, %{code_bias: bad_cb})

      assert {:error, {:invalid_option, :code_bias}} =
               PrecisePositioning.solve_float(ctx.sp3_grg, float_obs, epoch, base_opts ++ [code_bias: bad_cb])

      assert {:error, {:invalid_option, :code_bias}} =
               PrecisePositioning.solve_float_epochs(ctx.sp3_cod, sp3_auto_epochs, code_bias: bad_cb)

      assert {:error, {:invalid_option, :code_bias}} =
               PrecisePositioning.solve_ppp_auto_init_float(ctx.sp3_cod, sp3_auto_epochs, code_bias: bad_cb)

      assert {:error, {:invalid_option, :code_bias}} =
               RAIM.solve_float_epoch_with_raim(ctx.sp3_grg, float_obs, epoch, base_opts ++ [code_bias: bad_cb])

      assert {:error, {:invalid_argument, :precise_positioning_solve_float}} =
               PrecisePositioning.solve_float(%{ctx.sp3_grg | handle: make_ref()}, float_obs, epoch, base_opts)

      # Non-SP3 sources refuse precomputed PPP options with typed {:unsupported_option, key}.
      assert {:error, {:unsupported_option, :code_bias}} =
               PrecisePositioning.solve_ppp_auto_init_float(ctx.nav, nav_auto_epochs, code_bias: cb_solve)

      assert {:error, {:unsupported_option, :solid_earth_tide}} =
               PrecisePositioning.solve_ppp_auto_init_float(ctx.nav, nav_auto_epochs, solid_earth_tide: true)

      assert {:error, {:unsupported_option, :code_bias}} =
               PrecisePositioning.solve_ppp_auto_init_float_with_strategy(
                 ctx.nav,
                 nav_auto_epochs,
                 :reference,
                 code_bias: cb_solve
               )

      assert {:error, {:unsupported_option, :code_bias}} =
               PrecisePositioning.solve_ppp_auto_init_fixed(
                 ctx.nav,
                 nav_auto_epochs,
                 code_bias: cb_solve,
                 ambiguity_wavelength_m: l1_wl
               )

      assert {:error, {:unsupported_option, :code_bias}} =
               PrecisePositioning.solve_ppp_auto_init_fixed_with_strategy(
                 ctx.nav,
                 nav_auto_epochs,
                 :reference,
                 code_bias: cb_solve,
                 ambiguity_wavelength_m: l1_wl
               )
    end
  end

  describe "SP3 ContinuityOptions SpeedBound::ExplicitMaxSpeed" do
    test "check_continuity, continuity_verdict, merge, and persisted verification match core bit-for-bit", ctx do
      g = ctx.golden["sp3_explicit_max_speed"]

      assert {:ok, rep_low} =
               SP3.check_continuity(ctx.sp3_grg, max_speed_m_s: g["low_bound_m_s"], residual_tolerance_m: nil)

      assert rep_low.pairs_checked == g["low_pairs_checked"]
      assert length(rep_low.defects) == g["low_defect_count"]
      refute rep_low.attested?

      for {got, exp} <- Enum.zip(Enum.take(rep_low.defects, 3), g["low_first_defects"]) do
        assert got.kind == :speed_bound
        assert got.satellite == exp["satellite"]
        assert CoreGolden.bits(got.from_j2000_s) === CoreGolden.bits(exp["from_j2000_s"])
        assert CoreGolden.bits(got.to_j2000_s) === CoreGolden.bits(exp["to_j2000_s"])
        assert CoreGolden.bits(got.interval_s) === CoreGolden.bits(exp["interval_s"])
        assert CoreGolden.bits(got.displacement_m) === CoreGolden.bits(exp["displacement_m"])
        assert CoreGolden.bits(got.implied_speed_m_s) === CoreGolden.bits(exp["implied_speed_m_s"])
        assert CoreGolden.bits(got.bound_m_s) === CoreGolden.bits(exp["bound_m_s"])
      end

      assert {:ok, rep_high} =
               SP3.check_continuity(ctx.sp3_grg, max_speed_m_s: g["high_bound_m_s"], residual_tolerance_m: nil)

      assert rep_high.pairs_checked == g["high_pairs_checked"]
      assert length(rep_high.defects) == g["high_defect_count"]
      assert rep_high.attested?

      assert {:ok, rep_zero} = SP3.check_continuity(ctx.sp3_grg, max_speed_m_s: 0.0, residual_tolerance_m: nil)
      assert rep_zero.pairs_checked == g["zero_pairs_checked"]
      assert length(rep_zero.defects) == g["zero_defect_count"]

      assert {:ok, verdict} =
               SP3.continuity_verdict(
                 ctx.sp3_grg,
                 CoreGolden.f(g["verdict_from_s"]),
                 CoreGolden.f(g["verdict_through_s"]),
                 max_speed_m_s: g["low_bound_m_s"],
                 residual_tolerance_m: nil
               )

      assert verdict.accepted == g["verdict_accepted"]
      assert length(verdict.influencing_defects) == g["verdict_influencing_count"]
      assert length(verdict.all_defects) == g["verdict_all_count"]

      merge_opts = [
        min_agree: 1,
        clock_min_common: 1,
        verify_continuity: [max_speed_m_s: g["low_bound_m_s"], residual_tolerance_m: nil]
      ]

      assert {:ok, _combined, merge_report} = SP3.merge([ctx.sp3_grg], merge_opts)
      assert merge_report.continuity.pairs_checked == g["merge_pairs_checked"]
      assert length(merge_report.continuity.defects) == g["merge_defect_count"]

      assert {:ok, merge_verdict} =
               SP3.merge_continuity_verdict(
                 merge_report,
                 CoreGolden.f(g["verdict_from_s"]),
                 CoreGolden.f(g["verdict_through_s"])
               )

      assert merge_verdict.accepted == g["merge_verdict_accepted"]
      assert length(merge_verdict.influencing_defects) == g["merge_verdict_influencing_count"]

      # Conflicting, negative, non-finite, and unknown options are refused with typed errors.
      assert {:error, {:continuity_options, %{field: :speed_bound, reason: :conflicting_speed_bound}}} =
               SP3.check_continuity(ctx.sp3_grg, orbit_class: :meo_gnss, max_speed_m_s: 1500.0)

      assert {:error, {:continuity_options, %{field: :speed_bound, reason: :negative}}} =
               SP3.check_continuity(ctx.sp3_grg, max_speed_m_s: -1.0)

      assert {:error, {:continuity_options, %{field: :speed_bound, reason: :not_numeric_or_finite}}} =
               SP3.check_continuity(ctx.sp3_grg, max_speed_m_s: :bad)

      assert {:error, {:continuity_options, %{field: :speed_bound, reason: :not_numeric_or_finite}}} =
               SP3.check_continuity(ctx.sp3_grg, max_speed_m_s: Integer.pow(10, 400))

      assert {:error, {:invalid_option, :unknown_key}} =
               SP3.check_continuity(ctx.sp3_grg, unknown_key: 1)

      assert {:error, {:invalid_verify_continuity, {:continuity_options, %{field: :speed_bound, reason: :negative}}}} =
               SP3.merge([ctx.sp3_grg], min_agree: 1, verify_continuity: [max_speed_m_s: -5.0])

      assert {:error,
              {:invalid_verify_continuity,
               {:continuity_options, %{field: :speed_bound, reason: :conflicting_speed_bound}}}} =
               SP3.merge([ctx.sp3_grg],
                 min_agree: 1,
                 verify_continuity: [orbit_class: :leo, max_speed_m_s: 1500.0]
               )
    end
  end

  describe "Broadcast extra ionosphere options refused consistently across positioning, QC, and static solves" do
    test "solve, solve_exact, fde, robust_fde, and StaticPositioning refuse SP3-only iono options on Broadcast", ctx do
      obs = decode_obs(ctx.golden["spp_and_dgnss"]["gps_obs"])
      epoch = ~N[2020-06-25 12:00:00]
      {:ok, exact_ep} = ExactEpoch.from_civil(2020, 6, 25, 12, 0, 0.0)
      {:ok, sbas_grid} = IonoGrid.new([{55.0, 10.0, 2.5, 0.25, 0.0}], 1)

      cases = [
        {:galileo_nequick, :garbage},
        {:sbas_iono_grid, sbas_grid},
        {:sbas_iono_grid, :garbage}
      ]

      for {key, val} <- cases do
        assert {:error, {:unsupported_option, ^key}} =
                 Positioning.solve(ctx.nav, obs, epoch, [{key, val}])

        assert {:error, {:unsupported_option, ^key}} =
                 Positioning.solve_at_exact_epoch(ctx.nav, obs, epoch, exact_ep, [{key, val}])

        assert {:error, {:unsupported_option, ^key}} =
                 QC.fde(ctx.nav, obs, epoch, [{:weights, :unit}, {key, val}])

        assert {:error, {:unsupported_option, ^key}} =
                 QC.robust_fde(ctx.nav, obs, epoch, [{:weights, :unit}, {key, val}])

        assert {:error, {:unsupported_option, ^key}} =
                 StaticPositioning.solve(ctx.nav, [{obs, epoch}], [{key, val}])

        assert {:error, {:unsupported_option, ^key}} =
                 StaticPositioning.solve(ctx.nav, [{obs, epoch, [{key, val}]}], [])
      end
    end
  end

  describe "BeiDou coefficients of a broadcast solve" do
    test "every broadcast solve reads them and refuses malformed ones", ctx do
      obs = decode_obs(ctx.golden["spp_and_dgnss"]["gps_obs"])
      epoch = ~N[2020-06-25 12:00:00]
      {:ok, exact_ep} = ExactEpoch.from_civil(2020, 6, 25, 12, 0, 0.0)
      bad = [ionosphere: true, beidou_klobuchar: :garbage]

      for solve <- [
            &Positioning.solve(ctx.nav, obs, epoch, &1),
            &Positioning.solve_at_exact_epoch(ctx.nav, obs, epoch, exact_ep, &1),
            &Positioning.solve_with_fallback([], ctx.nav, obs, epoch, &1),
            &Positioning.solve_with_doppler(ctx.nav, obs, [], epoch, &1),
            &Positioning.solve_with_placement_pseudoranges(ctx.nav, obs, Map.new(obs), epoch, &1),
            &QC.fde(ctx.nav, obs, epoch, [{:weights, :unit} | &1]),
            &QC.robust_fde(ctx.nav, obs, epoch, [{:weights, :unit} | &1]),
            &StaticPositioning.solve(ctx.nav, [{obs, epoch}], &1),
            &StaticPositioning.solve(ctx.nav, [{obs, epoch, &1}], []),
            &SBAS.solve_broadcast(ctx.nav, SBAS.new(), "S120", obs, epoch, &1),
            &SBAS.solve_broadcast_at_exact_epoch(ctx.nav, SBAS.new(), "S120", obs, epoch, exact_ep, &1)
          ] do
        assert solve.(bad) == {:error, {:invalid_option, :beidou_klobuchar}}
      end
    end
  end

  describe "SPP RINEX/RTCM Huber and assembly option validation" do
    test "invalid Huber and robust tuning returns typed option errors instead of arithmetic strings", ctx do
      msm_msg = %{
        message_number: 1094,
        system: "E",
        kind: "msm4",
        header: %{
          reference_station_id: 2003,
          epoch_time: 100,
          multiple_message: false,
          iods: 0,
          reserved: 0,
          clock_steering: 0,
          external_clock: 0,
          divergence_free_smoothing: false,
          smoothing_interval: 0
        },
        satellites: [
          %{
            id: 5,
            rough_range_ms: 70,
            rough_range_mod1: 100,
            extended_info: nil,
            rough_phase_range_rate_m_s: nil
          }
        ],
        signals: [
          %{
            satellite_id: 5,
            signal_id: 2,
            fine_pseudorange: 10,
            fine_phase_range: 20,
            lock_time_indicator: 5,
            half_cycle_ambiguity: false,
            cnr: 30,
            fine_phase_range_rate: nil
          }
        ]
      }

      map_epoch = fn "E", 100 -> {646_315_200.0, {{2020, 6, 25}, {0, 0, 0.0}}} end

      for {opts, expected_err} <- [
            {[huber: true, huber_outer_tol_m: :bad], {:invalid_option, :huber_outer_tol_m}},
            {[huber: true, huber_outer_tol_m: -1.0], {:invalid_option, :huber_outer_tol_m}},
            {[huber: true, huber_outer_tol_m: 0.0], {:invalid_option, :huber_outer_tol_m}},
            {[huber_outer_tol_m: -1.0], {:invalid_option, :huber_outer_tol_m}},
            {[huber: false, huber_k: 2.0], {:invalid_option, :huber_k}},
            {[huber: false, huber_sigma: 1.5], {:invalid_option, :huber_sigma}},
            {[huber: false, huber_max_iter: 10], {:invalid_option, :huber_max_iter}},
            {[huber: false, huber_outer_tol_m: 1.0e-3], {:invalid_option, :huber_outer_tol_m}},
            {[huber_k: 2.0], {:invalid_option, :huber_k}},
            {[robust: {2.0, 3.0, 10}, huber_k: 2.0], {:invalid_option, :huber_k}},
            {[huber: true, robust: {2.0, 3.0, 10}], {:incompatible_options, [:robust, :huber]}},
            {[huber: true, robust: :bad], {:incompatible_options, [:robust, :huber]}},
            {[huber: true, huber_k: :bad], {:invalid_option, :huber_k}},
            {[huber: true, huber_sigma: :bad], {:invalid_option, :huber_sigma}},
            {[huber: true, huber_max_iter: 0], {:invalid_option, :huber_max_iter}},
            {[huber: :bad], {:invalid_option, :huber}},
            {[robust: {-1.0, 1.0, 10, 1.0e-4}], {:invalid_option, :robust}},
            {[robust: :bad], {:invalid_option, :robust}},
            {[pressure_hpa: :bad], {:invalid_option, :pressure_hpa}}
          ] do
        assert {:error, ^expected_err} =
                 SPP.solve_spp_from_rinex_obs(ctx.nav, ctx.obs, opts)

        assert {:error, ^expected_err} =
                 SPP.spp_inputs_from_rinex_obs(ctx.nav, ctx.obs, opts)

        assert {:error, ^expected_err} =
                 SPP.spp_inputs_from_rtcm_msm(ctx.nav, [msm_msg], map_epoch, opts)
      end

      # Valid Huber and explicit robust tuple configurations succeed on all three entry points.
      for valid_opts <- [
            [huber: true, huber_k: 2.0],
            [huber: true, robust: nil],
            [robust: {2.0, 3.0, 10}],
            [robust: {2.0, 3.0, 10, 1.0e-3}]
          ] do
        assert {:ok, [_ | _]} = SPP.solve_spp_from_rinex_obs(ctx.nav, ctx.obs, valid_opts)
        assert {:ok, [_ | _]} = SPP.spp_inputs_from_rinex_obs(ctx.nav, ctx.obs, valid_opts)

        assert {:ok, [_ | _]} =
                 SPP.spp_inputs_from_rtcm_msm(ctx.nav, [msm_msg], map_epoch, [codes: %{"E" => ["C1C"]}] ++ valid_opts)
      end
    end
  end

  describe "Drag.estimate_decay* option validation and error shapes" do
    test "refuses unknown, invalid, and mode-mismatched options without raw strings or exceptions" do
      state = %State{epoch_tdb_seconds: 0.0, position_km: {6_678.0, 0.0, 0.0}, velocity_km_s: {0.0, 7.726, 0.0}}
      {:ok, drag} = Drag.from_bc_factor(0.02)
      context = PropagationContext.new()

      csv = """
      DATE,BSRN,ND,KP1,KP2,KP3,KP4,KP5,KP6,KP7,KP8,KP_SUM,AP1,AP2,AP3,AP4,AP5,AP6,AP7,AP8,AP_AVG,CP,C9,ISN,F10.7_OBS,F10.7_ADJ,F10.7_DATA_TYPE,F10.7_OBS_CENTER81,F10.7_OBS_LAST81,F10.7_ADJ_CENTER81,F10.7_ADJ_LAST81
      2000-01-01,1,1,10,10,10,10,10,10,10,10,80,4,4,4,4,4,4,4,4,4,0.0,0,10,100.0,101.0,OBS,99.0,98.0,102.0,103.0
      """

      {:ok, sw_table} = SpaceWeather.parse(csv)

      assert {:error, {:invalid_option, :force_model}} =
               Drag.estimate_decay(state, drag, force_model: :bogus)

      assert {:error, {:invalid_option, :unknown_opt}} =
               Drag.estimate_decay(state, drag, unknown_opt: 1)

      assert {:error, {:invalid_option, :space_weather_table}} =
               Drag.estimate_decay(state, drag, space_weather_table: :bad)

      assert {:error, {:invalid_option, :space_weather_policy}} =
               Drag.estimate_decay(state, drag, space_weather_policy: [allow_not_observed: true])

      assert {:error, {:invalid_option, :space_weather_policy}} =
               Drag.estimate_decay(state, drag, space_weather_table: sw_table, space_weather_policy: :bad)

      assert {:error, {:invalid_option, :opts}} =
               Drag.estimate_decay(state, drag, :not_a_list)

      assert {:error,
              %Drag.DecayError{kind: :invalid_option, detail: %{reason: {:invalid_option, :space_weather_table}}}} =
               Drag.estimate_decay_with_context(state, drag, context, space_weather_table: :bad)

      assert {:error, %Drag.DecayError{kind: :invalid_option, detail: %{reason: {:invalid_option, :unknown_opt}}}} =
               Drag.estimate_decay_with_context(state, drag, context, unknown_opt: 1)

      assert {:error, %Drag.DecayError{kind: :invalid_option, detail: %{reason: {:invalid_option, :opts}}}} =
               Drag.estimate_decay_with_source_and_context(state, drag, sw_table, context, :not_a_list)

      assert {:error,
              %Drag.DecayError{kind: :invalid_option, detail: %{reason: {:invalid_option, :space_weather_table}}}} =
               Drag.estimate_decay_with_source_and_context(state, drag, sw_table, context,
                 space_weather_table: sw_table
               )

      assert {:error,
              %Drag.DecayError{kind: :invalid_option, detail: %{reason: {:invalid_option, :space_weather_policy}}}} =
               Drag.estimate_decay_with_source_and_context(state, drag, sw_table, context, space_weather_policy: :bad)
    end
  end
end

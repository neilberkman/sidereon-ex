defmodule Sidereon.RequestBoundary47Test do
  use ExUnit.Case, async: true

  alias Sidereon.Astro.Relative.State
  alias Sidereon.{Conjunction, Constellation, Drag, Passes, Propagator, SGP4}

  alias Sidereon.GNSS.{
    Antex,
    Broadcast,
    DGNSS,
    Ionosphere,
    Observables,
    Positioning,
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
  alias Sidereon.GNSS.RINEX.Observations
  alias Sidereon.GNSS.SBAS
  alias Sidereon.GNSS.SBAS.IonoGrid
  alias Sidereon.GNSS.Time.{Ccsds, RtklibEpoch}
  alias Sidereon.Propagator.PropagationContext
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

  defp assert_opt_bits(nil, nil), do: :ok
  defp assert_opt_bits(got, exp), do: assert(CoreGolden.bits(got) === CoreGolden.bits(exp))

  defp split(dt) do
    {:ok, split_jd} = Time.epoch_to_split_jd(dt)
    split_jd
  end

  describe "Finding 4: SGP4-XP ephemeris_type: 4 refusal across element-set bridges" do
    test "parsed SGP4-XP TLE carries ephemeris_type 4 and is refused across SGP4, Passes, Constellation, and look_angle",
         ctx do
      assert ctx.iss_xp_tle.ephemeris_type == 4
      gs = %{latitude: 51.5074, longitude: -0.1278, altitude_m: 11.0}
      start_dt = ~U[2024-12-19 10:00:00Z]
      end_dt = ~U[2024-12-19 12:00:00Z]
      inst = {:julian_date, "TT", 2_460_664.0, 0.0}
      constellation = Constellation.from_tles("xp", [ctx.iss_xp_tle])

      assert {:error, :invalid_input} = SGP4.propagate(ctx.iss_xp_tle, start_dt)
      assert {:error, :invalid_input} = Passes.predict(ctx.iss_xp_tle, gs, start_dt, end_dt)
      assert {:error, :invalid_input} = Passes.predict_exact(ctx.iss_xp_tle, gs, start_dt, end_dt)
      assert {:error, :invalid_input} = Passes.look_angle_at_instant(ctx.iss_xp_tle, inst, gs)
      assert {:error, :invalid_input} = Sidereon.look_angle(ctx.iss_xp_tle, start_dt, gs)
      assert {:error, :invalid_input} = Constellation.passes(constellation, gs, start_dt, end_dt)
      assert {:error, :invalid_input} = Constellation.exact_passes(constellation, gs, start_dt, end_dt)
      assert {:error, :invalid_input} = Constellation.exact_passes(constellation, gs, start_dt, end_dt, parallel: true)
    end
  end

  describe "Section 1: IONEX receiver height_m forwarding" do
    test "non-zero receiver height changes slant delay and matches core bit-for-bit", ctx do
      g = ctx.golden["section_1_ionex_height"]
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

  describe "Section 2 (Finding 5): emission_media_batch VMF1, NeQuick-G, and IonexWithPolicy" do
    test "matches core bit-for-bit for VMF1 + Galileo NeQuick-G and IonexWithPolicy Hold", ctx do
      g = ctx.golden["section_2_emission_media"]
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

  describe "Section 3 (Finding 6): Direct SP3 extra iono models and DGNSS robust/code/QZSS controls" do
    test "direct SP3 positioning forwards beidou_klobuchar, galileo_nequick, and sbas_iono_grid bit-for-bit", ctx do
      g = ctx.golden["section_3_spp_and_dgnss"]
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

      {:ok, sbas_grid} = IonoGrid.new(igps, 1)
      gps_obs = decode_obs(g["gps_obs"])

      assert {:ok, sol_sbas_none} = Positioning.solve(ctx.sp3_cod, gps_obs, epoch, base_opts)

      assert {:ok, sol_sbas_some} =
               Positioning.solve(ctx.sp3_cod, gps_obs, epoch, base_opts ++ [sbas_iono_grid: sbas_grid])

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
                 base_opts ++ [sbas_iono_grid: sbas_grid]
               )

      assert_pos_bits(placement_sol.position, g["sol_sbas_some"]["position_m"])
    end

    test "DGNSS.position/6 forwards huber, pseudorange_code, and qzss_clock bit-for-bit", ctx do
      dg = ctx.golden["section_3_spp_and_dgnss"]["dgnss"]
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
      assert_pos_bits(robust.solution.position, dg["robust_pos"])
      assert CoreGolden.bits(robust.baseline_m) === CoreGolden.bits(dg["robust_baseline_m"])
      assert_pos_bits(if_sep.solution.position, dg["if_sep_pos"])
      assert plain.solution.position != robust.solution.position
    end
  end

  describe "Section 4 (Finding 7): SolvePolicy plausibility radius and residual RMS bounds" do
    test "spaceborne receiver at r=8_500_000 m is refused by default and solved with max_plausible_radius_m", ctx do
      g = ctx.golden["section_4_solve_policy"]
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

  describe "Sections 5 & 14 (Finding 8): RobustConfig default max_outer=100, outer_tol_m, and robust_fde tuning" do
    test "default huber converges on +300 m fault (>5 iterations), huber_max_iter: 5 exhausts, custom outer_tol_m & robust_fde match core bit-for-bit",
         ctx do
      g = ctx.golden["section_5_and_14_robust"]
      epoch = ~N[2020-06-24 01:00:00]
      [gx, gy, gz, gc] = CoreGolden.f(g["initial_guess"])
      guess = {gx, gy, gz, gc}
      faulted = decode_obs(g["faulted_obs"])
      base = [initial_guess: guess, ionosphere: false, troposphere: false]

      assert {:ok, sol_default} = Positioning.solve(ctx.sp3_grg, faulted, epoch, base ++ [huber: true])
      assert sol_default.metadata.converged
      assert sol_default.metadata.huber.outer_iterations == g["sol_default_100"]["outer_iterations"]
      assert sol_default.metadata.huber.outer_iterations > 5
      assert_pos_bits(sol_default.position, g["sol_default_100"]["position_m"])

      assert {:ok, sol_5} = Positioning.solve(ctx.sp3_grg, faulted, epoch, base ++ [huber: true, huber_max_iter: 5])
      refute sol_5.metadata.converged
      assert sol_5.metadata.huber.outer_iterations == g["sol_max_outer_5"]["outer_iterations"]
      assert_pos_bits(sol_5.position, g["sol_max_outer_5"]["position_m"])

      assert {:ok, sol_custom} =
               Positioning.solve(
                 ctx.sp3_grg,
                 faulted,
                 epoch,
                 base ++ [huber: true, huber_k: 0.9, huber_sigma: 2.5, huber_max_iter: 150, huber_outer_tol_m: 1.0e-2]
               )

      assert sol_custom.metadata.huber.outer_iterations == g["sol_custom_tol"]["outer_iterations"]
      assert_pos_bits(sol_custom.position, g["sol_custom_tol"]["position_m"])

      # Section 14: QC.robust_fde/4 forwards custom Huber controls bit-for-bit
      fde_base = base ++ [p_fa: 1.0e-3, max_exclusions: 2, weights: :unit]
      assert {:ok, fde_def} = QC.robust_fde(ctx.sp3_grg, faulted, epoch, fde_base)
      assert Enum.map(fde_def.excluded, &elem(&1, 0)) == g["fde_default_excluded"]
      assert_pos_bits(fde_def.solution.position, g["fde_default"]["position_m"])

      assert {:ok, fde_cust} =
               QC.robust_fde(
                 ctx.sp3_grg,
                 faulted,
                 epoch,
                 fde_base ++ [huber_k: 0.8, huber_sigma: 3.0, huber_max_iter: 40, huber_outer_tol_m: 1.0e-2]
               )

      assert Enum.map(fde_cust.excluded, &elem(&1, 0)) == g["fde_custom_excluded"]
      assert_pos_bits(fde_cust.solution.position, g["fde_custom"]["position_m"])
    end
  end

  describe "Section 6 & 17 (Findings 9 & 15): Troposphere ZWD, VMF1, and sub-horizon input validation" do
    test "zenith ZWD, mapping VMF1, zwd_zenith_wet_delay, and zwd_slant_delay_xyz match core bit-for-bit", ctx do
      g = ctx.golden["section_6_tropo_models"]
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
      g = ctx.golden["section_6_tropo_models"]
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

  describe "Section 7: Covariance propagation DP54 matches core DormandPrince54 bit-for-bit" do
    test "propagate_covariance with integrator: :dp54 and non-default step controls matches core", ctx do
      expected = ctx.golden["section_7_covariance_dp54"]["final_covariance"]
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

  describe "Section 9 (Finding 10): TCA single-side covariance defaults the omitted side independently" do
    test "primary-only and secondary-only covariances match core bit-for-bit", ctx do
      g = ctx.golden["section_9_tca_single_side_cov"]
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

  describe "Section 10 (Finding 11): Drag.estimate_decay exposes mu_km3_s2, integrator, and full IntegratorOptions" do
    test "custom mu_km3_s2 + RK4, explicit DP54, and default automatic DP853 match core bit-for-bit", ctx do
      g = ctx.golden["section_10_decay_config"]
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

      auto_opts = Keyword.put(dp54_opts, :method, :automatic)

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

  describe "Section 11: RINEX SPP signal codes, satellite allowlist, and outer_tol_m" do
    test "solve_spp_from_rinex_obs matches core bit-for-bit with codes, satellites, and huber_outer_tol_m", ctx do
      g = ctx.golden["section_11_rinex_spp"]["first_epoch"]

      assert {:ok, [first | _]} =
               SPP.solve_spp_from_rinex_obs(ctx.nav, ctx.obs,
                 codes: %{"G" => ["C1C"]},
                 satellites: ["G02", "G05", "G06", "G07", "G09", "G13", "G30"],
                 huber: true,
                 huber_outer_tol_m: 1.0e-2
               )

      assert {:ok, sol} = first.solution
      assert_pos_bits(sol.position, g["position_m"])
      assert sol.used_sats == g["used_sats"]
    end
  end

  describe "Section 12 (Finding 12): Time scale TCG/TCB acceptance and CUC agency_reserved_bits" do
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

  describe "Section 13 (Finding 13): Passes.predict and Constellation.passes expose elevation_mask_deg and time_tolerance_seconds" do
    test "elevation_mask_deg and time_tolerance_seconds match core bit-for-bit and shift AOS/LOS vs min_elevation",
         ctx do
      g = ctx.golden["section_13_passes_mask_tol"]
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

  describe "Section 15: Observables.predict light_time and sagnac toggles" do
    test "default true/true vs light_time: false and sagnac: false match core bit-for-bit", ctx do
      g = ctx.golden["section_15_predict_options"]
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

  describe "Section 18 (Finding 16): RTK receiver antenna calibration refuses empty PCV grid" do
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
    end
  end

  describe "Section 19: StaticPositioning with_geodetic and huber_outer_tol_m" do
    test "with_geodetic: false matches core bit-for-bit and default with_geodetic: true preserves geodetic", ctx do
      g = ctx.golden["section_19_static_options"]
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

  describe "Section 20 (Finding 17): SppPlacementOptions refuses duplicate satellites" do
    test "SppPlacementOptions.new raises ArgumentError on raw and parsed duplicate keys", ctx do
      obs = decode_obs(ctx.golden["section_3_spp_and_dgnss"]["gps_obs"])

      assert_raise ArgumentError, ~r/duplicate placement satellite/, fn ->
        SppPlacementOptions.new([{"G01", 21_000_000.0}, {"G01", 22_000_000.0}])
      end

      assert_raise ArgumentError, ~r/duplicate placement satellite/, fn ->
        SppPlacementOptions.new([{"G01", 21_000_000.0}, {"G1", 22_000_000.0}])
      end

      assert_raise ArgumentError, ~r/duplicate placement satellite/, fn ->
        SppPlacementOptions.new(%{"G01" => 21_000_000.0, "G1" => 22_000_000.0})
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
end

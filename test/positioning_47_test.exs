defmodule Sidereon.Positioning47Test do
  use ExUnit.Case, async: true

  alias Sidereon.GNSS.Broadcast
  alias Sidereon.GNSS.Broadcast.{DetailedRecord, GlonassRecord, GroupDelays}
  alias Sidereon.GNSS.Positioning
  alias Sidereon.GNSS.Positioning.SppPlacementOptions
  alias Sidereon.GNSS.RTK.{RelposEpoch, RelposObservation, RelposOptions, RelposRoverFix, RtklibRelpos}
  alias Sidereon.GNSS.SBAS
  alias Sidereon.GNSS.SBAS.IonoGrid
  alias Sidereon.GNSS.SP3
  alias Sidereon.GNSS.Time.{ExactEpoch, RtklibEpoch}
  alias Sidereon.ILS
  alias Sidereon.ILS.LambdaSearchOptions
  alias Sidereon.Test.CoreGolden

  @fixtures Path.expand("fixtures", __DIR__)
  @golden CoreGolden.load("positioning_47.json")

  defp assert_vec3_bits({x, y, z}, [ex, ey, ez]) do
    assert CoreGolden.bits(x) == CoreGolden.bits(ex)
    assert CoreGolden.bits(y) == CoreGolden.bits(ey)
    assert CoreGolden.bits(z) == CoreGolden.bits(ez)
  end

  # Recorded with the trust-region step of SciPy. The step of MINPACK ends up to
  # 8e-9 m from there in the measurements of sidereon-core, and these solves have no
  # option for the step.
  defp assert_vec3_near({x, y, z}, expected) do
    for {value, golden} <- Enum.zip([x, y, z], CoreGolden.f(expected)), do: assert_in_delta(value, golden, 8.0e-9)
  end

  defp assert_list_near(actual, expected) do
    assert length(actual) == length(expected)
    for {value, golden} <- Enum.zip(actual, CoreGolden.f(expected)), do: assert_in_delta(value, golden, 1.0e-12)
  end

  describe "broadcast selection policy" do
    test "defaults to :latest_usable and switches to :rtklib_nearest_reference bit-for-bit" do
      data = @golden["broadcast_selection_policy"]
      nav_path = Path.join(@fixtures, data["nav_fixture"])
      sat = data["satellite_id"]
      t_j2000_s = CoreGolden.f(data["t_j2000_s"])
      # Convert J2000 seconds to NaiveDateTime (2000-01-01T12:00:00 + t_j2000_s).
      epoch = NaiveDateTime.add(~N[2000-01-01 12:00:00], round(t_j2000_s), :second)

      {:ok, unstated} = Broadcast.load(nav_path)
      assert Broadcast.selection_policy(unstated) == :latest_usable

      {:ok, nearest} = Broadcast.load(nav_path, selection_policy: :rtklib_nearest_reference)
      assert Broadcast.selection_policy(nearest) == :rtklib_nearest_reference

      {:ok, latest_via_opt} = Broadcast.load(nav_path, selection_policy: :latest_usable)
      assert Broadcast.selection_policy(latest_via_opt) == :latest_usable

      {:ok, latest_via_with} = Broadcast.with_selection_policy(nearest, :latest_usable)
      assert Broadcast.selection_policy(latest_via_with) == :latest_usable
      assert Broadcast.selection_policy(nearest) == :rtklib_nearest_reference

      assert {:error, {:invalid_option, :selection_policy}} =
               Broadcast.with_selection_policy(nearest, :unknown_policy)

      {:ok, st_nearest} = Broadcast.position(nearest, sat, epoch)
      {:ok, st_latest_1} = Broadcast.position(latest_via_opt, sat, epoch)
      {:ok, st_latest_2} = Broadcast.position(latest_via_with, sat, epoch)

      assert_vec3_bits({st_nearest.x_m, st_nearest.y_m, st_nearest.z_m}, data["nearest_position_m"])
      assert CoreGolden.bits(st_nearest.clock_s) == CoreGolden.bits(data["nearest_clock_s"])

      assert_vec3_bits({st_latest_1.x_m, st_latest_1.y_m, st_latest_1.z_m}, data["latest_position_m"])
      assert CoreGolden.bits(st_latest_1.clock_s) == CoreGolden.bits(data["latest_clock_s"])
      assert st_latest_1 == st_latest_2
      assert st_nearest != st_latest_1
    end
  end

  describe "RINEX NAV unknown transmission and frame time sentinels" do
    test "distinguishes stated .9999E+09 sentinel from known transmission and frame times" do
      data = @golden["broadcast_unknown_ttr"]

      {:ok, gps_parse} = Broadcast.parse_rinex_nav_lenient(data["gps_nav"])
      assert [%DetailedRecord{} = r0, %DetailedRecord{} = r1] = gps_parse.records
      assert CoreGolden.bits(r0.stated.transmission_time_sow) == CoreGolden.bits(data["gps_stated_ttr_0"])
      assert r0.known_transmission_time_sow == nil
      assert CoreGolden.bits(r1.known_transmission_time_sow) == CoreGolden.bits(data["gps_known_ttr_1"])

      {:ok, glo_parse} = Broadcast.parse_rinex_glonass_lenient(data["glo_nav"])
      assert [%GlonassRecord{} = g0, %GlonassRecord{} = g1] = glo_parse.records
      assert CoreGolden.bits(g0.message_frame_time_s) == CoreGolden.bits(data["glo_stated_frame_0"])
      assert g0.known_message_frame_time_s == nil
      assert CoreGolden.bits(g1.known_message_frame_time_s) == CoreGolden.bits(data["glo_known_frame_1"])
    end
  end

  describe "BeiDou SPP signal frequencies and group delays" do
    test "matches core frequencies, code delays, IF combinations, and store configuration" do
      data = @golden["beidou_spp"]

      for {sig, key} <- [{:b1i, "b1i"}, {:b2i, "b2i"}, {:b3i, "b3i"}, {:b1c, "b1c"}] do
        assert CoreGolden.bits(Broadcast.beidou_spp_signal_frequency_hz(sig)) ==
                 CoreGolden.bits(data["frequencies_hz"][key])
      end

      delays = %GroupDelays{
        beidou_tgd1_s: CoreGolden.f(data["tgd1_s"]),
        beidou_tgd2_s: CoreGolden.f(data["tgd2_s"])
      }

      for {sig, key} <- [{:b1i, "b1i"}, {:b2i, "b2i"}, {:b3i, "b3i"}, {:b1c, "b1c"}] do
        assert {:ok, delay_m} = GroupDelays.beidou_code_delay_m(delays, sig)
        assert CoreGolden.bits(delay_m) == CoreGolden.bits(data["code_delay_m"][key])
      end

      assert {:ok, if_b1i_b3i} = GroupDelays.beidou_ionosphere_free_delay_m(delays, :b1i, :b3i)
      assert CoreGolden.bits(if_b1i_b3i) == CoreGolden.bits(data["if_delay_m"]["b1i_b3i"])

      assert {:ok, if_b1i_b2i} = GroupDelays.beidou_ionosphere_free_delay_m(delays, :b1i, :b2i)
      assert CoreGolden.bits(if_b1i_b2i) == CoreGolden.bits(data["if_delay_m"]["b1i_b2i"])

      assert {:ok, if_b2i_b3i} = GroupDelays.beidou_ionosphere_free_delay_m(delays, :b2i, :b3i)
      assert CoreGolden.bits(if_b2i_b3i) == CoreGolden.bits(data["if_delay_m"]["b2i_b3i"])

      assert GroupDelays.beidou_ionosphere_free_delay_m(delays, :b1i, :b1i) == {:ok, nil}

      p1 = CoreGolden.f(data["p1_m"])
      p2 = CoreGolden.f(data["p2_m"])

      assert {:ok, code_b1i_b3i} = GroupDelays.beidou_ionosphere_free_code_m(delays, :b1i, :b3i, p1, p2)
      assert CoreGolden.bits(code_b1i_b3i) == CoreGolden.bits(data["if_code_m"]["b1i_b3i"])

      assert {:ok, code_b1i_b2i} = GroupDelays.beidou_ionosphere_free_code_m(delays, :b1i, :b2i, p1, p2)
      assert CoreGolden.bits(code_b1i_b2i) == CoreGolden.bits(data["if_code_m"]["b1i_b2i"])

      assert GroupDelays.beidou_ionosphere_free_code_m(delays, :b2i, :b2i, p1, p2) == {:ok, nil}

      nav_path = Path.join(@fixtures, data["nav_fixture"])
      {:ok, store_default} = Broadcast.load(nav_path)
      assert Broadcast.beidou_spp_signals(store_default) == {:b1i, :b3i}

      {:ok, store_b1i_b2i} = Broadcast.with_beidou_spp_signals(store_default, :b1i, :b2i)
      assert Broadcast.beidou_spp_signals(store_b1i_b2i) == {:b1i, :b2i}
      assert {:error, _} = Broadcast.with_beidou_spp_signals(store_default, :b1i, :b1i)

      {:ok, rtk_epoch} = RtklibEpoch.from_civil(2020, 6, 25, 0, 0, 0.0)
      sat = data["satellite_id"]

      {:ok, if_default} = Broadcast.beidou_ionosphere_free_code_at(store_default, sat, rtk_epoch, p1, p2)
      {:ok, if_b1i_b2i} = Broadcast.beidou_ionosphere_free_code_at(store_b1i_b2i, sat, rtk_epoch, p1, p2)

      assert CoreGolden.bits(if_default) == CoreGolden.bits(data["if_code_at_b1i_b3i_m"])
      assert CoreGolden.bits(if_b1i_b2i) == CoreGolden.bits(data["if_code_at_b1i_b2i_m"])
      assert if_default != if_b1i_b2i
    end
  end

  describe "SPP placement pseudoranges and Doppler earth-rotation model" do
    test "matches core placement solve and both Doppler earth-rotation modes bit-for-bit" do
      data = @golden["spp_placement_and_doppler"]
      nav = Broadcast.load!(Path.join(@fixtures, data["nav_fixture"]), selection_policy: :rtklib_nearest_reference)
      [y, mo, d, h, mi, s] = data["epoch"]
      epoch = {{y, mo, d}, {h, mi, s}}
      observations = CoreGolden.observations(data["observations"])
      placement_pairs = CoreGolden.observations(data["placement_pseudoranges"])

      {:ok, base_sol} = Positioning.solve(nav, observations, epoch, ionosphere: false, troposphere: false)

      assert_vec3_bits(
        {base_sol.position.x_m, base_sol.position.y_m, base_sol.position.z_m},
        data["base_position_m"]
      )

      placement_opts = SppPlacementOptions.new(placement_pairs)

      {:ok, placed_sol} =
        Positioning.solve_with_placement_pseudoranges(nav, observations, placement_opts, epoch,
          ionosphere: false,
          troposphere: false
        )

      assert_vec3_bits(
        {placed_sol.position.x_m, placed_sol.position.y_m, placed_sol.position.z_m},
        data["placed_position_m"]
      )

      assert CoreGolden.bits(placed_sol.rx_clock_s) == CoreGolden.bits(data["placed_clock_s"])
      assert base_sol.position != placed_sol.position

      # SP3 placement solve bit-for-bit
      sp3 = SP3.load!(Path.join(@fixtures, data["sp3_fixture"]))
      {:ok, sp3_base} = Positioning.solve(sp3, observations, epoch, ionosphere: false, troposphere: false)

      assert_vec3_bits(
        {sp3_base.position.x_m, sp3_base.position.y_m, sp3_base.position.z_m},
        data["sp3_base_position_m"]
      )

      {:ok, sp3_placed} =
        Positioning.solve_with_placement_pseudoranges(sp3, observations, placement_opts, epoch,
          ionosphere: false,
          troposphere: false
        )

      assert_vec3_bits(
        {sp3_placed.position.x_m, sp3_placed.position.y_m, sp3_placed.position.z_m},
        data["sp3_placed_position_m"]
      )

      assert CoreGolden.bits(sp3_placed.rx_clock_s) == CoreGolden.bits(data["sp3_placed_clock_s"])
      assert sp3_base.position != sp3_placed.position

      # BeiDou ionosphere-free placement solve comparing beidou_if_bias_corrected: false vs true
      bds = data["beidou_if_placement"]
      bds_nav = Broadcast.load!(Path.join(@fixtures, bds["nav_fixture"]), selection_policy: :rtklib_nearest_reference)
      [by, bmo, bd, bh, bmi, bs] = bds["epoch"]
      bds_epoch = {{by, bmo, bd}, {bh, bmi, bs}}
      bds_obs = CoreGolden.observations(bds["observations"])
      bds_pl_pairs = CoreGolden.observations(bds["placement_pseudoranges"])
      [gx, gy, gz, gclk] = CoreGolden.f(bds["initial_guess"])
      bds_guess = {gx, gy, gz, gclk}

      {:ok, bds_sol_false} =
        Positioning.solve_with_placement_pseudoranges(
          bds_nav,
          bds_obs,
          SppPlacementOptions.new(bds_pl_pairs, beidou_if_bias_corrected: false),
          bds_epoch,
          initial_guess: bds_guess,
          ionosphere: false,
          troposphere: false,
          pseudorange_code: :ionosphere_free
        )

      {:ok, bds_sol_true} =
        Positioning.solve_with_placement_pseudoranges(
          bds_nav,
          bds_obs,
          SppPlacementOptions.new(bds_pl_pairs, beidou_if_bias_corrected: true),
          bds_epoch,
          initial_guess: bds_guess,
          ionosphere: false,
          troposphere: false,
          pseudorange_code: :ionosphere_free
        )

      assert_vec3_bits(
        {bds_sol_false.position.x_m, bds_sol_false.position.y_m, bds_sol_false.position.z_m},
        bds["bias_corrected_false_position_m"]
      )

      assert CoreGolden.bits(bds_sol_false.rx_clock_s) == CoreGolden.bits(bds["bias_corrected_false_clock_s"])

      assert_vec3_bits(
        {bds_sol_true.position.x_m, bds_sol_true.position.y_m, bds_sol_true.position.z_m},
        bds["bias_corrected_true_position_m"]
      )

      assert CoreGolden.bits(bds_sol_true.rx_clock_s) == CoreGolden.bits(bds["bias_corrected_true_clock_s"])
      assert bds_sol_false.position != bds_sol_true.position

      doppler_obs =
        Enum.map(data["doppler_observations"], fn [sat, dop, freq, drift] ->
          {sat, CoreGolden.f(dop), CoreGolden.f(freq), CoreGolden.f(drift)}
        end)

      {:ok, dop_rtklib} =
        Positioning.solve_with_doppler(nav, observations, doppler_obs, epoch,
          ionosphere: false,
          troposphere: false,
          earth_rotation: :rtklib_resdop
        )

      {:ok, dop_exact} =
        Positioning.solve_with_doppler(nav, observations, doppler_obs, epoch,
          ionosphere: false,
          troposphere: false,
          earth_rotation: :range_derivative
        )

      assert_vec3_bits(dop_rtklib.velocity.velocity_m_s, data["doppler_rtklib_velocity_m_s"])

      assert CoreGolden.bits(dop_rtklib.velocity.clock_drift_s_s) ==
               CoreGolden.bits(data["doppler_rtklib_clock_drift_s_s"])

      assert_vec3_bits(dop_exact.velocity.velocity_m_s, data["doppler_range_deriv_velocity_m_s"])

      assert CoreGolden.bits(dop_exact.velocity.clock_drift_s_s) ==
               CoreGolden.bits(data["doppler_range_deriv_clock_drift_s_s"])

      assert dop_rtklib.velocity.velocity_m_s != dop_exact.velocity.velocity_m_s

      assert {:error, {:invalid_option, :earth_rotation}} =
               Positioning.solve_with_doppler(nav, observations, doppler_obs, epoch, earth_rotation: :bogus)
    end

    test "solve_with_placement_pseudoranges refuses unsupported policy, inactive Huber, and unknown options" do
      data = @golden["spp_placement_and_doppler"]
      nav = Broadcast.load!(Path.join(@fixtures, data["nav_fixture"]))
      [y, mo, d, h, mi, s] = data["epoch"]
      epoch = {{y, mo, d}, {h, mi, s}}
      observations = CoreGolden.observations(data["observations"])
      placement = SppPlacementOptions.new(CoreGolden.observations(data["placement_pseudoranges"]))

      for {key, val} <- [
            robust: true,
            noise_model: :unit
          ] do
        assert {:error, {:unsupported_option, ^key}} =
                 Positioning.solve_with_placement_pseudoranges(
                   nav,
                   observations,
                   placement,
                   epoch,
                   [{:ionosphere, false}, {:troposphere, false}, {key, val}]
                 )
      end

      assert {:error, {:invalid_option, :huber_k}} =
               Positioning.solve_with_placement_pseudoranges(nav, observations, placement, epoch,
                 huber: false,
                 huber_k: -5
               )

      assert {:error, {:invalid_option, :huber_sigma}} =
               Positioning.solve_with_placement_pseudoranges(nav, observations, placement, epoch, huber_sigma: 1.5)

      assert {:error, {:invalid_option, :unknown_opt}} =
               Positioning.solve_with_placement_pseudoranges(nav, observations, placement, epoch,
                 ionosphere: false,
                 troposphere: false,
                 unknown_opt: 1
               )

      assert {:error, {:invalid_option, :opts}} =
               Positioning.solve_with_placement_pseudoranges(nav, observations, placement, epoch, %{})

      assert {:error, {:invalid_option, :opts}} =
               Positioning.solve_with_placement_pseudoranges(nav, observations, placement, epoch, [:not_a_kw])
    end

    test "solve_with_doppler refuses unsupported policy, SP3 galileo_ionosphere, inactive Huber, and unknown options" do
      data = @golden["spp_placement_and_doppler"]
      sp3 = SP3.load!(Path.join(@fixtures, data["sp3_fixture"]))
      nav = Broadcast.load!(Path.join(@fixtures, data["nav_fixture"]))
      [y, mo, d, h, mi, s] = data["epoch"]
      epoch = {{y, mo, d}, {h, mi, s}}
      observations = CoreGolden.observations(data["observations"])

      doppler_obs =
        Enum.map(data["doppler_observations"], fn [sat, dop, freq, drift] ->
          {sat, CoreGolden.f(dop), CoreGolden.f(freq), CoreGolden.f(drift)}
        end)

      for {key, val} <- [
            robust: true,
            noise_model: :unit,
            beidou_if_bias_corrected: true
          ] do
        assert {:error, {:unsupported_option, ^key}} =
                 Positioning.solve_with_doppler(sp3, observations, doppler_obs, epoch, [{key, val}])

        assert {:error, {:unsupported_option, ^key}} =
                 Positioning.solve_with_doppler(
                   sp3,
                   observations,
                   doppler_obs,
                   epoch,
                   [{:earth_rotation, :range_derivative}, {key, val}]
                 )

        assert {:error, {:unsupported_option, ^key}} =
                 Positioning.solve_with_doppler(nav, observations, doppler_obs, epoch, [{key, val}])
      end

      assert {:error, {:unsupported_option, :galileo_ionosphere}} =
               Positioning.solve_with_doppler(sp3, observations, doppler_obs, epoch, galileo_ionosphere: :nequick_g)

      assert {:error, {:invalid_option, :huber_k}} =
               Positioning.solve_with_doppler(sp3, observations, doppler_obs, epoch, huber: false, huber_k: -5)

      assert {:error, {:invalid_option, :unknown_opt}} =
               Positioning.solve_with_doppler(sp3, observations, doppler_obs, epoch, unknown_opt: 1)

      assert {:error, {:invalid_option, :opts}} =
               Positioning.solve_with_doppler(sp3, observations, doppler_obs, epoch, %{})
    end

    test "BeiDou group-delay helpers refuse overflowing finite delays and non-finite inputs" do
      for overflow <- [1.0e305, 6.0e299, -1.0e305] do
        assert {:error, :non_finite_result} =
                 GroupDelays.beidou_code_delay_m(%GroupDelays{beidou_tgd1_s: overflow}, :b1i)

        assert {:error, :non_finite_result} =
                 GroupDelays.beidou_ionosphere_free_delay_m(
                   %GroupDelays{beidou_tgd1_s: overflow, beidou_tgd2_s: 0.0},
                   :b1i,
                   :b2i
                 )

        assert {:error, :non_finite_result} =
                 GroupDelays.beidou_ionosphere_free_code_m(
                   %GroupDelays{beidou_tgd1_s: overflow, beidou_tgd2_s: 0.0},
                   :b1i,
                   :b2i,
                   2.0e7,
                   2.0e7
                 )
      end

      for bad <- [:nan, :infinity, :neg_infinity] do
        assert {:error, :non_finite_input} =
                 GroupDelays.beidou_code_delay_m(%GroupDelays{beidou_tgd1_s: bad}, :b1i)

        assert {:error, :non_finite_input} =
                 GroupDelays.beidou_ionosphere_free_delay_m(%GroupDelays{beidou_tgd1_s: bad}, :b1i, :b2i)

        assert {:error, :non_finite_input} =
                 GroupDelays.beidou_ionosphere_free_code_m(%GroupDelays{}, :b1i, :b2i, bad, 2.0e7)
      end
    end
  end

  describe "SBAS ionosphere variance models and grid preservation" do
    test "preserves t0_j2000_s and matches RTKLIB age-scaled vs DO-229 variance bit-for-bit" do
      data = @golden["sbas_iono"]
      assert CoreGolden.bits(SBAS.give_variance_m2_for_givei(5)) == CoreGolden.bits(data["give_variance_5"])
      assert SBAS.give_variance_m2_for_givei(15) == nil
      assert CoreGolden.bits(SBAS.udre_variance_m2_for_udrei(3)) == CoreGolden.bits(data["udre_variance_3"])
      assert SBAS.udre_variance_m2_for_udrei(15) == nil

      t0 = CoreGolden.f(data["t0_j2000_s"])
      t_eval = CoreGolden.f(data["t_eval_j2000_s"])
      receiver = CoreGolden.tuple3(data["receiver_deg"])
      el_deg = CoreGolden.f(data["elevation_deg"])
      az_deg = CoreGolden.f(data["azimuth_deg"])
      freq_hz = CoreGolden.f(data["frequency_hz"])

      igps =
        Enum.map(data["igps"], fn row ->
          %{
            latitude_deg: CoreGolden.f(row["latitude_deg"]),
            longitude_deg: CoreGolden.f(row["longitude_deg"]),
            vertical_delay_m: CoreGolden.f(row["vertical_delay_m"]),
            give_variance_m2: CoreGolden.f(row["give_variance_m2"]),
            t0_j2000_s: CoreGolden.f(row["t0_j2000_s"])
          }
        end)

      {:ok, unstated} = IonoGrid.new(igps, 2)
      assert IonoGrid.variance_model(unstated) == :do229

      {:ok, grid_rtklib} = IonoGrid.new(igps, 2, variance_model: :rtklib_age_scaled)
      assert IonoGrid.variance_model(grid_rtklib) == :rtklib_age_scaled
      info = IonoGrid.info(grid_rtklib)
      assert info.iodi == 2
      assert info.variance_model == :rtklib_age_scaled
      assert Enum.all?(info.igps, fn p -> CoreGolden.bits(p.t0_j2000_s) == CoreGolden.bits(t0) end)

      {:ok, grid_do229} = IonoGrid.with_variance_model(grid_rtklib, :do229)
      assert IonoGrid.variance_model(grid_do229) == :do229
      assert IonoGrid.variance_model(grid_rtklib) == :rtklib_age_scaled

      {:ok, delay} = IonoGrid.slant_delay_m(grid_rtklib, receiver, el_deg, az_deg, freq_hz)
      assert CoreGolden.bits(delay) == CoreGolden.bits(data["slant_delay_m"])

      {:ok, var_rtklib} = IonoGrid.slant_variance_m2(grid_rtklib, receiver, el_deg, az_deg, freq_hz, t_eval)
      {:ok, var_do229} = IonoGrid.slant_variance_m2(grid_do229, receiver, el_deg, az_deg, freq_hz, t_eval)
      {:ok, var_do229_direct} = IonoGrid.slant_variance_do229_m2(grid_rtklib, receiver, el_deg, az_deg, freq_hz)

      {:ok, var_explicit} =
        IonoGrid.slant_variance_m2_with_model(grid_rtklib, receiver, el_deg, az_deg, freq_hz, t_eval, :do229)

      assert CoreGolden.bits(var_rtklib) == CoreGolden.bits(data["slant_variance_rtklib_m2"])
      assert CoreGolden.bits(var_do229) == CoreGolden.bits(data["slant_variance_do229_m2"])
      assert CoreGolden.bits(var_do229_direct) == CoreGolden.bits(data["slant_variance_do229_m2"])
      assert CoreGolden.bits(var_explicit) == CoreGolden.bits(data["slant_variance_do229_m2"])
      assert var_rtklib != var_do229

      # Missing GIVE variance yields nil under :do229 but 0-contribution under :rtklib_age_scaled.
      [first_igp | rest_igps] = igps

      {:ok, missing_give_grid} =
        IonoGrid.new([%{first_igp | give_variance_m2: nil} | rest_igps], 2, variance_model: :rtklib_age_scaled)

      assert {:ok, nil} = IonoGrid.slant_variance_do229_m2(missing_give_grid, receiver, el_deg, az_deg, freq_hz)

      assert {:ok, val} =
               IonoGrid.slant_variance_m2(missing_give_grid, receiver, el_deg, az_deg, freq_hz, t_eval)

      assert is_float(val)

      # Verify SBAS SPP applies :sbas_iono_grid and :sbas_iono_variance_model bit-for-bit.
      give_5 = SBAS.give_variance_m2_for_givei(5)

      wide_igps =
        for lat <- Enum.take_every(35..75, 5),
            lon_step = if(lat <= 55, do: 5, else: 10),
            lon <- Enum.take_every(-30..50, lon_step) do
          {lat * 1.0, lon * 1.0, 1.5, give_5, t0 - 60.0}
        end

      {:ok, wide_grid} = IonoGrid.new(wide_igps, 1)

      nav =
        Broadcast.load!(Path.join(@fixtures, "nav/ESBC00DNK_R_20201770000_01D_MN.rnx"),
          selection_policy: :rtklib_nearest_reference
        )

      store = SBAS.new()
      observations = CoreGolden.observations(data["spp_observations"])
      epoch = {{2020, 6, 25}, {0, 0, 0}}

      {:ok, sol_rtklib} =
        SBAS.solve_broadcast(nav, store, "S120", observations, epoch,
          ionosphere: true,
          troposphere: false,
          sbas_iono_grid: wide_grid,
          sbas_iono_variance_model: :rtklib_age_scaled
        )

      {:ok, sol_do229} =
        SBAS.solve_broadcast(nav, store, "S120", observations, epoch,
          ionosphere: true,
          troposphere: false,
          sbas_iono_grid: wide_grid,
          sbas_iono_variance_model: :do229
        )

      assert_vec3_near(
        {sol_rtklib.position.x_m, sol_rtklib.position.y_m, sol_rtklib.position.z_m},
        data["spp_rtklib_position_m"]
      )

      assert_list_near(sol_rtklib.pseudorange_variances_m2, data["spp_rtklib_variances_m2"])

      assert_vec3_near(
        {sol_do229.position.x_m, sol_do229.position.y_m, sol_do229.position.z_m},
        data["spp_do229_position_m"]
      )

      assert_list_near(sol_do229.pseudorange_variances_m2, data["spp_do229_variances_m2"])
      assert sol_rtklib.pseudorange_variances_m2 != sol_do229.pseudorange_variances_m2

      # Exact-epoch SBAS SPP with :sbas_iono_grid and both variance models
      {:ok, exact_epoch} = ExactEpoch.from_civil(2020, 6, 25, 0, 0, 0.0)

      {:ok, sol_exact_rtklib} =
        SBAS.solve_broadcast_at_exact_epoch(nav, store, "S120", observations, epoch, exact_epoch,
          ionosphere: true,
          troposphere: false,
          sbas_iono_grid: wide_grid,
          sbas_iono_variance_model: :rtklib_age_scaled
        )

      {:ok, sol_exact_do229} =
        SBAS.solve_broadcast_at_exact_epoch(nav, store, "S120", observations, epoch, exact_epoch,
          ionosphere: true,
          troposphere: false,
          sbas_iono_grid: wide_grid,
          sbas_iono_variance_model: :do229
        )

      assert_vec3_near(
        {sol_exact_rtklib.position.x_m, sol_exact_rtklib.position.y_m, sol_exact_rtklib.position.z_m},
        data["spp_exact_rtklib_position_m"]
      )

      assert_list_near(sol_exact_rtklib.pseudorange_variances_m2, data["spp_exact_rtklib_variances_m2"])

      assert_vec3_near(
        {sol_exact_do229.position.x_m, sol_exact_do229.position.y_m, sol_exact_do229.position.z_m},
        data["spp_exact_do229_position_m"]
      )

      assert_list_near(sol_exact_do229.pseudorange_variances_m2, data["spp_exact_do229_variances_m2"])

      # RejectionReason::SbasIonoUncovered under :do229 when a quadrant lacks GIVE variance
      uncovered_ref = data["uncovered_do229"]

      partial_give_igps =
        Enum.map(wide_igps, fn {lat, lon, delay, gvar, t_igp} ->
          if lat >= 60.0 and lon >= 10.0, do: {lat, lon, delay, nil, t_igp}, else: {lat, lon, delay, gvar, t_igp}
        end)

      {:ok, partial_grid} = IonoGrid.new(partial_give_igps, 1)

      {:ok, sol_uncovered} =
        SBAS.solve_broadcast(nav, store, "S120", observations, epoch,
          ionosphere: true,
          troposphere: false,
          sbas_iono_grid: partial_grid,
          sbas_iono_variance_model: :do229
        )

      assert sol_uncovered.used_sats == uncovered_ref["used_sats"]

      assert Enum.any?(sol_uncovered.rejected_sats, fn {_sat, reason} -> reason == :sbas_iono_uncovered end)

      expected_rejected =
        Enum.map(uncovered_ref["rejected_sats"], fn [sat, reason] ->
          {sat, reason |> Macro.underscore() |> String.to_existing_atom()}
        end)

      assert sol_uncovered.rejected_sats == expected_rejected

      assert_vec3_near(
        {sol_uncovered.position.x_m, sol_uncovered.position.y_m, sol_uncovered.position.z_m},
        uncovered_ref["position_m"]
      )

      # IonoGrid.from_store/2 round-trip from encoded MT18 + MT26 frames preserves IGPs & t0_j2000_s bit-for-bit
      fs = data["from_store"]
      mt18_bytes = fs["mt18_hex"] |> Base.decode16!(case: :lower) |> :binary.bin_to_list()
      mt26_bytes = fs["mt26_hex"] |> Base.decode16!(case: :lower) |> :binary.bin_to_list()

      iono_store =
        SBAS.store_from_messages!([
          {mt18_bytes, :body_226, "S120", :gpst, fs["week"], CoreGolden.f(fs["mt18_tow_s"])},
          {mt26_bytes, :body_226, "S120", :gpst, fs["week"], CoreGolden.f(fs["mt26_tow_s"])}
        ])

      assert {:ok, %IonoGrid{} = store_grid} = IonoGrid.from_store(iono_store, "S120")
      store_info = IonoGrid.info(store_grid)
      assert store_info.iodi == fs["iodi"]
      assert length(store_info.igps) == length(fs["igps"])

      Enum.zip(store_info.igps, fs["igps"])
      |> Enum.each(fn {actual_p, exp_p} ->
        assert CoreGolden.bits(actual_p.latitude_deg) == CoreGolden.bits(exp_p["latitude_deg"])
        assert CoreGolden.bits(actual_p.longitude_deg) == CoreGolden.bits(exp_p["longitude_deg"])
        assert CoreGolden.bits(actual_p.vertical_delay_m) == CoreGolden.bits(exp_p["vertical_delay_m"])
        assert CoreGolden.bits(actual_p.give_variance_m2) == CoreGolden.bits(exp_p["give_variance_m2"])
        assert CoreGolden.bits(actual_p.t0_j2000_s) == CoreGolden.bits(exp_p["t0_j2000_s"])
      end)

      store_rx = CoreGolden.tuple3(fs["receiver_deg"])
      store_el = CoreGolden.f(fs["elevation_deg"])
      store_az = CoreGolden.f(fs["azimuth_deg"])
      store_t_eval = CoreGolden.f(fs["t_eval_j2000_s"])

      assert {:ok, fs_delay} = IonoGrid.slant_delay_m(store_grid, store_rx, store_el, store_az, freq_hz)
      assert CoreGolden.bits(fs_delay) == CoreGolden.bits(fs["slant_delay_m"])

      assert {:ok, fs_var_rtklib} =
               IonoGrid.slant_variance_m2_with_model(
                 store_grid,
                 store_rx,
                 store_el,
                 store_az,
                 freq_hz,
                 store_t_eval,
                 :rtklib_age_scaled
               )

      assert CoreGolden.bits(fs_var_rtklib) == CoreGolden.bits(fs["slant_variance_rtklib_m2"])

      assert {:ok, fs_var_do229} = IonoGrid.slant_variance_do229_m2(store_grid, store_rx, store_el, store_az, freq_hz)
      assert CoreGolden.bits(fs_var_do229) == CoreGolden.bits(fs["slant_variance_do229_m2"])

      assert {:error, {:invalid_option, :sbas_iono_variance_model}} =
               SBAS.solve_broadcast(nav, store, "S120", observations, epoch, sbas_iono_variance_model: :bogus)
    end
  end

  describe "ILS LAMBDA search options" do
    test "exposes max iteration limit and enforces explicit iteration_limit" do
      data = @golden["ils_options"]
      assert ILS.max_lambda_search_iterations() == data["max_iterations"]

      float_cycles = CoreGolden.f(data["float_cycles"])
      covariance = CoreGolden.f(data["covariance"])

      {:ok, res} = ILS.lambda_ils_search_with_options(float_cycles, covariance, 3.0, LambdaSearchOptions.default())
      assert res.fixed == data["fixed"]
      assert res.fixed_status == data["fixed_status"]
      assert CoreGolden.bits(res.ratio) == CoreGolden.bits(data["ratio"])
      assert CoreGolden.bits(res.best_score) == CoreGolden.bits(data["best_score"])
      assert res.candidates_evaluated == data["candidates_evaluated"]

      assert {:error, {:iteration_limit_exceeded, 1}} =
               ILS.lambda_ils_search_with_options(
                 float_cycles,
                 covariance,
                 3.0,
                 LambdaSearchOptions.new(iteration_limit: 1)
               )

      assert {:error, :invalid_input} =
               ILS.lambda_ils_search_with_options(float_cycles, covariance, 3.0, iteration_limit: 0)

      assert {:error, :invalid_input} =
               ILS.lambda_ils_search_with_options(
                 float_cycles,
                 covariance,
                 3.0,
                 iteration_limit: ILS.max_lambda_search_iterations() + 1
               )
    end
  end

  describe "RTKLIB relpos hydrostatic troposphere toggle" do
    test "defaults to true and matches core positions with toggle on and off" do
      data = @golden["relpos_hydrostatic_troposphere"]
      defaults = RelposOptions.default()
      assert defaults.hydrostatic_troposphere == true

      base = CoreGolden.tuple3(data["base_ecef_m"])
      rover = CoreGolden.tuple3(data["rover_ecef_m"])
      positions = Enum.map(data["positions"], &CoreGolden.tuple3/1)
      f_l1 = 1_575_420_000.0
      wavelength_m = 299_792_458.0 / f_l1

      dist = fn {x1, y1, z1}, {x2, y2, z2} ->
        :math.sqrt((x1 - x2) * (x1 - x2) + (y1 - y2) * (y1 - y2) + (z1 - z2) * (z1 - z2))
      end

      run = fn hydrostatic_troposphere ->
        options = %{
          defaults
          | dynamics: false,
            mode: :static,
            systems: ["G"],
            frequencies: 1,
            ambiguity_mode: :off,
            base_ecef_m: base,
            hydrostatic_troposphere: hydrostatic_troposphere
        }

        {:ok, filter} = RtklibRelpos.new(options)

        filter =
          Enum.reduce([10, 40], filter, fn seconds, acc ->
            {:ok, time} = RtklibEpoch.new(seconds, 0.25)

            fix = %{
              RelposRoverFix.new(true, time, rover)
              | azimuth_elevation_rad: List.duplicate({1.0, 0.9}, length(positions))
            }

            observations =
              for {receiver, rx} <- [{:rover, rover}, {:base, base}],
                  {pos, idx} <- Enum.with_index(positions, 1) do
                rho = dist.(rx, pos)

                %{
                  RelposObservation.new("G", idx, receiver, time)
                  | codes: {1, 0, 0},
                    frequency_hz: {f_l1, 0.0, 0.0},
                    carrier_phase_cycles: {rho / wavelength_m, 0.0, 0.0},
                    pseudorange_m: {rho, 0.0, 0.0},
                    satellite_position_m: pos,
                    satellite_health: 0
                }
              end

            {:ok, next, true} = RtklibRelpos.update(acc, RelposEpoch.new(observations, fix))
            next
          end)

        RtklibRelpos.position_ecef_m(filter)
      end

      pos_on = run.(true)
      pos_off = run.(false)
      assert_vec3_bits(pos_on, data["position_hydrostatic_on_m"])
      assert_vec3_bits(pos_off, data["position_hydrostatic_off_m"])
      assert pos_on != pos_off
    end
  end
end

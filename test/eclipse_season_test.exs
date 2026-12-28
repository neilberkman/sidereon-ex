defmodule Sidereon.EclipseSeasonTest do
  use ExUnit.Case, async: true

  alias Sidereon.EclipseSeason
  alias Sidereon.EclipseSeason.EclipseSeason, as: Season

  alias Sidereon.EclipseSeason.{
    GnssTurnLimits,
    GnssTurnSeasons,
    SatelliteSeasons,
    SeasonError,
    SeasonGeometry,
    SeasonOptions,
    SeasonSpan,
    ShadowPass,
    TurnLimit
  }

  alias Sidereon.GNSS.Attitude.{AttitudeSample, GnssAttitudeError, GnssAttitudeLaw, OrbitAttitudeTrajectory}
  alias Sidereon.Propagator.Analytic.{CircularElements, EcksteinHechlerPropagator, ZonalHarmonics}

  @oracle_path Path.join(__DIR__, "fixtures/eclipse/orekit_season_oracle.json")
  @golden_path Path.join(__DIR__, "fixtures/core_goldens/eclipse_season.json")

  defp float_hex(value) when is_float(value) do
    <<bits::unsigned-big-64>> = <<value::float-big-64>>
    "0x" <> String.pad_leading(String.downcase(Integer.to_string(bits, 16)), 16, "0")
  end

  defp hex_float("0x" <> hex) do
    bits = String.to_integer(hex, 16)
    <<value::float-big-64>> = <<bits::unsigned-big-64>>
    value
  end

  defp encode_span(%SeasonSpan{} = s) do
    %{
      "entry_s" => float_hex(s.entry_s),
      "exit_s" => float_hex(s.exit_s),
      "entry_in_window" => s.entry_in_window,
      "exit_in_window" => s.exit_in_window,
      "entry_beta_rad" => float_hex(s.entry_beta_rad),
      "exit_beta_rad" => float_hex(s.exit_beta_rad),
      "min_abs_beta_rad" => float_hex(s.min_abs_beta_rad),
      "min_abs_beta_epoch_s" => float_hex(s.min_abs_beta_epoch_s)
    }
  end

  defp encode_pass(%ShadowPass{} = p) do
    %{
      "penumbra_entry_s" => float_hex(p.penumbra_entry_s),
      "penumbra_exit_s" => float_hex(p.penumbra_exit_s),
      "umbra_entry_s" => if(p.umbra_entry_s, do: float_hex(p.umbra_entry_s)),
      "umbra_exit_s" => if(p.umbra_exit_s, do: float_hex(p.umbra_exit_s)),
      "deepest_s" => float_hex(p.deepest_s),
      "beta_rad" => float_hex(p.beta_rad),
      "duration_s" => float_hex(p.duration_s),
      "umbra_duration_s" => float_hex(p.umbra_duration_s)
    }
  end

  defp build_gps_orbit(start_s, raan_deg) do
    deg = :math.pi() / 180.0

    {:ok, prop} =
      EcksteinHechlerPropagator.from_mean_elements_with_terms(
        start_s,
        %CircularElements{
          a_km: 26_560.0,
          ex: 0.0,
          ey: 0.0,
          i_rad: 55.0 * deg,
          raan_rad: raan_deg * deg,
          mean_latitude_argument_rad: 0.0
        },
        ZonalHarmonics.earth(),
        :orekit
      )

    prop
  end

  describe "Orekit season geometry oracle (640 cases, 0 ULP)" do
    test "matches beta and spherical/WGS84 penumbra and umbra switching functions bit-for-bit" do
      fixture = @oracle_path |> File.read!() |> Jason.decode!()
      cases = fixture["cases"]
      assert length(cases) == 640

      wgs84_opts = SeasonOptions.default()
      assert wgs84_opts.earth == :wgs84_oblate
      spherical_opts = %{wgs84_opts | earth: :spherical}

      for c <- cases do
        sample = %AttitudeSample{
          position_m: c["position_m_bits"] |> Enum.map(&hex_float/1) |> List.to_tuple(),
          velocity_m_s: c["velocity_m_s_bits"] |> Enum.map(&hex_float/1) |> List.to_tuple(),
          sun_position_m: c["sun_m_bits"] |> Enum.map(&hex_float/1) |> List.to_tuple()
        }

        assert {:ok, %SeasonGeometry{} = sph} = EclipseSeason.season_geometry(sample, spherical_opts)
        assert float_hex(sph.beta_rad) == c["beta_bits"], "spherical beta mismatch on #{c["name"]}"
        assert float_hex(sph.penumbra_function_rad) == c["spherical"]["penumbra_bits"]
        assert float_hex(sph.umbra_function_rad) == c["spherical"]["umbra_bits"]

        assert {:ok, %SeasonGeometry{} = obl} = EclipseSeason.season_geometry(sample, wgs84_opts)
        assert float_hex(obl.beta_rad) == c["beta_bits"], "wgs84 beta mismatch on #{c["name"]}"
        assert float_hex(obl.penumbra_function_rad) == c["wgs84"]["penumbra_bits"]
        assert float_hex(obl.umbra_function_rad) == c["wgs84"]["umbra_bits"]
      end
    end
  end

  describe "turn limits and yaw_rate_beta_limit_rad" do
    test "computes yaw_rate_beta_limit_rad bit-for-bit and returns GnssTurnLimits for every law family" do
      g = @golden_path |> File.read!() |> Jason.decode!()
      deg = :math.pi() / 180.0

      assert {:ok, limit} = EclipseSeason.yaw_rate_beta_limit_rad(0.00836 * deg, 0.11 * deg)
      assert float_hex(limit) == g["yaw_rate_beta_limit_rad"]

      {:ok, iif} = GnssAttitudeLaw.for_block(:gps_iif)

      assert {:ok,
              %GnssTurnLimits{
                noon: %TurnLimit{mode: :noon_turn, limit: {:yaw_rate, _}},
                midnight: %TurnLimit{mode: :shadow, limit: {:fixed, _}},
                low_beta: nil
              }} = EclipseSeason.gnss_turn_limits(iif)

      {:ok, iir} = GnssAttitudeLaw.for_block(:gps_iir)

      assert {:ok,
              %GnssTurnLimits{
                noon: %TurnLimit{mode: :noon_turn, limit: {:yaw_rate, _}},
                midnight: %TurnLimit{mode: :midnight_turn, limit: {:yaw_rate, _}},
                low_beta: nil
              }} = EclipseSeason.gnss_turn_limits(iir)

      {:ok, bd2} = GnssAttitudeLaw.for_block(:beidou2_meo)

      assert {:ok,
              %GnssTurnLimits{
                noon: nil,
                midnight: nil,
                low_beta: %TurnLimit{mode: :orbit_normal, limit: {:hysteresis, %{enter_rad: _, exit_rad: _}}}
              }} = EclipseSeason.gnss_turn_limits(bd2)

      assert {:ok, %GnssTurnLimits{noon: nil, midnight: nil, low_beta: nil}} =
               EclipseSeason.gnss_turn_limits(:orbit_normal)
    end
  end

  describe "eclipse_seasons, gnss_turn_seasons, and constellation batching" do
    test "matches core goldens bit-for-bit and serial matches parallel" do
      g = @golden_path |> File.read!() |> Jason.decode!()
      start_s = hex_float(g["start_s"])
      end_s = hex_float(g["end_s"])
      deg = :math.pi() / 180.0

      orbit0 = build_gps_orbit(start_s, 0.0)
      orbit1 = build_gps_orbit(start_s, 60.0)
      traj0 = OrbitAttitudeTrajectory.from_eckstein_hechler(orbit0)
      traj1 = OrbitAttitudeTrajectory.from_eckstein_hechler(orbit1)

      assert {:ok, seasons} = EclipseSeason.eclipse_seasons(traj0, start_s, end_s, earth: :spherical)
      assert length(seasons) == g["penumbra_season_count"]
      first = hd(seasons)
      assert %Season{} = first
      assert encode_span(first.span) == g["first_penumbra_span"]
      assert SeasonSpan.duration_s(first.span) == first.span.exit_s - first.span.entry_s
      assert length(first.passes) == g["first_penumbra_pass_count"]
      assert encode_pass(hd(first.passes)) == g["first_penumbra_first_pass"]
      assert encode_pass(Season.longest_pass(first)) == g["first_penumbra_longest_pass"]

      assert {:ok, umbra} =
               EclipseSeason.eclipse_seasons(traj0, start_s, end_s,
                 limit: :umbra,
                 earth: :spherical,
                 shadow_passes: false
               )

      assert Enum.map(umbra, &encode_span(&1.span)) == g["umbra_spans"]
      assert Season.longest_pass(hd(umbra)) == nil

      assert {:ok, beta_seasons} =
               EclipseSeason.eclipse_seasons(traj0, start_s, end_s,
                 limit: {:beta, 10.0 * deg},
                 earth: :spherical,
                 shadow_passes: false
               )

      assert Enum.map(beta_seasons, &encode_span(&1.span)) == g["beta_10deg_spans"]

      {:ok, law_iif} = GnssAttitudeLaw.for_block(:gps_iif)
      {:ok, law_iii} = GnssAttitudeLaw.for_block(:gps_iii)
      {:ok, law_bd2} = GnssAttitudeLaw.for_block(:beidou2_meo)

      assert {:ok, %GnssTurnSeasons{} = turns_iif} =
               EclipseSeason.gnss_turn_seasons(law_iif, traj0, start_s, end_s)

      assert Enum.map(turns_iif.noon, &encode_span(&1.span)) == g["turns_iif"]["noon"]
      assert Enum.map(turns_iif.midnight, &encode_span(&1.span)) == g["turns_iif"]["midnight"]

      assert {:ok, %GnssTurnSeasons{} = turns_bd2} =
               EclipseSeason.gnss_turn_seasons(law_bd2, traj0, start_s, end_s)

      assert Enum.map(turns_bd2.low_beta, &encode_span(&1.span)) == g["turns_bd2_low_beta"]

      entries = [{law_iif, traj0}, {law_iii, traj1}]

      assert {:ok, serial} =
               EclipseSeason.constellation_seasons_serial(entries, start_s, end_s,
                 earth: :spherical,
                 shadow_passes: false
               )

      assert {:ok, parallel} =
               EclipseSeason.constellation_seasons_parallel(entries, start_s, end_s,
                 earth: :spherical,
                 shadow_passes: false
               )

      assert serial == parallel

      encoded_batch =
        Enum.map(serial, fn {:ok, %SatelliteSeasons{} = sat} ->
          %{
            "eclipse_spans" => Enum.map(sat.eclipse, &encode_span(&1.span)),
            "noon_spans" => Enum.map(sat.turns.noon, &encode_span(&1.span)),
            "midnight_spans" => Enum.map(sat.turns.midnight, &encode_span(&1.span))
          }
        end)

      assert encoded_batch == g["constellation_batch"]

      # A satellite without a law has its eclipse seasons and no turns.
      for search <- [&EclipseSeason.constellation_seasons_serial/3, &EclipseSeason.constellation_seasons_parallel/3],
          entry <- [{nil, traj0}, %{trajectory: traj0}, %{law: nil, trajectory: traj0}] do
        {:ok, [{:ok, with_law}]} = search.([{law_iif, traj0}], start_s, end_s)
        assert {:ok, [{:ok, %SatelliteSeasons{} = without_law}]} = search.([entry], start_s, end_s)
        assert without_law.eclipse == with_law.eclipse
        assert without_law.turns == %GnssTurnSeasons{noon: [], midnight: [], low_beta: []}
      end
    end

    test "longest_pass breaks equal duration ties by selecting the last pass" do
      span = %SeasonSpan{
        entry_s: 0.0,
        exit_s: 2000.0,
        entry_in_window: true,
        exit_in_window: true,
        entry_beta_rad: 0.1,
        exit_beta_rad: -0.1,
        min_abs_beta_rad: 0.0,
        min_abs_beta_epoch_s: 1000.0
      }

      pass_first = %ShadowPass{
        penumbra_entry_s: 0.0,
        penumbra_exit_s: 100.0,
        umbra_entry_s: 20.0,
        umbra_exit_s: 80.0,
        deepest_s: 50.0,
        beta_rad: 0.01,
        duration_s: 100.0,
        umbra_duration_s: 60.0
      }

      pass_second = %ShadowPass{
        penumbra_entry_s: 1000.0,
        penumbra_exit_s: 1100.0,
        umbra_entry_s: 1020.0,
        umbra_exit_s: 1080.0,
        deepest_s: 1050.0,
        beta_rad: -0.01,
        duration_s: 100.0,
        umbra_duration_s: 60.0
      }

      season = %Season{span: span, passes: [pass_first, pass_second]}
      assert Season.longest_pass(season) == pass_second

      neg_zero = -0.0
      pos_zero = 0.0
      p_pos = %{pass_first | duration_s: pos_zero, deepest_s: 10.0}
      p_neg = %{pass_second | duration_s: neg_zero, deepest_s: 20.0}
      assert Season.longest_pass(%Season{span: span, passes: [p_pos, p_neg]}).deepest_s == 10.0
      assert Season.longest_pass(%Season{span: span, passes: [p_neg, p_pos]}).deepest_s == 10.0
      p_pos_later = %{p_pos | deepest_s: 30.0}
      assert Season.longest_pass(%Season{span: span, passes: [p_pos, p_pos_later]}).deepest_s == 30.0
    end
  end

  describe "the window of a constellation" do
    test "that ends before it starts is an error of the whole call" do
      traj = OrbitAttitudeTrajectory.from_eckstein_hechler(build_gps_orbit(0.0, 0.0))
      {:ok, law} = GnssAttitudeLaw.for_block(:gps_iif)

      assert {:error, %SeasonError{kind: :invalid_input, detail: %{field: "end_s", reason: "before start_s"}}} =
               error = EclipseSeason.eclipse_seasons(traj, 86_400.0, 0.0)

      for search <- [
            &EclipseSeason.constellation_seasons_serial/3,
            &EclipseSeason.constellation_seasons_parallel/3
          ] do
        for entries <- [[], [{law, traj}], [{law, traj}, {law, traj}]] do
          assert search.(entries, 86_400.0, 0.0) == error
        end

        assert {:ok, []} = search.([], 0.0, 0.0)
        assert {:ok, [{:ok, %SatelliteSeasons{}}]} = search.([{law, traj}], 0.0, 0.0)
      end
    end
  end

  describe "typed errors" do
    test "returns structured SeasonError variants" do
      assert {:error, %SeasonError{kind: :invalid_input, detail: %{field: "yaw_rate_rad_s"}}} =
               EclipseSeason.yaw_rate_beta_limit_rad(1.0e-4, 0.0)

      bad_law = GnssAttitudeLaw.gps_iir(0.0)

      assert {:error, %SeasonError{kind: :law, detail: %{error: %GnssAttitudeError{}}}} =
               EclipseSeason.gnss_turn_limits(bad_law)

      zero_sample = %AttitudeSample{
        position_m: {0.0, 0.0, 0.0},
        velocity_m_s: {0.0, 7500.0, 0.0},
        sun_position_m: {1.496e11, 0.0, 0.0}
      }

      assert {:error, %SeasonError{kind: :degenerate_geometry}} =
               EclipseSeason.season_geometry(zero_sample)

      hyperbolic = %AttitudeSample{
        position_m: {7.0e6, 0.0, 0.0},
        velocity_m_s: {0.0, 20_000.0, 0.0},
        sun_position_m: {1.496e11, 0.0, 0.0}
      }

      assert {:error, %SeasonError{kind: :open_orbit}} =
               EclipseSeason.season_geometry(hyperbolic)

      inside_earth = %AttitudeSample{
        position_m: {1.0e6, 0.0, 0.0},
        velocity_m_s: {0.0, 19_965.0, 0.0},
        sun_position_m: {1.496e11, 0.0, 0.0}
      }

      assert {:error, %SeasonError{kind: :shadow}} =
               EclipseSeason.season_geometry(inside_earth)
    end
  end
end

defmodule Sidereon.AtmosphereTest do
  use ExUnit.Case, async: true

  import Bitwise, only: [bsl: 2]

  alias Sidereon.Atmosphere
  alias Sidereon.SpaceWeather
  alias Sidereon.SpaceWeather.ApHistory
  alias Sidereon.Test.CoreGolden

  @drag_arc_csv Path.expand("fixtures/space_weather/drag_arc.csv", __DIR__)

  # The call with the indices of a moderate day where a test states none.
  defp density(position, datetime, opts \\ []),
    do: Atmosphere.density(position, datetime, Keyword.merge([f107: 150.0, f107a: 150.0, ap: 4.0], opts))

  test "the space weather indices are required" do
    position = %{latitude: 0.0, longitude: 0.0, altitude_km: 400.0}
    datetime = ~U[2024-06-20 12:00:00Z]
    moderate = Atmosphere.moderate_indices()
    assert Enum.sort(moderate) == [ap: 4.0, f107: 150.0, f107a: 150.0]
    assert {:ok, _result} = Atmosphere.density(position, datetime, moderate)

    for key <- [:f107, :f107a, :ap], history <- [[], [ap_array: List.duplicate(4.0, 7)]] do
      missing = {:error, {:missing_field, key}}
      assert Atmosphere.density(position, datetime, Keyword.delete(moderate, key) ++ history) == missing
      assert Atmosphere.density(position, datetime, Keyword.put(moderate, key, nil) ++ history) == missing
    end

    assert Atmosphere.density(position, datetime, []) == {:error, {:missing_field, :f107}}
  end

  describe "density/3" do
    test "returns density and temperature at ISS altitude" do
      position = %{latitude: 0.0, longitude: 0.0, altitude_km: 400.0}
      datetime = ~U[2024-06-20 12:00:00Z]

      {:ok, result} = density(position, datetime)

      assert is_float(result.density)
      assert is_float(result.temperature)

      # ISS altitude density should be in the range ~1e-13 to ~1e-10 kg/m^3
      assert result.density > 1.0e-14,
             "density too low: #{:erlang.float_to_binary(result.density, decimals: 3)}"

      assert result.density < 1.0e-9,
             "density too high: #{:erlang.float_to_binary(result.density, decimals: 3)}"

      # Temperature at 400 km should be between 500 K and 2000 K
      assert result.temperature > 500.0
      assert result.temperature < 2000.0
    end

    test "sea level density is approximately 1.225 kg/m^3" do
      position = %{latitude: 45.0, longitude: 0.0, altitude_km: 0.0}
      datetime = ~U[2024-06-20 12:00:00Z]

      {:ok, result} = density(position, datetime)

      assert_in_delta result.density, 1.225, 0.4
      assert_in_delta result.temperature, 288.15, 10.0
    end

    test "density decreases with altitude" do
      datetime = ~U[2024-06-20 12:00:00Z]

      {:ok, r0} =
        density(%{latitude: 0.0, longitude: 0.0, altitude_km: 0.0}, datetime)

      {:ok, r200} =
        density(
          %{latitude: 0.0, longitude: 0.0, altitude_km: 200.0},
          datetime
        )

      {:ok, r400} =
        density(
          %{latitude: 0.0, longitude: 0.0, altitude_km: 400.0},
          datetime
        )

      {:ok, r800} =
        density(
          %{latitude: 0.0, longitude: 0.0, altitude_km: 800.0},
          datetime
        )

      assert r0.density > r200.density
      assert r200.density > r400.density
      assert r400.density > r800.density
    end

    test "higher solar activity increases thermospheric density" do
      position = %{latitude: 0.0, longitude: 0.0, altitude_km: 400.0}
      datetime = ~U[2024-06-20 12:00:00Z]

      {:ok, low} = density(position, datetime, f107: 70.0, f107a: 70.0)
      {:ok, high} = density(position, datetime, f107: 250.0, f107a: 250.0)

      assert high.density > low.density
    end

    test "accepts tuple datetime format" do
      position = %{latitude: 0.0, longitude: 0.0, altitude_km: 400.0}
      datetime = {{2024, 6, 20}, {12, 0, 0}}

      {:ok, result} = density(position, datetime)

      assert is_float(result.density)
      assert result.density > 0.0
    end

    test "works with custom geomagnetic index" do
      position = %{latitude: 0.0, longitude: 0.0, altitude_km: 400.0}
      datetime = ~U[2024-06-20 12:00:00Z]

      {:ok, quiet} = density(position, datetime, ap: 4.0)
      {:ok, storm} = density(position, datetime, ap: 100.0)

      # Geomagnetic storms increase thermospheric density
      assert storm.density > quiet.density
    end

    test "returns tagged errors for malformed position fields" do
      datetime = ~U[2024-06-20 12:00:00Z]

      assert {:error, {:missing_field, :altitude_km}} =
               density(%{latitude: 0.0, longitude: 0.0}, datetime)

      assert {:error, {:invalid_field, :latitude, "0"}} =
               density(
                 %{latitude: "0", longitude: 0.0, altitude_km: 400.0},
                 datetime
               )
    end

    test "returns tagged errors for malformed options and datetime" do
      position = %{latitude: 0.0, longitude: 0.0, altitude_km: 400.0}

      assert {:error, {:invalid_option, :f107}} =
               density(position, ~U[2024-06-20 12:00:00Z], f107: "high")

      assert {:error, {:invalid_datetime, {{2024, 2, 30}, {12, 0, 0}}}} =
               density(position, {{2024, 2, 30}, {12, 0, 0}})
    end

    test "rejects out-of-domain altitude" do
      datetime = ~U[2024-06-20 12:00:00Z]

      assert {:error, {:invalid_field, :altitude_km, -10.0}} =
               density(
                 %{latitude: 0.0, longitude: 0.0, altitude_km: -10.0},
                 datetime
               )

      assert {:error, {:invalid_field, :altitude_km, 5000.0}} =
               density(
                 %{latitude: 0.0, longitude: 0.0, altitude_km: 5000.0},
                 datetime
               )
    end

    test "accepts altitude domain boundaries" do
      datetime = ~U[2024-06-20 12:00:00Z]

      assert {:ok, _} =
               density(
                 %{latitude: 0.0, longitude: 0.0, altitude_km: 0.0},
                 datetime
               )

      assert {:ok, _} =
               density(
                 %{latitude: 0.0, longitude: 0.0, altitude_km: 1000.0},
                 datetime
               )
    end

    test "rejects negative solar and geomagnetic indices" do
      position = %{latitude: 0.0, longitude: 0.0, altitude_km: 400.0}
      datetime = ~U[2024-06-20 12:00:00Z]

      assert {:error, {:invalid_option, :f107}} =
               density(position, datetime, f107: -1.0)

      assert {:error, {:invalid_option, :ap}} =
               density(position, datetime, ap: -5.0)
    end

    test "rejects out-of-domain latitude and accepts pole and leap-year day-of-year boundaries" do
      datetime = ~U[2024-06-20 12:00:00Z]

      assert {:error, {:nif_error, :out_of_domain}} =
               density(
                 %{latitude: 90.1, longitude: 0.0, altitude_km: 400.0},
                 datetime
               )

      assert {:error, {:nif_error, :out_of_domain}} =
               density(
                 %{latitude: -90.1, longitude: 0.0, altitude_km: 400.0},
                 datetime
               )

      assert {:ok, %{density: d_north, temperature: t_north}} =
               density(
                 %{latitude: 90.0, longitude: 0.0, altitude_km: 400.0},
                 ~U[2024-01-01 00:00:00Z]
               )

      assert {:ok, %{density: d_south, temperature: t_south}} =
               density(
                 %{latitude: -90.0, longitude: 0.0, altitude_km: 400.0},
                 ~U[2024-12-31 23:59:59Z]
               )

      assert d_north > 0.0 and t_north > 0.0
      assert d_south > 0.0 and t_south > 0.0
    end
  end

  describe "density/3 with 3-hour geomagnetic Ap history (:ap_array)" do
    setup do
      {:ok, golden: CoreGolden.load("atmosphere_ap_history_47.json")}
    end

    defp assert_result_bits(result, expected) do
      assert CoreGolden.bits(result.density) === CoreGolden.bits(expected["density"])
      assert CoreGolden.bits(result.temperature) === CoreGolden.bits(expected["temperature"])
    end

    test "omitting :ap_array or passing nil keeps exact daily-Ap bits", %{golden: g} do
      pos = %{latitude: 28.5, longitude: -80.6, altitude_km: 400.0}
      dt = ~U[2024-06-20 12:00:00Z]

      assert {:ok, default_res} = density(pos, dt)
      assert {:ok, nil_res} = density(pos, dt, ap_array: nil)

      assert_result_bits(default_res, g["daily_default"])
      assert_result_bits(nil_res, g["daily_default"])
    end

    test "matches core gtd7d bit-for-bit for quiet and storm histories", %{golden: g} do
      pos = %{latitude: 28.5, longitude: -80.6, altitude_km: 400.0}
      dt = ~U[2024-06-20 12:00:00Z]

      quiet_ap = CoreGolden.f(g["quiet_history"]["ap_array"])
      storm_ap = CoreGolden.f(g["storm_history"]["ap_array"])

      assert {:ok, quiet} = density(pos, dt, ap_array: quiet_ap)
      assert {:ok, storm} = density(pos, dt, ap_array: storm_ap)

      assert_result_bits(quiet, g["quiet_history"]["result"])
      assert_result_bits(storm, g["storm_history"]["result"])
      assert storm.density > quiet.density
    end

    test "3-hour history differing from daily Ap matches core gtd7d bit-for-bit and differs from daily mode",
         %{golden: g} do
      pos = %{latitude: 28.5, longitude: -80.6, altitude_km: 400.0}
      dt = ~U[2024-06-20 12:00:00Z]
      history_ap = CoreGolden.f(g["differs_from_daily"]["ap_array"])

      assert {:ok, daily} = density(pos, dt, ap: 4.0)
      assert {:ok, history} = density(pos, dt, ap: 4.0, ap_array: history_ap)

      assert_result_bits(daily, g["daily_default"])
      assert_result_bits(history, g["differs_from_daily"]["result"])
      assert history.density != daily.density
      assert history.temperature != daily.temperature
    end

    test "high-altitude non-zero longitude fractional-second evaluation matches core gtd7d bit-for-bit",
         %{golden: g} do
      pos = %{latitude: -33.8688, longitude: 151.2093, altitude_km: 600.0}
      dt = ~U[2024-06-20 07:15:30.500000Z]
      hi_ap = CoreGolden.f(g["high_altitude_anomalous_oxygen"]["ap_array"])

      assert {:ok, res} =
               density(pos, dt,
                 f107: 180.0,
                 f107a: 165.0,
                 ap: 12.0,
                 ap_array: hi_ap
               )

      assert_result_bits(res, g["high_altitude_anomalous_oxygen"]["result"])

      # Non-UTC DateTime representing the same instant produces identical bits.
      shifted = %{DateTime.add(dt, 7200, :second) | utc_offset: 7200, zone_abbr: "+02", time_zone: "Etc/GMT-2"}

      assert {:ok, shifted_res} =
               density(pos, shifted,
                 f107: 180.0,
                 f107a: 165.0,
                 ap: 12.0,
                 ap_array: hi_ap
               )

      assert_result_bits(shifted_res, g["high_altitude_anomalous_oxygen"]["result"])
    end

    test "accepts all-zero and integer Ap history values bit-for-bit", %{golden: g} do
      pos = %{latitude: 0.0, longitude: 0.0, altitude_km: 400.0}
      dt = ~U[2024-06-20 12:00:00Z]

      assert {:ok, zero_floats} =
               density(pos, dt, ap_array: [0.0, 0.0, 0.0, 0.0, 0.0, 0.0, 0.0])

      assert {:ok, zero_ints} = density(pos, dt, ap_array: [0, 0, 0, 0, 0, 0, 0])

      assert_result_bits(zero_floats, g["zero_history"]["result"])
      assert_result_bits(zero_ints, g["zero_history"]["result"])
    end

    test "feeds SpaceWeather.ap_array_at/2 and ap_history_at_with_policy/3 directly into density/3 bit-for-bit",
         %{golden: g} do
      tbl = g["space_weather_table"]
      assert {:ok, table} = SpaceWeather.load(@drag_arc_csv)
      epoch = CoreGolden.f(tbl["epoch_j2000_s"])

      assert {:ok, sw} = SpaceWeather.space_weather_at(table, epoch)
      assert {:ok, ap_array} = SpaceWeather.ap_array_at(table, epoch)
      assert {:ok, history} = SpaceWeather.ap_history_at_with_policy(table, epoch, %SpaceWeather.Policy{})

      assert CoreGolden.bits(sw.f107) === CoreGolden.bits(tbl["f107"])
      assert CoreGolden.bits(sw.f107a) === CoreGolden.bits(tbl["f107a"])
      assert CoreGolden.bits(sw.ap) === CoreGolden.bits(tbl["ap"])

      assert Enum.map(ap_array, &CoreGolden.bits/1) ===
               Enum.map(tbl["ap_array"], &CoreGolden.bits/1)

      pos = %{latitude: 51.5, longitude: -0.1, altitude_km: 450.0}
      dt = ~U[2000-01-03 12:00:00Z]

      assert {:ok, daily} =
               density(pos, dt, f107: sw.f107, f107a: sw.f107a, ap: sw.ap)

      assert {:ok, from_list} =
               density(pos, dt, f107: sw.f107, f107a: sw.f107a, ap_array: ap_array)

      assert {:ok, from_struct} =
               density(pos, dt, f107: sw.f107, f107a: sw.f107a, ap_array: history)

      assert {:ok, from_with_ap} =
               density(pos, dt, f107: sw.f107, f107a: sw.f107a, ap: sw.ap, ap_array: ap_array)

      assert_result_bits(daily, tbl["daily"])
      assert_result_bits(from_list, tbl["history"])
      assert_result_bits(from_struct, tbl["history"])
      assert_result_bits(from_with_ap, tbl["history"])
      assert from_list.density != daily.density
    end

    test "rejects wrong length, non-finite, negative, and malformed :ap_array values" do
      pos = %{latitude: 28.5, longitude: -80.6, altitude_km: 400.0}
      dt = ~U[2024-06-20 12:00:00Z]
      huge = bsl(1, 2000)

      bad_arrays = [
        [],
        [4.0, 4.0, 4.0, 4.0, 4.0, 4.0],
        [4.0, 4.0, 4.0, 4.0, 4.0, 4.0, 4.0, 4.0],
        [4.0, :nan, 4.0, 4.0, 4.0, 4.0, 4.0],
        [4.0, 4.0, :infinity, 4.0, 4.0, 4.0, 4.0],
        [4.0, 4.0, 4.0, :neg_infinity, 4.0, 4.0, 4.0],
        [4.0, 4.0, 4.0, 4.0, huge, 4.0, 4.0],
        [-1.0, 4.0, 4.0, 4.0, 4.0, 4.0, 4.0],
        [4.0, -0.1, 4.0, 4.0, 4.0, 4.0, 4.0],
        [4.0, 4.0, 4.0, 4.0, 4.0, 4.0, -0.001],
        [4.0, "4.0", 4.0, 4.0, 4.0, 4.0, 4.0],
        [4.0, nil, 4.0, 4.0, 4.0, 4.0, 4.0],
        [4.0, 4.0, 4.0, 4.0, 4.0, 4.0 | 4.0],
        {4.0, 4.0, 4.0, 4.0, 4.0, 4.0, 4.0},
        %{ap: [4.0, 4.0, 4.0, 4.0, 4.0, 4.0, 4.0]},
        4.0,
        "quiet",
        %ApHistory{ap: [4.0, 4.0, 4.0], class: :observed, ap_defaulted: false, bins_from_daily_ap: 0},
        %ApHistory{
          ap: [4.0, :nan, 4.0, 4.0, 4.0, 4.0, 4.0],
          class: :observed,
          ap_defaulted: false,
          bins_from_daily_ap: 0
        },
        %ApHistory{
          ap: [4.0, -2.0, 4.0, 4.0, 4.0, 4.0, 4.0],
          class: :observed,
          ap_defaulted: false,
          bins_from_daily_ap: 0
        }
      ]

      for bad <- bad_arrays do
        assert {:error, {:invalid_option, :ap_array}} =
                 density(pos, dt, ap_array: bad),
               "expected invalid_option for #{inspect(bad)}"
      end

      valid_ap = [4.0, 4.0, 4.0, 4.0, 4.0, 4.0, 4.0]

      assert {:error, {:invalid_option, :ap}} =
               density(pos, dt, ap: -1.0, ap_array: valid_ap)

      assert {:error, {:invalid_option, :f107}} =
               density(pos, dt, f107: :nan, ap_array: valid_ap)

      assert {:error, {:invalid_option, :f107a}} =
               density(pos, dt, f107a: huge, ap_array: valid_ap)

      assert {:error, {:nif_error, :out_of_domain}} =
               density(%{latitude: 90.1, longitude: 0.0, altitude_km: 400.0}, dt, ap_array: valid_ap)
    end

    test "native atmosphere_density_with_ap_array rejects wrong length and negative values" do
      assert {:error, :invalid_input} =
               Sidereon.NIF.atmosphere_density_with_ap_array(
                 0.0,
                 0.0,
                 400.0,
                 2024,
                 172,
                 43_200.0,
                 150.0,
                 150.0,
                 4.0,
                 [4.0, 4.0, 4.0]
               )

      assert {:error, :out_of_domain} =
               Sidereon.NIF.atmosphere_density_with_ap_array(
                 0.0,
                 0.0,
                 400.0,
                 2024,
                 172,
                 43_200.0,
                 150.0,
                 150.0,
                 4.0,
                 [4.0, -1.0, 4.0, 4.0, 4.0, 4.0, 4.0]
               )
    end
  end

  describe "nrlmsise00/3" do
    @place %{latitude: 45.0, longitude: 30.0, altitude_km: 400.0}
    @noon ~U[2024-06-20 12:00:00Z]
    @indices [f107: 180.0, f107a: 160.0, ap: 15.0]

    test "gives every species and both temperatures of the same evaluation" do
      {:ok, total} = Atmosphere.density(@place, @noon, @indices)
      assert {:ok, all} = Atmosphere.nrlmsise00(@place, @noon, @indices)
      assert all.density === total.density
      assert all.temperature === total.temperature
      assert all.exospheric_temperature > all.temperature

      # The mass of the species in atomic mass units is the total density.
      masses = [
        helium: 4.0,
        atomic_oxygen: 16.0,
        molecular_nitrogen: 28.0,
        molecular_oxygen: 32.0,
        argon: 40.0,
        hydrogen: 1.0,
        atomic_nitrogen: 14.0,
        anomalous_oxygen: 16.0
      ]

      sum = for({species, mass} <- masses, do: mass * all[species]) |> Enum.sum()
      assert_in_delta 1.66e-27 * sum / all.density, 1.0, 1.0e-3

      assert {:ok, without} = Atmosphere.nrlmsise00(@place, @noon, [anomalous_oxygen: false] ++ @indices)
      assert without.density < all.density
      assert without.anomalous_oxygen === all.anomalous_oxygen
    end

    test "takes the solar time, the switches and an Ap history" do
      evaluate = &Atmosphere.nrlmsise00(@place, @noon, &1 ++ @indices)
      {:ok, solar_time} = Atmosphere.local_solar_time(43_200, 30.0)
      assert solar_time == 14.0
      assert evaluate.(local_solar_time_h: solar_time) === evaluate.([])
      refute evaluate.(local_solar_time_h: 2.0) === evaluate.([])

      switches = Atmosphere.default_switches()
      assert length(switches) == 24
      assert evaluate.(switches: switches) === evaluate.([])
      refute evaluate.(switches: List.replace_at(switches, 9, 0)) === evaluate.([])

      history = [15.0, 40.0, 30.0, 20.0, 10.0, 9.5, 4.0]
      with_history = List.replace_at(switches, 9, -1)
      {:ok, total} = Atmosphere.density(@place, @noon, [ap_array: history] ++ @indices)
      assert {:ok, all} = evaluate.(ap_array: history)
      assert all.density === total.density
      assert evaluate.(ap_array: history, switches: with_history) === {:ok, all}

      assert evaluate.(switches: with_history) === {:error, {:option_requires, :switches, :ap_array}}

      assert evaluate.(ap_array: history, switches: switches) ===
               {:error, {:incompatible_options, [:switches, :ap_array]}}

      for {key, value} <- [
            switches: [1],
            switches: List.replace_at(switches, 3, 1.0),
            local_solar_time_h: "noon",
            anomalous_oxygen: 1,
            other: 1
          ] do
        assert evaluate.([{key, value}]) === {:error, {:invalid_option, key}}
      end

      assert Atmosphere.density(@place, @noon, [switches: switches] ++ @indices) ===
               {:error, {:invalid_option, :switches}}

      assert Atmosphere.local_solar_time(nil, 0.0) === {:error, {:invalid_field, :seconds_of_day, nil}}
    end
  end
end

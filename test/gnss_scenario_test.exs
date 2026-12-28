defmodule Sidereon.GNSSScenarioTest do
  use ExUnit.Case, async: true

  alias Sidereon.GNSS.EphemerisSource.Function
  alias Sidereon.GNSS.Ionosphere
  alias Sidereon.GNSS.RINEX.Observations
  alias Sidereon.GNSS.Scenario
  alias Sidereon.GNSS.SP3

  # The committed scenario `scenario/0` normalizes to, in the core's own form.
  @scenario_path Path.join(__DIR__, "fixtures/scenario/g01_two_epochs.json")
  @expected_path Path.join(__DIR__, "fixtures/scenario/g01_two_epochs_expected.json")

  describe "deterministic scenario simulator parity" do
    test "returns identical bytes and core-pinned arrays for the same seed" do
      assert {:ok, bytes1, fingerprint1} = Scenario.simulate_bytes(scenario())
      assert {:ok, bytes2, fingerprint2} = Scenario.simulate_bytes(scenario())

      assert bytes1 == bytes2
      assert fingerprint1 == fingerprint2
      assert fingerprint1 == String.to_integer(expected_simulation()["determinism_fingerprint"])

      decoded = Jason.decode!(bytes1)
      observations = decoded["observations"]
      truth = decoded["truth_terms"]
      receiver = decoded["receiver_truth"]

      assert decoded["schema_version"] == 1
      assert decoded["engine_version"] == expected_simulation()["engine_version"]
      assert observations["epoch_offsets"] == [0, 1, 2]
      assert observations["epoch_index"] == [0, 1]

      # The observations are the core's own simulation of the same scenario,
      # written by test/generators/core_goldens.
      expected = expected_simulation()
      assert observations == expected["observations"]
      assert truth == expected["truth_terms"]
      assert receiver == expected["receiver_truth"]

      assert_close_list(truth["geometric_range_m"], observations["pseudorange_m"], 0.0)
      assert_close_list(truth["doppler_satellite_motion_hz"], observations["doppler_hz"], 0.0)

      assert Enum.map(receiver, & &1["position_ecef_m"]) == [
               [6_378_137.0, 0.0, 0.0],
               [6_378_137.0, 0.0, 0.0]
             ]
    end

    test "returns decoded observable and truth arrays" do
      assert {:ok, result} = Scenario.simulate(scenario())

      assert {:ok, again} = Scenario.simulate(scenario())
      assert result.determinism_fingerprint == again.determinism_fingerprint
      assert result.observations.satellite_id == [%{prn: 1, system: "Gps"}, %{prn: 1, system: "Gps"}]
      assert_close_list(result.truth_terms.thermal_noise_m, [0.0, 0.0], 0.0)
    end

    test "accepts string-keyed scenario maps" do
      string_keyed = scenario() |> Jason.encode!() |> Jason.decode!()

      assert {:ok, atom_bytes, atom_fp} = Scenario.simulate_bytes(scenario())
      assert {:ok, bytes, ^atom_fp} = Scenario.simulate_bytes(string_keyed)
      assert bytes == atom_bytes
      decoded = Jason.decode!(bytes)

      assert decoded["observations"] == expected_simulation()["observations"]
    end

    test "accepts schema string kinds for external product maps" do
      scenario = %{
        scenario()
        | constellation: %{
            kind: :external_products,
            source: %{kind: "sp3", product_id: "fixture", content_digest: "sha256:fixture"},
            satellites: ["G01"]
          }
      }

      assert {:error, :external_source_required} = Scenario.simulate_bytes(scenario)
    end
  end

  test "the map form and the committed core scenario simulate to the same bytes" do
    text = File.read!(@scenario_path)
    assert {:ok, text_bytes, text_fp} = Scenario.simulate_bytes(text)
    assert {:ok, map_bytes, ^text_fp} = Scenario.simulate_bytes(scenario())
    assert map_bytes == text_bytes
  end

  describe "the fields of a scenario" do
    test "are required, known and of their kind" do
      base = scenario()
      put = fn path, value -> put_in(base, path, value) end
      satellite = [:constellation, :satellites, Access.at(0)]

      for {broken, reason} <- [
            {Map.delete(base, :epochs), {:missing_field, :epochs}},
            {Map.put(base, :epoch, 1), {:invalid_field, :epoch}},
            {put.([:epochs, :count], 1.5), {:invalid_field, :count}},
            {put.([:epochs, :cadence_s], "30"), {:invalid_field, :cadence_s}},
            {put.([:receiver], %{kind: :moving}), {:invalid_field, :kind}},
            {put.([:receiver], %{position: %{}}), {:missing_field, :kind}},
            {put.([:receiver, :position, :lat_rad], 0.0), {:invalid_field, :lat_deg}},
            {put.([:receiver, :position], %{lon_deg: 1.0}), {:missing_field, :lat_deg}},
            {put.([:constellation, :satellites], []), {:invalid_field, :satellites}},
            {put.(satellite ++ [:satellite_id], "G1x"), {:invalid_field, :satellite_id}},
            {put.(satellite ++ [:satellite_id], "X01"), {:invalid_field, :system}},
            {put.(satellite ++ [:satellite_id], "G300"), {:invalid_field, :prn}},
            {put.(satellite ++ [:raan], 1.0), {:invalid_field, :raan}},
            {%{base | signals: [%{system: :gps, code_observable: "C1W"}]}, {:missing_field, :phase_observable}},
            {%{base | signals: [%{system: :glonass}]}, {:missing_field, :code_observable}},
            {put.([:error_budget, :receiver_clock], %{bias_s: 1.0e-6}), {:missing_field, :enabled}},
            {put.([:error_budget, :receiver_clock], %{enabled: 1}), {:invalid_field, :enabled}},
            {put.([:error_budget, :troposphere], %{kind: :saastamoinen}), {:invalid_field, :kind}},
            {put.([:error_budget, :troposphere], %{kind: :saastamoinen_niell, pressure_hpa: 1013.25}),
             {:missing_field, :temperature_k}},
            {put.([:error_budget, :ionosphere], %{kind: :klobuchar, alpha: [1.0], beta: []}), {:invalid_field, :alpha}}
          ] do
        assert Scenario.simulate_bytes(broken) == {:error, reason}
        assert Scenario.validate(broken) == {:error, reason}
      end

      assert Scenario.simulate_bytes(:none) == {:error, {:invalid_input, :scenario}}
      assert {:error, {:json, _message}} = Scenario.validate("{}")
      assert {:error, {:invalid_input, "epochs.count", _reason}} = Scenario.validate(put.([:epochs, :count], 0))
    end

    test "may be a keyword list, in radians and with a troposphere" do
      base = scenario()
      assert Scenario.validate(base) == :ok
      assert Scenario.simulate_bytes(Map.to_list(base)) == Scenario.simulate_bytes(base)

      weather = %{kind: :saastamoinen_niell, pressure_hpa: 1013.25, temperature_k: 288.15, relative_humidity: 0.5}
      assert {:ok, result} = Scenario.simulate(put_in(base, [:error_budget, :troposphere], weather))
      assert result.observations != elem(Scenario.simulate(base), 1).observations
    end

    test "are read from a text to the nearest number" do
      for semi_major_axis <- [26_560_000.000000004, 26_560_123.456789013] do
        scenario = put_in(scenario(), [:constellation, :satellites, Access.at(0), :semi_major_axis_m], semi_major_axis)
        assert {:ok, bytes, _} = Scenario.simulate_bytes(scenario)
        {:ok, result} = Scenario.simulate(scenario)

        assert result |> Map.delete(:determinism_fingerprint) |> Jason.encode!() |> Jason.decode!() ==
                 Jason.decode!(bytes)
      end
    end
  end

  test "a scenario gives its epochs and satellites" do
    assert Scenario.epochs(scenario()) == {:ok, [646_229_000.0, 646_229_030.0]}
    assert Scenario.satellites(scenario()) == {:ok, ["G01"]}
    assert Scenario.epochs(scenario(), max_epochs: 2) == Scenario.epochs(scenario())
    assert {:error, {:invalid_input, "epochs.count", _reason}} = Scenario.epochs(scenario(), max_epochs: 1)
    assert {:error, {:invalid_input, "epochs.count", _reason}} = Scenario.simulate(scenario(), max_epochs: 1)
    assert Scenario.simulate(scenario(), max_epochs: -1) == {:error, {:invalid_option, :max_epochs}}

    # A count without memory for it is an error too.
    many = put_in(scenario(), [:epochs, :count], 4_294_967_295)
    assert {:error, {:invalid_input, "epochs.count", _reason}} = Scenario.simulate_bytes(many)
  end

  test "a simulation gives observations of a position solve and a RINEX product" do
    assert {:ok, bytes, _} = Scenario.simulate_bytes(scenario())
    assert {:ok, result} = Scenario.simulate(scenario())

    for simulation <- [bytes, result] do
      assert Scenario.spp_observations(simulation, 1) ==
               {:ok, [{"G01", Enum.at(result.observations.pseudorange_m, 1)}]}

      assert Scenario.spp_observations(simulation, 2) == {:error, {:invalid_input, :epoch_index}}
      assert Scenario.spp_observations(simulation, -1) == {:error, {:invalid_input, :epoch_index}}

      assert {:ok, %Observations{} = product} = Scenario.to_rinex(simulation)
      assert length(Observations.epochs(product)) == 2
      assert {:ok, text} = Observations.to_rinex_string(product)
      assert text =~ "RINEX VERSION / TYPE"
    end

    assert {:error, {:json, _}} = Scenario.to_rinex("{}")
    assert Scenario.to_rinex(nil) == {:error, {:invalid_input, :simulation}}
  end

  describe "a scenario over products" do
    setup do
      sp3 = SP3.load!(Path.join(__DIR__, "fixtures/sp3/GRG0MGXFIN_20201760000_01D_15M_ORB.SP3"))
      product = %{kind: :sp3, product_id: "orbits", content_digest: "unknown"}

      scenario = %{
        scenario()
        | epochs: %{start_j2000_s: 646_275_600.0, count: 2, cadence_s: 30.0},
          constellation: %{kind: :external_products, source: product, satellites: ["G01", "G08"]}
      }

      {:ok, sp3: sp3, scenario: scenario, product: product}
    end

    test "reads any source whose content it states", %{sp3: sp3, scenario: scenario, product: product} do
      assert {:ok, digest} = Scenario.source_fingerprint(scenario, sp3)
      stated = %{product | content_digest: digest}
      scenario = put_in(scenario, [:constellation, :source], stated)

      assert {:ok, bytes, fingerprint} = Scenario.simulate_bytes(scenario, source: {sp3, stated})

      assert Scenario.simulate_bytes(Jason.encode!(core_form(scenario)), source: {sp3, stated}) ==
               {:ok, bytes, fingerprint}

      # A function of the caller is a source as any other.
      {:ok, function} =
        Function.new(fn _satellite, _time, _rest -> %{position_m: {20.0e6, 15.0e6, 5.0e6}, clock_s: 0.0} end,
          time_scale: :gpst
        )

      assert {:ok, other_digest} = Scenario.source_fingerprint(scenario, function)
      refute other_digest == digest
      own = %{product | content_digest: other_digest}

      assert {:ok, result} =
               Scenario.simulate(put_in(scenario, [:constellation, :source], own), source: {function, own})

      assert length(result.observations.pseudorange_m) == 4

      assert Scenario.simulate_bytes(scenario) == {:error, :external_source_required}

      assert {:error, {:external_source_mismatch, "constellation.source", _, _}} =
               Scenario.simulate_bytes(scenario, source: {sp3, product})

      other = put_in(scenario, [:constellation, :source], product)

      assert {:error, {:external_source_mismatch, "constellation.source.content_digest", "unknown", ^digest}} =
               Scenario.simulate_bytes(other, source: {sp3, product})

      assert Scenario.simulate_bytes(scenario, source: sp3) == {:error, {:invalid_option, :source}}
      assert Scenario.simulate_bytes(scenario, source: {sp3, %{kind: :sp3}}) == {:error, {:invalid_option, :source}}
      assert Scenario.simulate_bytes(scenario, source: {:none, stated}) == {:error, :invalid_source}

      assert {:error, {:invalid_input, "constellation.kind", _}} =
               Scenario.simulate_bytes(scenario(), source: {sp3, stated})

      assert {:error, {:invalid_input, "constellation.kind", _}} = Scenario.source_fingerprint(scenario(), sp3)
    end

    test "takes the ionosphere from an IONEX product that it states", %{sp3: sp3, scenario: scenario, product: product} do
      {:ok, ionex} = Ionosphere.load_ionex(Path.join(__DIR__, "fixtures/synthetic_2map_7x7.20i"))
      assert {:ok, digest} = Scenario.ionex_fingerprint(ionex)
      maps = %{kind: :ionex, product_id: "maps", content_digest: digest}
      # The maps are those of 0h and 2h of the day.
      within = %{scenario | epochs: %{scenario.epochs | start_j2000_s: 646_232_400.0}}

      gps = sp3 |> SP3.satellite_ids() |> Enum.filter(&String.starts_with?(&1, "G"))
      within = put_in(within, [:constellation, :satellites], gps)
      # The maps give no delay below the horizon.
      within = put_in(within, [:error_budget, :elevation_mask_deg], 10.0)
      with_maps = put_in(within, [:error_budget, :ionosphere], %{kind: :supplied_ionex, source: maps})

      assert {:error, :external_ionosphere_required} = Scenario.source_fingerprint(with_maps, sp3)
      assert {:ok, orbits} = Scenario.source_fingerprint(with_maps, sp3, ionex: {ionex, maps})
      stated = %{product | content_digest: orbits}
      with_maps = put_in(with_maps, [:constellation, :source], stated)

      assert {:ok, result} = Scenario.simulate(with_maps, source: {sp3, stated}, ionex: {ionex, maps})
      assert result.observations.satellite_id != []

      # Another ionosphere would leave the maps without effect.
      assert {:error, {:invalid_input, "error_budget.ionosphere.kind", _}} =
               Scenario.simulate_bytes(scenario(), ionex: {ionex, maps})

      assert Scenario.simulate_bytes(scenario(), ionex: {ionex, nil}) == {:error, {:invalid_option, :ionex}}
    end
  end

  # The schema of the engine needs every field; the bytes of a map state them all.
  defp core_form(scenario) do
    text = File.read!(@scenario_path) |> Jason.decode!()

    satellites = for "G" <> prn <- scenario.constellation.satellites, do: %{system: "Gps", prn: String.to_integer(prn)}

    text
    |> Map.put("epochs", scenario.epochs)
    |> Map.put("constellation", %{scenario.constellation | satellites: satellites})
  end

  defp expected_simulation, do: @expected_path |> File.read!() |> Jason.decode!()

  defp scenario do
    %{
      seed: 12_345,
      epochs: %{start_j2000_s: 646_229_000.0, count: 2, cadence_s: 30.0},
      receiver: %{
        kind: :static_geodetic,
        position: %{lat_deg: 0.0, lon_deg: 0.0, height_m: 0.0}
      },
      constellation: %{
        kind: :synthetic_keplerian,
        satellites: [
          %{
            satellite_id: "G01",
            semi_major_axis_m: 26_560_000.0,
            eccentricity: 0.01,
            inclination_deg: 55.0,
            raan_deg: 0.0,
            arg_perigee_deg: 0.0,
            mean_anomaly_deg: 5.0,
            epoch_j2000_s: 646_229_000.0
          }
        ]
      },
      signals: [%{system: :gps}],
      error_budget: %{elevation_mask_deg: -90.0}
    }
  end

  defp assert_close_list(actual, expected, tolerance) do
    if tolerance == 0.0 do
      assert actual == expected
    else
      actual
      |> Enum.zip(expected)
      |> Enum.each(fn {actual_value, expected_value} ->
        assert_in_delta actual_value, expected_value, tolerance
      end)
    end
  end
end

defmodule Sidereon.Conjunction.TcaCatalogTest do
  use ExUnit.Case, async: true

  alias Sidereon.Conjunction

  alias Sidereon.Conjunction.{
    TcaCatalogEntry,
    TcaCatalogHit,
    TcaCatalogSatelliteError,
    TcaCatalogScreeningOptions,
    TcaCatalogScreeningReport,
    TcaCatalogStageCounts
  }

  alias Sidereon.Test.CoreGolden

  @l1_a "1 25544U 98067A   18184.80969102  .00001614  00000-0  31745-4 0  9993"
  @l2_a "2 25544  51.6414 295.8524 0003435 262.6267 204.2868 15.54005638121106"
  @l1_b "1 25544U 98067A   18184.80969102  .00001614  00000-0  31745-4 0  9993"
  @l2_b "2 25544  51.6414 295.8524 0003435 262.6267 202.7868 15.64005638121100"
  @l1_c "1 25544U 98067A   18184.80969102  .00001614  00000-0  31745-4 0  9993"
  @l2_c "2 25544  51.6414 295.8524 0003435 262.6267  24.2868 15.54005638121106"

  defp golden, do: CoreGolden.load("astro_47.json")["tca_catalog"]

  defp assert_same_bits(actual, expected_hex), do: assert(CoreGolden.bits(actual) == CoreGolden.bits(expected_hex))

  test "an entry without an SGP4 mode takes the default one" do
    # The two modes differ for a deep-space orbit only.
    line1 = "1 23599U 95029B   06171.76535463  .00085586  12891-6  12956-2 0  2905"
    line2 = "2 23599   6.9327   0.2849 5782022 274.4436  25.2425  4.47796565123555"
    behind = "2 23599   6.9327   0.2849 5782022 274.4436  25.2435  4.47796565123556"

    screen = fn mode ->
      catalog =
        for {name, elements} <- [{"A", {line1, line2}}, {"B", {line1, behind}}],
            do: %TcaCatalogEntry{name: name, elements: elements, opsmode: mode}

      assert {:ok, %{hits: [_ | _], errors: []} = report} =
               Conjunction.screen_tca_catalog_serial(catalog, {2_453_907.5, 0.0}, {2_453_908.5, 0.0}, 100.0)

      report
    end

    assert screen.(nil) == screen.(:improved)
    refute screen.(nil) == screen.(:afspc)
  end

  test "serial and parallel TCA catalog screens match core goldens bit-for-bit" do
    ref = golden()
    assert Conjunction.default_catalog_grid_memory_bytes() == ref["default_grid_memory_bytes"]

    [w0, w1] = Enum.map(ref["window_start"], &CoreGolden.f/1)
    [e0, e1] = Enum.map(ref["window_end"], &CoreGolden.f/1)

    catalog = [
      %TcaCatalogEntry{name: "ISS", elements: {@l1_a, @l2_a}},
      %TcaCatalogEntry{name: "CHASER", elements: {@l1_b, @l2_b}},
      %TcaCatalogEntry{name: "OPPOSITE", elements: {@l1_c, @l2_c}}
    ]

    assert {:ok, %TcaCatalogScreeningReport{} = serial} =
             Conjunction.screen_tca_catalog_serial(catalog, {w0, w1}, {e0, e1}, 30.0)

    assert {:ok, %TcaCatalogScreeningReport{} = parallel} =
             Conjunction.screen_tca_catalog_parallel(
               catalog,
               {w0, w1},
               {e0, e1},
               30.0,
               %TcaCatalogScreeningOptions{}
             )

    assert serial == parallel
    assert length(serial.hits) == ref["hit_count"]
    assert length(serial.errors) == ref["error_count"]

    [%TcaCatalogHit{} = hit] = serial.hits
    assert hit.primary_index == ref["hit0"]["primary_index"]
    assert hit.primary_name == ref["hit0"]["primary_name"]
    assert hit.secondary_index == ref["hit0"]["secondary_index"]
    assert hit.secondary_name == ref["hit0"]["secondary_name"]
    assert_same_bits(hit.candidate.tca_time_jd_whole, ref["hit0"]["tca_whole"])
    assert_same_bits(hit.candidate.tca_time_jd_fraction, ref["hit0"]["tca_fraction"])
    assert_same_bits(hit.candidate.miss_distance_km, ref["hit0"]["miss_distance_km"])

    {rx, ry, rz} = hit.candidate.relative_position_km

    Enum.zip([rx, ry, rz], ref["hit0"]["rel_pos_km"])
    |> Enum.each(fn {a, e} -> assert_same_bits(a, e) end)

    %TcaCatalogStageCounts{} = stats = serial.stats
    assert stats.pairs_total == ref["stats"]["pairs_total"]
    assert stats.discarded_radial == ref["stats"]["discarded_radial"]
    assert stats.discarded_orbit_geometry == ref["stats"]["discarded_orbit_geometry"]
    assert stats.discarded_time_window == ref["stats"]["discarded_time_window"]
    assert stats.discarded_grid == ref["stats"]["discarded_grid"]
    assert stats.searched_pairs == ref["stats"]["searched_pairs"]
    assert stats.unbounded_satellites == ref["stats"]["unbounded_satellites"]
    assert stats.time_tiles == ref["stats"]["time_tiles"]

    # Also works with parsed %Sidereon.Elements{} entries
    {:ok, el_a} = Sidereon.parse_tle(@l1_a, @l2_a)
    {:ok, el_b} = Sidereon.parse_tle(@l1_b, @l2_b)
    {:ok, el_c} = Sidereon.parse_tle(@l1_c, @l2_c)

    el_catalog = [
      %TcaCatalogEntry{name: "ISS", elements: el_a},
      %TcaCatalogEntry{name: "CHASER", elements: el_b},
      %TcaCatalogEntry{name: "OPPOSITE", elements: el_c}
    ]

    assert {:ok, from_elements} =
             Conjunction.screen_tca_catalog_serial(el_catalog, {w0, w1}, {e0, e1}, 30.0)

    assert from_elements == serial

    # Time-tiled screening yielding time_tiles > 1 matches untiled hits bit-for-bit
    tiled_ref = ref["tiled"]

    assert {:ok, tiled_serial} =
             Conjunction.screen_tca_catalog_serial(
               catalog,
               {w0, w1},
               {e0, e1},
               30.0,
               max_grid_memory_bytes: tiled_ref["max_grid_memory_bytes"]
             )

    assert {:ok, tiled_parallel} =
             Conjunction.screen_tca_catalog_parallel(
               catalog,
               {w0, w1},
               {e0, e1},
               30.0,
               %TcaCatalogScreeningOptions{max_grid_memory_bytes: tiled_ref["max_grid_memory_bytes"]}
             )

    assert tiled_serial == tiled_parallel
    assert tiled_serial.stats.time_tiles == tiled_ref["time_tiles"]
    assert tiled_serial.stats.time_tiles > 1
    assert length(tiled_serial.hits) == tiled_ref["hit_count"]
    assert_same_bits(hd(tiled_serial.hits).candidate.miss_distance_km, tiled_ref["hit0_miss_distance_km"])
    assert_same_bits(hd(tiled_serial.hits).candidate.tca_time_jd_whole, tiled_ref["hit0_tca_whole"])
    assert_same_bits(hd(tiled_serial.hits).candidate.tca_time_jd_fraction, tiled_ref["hit0_tca_fraction"])

    # AFSPC opsmode on near-GEO pair diverges from :improved and matches core bits
    afspc_ref = ref["afspc"]
    [dw0, dw1] = Enum.map(afspc_ref["window_start"], &CoreGolden.f/1)
    [de0, de1] = Enum.map(afspc_ref["window_end"], &CoreGolden.f/1)

    ds_a = %{
      el_a
      | inclination_deg: 0.1,
        raan_deg: 0.0,
        arg_perigee_deg: 0.0,
        mean_motion: 1.0027,
        eccentricity: 0.0001
    }

    ds_b = %{ds_a | mean_motion: 1.0127, mean_anomaly_deg: ds_a.mean_anomaly_deg - 0.5}

    assert {:ok, ds_imp} =
             Conjunction.screen_tca_catalog_serial(
               [
                 %TcaCatalogEntry{name: "GEO_A", elements: ds_a, opsmode: :improved},
                 %TcaCatalogEntry{name: "GEO_B", elements: ds_b, opsmode: :improved}
               ],
               {dw0, dw1},
               {de0, de1},
               500.0
             )

    assert {:ok, ds_afspc} =
             Conjunction.screen_tca_catalog_serial(
               [
                 %TcaCatalogEntry{name: "GEO_A", elements: ds_a, opsmode: :afspc},
                 %TcaCatalogEntry{name: "GEO_B", elements: ds_b, opsmode: :afspc}
               ],
               {dw0, dw1},
               {de0, de1},
               500.0
             )

    assert length(ds_afspc.hits) == afspc_ref["hit_count"]
    assert_same_bits(hd(ds_imp.hits).candidate.miss_distance_km, afspc_ref["improved_hit0_miss_distance_km"])
    assert_same_bits(hd(ds_afspc.hits).candidate.miss_distance_km, afspc_ref["hit0_miss_distance_km"])
    assert_same_bits(hd(ds_afspc.hits).candidate.tca_time_jd_whole, afspc_ref["hit0_tca_whole"])
    assert_same_bits(hd(ds_afspc.hits).candidate.tca_time_jd_fraction, afspc_ref["hit0_tca_fraction"])
    {arx, ary, arz} = hd(ds_afspc.hits).candidate.relative_position_km
    Enum.zip([arx, ary, arz], afspc_ref["hit0_rel_pos_km"]) |> Enum.each(fn {a, e} -> assert_same_bits(a, e) end)
    assert ds_afspc.hits != ds_imp.hits

    # Per-satellite TcaCatalogSatelliteError isolation alongside valid hits
    err_ref = ref["with_error"]
    decaying_el = %{el_a | eccentricity: 0.4, mean_motion: 12.0}

    err_catalog = [
      %TcaCatalogEntry{name: "ISS", elements: el_a},
      %TcaCatalogEntry{name: "DECAYING", elements: decaying_el},
      %TcaCatalogEntry{name: "CHASER", elements: el_b},
      %TcaCatalogEntry{name: "OPPOSITE", elements: el_c}
    ]

    assert {:ok, err_serial} = Conjunction.screen_tca_catalog_serial(err_catalog, {w0, w1}, {e0, e1}, 30.0)
    assert {:ok, err_parallel} = Conjunction.screen_tca_catalog_parallel(err_catalog, {w0, w1}, {e0, e1}, 30.0)
    assert err_serial == err_parallel
    assert length(err_serial.hits) == err_ref["hit_count"]
    assert hd(err_serial.hits).primary_index == err_ref["hit0_primary_index"]
    assert hd(err_serial.hits).secondary_index == err_ref["hit0_secondary_index"]
    assert_same_bits(hd(err_serial.hits).candidate.miss_distance_km, err_ref["hit0_miss_distance_km"])
    assert length(err_serial.errors) == err_ref["error_count"]
    assert [%TcaCatalogSatelliteError{} = sat_err] = err_serial.errors
    assert sat_err.index == err_ref["error0_index"]
    assert sat_err.name == err_ref["error0_name"]
    assert sat_err.error == err_ref["error0_message"]
    assert err_serial.stats.pairs_total == err_ref["pairs_total"]

    # Empty and single-satellite catalogs
    assert {:ok, empty_rep} = Conjunction.screen_tca_catalog_serial([], {w0, w1}, {e0, e1}, 30.0)
    assert length(empty_rep.hits) == ref["empty"]["hit_count"]
    assert length(empty_rep.errors) == ref["empty"]["error_count"]
    assert empty_rep.stats.pairs_total == ref["empty"]["pairs_total"]
    assert empty_rep.stats.time_tiles == ref["empty"]["time_tiles"]

    assert {:ok, single_rep} =
             Conjunction.screen_tca_catalog_serial(
               [%TcaCatalogEntry{name: "ISS", elements: el_a}],
               {w0, w1},
               {e0, e1},
               30.0
             )

    assert length(single_rep.hits) == ref["single"]["hit_count"]
    assert length(single_rep.errors) == ref["single"]["error_count"]
    assert single_rep.stats.pairs_total == ref["single"]["pairs_total"]
    assert single_rep.stats.time_tiles == ref["single"]["time_tiles"]

    assert {:error, _} = Conjunction.screen_tca_catalog_serial(catalog, {w0, w1}, {e0, e1}, -1.0)
  end
end

defmodule Sidereon.Conjunction.TcaCatalogTest do
  use ExUnit.Case, async: true

  alias Sidereon.Conjunction
  alias Sidereon.Conjunction.{
    TcaCatalogEntry,
    TcaCatalogHit,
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

  defp assert_same_bits(actual, expected_hex),
    do: assert(CoreGolden.bits(actual) == CoreGolden.bits(expected_hex))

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

    assert {:error, _} = Conjunction.screen_tca_catalog_serial(catalog, {w0, w1}, {e0, e1}, -1.0)
  end
end

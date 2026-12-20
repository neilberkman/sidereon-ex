defmodule Sidereon.MmapTerrainDtedBuilders47Test do
  use ExUnit.Case, async: true

  alias Sidereon.Terrain.MmapTerrain
  alias Sidereon.Terrain.MmapTerrain.{DtedTileListEntry, OrthometricHeightM, TerrainStoreError, TerrainTileId}
  alias Sidereon.Test.CoreGolden

  @dted_dir Path.expand("fixtures/dted/tiles", __DIR__)

  setup_all do
    %{golden: CoreGolden.load("batch_media_terrain_47.json")["terrain"]}
  end

  test "from_dted_tree and from_dted_tile_list match byte-identical stores and golden heights", %{golden: g} do
    {:ok, from_tree} = MmapTerrain.from_dted_tree(@dted_dir)
    {:ok, tree_bytes} = MmapTerrain.dted_tree_to_mmap_store(@dted_dir)
    {:ok, via_bytes} = MmapTerrain.from_bytes(tree_bytes)

    assert MmapTerrain.digest_provenance(from_tree) == :verified
    assert Integer.to_string(MmapTerrain.checksum64(from_tree)) == g["checksum64"]
    assert MmapTerrain.checksum64(from_tree) == MmapTerrain.checksum64(via_bytes)
    assert length(MmapTerrain.tile_index(from_tree)) == g["tile_count"]

    entries = [
      DtedTileListEntry.new(TerrainTileId.new(36, -106), Path.join(@dted_dir, "n36_w106_1arc_v3.dt2")),
      DtedTileListEntry.new(TerrainTileId.new(36, -107), Path.join(@dted_dir, "n36_w107_1arc_v3.dt2"))
    ]

    {:ok, from_list} = MmapTerrain.from_dted_tile_list(entries)
    assert MmapTerrain.digest_provenance(from_list) == :verified
    assert MmapTerrain.checksum64(from_list) == MmapTerrain.checksum64(from_tree)
    assert MmapTerrain.tile_index(from_list) == MmapTerrain.tile_index(from_tree)

    {:ok, %OrthometricHeightM{value_m: h1_tree}} = MmapTerrain.height_m(from_tree, -105.5, 36.5)
    {:ok, %OrthometricHeightM{value_m: h1_list}} = MmapTerrain.height_m(from_list, -105.5, 36.5)
    {:ok, %OrthometricHeightM{value_m: h2_tree}} = MmapTerrain.height_m(from_tree, -106.5, 36.5)
    {:ok, %OrthometricHeightM{value_m: h2_list}} = MmapTerrain.height_m(from_list, -106.5, 36.5)

    assert CoreGolden.bits(h1_tree) == CoreGolden.bits(g["h_36_m105_5"])
    assert CoreGolden.bits(h1_list) == CoreGolden.bits(g["h_36_m105_5"])
    assert CoreGolden.bits(h2_tree) == CoreGolden.bits(g["h_36_m106_5"])
    assert CoreGolden.bits(h2_list) == CoreGolden.bits(g["h_36_m106_5"])
  end

  test "from_dted_tree and from_dted_tile_list refuse invalid inputs cleanly" do
    assert {:error, :invalid_path} = MmapTerrain.from_dted_tree(:not_a_path)
    assert {:error, %TerrainStoreError{kind: :io}} = MmapTerrain.from_dted_tree(Path.join(@dted_dir, "does_not_exist"))

    assert {:error, :invalid_tile_list} = MmapTerrain.from_dted_tile_list(:not_a_list)
    assert {:error, {:invalid_tile_list_entry, 0}} = MmapTerrain.from_dted_tile_list([:bad_entry])

    # Mismatched tile ID vs file origin
    wrong_id = [DtedTileListEntry.new(TerrainTileId.new(37, -106), Path.join(@dted_dir, "n36_w106_1arc_v3.dt2"))]
    assert {:error, %TerrainStoreError{kind: :tile_id_mismatch}} = MmapTerrain.from_dted_tile_list(wrong_id)

    # Duplicate tile ID
    dup_id = [
      DtedTileListEntry.new(TerrainTileId.new(36, -106), Path.join(@dted_dir, "n36_w106_1arc_v3.dt2")),
      DtedTileListEntry.new(TerrainTileId.new(36, -106), Path.join(@dted_dir, "n36_w106_1arc_v3.dt2"))
    ]

    assert {:error, %TerrainStoreError{kind: :duplicate_tile}} = MmapTerrain.from_dted_tile_list(dup_id)
  end
end

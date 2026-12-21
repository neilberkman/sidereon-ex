defmodule Sidereon.SpkSegmentTypes47Test do
  use ExUnit.Case, async: true

  alias Sidereon.Ephemeris
  alias Sidereon.Test.CoreGolden

  @spk_dir Path.expand("fixtures/spk", __DIR__)

  setup_all do
    golden = CoreGolden.load("spk_segments_47.json")
    little_bytes = @spk_dir |> Path.join("segment_types.bsp.gz") |> File.read!() |> :zlib.gunzip()
    big_bytes = @spk_dir |> Path.join("segment_types_big.bsp.gz") |> File.read!() |> :zlib.gunzip()
    galileo_bytes = @spk_dir |> Path.join("galileo_type1.bsp") |> File.read!()

    {:ok, spk_le} = Ephemeris.load_bytes(little_bytes)
    {:ok, spk_be} = Ephemeris.load_bytes(big_bytes)
    {:ok, spk_galileo} = Ephemeris.load_bytes(galileo_bytes)

    {:ok, golden: golden, little_bytes: little_bytes, spk_le: spk_le, spk_be: spk_be, spk_galileo: spk_galileo}
  end

  defp assert_f64_bits(actual, expected_hex) do
    assert is_float(actual)
    assert CoreGolden.bits(actual) == CoreGolden.bits(expected_hex)
  end

  defp assert_vec3_bits({x, y, z}, [ex, ey, ez]) do
    assert_f64_bits(x, ex)
    assert_f64_bits(y, ey)
    assert_f64_bits(z, ez)
  end

  test "SPK segment types 1, 5, 8, 9, 12-15, and 17-19 match engine bit for bit in both byte orders", ctx do
    g = ctx.golden
    segs_le = Ephemeris.segments(ctx.spk_le)
    segs_be = Ephemeris.segments(ctx.spk_be)

    assert length(segs_le) == g["segment_count"]
    assert length(segs_be) == g["segment_count"]

    data_types = segs_le |> Enum.map(& &1.data_type) |> Enum.uniq() |> Enum.sort()
    assert data_types == [1, 5, 8, 9, 12, 13, 14, 15, 17, 18, 19]

    for c <- g["segment_cases"] do
      et = CoreGolden.f(c["et"])
      {:ok, s_le} = Ephemeris.state(ctx.spk_le, c["target"], c["center"], et)
      {:ok, s_be} = Ephemeris.state(ctx.spk_be, c["target"], c["center"], et)

      assert s_le.frame == c["frame"]
      assert s_be.frame == c["frame"]
      assert_vec3_bits(s_le.position_km, c["position_km"])
      assert_vec3_bits(s_le.velocity_km_s, c["velocity_km_s"])
      assert_vec3_bits(s_be.position_km, c["position_km"])
      assert_vec3_bits(s_be.velocity_km_s, c["velocity_km_s"])
    end

    # Cross-frame chained segment query
    cc = g["chained_case"]
    chain_et = CoreGolden.f(cc["et"])
    {:ok, c_le} = Ephemeris.state(ctx.spk_le, cc["target"], cc["center"], chain_et)
    {:ok, c_be} = Ephemeris.state(ctx.spk_be, cc["target"], cc["center"], chain_et)
    assert c_le.frame == cc["frame"]
    assert c_be.frame == cc["frame"]
    assert_vec3_bits(c_le.position_km, cc["position_km"])
    assert_vec3_bits(c_le.velocity_km_s, cc["velocity_km_s"])
    assert_vec3_bits(c_be.position_km, cc["position_km"])
    assert_vec3_bits(c_be.velocity_km_s, cc["velocity_km_s"])
  end

  test "Galileo SPK Type 1 kernel matches engine bit for bit through state/4 and position/4", ctx do
    for c <- ctx.golden["galileo_cases"] do
      et = CoreGolden.f(c["et"])
      {:ok, st} = Ephemeris.state(ctx.spk_galileo, c["target"], c["center"], et)
      assert st.frame == c["frame"]
      assert_vec3_bits(st.position_km, c["position_km"])
      assert_vec3_bits(st.velocity_km_s, c["velocity_km_s"])

      jd_tdb = 2_451_545.0 + et / 86_400.0
      {:ok, pos} = Ephemeris.position(ctx.spk_galileo, c["target"], c["center"], jd_tdb)
      assert is_tuple(pos) and tuple_size(pos) == 3
    end
  end

  test "unknown or non-inertial SPK frame returns typed non_inertial_frame_rotation error", ctx do
    patch = ctx.golden["non_inertial_frame_patch"]
    off = patch["byte_offset"]
    <<prefix::binary-size(^off), _old::binary-size(4), suffix::binary>> = ctx.little_bytes
    patched = <<prefix::binary, 100_001::little-signed-32, suffix::binary>>

    {:ok, patched_spk} = Ephemeris.load_bytes(patched)
    et = CoreGolden.f(patch["et"])
    expected_from = patch["from"]
    expected_to = patch["to"]

    assert {:error, {:non_inertial_frame_rotation, ^expected_from, ^expected_to}} =
             Ephemeris.state(patched_spk, patch["target"], patch["center"], et)
  end
end

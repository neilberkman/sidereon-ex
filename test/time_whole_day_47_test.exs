defmodule Sidereon.TimeWholeDay47Test do
  use ExUnit.Case, async: true

  alias Sidereon.Astro.BodyFrames
  alias Sidereon.Coordinates
  alias Sidereon.GNSS.{SatMetadata, Time, Troposphere}
  alias Sidereon.GNSS.Time.Iso8601
  alias Sidereon.Test.CoreGolden

  setup_all do
    {:ok, golden: CoreGolden.load("time_whole_day_47.json")}
  end

  defp f64_bytes(v), do: <<v::float-64>>
  defp i64_bytes(v), do: <<v::big-signed-64>>

  defp hash_day(year, month, day) do
    base_dt = DateTime.new!(Date.new!(year, month, day), ~T[00:00:00], "Etc/UTC")
    base_ndt = NaiveDateTime.new!(year, month, day, 0, 0, 0)

    init = {
      :crypto.hash_init(:sha256),
      :crypto.hash_init(:sha256),
      :crypto.hash_init(:sha256),
      :crypto.hash_init(:sha256),
      :crypto.hash_init(:sha256),
      :crypto.hash_init(:sha256)
    }

    {h_split, h_utc_inst, h_mars, h_teme, h_meta, h_tropo} =
      Enum.reduce(0..86_399, init, fn sod, {hs, hu, hm, ht, hme, htr} ->
        dt = DateTime.add(base_dt, sod, :second)
        ndt = NaiveDateTime.add(base_ndt, sod, :second)

        {:ok, {jd_w, jd_f}} = Time.epoch_to_split_jd(ndt)
        hs = :crypto.hash_update(hs, <<jd_w::float-64, jd_f::float-64>>)

        {:ok, {inst_w, inst_f}} = Time.utc_instant_split(ndt)
        hu = :crypto.hash_update(hu, <<inst_w::float-64, inst_f::float-64>>)

        {:ok, mars} = BodyFrames.iau_orientation(:mars, dt)

        mars_bytes =
          IO.iodata_to_binary([
            f64_bytes(mars.et_tdb_s)
            | Enum.flat_map(mars.rotation_icrf_to_fixed, fn row ->
                Enum.map(row, &f64_bytes/1)
              end)
          ])

        hm = :crypto.hash_update(hm, mars_bytes)

        {:ok, teme} = Coordinates.teme_to_gcrs_matrix(dt)

        teme_bytes =
          IO.iodata_to_binary(Enum.flat_map(teme, fn {a, b, c} -> [f64_bytes(a), f64_bytes(b), f64_bytes(c)] end))

        ht = :crypto.hash_update(ht, teme_bytes)

        {:ok, meta} = SatMetadata.MetadataEpoch.from_utc_instant(dt)

        hme =
          :crypto.hash_update(
            hme,
            <<i64_bytes(meta.year)::binary, i64_bytes(meta.day_of_year)::binary, i64_bytes(meta.second_of_day)::binary>>
          )

        {:ok, %{dry: dry, wet: wet}} = Troposphere.mapping(30.0, 40.0, 100.0, ndt)
        htr = :crypto.hash_update(htr, <<dry::float-64, wet::float-64>>)

        {hs, hu, hm, ht, hme, htr}
      end)

    %{
      "split_jd_sha256" => h_split |> :crypto.hash_final() |> Base.encode16(case: :lower),
      "utc_instant_split_sha256" => h_utc_inst |> :crypto.hash_final() |> Base.encode16(case: :lower),
      "body_frames_mars_sha256" => h_mars |> :crypto.hash_final() |> Base.encode16(case: :lower),
      "teme_to_gcrs_sha256" => h_teme |> :crypto.hash_final() |> Base.encode16(case: :lower),
      "sat_metadata_unix_us_sha256" => h_meta |> :crypto.hash_final() |> Base.encode16(case: :lower),
      "tropo_mapping_sha256" => h_tropo |> :crypto.hash_final() |> Base.encode16(case: :lower)
    }
  end

  test "every second (0..86_399) of 2024-06-15 matches engine bit for bit across time-taking entry points", %{
    golden: g
  } do
    assert hash_day(2024, 6, 15) == g["day_2024_06_15"]
  end

  test "every second (0..86_399) of Jan 1 2024 matches engine bit for bit across time-taking entry points", %{
    golden: g
  } do
    assert hash_day(2024, 1, 1) == g["day_2024_01_01"]
  end

  test "2016-12-31 leap second (23:59:60 and 23:59:60.5) matches engine bit for bit", %{golden: g} do
    for c <- g["leap_cases"] do
      [y, mo, d, hr, mi, sec_hex] = c["civil"]
      sec = CoreGolden.f(sec_hex)

      case c["utc_instant_split"] do
        nil ->
          assert {:error, _} = Time.utc_instant_split({{y, mo, d}, {hr, mi, sec}})

        [exp_w, exp_f] ->
          {:ok, {got_w, got_f}} = Time.utc_instant_split({{y, mo, d}, {hr, mi, sec}})
          assert CoreGolden.bits(got_w) == CoreGolden.bits(exp_w)
          assert CoreGolden.bits(got_f) == CoreGolden.bits(exp_f)
      end

      {:ok, iso_inst} = Iso8601.parse_instant(c["iso"], :utc)

      case {c["iso_julian_date"], c["iso_nanos"]} do
        {[exp_w, exp_f], _} ->
          assert {:julian_date, "UTC", got_w, got_f} = iso_inst
          assert CoreGolden.bits(got_w) == CoreGolden.bits(exp_w)
          assert CoreGolden.bits(got_f) == CoreGolden.bits(exp_f)

        {nil, exp_nanos_str} when is_binary(exp_nanos_str) ->
          assert {:nanos, "UTC", got_nanos} = iso_inst
          assert Integer.to_string(got_nanos) == exp_nanos_str
      end

      {:ok, mars} = BodyFrames.iau_orientation(:mars, c["iso"])
      assert CoreGolden.bits(mars.et_tdb_s) == CoreGolden.bits(c["mars_et_tdb_s"])

      assert mars.rotation_icrf_to_fixed |> Enum.at(0) |> Enum.at(0) |> CoreGolden.bits() ==
               CoreGolden.bits(c["mars_r00"])

      assert mars.rotation_icrf_to_fixed |> Enum.at(0) |> Enum.at(1) |> CoreGolden.bits() ==
               CoreGolden.bits(c["mars_r01"])

      assert mars.rotation_icrf_to_fixed |> Enum.at(2) |> Enum.at(2) |> CoreGolden.bits() ==
               CoreGolden.bits(c["mars_r22"])
    end
  end
end

defmodule Sidereon.GNSS.SP3StoreV2Test do
  @moduledoc """
  Known difference: a version 2 precise-interpolant store written by sidereon
  4.3.0 keeps its cubic clock splines when opened, while `Interpolant.from_sp3/1`
  of the same product interpolates clocks linearly. The store keeps no product
  epoch grid, so `extrapolate: false` does not apply to it.

  `test/fixtures/sp3/store_v2/generate.exs`, run under sidereon 4.3.0, wrote the
  store and recorded the states 4.3.0 read back from it.
  """
  use ExUnit.Case, async: true

  alias Sidereon.GNSS.PreciseEphemeris.Interpolant
  alias Sidereon.GNSS.SP3

  @dir Path.join(__DIR__, "fixtures/sp3/store_v2")

  setup_all do
    fixture = @dir |> Path.join("g01_quadratic_clock_v2.json") |> File.read!() |> Jason.decode!()
    store_path = Path.join(@dir, fixture["store"]["file"])
    sp3_text = @dir |> Path.join(fixture["sp3"]["file"]) |> File.read!()
    {:ok, product} = SP3.parse(sp3_text)

    queries =
      Enum.map(fixture["queries"], fn query ->
        %{
          offset_s: query["offset_from_first_epoch_s"],
          epoch: float(query["epoch_j2000_s"]),
          status: String.to_existing_atom(query["status"]),
          clock_bits: Base.decode16!(query["clock_s"], case: :lower)
        }
      end)

    %{
      fixture: fixture,
      store_path: store_path,
      bytes: File.read!(store_path),
      sp3_text: sp3_text,
      product: product,
      queries: queries
    }
  end

  defp float(hex) do
    <<value::float-64>> = Base.decode16!(hex, case: :lower)
    value
  end

  defp bits(value) when is_float(value), do: <<value::float-64>>
  defp bits({x, y, z}), do: Enum.map([x, y, z], &bits/1)

  defp store_version(<<_::binary-size(8), version::little-16, _::binary>>), do: version

  defp states(source, epochs, opts \\ []) do
    {:ok, batch} =
      Interpolant.states_at_j2000_s(source, List.duplicate("G01", length(epochs)), epochs, opts)

    batch
  end

  defp at(queries, offset_s), do: Enum.find(queries, &(&1.offset_s == offset_s))

  test "the fixture is the version 2 store 4.3.0 wrote for the product", context do
    assert store_version(context.bytes) == 2
    assert context.fixture["store"]["version"] == 2
    assert context.fixture["writer"]["sidereon"] == "4.3.0"
    assert context.fixture["writer"]["sidereon_core"] == "4.3.0"
    sha256 = &Base.encode16(:crypto.hash(:sha256, &1), case: :lower)
    assert sha256.(context.bytes) == context.fixture["store"]["sha256"]
    assert sha256.(context.sp3_text) == context.fixture["sp3"]["sha256"]
    assert bits(hd(SP3.epochs_j2000_seconds(context.product))) == bits(at(context.queries, 0.0).epoch)
  end

  test "known difference: opened version 2 stores keep the 4.3.0 cubic clocks", context do
    epochs = Enum.map(context.queries, & &1.epoch)
    {:ok, opened} = Interpolant.open(context.bytes)
    {:ok, from_path} = Interpolant.from_path(context.store_path)
    {:ok, checksum} = Interpolant.checksum(opened)
    {:ok, attested} = Interpolant.from_path_attested(context.store_path, checksum)

    for store <- [opened, from_path, attested] do
      batch = states(store, epochs, extrapolate: true)
      assert batch.statuses == Enum.map(context.queries, & &1.status)
      assert Enum.map(batch.clocks_s, &bits/1) == Enum.map(context.queries, & &1.clock_bits)
    end
  end

  test "known difference: interior clocks differ from the parsed product's linear clocks", context do
    {:ok, opened} = Interpolant.open(context.bytes)
    {:ok, parsed} = Interpolant.from_sp3(context.product)
    epochs = for offset <- [450.0, 4050.0, 8550.0], do: at(context.queries, offset).epoch
    store = states(opened, epochs)
    linear = states(parsed, epochs)

    assert store.statuses == [:valid, :valid, :valid]
    assert linear.statuses == [:valid, :valid, :valid]
    assert Enum.map(store.positions_ecef_m, &bits/1) == Enum.map(linear.positions_ecef_m, &bits/1)

    for {cubic, linear_clock} <- Enum.zip(store.clocks_s, linear.clocks_s) do
      refute bits(cubic) == bits(linear_clock)
    end
  end

  test "a version 2 store refuses an epoch before its first record unless extrapolation is stated", context do
    before_first = at(context.queries, -1.0)
    {:ok, opened} = Interpolant.open(context.bytes)
    {:ok, parsed} = Interpolant.from_sp3(context.product)

    stated = states(opened, [before_first.epoch], extrapolate: true)
    assert stated.statuses == [:valid]
    assert Enum.map(stated.clocks_s, &bits/1) == [before_first.clock_bits]

    for source <- [opened, parsed], opts <- [[], [extrapolate: false]] do
      assert %{statuses: [:gap], results: [{:error, :epoch_out_of_range}]} =
               states(source, [before_first.epoch], opts)
    end
  end

  test "a store written from the reparsed product reads linear clocks and honours extrapolate: false",
       context do
    {:ok, parsed} = Interpolant.from_sp3(context.product)
    {:ok, bytes} = Interpolant.artifact_bytes(context.product)
    assert store_version(bytes) == 3
    {:ok, rewritten} = Interpolant.open(bytes)
    epochs = Enum.map(context.queries, & &1.epoch)

    for opts <- [[], [extrapolate: false]] do
      expected = states(parsed, epochs, opts)
      actual = states(rewritten, epochs, opts)
      assert actual.statuses == expected.statuses
      assert actual.results == expected.results
      assert Enum.map(actual.clocks_s, &bits_or_nil/1) == Enum.map(expected.clocks_s, &bits_or_nil/1)
    end
  end

  defp bits_or_nil(nil), do: nil
  defp bits_or_nil(value), do: bits(value)
end

defmodule Sidereon.GNSS.CacheReadFailureTest do
  # A file of the cache that is there and cannot be read ends the fetch with
  # `:cache_read_failed`. Every request is answered by a function of the test; there
  # is no network.
  #
  # Not async: `setup_all` puts a wrapper in the place of the module that reads the
  # cache files, so that a test can act between the commit and the read.
  use ExUnit.Case, async: false

  alias Sidereon.GNSS.CachedFile
  alias Sidereon.GNSS.CachedFileOriginal
  alias Sidereon.GNSS.Data
  alias Sidereon.GNSS.Distribution
  alias Sidereon.TestSupport.ExactSp3Fixture

  @target ~N[2026-12-24 12:00:00]
  @original CachedFileOriginal
  @missing {:ok, 404, [], ""}
  @moduletag :tmp_dir

  setup_all do
    source = Path.expand("../lib/sidereon/gnss/cached_file.ex", __DIR__)
    {CachedFile, original, file} = :code.get_object_code(CachedFile)

    source
    |> File.read!()
    |> String.replace("defmodule Sidereon.GNSS.CachedFile do", "defmodule Sidereon.GNSS.CachedFileOriginal do")
    |> Code.compile_string()

    wrapper =
      quote do
        @moduledoc false
        def read(path) do
          result = unquote(@original).read(path)
          Process.get(:after_read, fn _path -> :ok end).(path)
          result
        end

        def read_committed(path, sha256) do
          before = Process.get(:before_read, fn _path -> :read end)

          case before.(path) do
            {:content, bytes} -> {:ok, bytes}
            _read -> unquote(@original).read_committed(path, sha256)
          end
        end
      end

    Code.put_compiler_option(:ignore_module_conflict, true)
    Module.create(CachedFile, wrapper, Macro.Env.location(__ENV__))
    Code.put_compiler_option(:ignore_module_conflict, false)

    on_exit(fn ->
      :code.purge(CachedFile)
      {:module, CachedFile} = :code.load_binary(CachedFile, file, original)
    end)
  end

  describe "a committed orbit product" do
    for {name, damage} <- [missing: :rm, unreadable: :folder, changed: :append],
        policy <- [:stop, :record],
        issue <- [nil, :all, 1] do
      test "that is #{name} ends it with #{policy} and common issue #{inspect(issue)}", %{tmp_dir: root} do
        damage = unquote(damage)
        before_read(&damage(damage, &1))
        opts = [on_center_error: unquote(policy)] ++ if(unquote(issue), do: [common_issue: unquote(issue)], else: [])

        assert {:error, {:cache_read_failed, name} = reason} = merge(root, archive(fn _file -> true end), opts)
        assert name =~ ~r/^ESA0OPSULT_20263581200_.*SP3$/
        assert Distribution.describe_failure(reason).type == "cache_read_failure"
        # Neither an older issue nor the next center is asked for.
        assert length(asked()) == 1
      end
    end

    test "from the cache is read by the same rule", %{tmp_dir: root} do
      client = archive(fn _file -> true end)
      assert {:ok, _merged, _report} = merge(root, client)
      before_read(&damage(:rm, &1))
      assert {:error, {:cache_read_failed, _name}} = merge(root, client, offline: true, on_center_error: :record)
    end
  end

  describe "a delivered product that does not parse" do
    test "at the only source ends the walk of its center", %{tmp_dir: root} do
      before_read(&if(&1 =~ "ESA0", do: {:content, "no orbit file"}))
      client = archive(fn _file -> true end)

      assert {:error, {:product_validation_failed, _}} = merge(root, client, on_center_error: :stop)
      assert length(asked()) == 1

      assert {:ok, _merged, report} = merge(root, client)
      assert [%{center: "esa_ult", reason: "product_validation_failure", source: :direct} = absent] = report.absent
      assert [%{outcome: "rejected", source: :direct}] = absent.attempts
      assert absent.filename =~ "20263581200"
      assert :ok = Data.verify_merge_report(stored(report))
    end

    test "at the second source keeps the older products", %{tmp_dir: root} do
      # The newest issue is only at CDDIS and does not parse there.
      before_read(&if(&1 =~ "20263581200", do: {:content, "no orbit file"}))
      client = archive(fn file -> file.issue == "0600" or (file.cddis? and file.issue == "1200") end)

      for {policy, folder} <- [stop: "a", record: "b"] do
        opts = [sources: [:direct, :nasa_cddis], on_center_error: policy]
        assert {:ok, _merged, report} = merge(Path.join(root, folder), client, opts)
        assert Enum.map(report.contributors, & &1.issue) == ["0600", "0600"]

        for contributor <- report.contributors do
          attempts = Enum.map(contributor.acquisition.attempts, &{&1.source, &1.error_type, &1.outcome})

          assert Enum.take(attempts, 2) == [
                   {:direct, :product_not_published, "not_published"},
                   {:nasa_cddis, :product_validation_failed, "rejected"}
                 ]

          # One center has an issue in between, which no source has.
          assert attempts |> Enum.drop(2) |> Enum.all?(&match?({_source, _type, "not_published"}, &1))
        end

        assert :ok = Data.verify_merge_report(stored(report))
      end
    end

    test "after another failure states the first one, and its report is accepted", %{tmp_dir: root} do
      # At CDDIS the newest issue of one center is a wrong file, and no older one parses.
      before_read(&if(&1 =~ "ESA0", do: {:content, "no orbit file"}))

      client =
        archive(fn file ->
          cond do
            file.token == "GFZ0" -> not file.cddis?
            not file.cddis? -> false
            file.issue == "1200" and file.date == ~D[2026-12-24] -> {:ok, 200, [], "<html></html>"}
            true -> true
          end
        end)

      for {issue, folder} <- [{[], "a"}, {[common_issue: 1], "b"}] do
        opts = [sources: [:direct, :nasa_cddis]] ++ issue
        assert {:ok, _merged, report} = merge(Path.join(root, folder), client, opts)
        assert [%{center: "esa_ult", reason: reason} = absent] = report.absent
        assert [_, %{outcome: "rejected"} | later] = absent.attempts
        assert reason == "error_document"
        if issue == [], do: assert(Enum.any?(later, &(&1.error_type == :product_validation_failed)))
        assert :ok = Data.verify_merge_report(stored(report))
      end
    end
  end

  test "an old cache entry behind an unreadable link is no miss", %{tmp_dir: root} do
    {:ok, product} = Data.ops_ultra_sp3(:esa_ult, ~D[2026-12-24], issue: "1200")
    {:ok, identity} = Distribution.identity(product)
    {:ok, path} = Distribution.cache_path(identity, :direct, cache_dir: root)
    File.mkdir_p!(Path.dirname(path))
    File.ln_s!(Path.basename(path), path)
    assert {:error, :eloop} = File.stat(path)

    opts = [sources: [:direct], cache_dir: root, retries: 1]
    assert {:error, {:cache_read_failed, _name}} = Data.fetch(product, [offline: true] ++ opts)
    # A download fills the entry, as after any other unreadable one.
    assert {:ok, _path} = Data.fetch(product, [http_client: archive(fn _file -> true end)] ++ opts)
  end

  describe "the caches of single files" do
    test "name the file that cannot be read", %{tmp_dir: root} do
      no_request = fn url, _opts -> flunk("no request expected: #{url}") end

      for {name, fetch, relpath} <- single_files(), offline <- [true, false], part <- ["", ".provenance.json"] do
        cache = Path.join(root, "#{name}-#{offline}-#{part}")
        path = Path.join(cache, relpath)
        File.mkdir_p!(Path.dirname(path))
        if part != "", do: File.write!(path, "content")
        File.mkdir!(path <> part)

        assert {name, fetch.(cache_dir: cache, offline: offline, http_client: no_request)} ==
                 {name, {:error, {:cache_read_failed, {:read, path <> part, :eisdir}}}}
      end
    end

    test "do not take a sidecar that is no JSON object for a failure", %{tmp_dir: root} do
      for {name, fetch, relpath} <- single_files(), {text, index} <- Enum.with_index(["{", "[]", "1", "{}"]) do
        cache = Path.join(root, "#{name}-#{index}")
        path = Path.join(cache, relpath)
        File.mkdir_p!(Path.dirname(path))
        File.write!(path, "content")
        File.write!(path <> ".provenance.json", text)
        assert {name, text, fetch.(cache_dir: cache, offline: true)} == {name, text, {:error, :offline_cache_miss}}
      end
    end

    test "return the content that was verified", %{tmp_dir: root} do
      page = "<html>status</html>"
      opts = [cache_dir: root, http_client: fn _url, _opts -> {:ok, 200, page} end]
      assert {:ok, ^page} = Data.fetch_navcen_constellation_status(opts)
      path = Path.join(root, "navcen/constellation.html")
      # The file changes after its check.
      Process.put(:after_read, &if(&1 == path, do: File.write!(path, "changed")))
      assert {:ok, ^page} = Data.fetch_navcen_constellation_status([offline: true] ++ opts)
      assert File.read!(path) == "changed"
    end

    test "do not take an unreadable marker for a missing tile", %{tmp_dir: root} do
      {:ok, relpath} = Data.dted_cache_relpath(36, -107)
      marker = Path.join(root, relpath <> ".no_coverage.json")
      File.mkdir_p!(marker)
      failure = {:cache_read_failed, {:read, marker, :eisdir}}

      for offline <- [true, false] do
        opts = [cache_dir: root, offline: offline, http_client: fn _url, _opts -> flunk("no request expected") end]
        assert {:error, ^failure} = Data.fetch_dted(36.5, -106.5, opts)
        assert {:ok, report} = Data.prefetch_dted_tiles(["N36W107"], opts)
        assert inspect(report.errors) =~ "cache_read_failed"
      end
    end
  end

  # --- helpers --------------------------------------------------------------

  defp single_files do
    {:ok, weather} = Data.space_weather_cache_relpath()
    {:ok, tile} = Data.dted_cache_relpath(36, -107)
    {:ok, gp} = Data.celestrak_gp_url({:group, "gps-ops"}, :json)
    {:ok, product} = Data.ops_ultra_sp3(:esa_ult, ~D[2026-12-24], issue: "1200")
    {:ok, orbit} = Data.canonical_filename(product)

    [
      {:weather, &Data.fetch_space_weather/1, weather},
      {:navcen, &Data.fetch_navcen_constellation_status/1, "navcen/constellation.html"},
      {:gp, &Data.fetch_celestrak_gp({:group, "gps-ops"}, :json, &1),
       "celestrak-gp/" <> Base.encode16(:crypto.hash(:sha256, gp), case: :lower)},
      {:terrain, &Data.fetch_dted(36.5, -106.5, &1), tile},
      {:product, &Data.fetch(product, &1), product.cache_filename || orbit}
    ]
  end

  defp before_read(fun), do: Process.put(:before_read, fun)

  defp damage(:rm, path), do: File.rm!(path)
  defp damage(:append, path), do: File.write!(path, File.read!(path) <> "\n")

  defp damage(:folder, path) do
    File.rm!(path)
    File.mkdir!(path)
  end

  defp merge(root, client, opts \\ []) do
    opts =
      Keyword.merge([on_center_error: :record, cache_dir: root, http_client: client, retries: 1, min_agree: 1], opts)

    Data.fetch_merged_sp3(@target, [:esa_ult, :gfz_ult], opts)
  end

  # `answer` says whether a file is there, or gives the response.
  defp archive(answer) do
    fn url, _request ->
      Process.put(:asked, [url | asked()])
      file = file(url)

      case answer.(file) do
        true -> {:ok, 200, [], product(file)}
        false -> @missing
        response -> response
      end
    end
  end

  defp asked, do: Process.get(:asked, [])

  defp file(url) do
    name = Path.basename(url)
    [_, day, span, sample | _] = String.split(name, "_")
    <<year::binary-size(4), day::binary-size(3), issue::binary-size(4)>> = day

    %{
      cddis?: String.starts_with?(url, "https://cddis.nasa.gov/"),
      token: binary_part(name, 0, 4),
      date: Date.add(Date.new!(String.to_integer(year), 1, 1), String.to_integer(day) - 1),
      issue: issue,
      span_s: String.to_integer(binary_part(span, 0, 2)) * 86_400,
      sample_s: String.to_integer(binary_part(sample, 0, 2)) * 60
    }
  end

  defp product(file) do
    agency = %{"ESA0" => "ESOC", "GFZ0" => "GFZ"}[file.token]

    file.date
    |> ExactSp3Fixture.build(issue: file.issue, span_s: file.span_s, sample_s: file.sample_s, agency: agency)
    |> :zlib.gzip()
  end

  defp stored(report), do: report |> Data.merge_report_to_map() |> Jason.encode!() |> Jason.decode!()
end

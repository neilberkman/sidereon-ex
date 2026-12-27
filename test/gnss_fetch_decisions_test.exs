defmodule Sidereon.GNSS.FetchDecisionsTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias Sidereon.GNSS.Data
  alias Sidereon.GNSS.Distribution
  alias Sidereon.GNSS.Distribution.EarthdataAuth
  alias Sidereon.GNSS.ExactCache
  alias Sidereon.TestSupport.ExactSp3Fixture

  @date ~D[2026-07-12]
  @target ~N[2026-07-12 06:30:00]
  @archive_host "cddis.nasa.gov"
  @login_host "urs.earthdata.nasa.gov"
  @old_date ~D[2022-11-26]
  @old_url "https://cddis.nasa.gov/archive/gnss/products/2237/igs22376.sp3.Z"
  @old_fixture Path.join(__DIR__, "fixtures/gnss_data/igs22376.sp3.Z.b64")
  @ionex_fixture Path.join(__DIR__, "fixtures/synthetic_2map_7x7.20i")
  @moduletag :tmp_dir

  # --- redirects ------------------------------------------------------------

  describe "redirects of an authenticated fetch" do
    test "an http callback is asked over https with the credentials of its host", %{tmp_dir: root} do
      {:ok, url} = Distribution.cddis_url(final_identity())
      http_callback = String.replace(url, "https://", "http://") <> "?code=callback-secret"
      body = :zlib.gzip(sp3(@date))

      client =
        recording(fn
          ^url, _headers ->
            redirect("https://#{@login_host}/oauth/authorize?a=1", "archive=one; Secure")

          "https://#{@login_host}" <> _, _headers ->
            redirect(http_callback, "login=two; Secure")

          "https://#{@archive_host}" <> _, _headers ->
            {:ok, 200, [], body}
        end)

      assert {:ok, result} = acquire_cddis(root, client, EarthdataAuth.bearer("bearer-secret"))

      assert [{first, first_headers}, {login, login_headers}, {callback, callback_headers}] = requests()
      assert Enum.all?([first, login, callback], &String.starts_with?(&1, "https://"))
      assert callback == url <> "?code=callback-secret"

      assert Enum.map([first_headers, login_headers, callback_headers], & &1["authorization"]) ==
               List.duplicate("Bearer bearer-secret", 3)

      assert Enum.map([first_headers, login_headers, callback_headers], & &1["cookie"]) == [nil, nil, "archive=one"]
      assert_no_secret(result)
      assert_no_secret(File.read!(result.path <> ".provenance.json"))
    end

    test "a user name and password go to the login host alone", %{tmp_dir: root} do
      netrc = Path.join(root, "netrc")
      File.write!(netrc, "machine #{@login_host} login someone password netrc-secret\n")
      {:ok, url} = Distribution.cddis_url(final_identity())
      body = :zlib.gzip(sp3(@date))

      client =
        recording(fn
          ^url, _headers -> redirect("https://#{@login_host}/oauth/authorize?a=1")
          "https://#{@login_host}" <> _, _headers -> redirect(url <> "?code=callback-secret")
          _url, _headers -> {:ok, 200, [], body}
        end)

      assert {:ok, result} = acquire_cddis(root, client, EarthdataAuth.netrc(netrc))
      basic = "Basic " <> Base.encode64("someone:netrc-secret")
      assert Enum.map(requests(), fn {_url, headers} -> headers["authorization"] end) == [nil, basic, nil]
      assert_no_secret(result)
    end

    test "a foreign host is not asked", %{tmp_dir: root} do
      {:ok, url} = Distribution.cddis_url(final_identity())

      for {location, index} <-
            Enum.with_index([
              "https://example.org/a?token=callback-secret",
              "http://example.org/a",
              "http://#{@archive_host}:8080/a",
              "https://#{@archive_host}.example.org/a",
              "ftp://#{@archive_host}/a",
              ""
            ]) do
        client = recording(fn _url, _headers -> redirect(location) end)

        assert {:error, {:redirect_policy_failure, 302, ^url} = reason} =
                 acquire_cddis(Path.join(root, "#{index}"), client, EarthdataAuth.bearer("bearer-secret"))

        assert [{^url, _headers}] = requests()
        assert_no_secret(reason)
      end
    end

    test "a cookie set without Secure is sent over https only", %{tmp_dir: root} do
      {:ok, url} = Distribution.cddis_url(final_identity())
      http_url = String.replace(url, "https://", "http://")
      body = :zlib.gzip(sp3(@date))

      client =
        recording(fn
          ^url, _headers -> redirect(http_url <> "?next=1", "plain=cookie-secret")
          _url, _headers -> {:ok, 200, [], body}
        end)

      assert {:ok, result} = acquire_cddis(root, client, EarthdataAuth.bearer("bearer-secret"))
      assert [{^url, _}, {next, %{"cookie" => "plain=cookie-secret"}}] = requests()
      assert next == url <> "?next=1"
      assert_no_secret(result)
    end

    test "an endless redirect ends at the core's limit", %{tmp_dir: root} do
      client = recording(fn _url, _headers -> redirect("http://#{@archive_host}/again") end)

      assert {:error, {:redirect_policy_failure, 302, _url}} =
               acquire_cddis(root, client, EarthdataAuth.bearer("bearer-secret"))

      limit = Sidereon.NIF.core_option_defaults().downloads.max_redirects
      assert length(requests()) == limit + 1
    end
  end

  # --- ordered sources ------------------------------------------------------

  describe "ordered sources of a catalog fetch" do
    test "the next source is asked after an absence and the attempt names its source", %{tmp_dir: root} do
      client = by_host(%{@archive_host => {:ok, 200, [], :zlib.gzip(sp3(@date))}}, {:ok, 404, [], ""})
      opts = [cache_dir: root, http_client: client, retries: 1]

      assert {:ok, _merged, report} =
               Data.fetch_merged_sp3(@date, [:cod], [sources: [:direct, :nasa_cddis]] ++ opts)

      assert [contributor] = report.contributors
      assert contributor.artifact_identity.distribution_source == :nasa_cddis

      assert [%{source: :direct, error_type: :product_not_published, status: 404}] =
               contributor.acquisition.attempts

      assert :ok = Data.verify_merge_report(report)
      map = report |> Data.merge_report_to_map() |> Jason.encode!() |> Jason.decode!()
      assert :ok = Data.verify_merge_report(map)
    end

    test "an ultra-rapid product from the second source verifies", %{tmp_dir: root} do
      client =
        client_for(fn url, identity ->
          if String.contains?(url, @archive_host), do: {:ok, 200, [], ultra(identity)}, else: {:ok, 404, [], ""}
        end)

      assert {:ok, _merged, report} =
               Data.fetch_merged_sp3(@target, [:esa_ult],
                 sources: [:direct, :nasa_cddis],
                 cache_dir: root,
                 http_client: client,
                 retries: 1
               )

      assert [%{artifact_identity: %{distribution_source: :nasa_cddis}}] = report.contributors
      assert :ok = Data.verify_merge_report(report)

      assert :ok =
               report |> Data.merge_report_to_map() |> Jason.encode!() |> Jason.decode!() |> Data.verify_merge_report()
    end

    test "a source that cannot be used does not stop the list, a refused one does", %{tmp_dir: root} do
      product = final_product()

      busy = by_host(%{@archive_host => {:ok, 200, [], :zlib.gzip(sp3(@date))}}, {:ok, 503, [], ""})
      opts = [cache_dir: Path.join(root, "busy"), http_client: busy, retries: 1]
      assert {:ok, path} = Data.fetch(product, [sources: [:direct, :nasa_cddis]] ++ opts)
      {:ok, entry} = Distribution.cache_path(final_identity(), :nasa_cddis, Keyword.take(opts, [:cache_dir]))
      assert String.starts_with?(path, Path.dirname(entry))

      denied = by_host(%{@archive_host => {:ok, 403, [], ""}}, {:ok, 200, [], :zlib.gzip(sp3(@date))})
      opts = [cache_dir: Path.join(root, "denied"), http_client: denied, retries: 1]

      assert {:error, {:authorization_denied, 403, _url}} =
               Data.fetch(product, [sources: [:nasa_cddis, :direct]] ++ opts)
    end

    test "the deciding failure is returned when no source has the product", %{tmp_dir: root} do
      product = final_product()

      for {direct, archive, expected} <- [
            {404, 404, {:product_not_published, 404}},
            {404, 503, {:http_status, 503}},
            {410, 404, {:retired_endpoint, 410}},
            {404, 401, {:authentication_required, 401}}
          ] do
        client = by_host(%{@archive_host => {:ok, archive, [], ""}}, {:ok, direct, [], ""})
        opts = [cache_dir: Path.join(root, "#{direct}-#{archive}"), http_client: client, retries: 1]
        assert {:error, {type, status, _url}} = Data.fetch(product, [sources: [:direct, :nasa_cddis]] ++ opts)
        assert {type, status} == expected
      end
    end

    test "IONEX candidates are asked from the sources", %{tmp_dir: root} do
      client = by_host(%{@archive_host => {:ok, 200, [], :zlib.gzip(ionex(@date))}}, {:ok, 404, [], ""})

      assert {:ok, path} =
               Data.fetch_ionex(:cod_rap, @date,
                 sources: [:direct, :nasa_cddis],
                 cache_dir: root,
                 http_client: client,
                 retries: 1
               )

      assert path =~ "/nasa_cddis/ionex/"
    end

    test "both lines of the predicted IONEX are asked with :cross_line", %{tmp_dir: root} do
      parent = self()

      client = fn url, _opts ->
        send(parent, {:asked, Path.basename(url)})
        {:ok, 404, [], ""}
      end

      fetch = &Data.fetch_ionex("cod_prd1", ~D[2026-07-12], [cache_dir: root, http_client: client, retries: 1] ++ &1)

      assert {:error, _} = fetch.(cross_line: true, lookback: 0)
      assert_received {:asked, "COD0OPSP0D" <> _}
      assert_received {:asked, "COD0OPSP1D" <> _}

      assert {:error, _} = fetch.(cross_line: false, lookback: 0)
      assert_received {:asked, "COD0OPS" <> _}
      refute_received {:asked, _}
    end

    test "a list with another source, a repeated one or none is refused", %{tmp_dir: root} do
      for sources <- [[], [:direct, :direct], [:in_memory], [:elsewhere], :direct] do
        opts = [sources: sources, cache_dir: root, http_client: fn _url, _opts -> flunk("asked") end]
        assert {:error, {:invalid_option, :sources}} = Data.fetch(final_product(), opts)
        assert {:error, {:invalid_option, :sources}} = Data.fetch_merged_sp3(@date, [:cod], opts)
        assert {:error, {:invalid_option, :sources}} = Data.fetch_ionex(:cod_rap, @date, opts)
      end
    end
  end

  # --- a cache of a version before 0.33.0 ------------------------------------

  describe "a merge from a cache that a version before 0.33.0 filled" do
    test "states the address of that time, and its report is accepted", %{tmp_dir: root} do
      client = fn _url, _opts -> {:ok, 200, [], :zlib.gzip(sp3(@date))} end
      {:ok, request} = Data.request(final_product(), [:direct])
      {:ok, fetched} = Data.acquire(request, cache_dir: Path.join(root, "now"), http_client: client)
      today = fetched.provenance.original_url
      former = String.replace(today, "https://www.aiub.unibe.ch/download/", "http://ftp.aiub.unibe.ch/")

      # Those versions kept three plain files below this folder.
      {:ok, path} = Distribution.cache_path(final_identity(), :direct, cache_dir: Path.join(root, "former"))

      fields = [
        ~w(sp3 cod COD final MGX 0 2026-07-12 0000 01D 05M),
        final_product() |> Data.canonical_filename() |> elem(1)
      ]

      payload = Enum.join(List.flatten(fields) ++ ["SP3", "", ""], <<0>>)
      key = :sha256 |> :crypto.hash(payload) |> Base.encode16(case: :lower) |> binary_part(0, 20)
      assert Path.dirname(path) == Path.join([root, "former", "products/v1/direct/sp3", "cod-final-" <> key])

      File.mkdir_p!(Path.dirname(path))
      File.write!(path, File.read!(fetched.path))
      File.write!(path <> ".archive", File.read!(fetched.path <> ".archive"))
      provenance = String.replace(File.read!(fetched.path <> ".provenance.json"), today, former)
      File.write!(path <> ".provenance.json", provenance)

      assert {:ok, _merged, report} =
               Data.fetch_merged_sp3(@date, [:cod], cache_dir: Path.join(root, "former"), offline: true)

      record = stored(report)
      assert get_in(record, acquisition(0, "original_url")) == former
      assert :ok = Data.verify_merge_report(record)
    end
  end

  # --- failed centers -------------------------------------------------------

  describe "a failed center" do
    setup %{tmp_dir: root} do
      client =
        client_for(fn _url, identity ->
          case identity.analysis_center do
            "esa_ult" -> {:ok, 200, [], ultra(identity)}
            "igs_ult" -> {:ok, 500, [], ""}
            "gfz_ult" -> {:ok, 200, [], :zlib.gzip("no product")}
          end
        end)

      {:ok, opts: [cache_dir: root, http_client: client, retries: 1]}
    end

    test "stops the fetch by default", %{opts: opts} do
      assert {:error, {:http_status, 500, _url}} = Data.fetch_merged_sp3(@target, [:esa_ult, :igs_ult], opts)

      assert {:error, {:http_status, 500, _url}} =
               Data.fetch_merged_sp3(@target, [:esa_ult, :igs_ult], [on_center_error: :stop] ++ opts)
    end

    test "is asked again after the stated wait", %{opts: opts} do
      for key <- [:backoff, :backoff_s] do
        started = System.monotonic_time(:millisecond)
        opts = [{key, 0.8} | Keyword.put(opts, :retries, 2)]
        assert {:error, {:http_status, 500, _url}} = Data.fetch_merged_sp3(@target, [:igs_ult], opts)
        # The default wait is 0.5 s.
        assert System.monotonic_time(:millisecond) - started >= 800
      end
    end

    test "is recorded with its reason on request", %{opts: opts} do
      assert {:ok, _merged, report} =
               Data.fetch_merged_sp3(@target, [:igs_ult, :esa_ult, :gfz_ult], [on_center_error: :record] ++ opts)

      assert Enum.map(report.contributors, & &1.center) == ["esa_ult"]

      assert [
               %{center: "igs_ult", reason: "http_status", http_status: 500, detail: nil},
               %{center: "gfz_ult", reason: "product_validation_failure", http_status: nil, detail: nil}
             ] = report.absent

      assert :ok = Data.verify_merge_report(report)

      assert :ok =
               report |> Data.merge_report_to_map() |> Jason.encode!() |> Jason.decode!() |> Data.verify_merge_report()
    end

    test "an empty result and refused options still end the fetch", %{opts: opts} do
      record = [on_center_error: :record] ++ opts
      assert {:error, {:no_products, [%{center: "igs_ult"}]}} = Data.fetch_merged_sp3(@target, [:igs_ult], record)
      assert {:error, {:unknown_center, "nowhere"}} = Data.fetch_merged_sp3(@target, [:nowhere, :esa_ult], record)

      assert {:error, {:invalid_option, :on_center_error}} =
               Data.fetch_merged_sp3(@target, [:esa_ult], [on_center_error: :ignore] ++ opts)

      # A refusal that only the fetch of a center finds is no failure of the center.
      assert Data.fetch_merged_sp3(@target, [:igs_ult, :esa_ult], [max_archive_bytes: 0] ++ record) ==
               {:error, {:invalid_option, :max_archive_bytes}}

      assert {:error, {:http_client_failure, :invalid_option, _url}} =
               Data.fetch_merged_sp3(@target, [:igs_ult, :esa_ult], Keyword.put(record, :http_client, :none))
    end
  end

  # --- walk over candidates --------------------------------------------------

  @both [sources: [:direct, :nasa_cddis]]

  describe "a walk over candidates" do
    test "goes on when one source has it not and the other fails", %{tmp_dir: root} do
      for {name, answer, type, status, detail} <- [
            {"401", {:ok, 401, [], ""}, :authentication_required, 401, nil},
            {"403", {:ok, 403, [], ""}, :authorization_denied, 403, nil},
            {"410", {:ok, 410, [], ""}, :retired_endpoint, 410, nil},
            {"429", {:ok, 429, [], ""}, :http_status, 429, nil},
            {"503", {:ok, 503, [], ""}, :http_status, 503, nil},
            {"timeout", {:error, :timeout}, :transport, nil, "timeout"},
            {"refused", {:error, :econnrefused}, :transport, nil, "connection"}
          ],
          order <- [[:direct, :nasa_cddis], [:nasa_cddis, :direct]] do
        client = walk_client(%{"0000" => :product}, answer)
        opts = [sources: order] ++ walk_opts(Path.join(root, "#{name}-#{hd(order)}"), client)

        assert {:ok, _merged, report} = Data.fetch_merged_sp3(@target, [:esa_ult], opts)
        assert [%{issue: "0000", acquisition: %{attempts: attempts}}] = report.contributors

        failures = for %{error_type: ^type} = made <- attempts, do: made
        assert Enum.all?(failures, &match?(%{status: ^status, detail: ^detail}, &1))
        assert Enum.all?(failures, &(&1.url =~ @archive_host))
        asked = Enum.count(requests(), fn {url, _headers} -> url =~ @archive_host end)
        assert length(failures) == asked
        # Only a source that has withdrawn a product is asked again.
        again = type == :retired_endpoint and hd(order) == :nasa_cddis
        assert asked == if(again, do: 2, else: 1)

        assert :ok = Data.verify_merge_report(report)
        assert %{"schema_version" => 6} = record = stored(report)
        assert :ok = Data.verify_merge_report(record)
      end
    end

    test "goes on after a rejection at the second source, if the first one has it not", %{tmp_dir: root} do
      page = {:ok, 200, [], "<html></html>"}

      for {name, answer, type} <- [
            {"400", {:ok, 400, [], ""}, :http_status},
            {"page", page, :error_document},
            {"redirect", redirect("https://example.org/"), :redirect_policy_failure},
            {"content", {:ok, 200, [], :zlib.gzip("no orbit file")}, :product_validation_failed}
          ] do
        client = walk_client(%{"0000" => :product}, answer)
        opts = @both ++ walk_opts(Path.join(root, name), client)
        assert {:ok, _merged, report} = Data.fetch_merged_sp3(@target, [:esa_ult], opts)
        assert [%{issue: "0000", acquisition: %{attempts: attempts}} = made] = report.contributors
        assert made.artifact_identity.distribution_source == :direct

        # Both sources are asked for every newer candidate.
        for pair <- Enum.chunk_every(attempts, 2) do
          assert [
                   %{source: :direct, error_type: :product_not_published, outcome: "not_published"},
                   %{source: :nasa_cddis, error_type: ^type, outcome: "rejected"}
                 ] = pair
        end

        assert :ok = report |> stored() |> Data.verify_merge_report()

        # Without a product the first failure is the result.
        client = walk_client(%{}, answer)
        opts = [on_center_error: :record] ++ @both ++ walk_opts(Path.join(root, name <> " none"), client)
        assert {:error, {:no_products, [absent]}} = Data.fetch_merged_sp3(@target, [:esa_ult], opts)
        assert absent.reason == Distribution.failure_name(type)
        assert absent.source == :nasa_cddis
        assert [_, %{url: url, status: status} | _] = absent.attempts
        assert absent.http_status == status
        assert is_nil(url) or absent.url == url
        assert length(absent.attempts) >= 4
      end
    end

    test "ends at a rejection when no earlier source has said that it has it not", %{tmp_dir: root} do
      for {first, index} <- Enum.with_index([400, 410, 503]) do
        client =
          recording(fn url, _headers ->
            {:ok, if(String.contains?(url, @archive_host), do: 400, else: first), [], ""}
          end)

        opts = @both ++ walk_opts(Path.join(root, "#{index}"), client)
        assert {:error, {:http_status, 400, url}} = Data.fetch_merged_sp3(@target, [:esa_ult], opts)
        asked = requests()
        assert length(asked) == if(first == 400, do: 1, else: 2)
        assert {^url, _headers} = List.last(asked)
      end
    end

    test "asks the other source for the older candidates when the first one is down", %{tmp_dir: root} do
      client =
        recording(fn url, _headers ->
          file = ultra_file(url)

          cond do
            not String.contains?(url, @archive_host) -> {:ok, 503, [], ""}
            file.issue == "0000" -> {:ok, 200, [], ultra(file)}
            true -> {:ok, 404, [], ""}
          end
        end)

      assert {:ok, _merged, report} = Data.fetch_merged_sp3(@target, [:esa_ult], @both ++ walk_opts(root, client))
      assert [%{issue: "0000", artifact_identity: %{distribution_source: :nasa_cddis}} = made] = report.contributors
      assert %{error_type: :http_status, source: :direct} = hd(made.acquisition.attempts)
      assert Enum.count(requests(), fn {url, _headers} -> not String.contains?(url, @archive_host) end) == 1
      assert :ok = report |> stored() |> Data.verify_merge_report()
    end

    test "without a product ends with the first failure, stated with its own address", %{tmp_dir: root} do
      client = walk_client(%{}, {:ok, 503, [], ""})
      opts = @both ++ walk_opts(root, client)
      assert {:error, {:http_status, 503, url}} = Data.fetch_merged_sp3(@target, [:esa_ult], opts)
      asked = requests()
      assert [{first, _}, {^url, _} | older] = asked
      assert length(older) > 1 and Enum.all?(older, fn {url, _headers} -> not String.contains?(url, @archive_host) end)

      record = [on_center_error: :record] ++ opts
      assert {:error, {:no_products, [absent]}} = Data.fetch_merged_sp3(@target, [:esa_ult], record)
      assert %{reason: "http_status", http_status: 503, url: ^url, detail: nil} = absent
      assert Path.basename(first) == absent.filename <> ".gz"
    end

    test "ends when no source says that the product is not there", %{tmp_dir: root} do
      down = recording(fn _url, _headers -> {:error, :timeout} end)
      opts = walk_opts(root, down)
      assert {:error, {:transport, :timeout, url}} = Data.fetch_merged_sp3(@target, [:esa_ult], opts)
      assert [{^url, _headers}] = requests()

      assert {:error, {:transport, :timeout, ^url}} = Data.fetch_merged_sp3(@target, [:esa_ult], @both ++ opts)
      assert [{^url, _}, _second] = requests()

      retired = recording(fn _url, _headers -> {:ok, 410, [], ""} end)

      assert {:error, {:retired_endpoint, 410, _}} =
               Data.fetch_merged_sp3(@target, [:esa_ult], walk_opts(root, retired))

      assert [_only] = requests()
    end

    test "ends at once at a failure that no source may cover up", %{tmp_dir: root} do
      # An archive that takes no credentials refuses, also with a login stated.
      for {status, type} <- [{400, :http_status}, {401, :authentication_failed}, {403, :authorization_denied}] do
        client = recording(fn _url, _headers -> {:ok, status, [], ""} end)
        opts = @both ++ [earthdata_auth: EarthdataAuth.bearer("bearer-secret")] ++ walk_opts(root, client)
        assert {:error, {^type, ^status, _url}} = Data.fetch_merged_sp3(@target, [:esa_ult], opts)
        assert [_only] = requests()
      end
    end

    test "counts a login page and unusable credentials as a failed login", %{tmp_dir: root} do
      empty = Path.join(root, "empty")
      File.write!(empty, "machine example.org login someone password netrc-secret\n")
      page = {:ok, 200, [{"content-type", "text/html"}], "<html></html>"}

      for {name, auth, type, status} <- [
            {"page", EarthdataAuth.bearer("bearer-secret"), :invalid_content_type, nil},
            {"missing", EarthdataAuth.netrc(Path.join(root, "none")), :authentication_failed, nil},
            {"no entry", EarthdataAuth.netrc(empty), :authentication_required, nil}
          ] do
        client =
          recording(fn url, _headers ->
            cond do
              String.contains?(url, @login_host) -> page
              String.contains?(url, @archive_host) -> redirect("https://#{@login_host}/oauth/authorize?a=1")
              ultra_file(url).issue == "0000" -> {:ok, 200, [], ultra(ultra_file(url))}
              true -> {:ok, 404, [], ""}
            end
          end)

        opts = @both ++ [earthdata_auth: auth] ++ walk_opts(Path.join(root, "c " <> name), client)
        assert {:ok, _merged, report} = Data.fetch_merged_sp3(@target, [:esa_ult], opts)
        assert [%{issue: "0000", acquisition: %{attempts: attempts}}] = report.contributors

        assert [%{status: ^status, url: "https://#{@login_host}/" <> _}] =
                 Enum.filter(attempts, &(&1.error_type == type))

        assert :ok = report |> stored() |> Data.verify_merge_report()
        assert_no_secret(report)
      end
    end

    test "every reason has a name of the core, and the own cache is told from a source" do
      names = Map.new(Sidereon.NIF.data_acquisition_failure_kinds())
      url = "https://example.org/a"

      for {reason, name} <- [
            {{:transport, :ftp_perm, url}, "transport_failure"},
            {{:http_status, 700, url}, "transport_failure"},
            {{:http_client_failure, :raised, url}, "http_client_failure"},
            {{:malformed_url, url}, "malformed_url"},
            {{:unsupported_distribution, :nasa_cddis, "sp3"}, "unsupported_distribution"},
            {{:content_length_mismatch, 1, 2, url}, "content_length_mismatch"},
            {{:download_size_exceeded, 1}, "download_size_exceeded"},
            {{:decompression_failed, :a}, "decompression_failure"},
            {{:product_validation_failed, :a}, "product_validation_failure"},
            {{:checksum_mismatch, "a", "b"}, "checksum_mismatch"},
            {{:error_document, url}, "error_document"},
            {:offline_cache_miss, "offline_cache_miss"},
            {:unforeseen, "unclassified_failure"},
            {{:cache_read_failed, "a"}, "cache_read_failure"},
            {{:cache_write_failed, {:lock_timeout, "a"}}, "cache_write_failure"},
            {:single_flight_timeout, "cache_write_failure"},
            # Of the plain fetches
            {{:http_status, 503, url}, "http_status"},
            {{:not_found_on_archive, url}, "product_not_published"},
            {{:http_status, 410, url}, "retired_endpoint"},
            {{:redirect_not_allowed, 302, url}, "redirect_policy_failure"},
            {{:network, "text"}, "transport_failure"},
            {{:network, {:ftp, :timeout}}, "transport_failure"},
            {{:decompress, :a}, "decompression_failure"},
            {{:cache_not_writable, "a"}, "cache_write_failure"},
            {:single_flight_ownership_lost, "cache_write_failure"}
          ] do
        assert %{type: ^name} = Distribution.describe_failure(reason)
        assert Distribution.own_host_failure?(reason) == Map.fetch!(names, name)
        assert Map.fetch!(names, name) == String.starts_with?(name, "cache_")
      end
    end

    test "a described failure has a public address or none" do
      for {given, stated} <- [
            {"https://someone:secret@example.org/a/b.gz?token=secret#secret", "https://example.org/a/b.gz"},
            {"ftp://someone:secret@example.org/a", "ftp://example.org/a"},
            {"https://example.org:8443/a", "https://example.org:8443/a"},
            {"file:///a", nil},
            {"no address", nil},
            {nil, nil}
          ],
          reason <- [
            {:transport, :timeout, given},
            {:http_status, 503, given},
            {:http_client_failure, :raised, given},
            {:malformed_url, given},
            {:content_length_mismatch, 1, 2, given},
            {:invalid_content_type, "text/html", given},
            {:error_document, given}
          ] do
        assert Distribution.describe_failure(reason).url == stated
      end
    end

    test "a failure of the own cache ends the fetch with either policy", %{tmp_dir: root} do
      file = Path.join(root, "file")
      File.write!(file, "")
      client = fn _url, _opts -> flunk("asked") end

      for policy <- [:stop, :record] do
        opts = [on_center_error: policy] ++ walk_opts(file, client)
        assert {:error, {:cache_write_failed, _detail}} = Data.fetch_merged_sp3(@target, [:esa_ult], opts)
      end
    end

    test "a source that does not carry the product is named so", %{tmp_dir: root} do
      opts = issue_opts(root, %{"wum_nrt" => ["0600"], "igs_ult" => ["0600"]})

      assert {:ok, _merged, report} =
               Data.fetch_merged_sp3(@target, [:wum_nrt], [sources: [:nasa_cddis, :direct]] ++ opts)

      assert [%{acquisition: %{attempts: [%{error_type: :unsupported_distribution, source: :nasa_cddis}]}}] =
               report.contributors

      assert :ok = report |> stored() |> Data.verify_merge_report()

      cddis = [sources: [:nasa_cddis]] ++ Keyword.put(opts, :cache_dir, Path.join(root, "cddis"))
      record = [on_center_error: :record] ++ cddis
      assert {:ok, _merged, report} = Data.fetch_merged_sp3(@target, [:wum_nrt, :igs_ult], record)
      assert [%{reason: "unsupported_distribution", http_status: nil, detail: nil}] = report.absent
      assert :ok = report |> stored() |> Data.verify_merge_report()
      assert {:error, {:unsupported_product, _detail}} = Data.fetch_merged_sp3(@target, [:wum_nrt, :igs_ult], cddis)
    end

    test "each recorded failure has the name of an attempt and verifies", %{tmp_dir: root} do
      for {name, answer, expected} <- [
            {"timeout", {:error, :timeout}, {"transport_failure", nil, "timeout"}},
            {"number", {:ok, 700, [], ""}, {"transport_failure", nil, "http_700"}},
            {"401", {:ok, 401, [], ""}, {"authentication_required", 401, nil}},
            {"410", {:ok, 410, [], ""}, {"retired_endpoint", 410, nil}},
            {"redirect", redirect("https://example.org/a"), {"redirect_policy_failure", 302, nil}},
            {"page", {:ok, 200, [{"content-type", "text/html"}], "a"}, {"invalid_content_type", nil, nil}},
            {"client", :nothing, {"http_client_failure", nil, "invalid_response"}},
            {"archive", {:ok, 200, [], "\x1F\x8B"}, {"decompression_failure", nil, nil}}
          ] do
        client =
          client_for(fn _url, file ->
            if file.analysis_center == "igs_ult", do: {:ok, 200, [], ultra(file)}, else: answer
          end)

        opts = [on_center_error: :record] ++ walk_opts(Path.join(root, name), client)
        assert {:ok, _merged, report} = Data.fetch_merged_sp3(@target, [:esa_ult, :igs_ult], opts)
        assert [%{reason: reason, http_status: status, detail: detail}] = report.absent
        assert {reason, status, detail} == expected
        assert :ok = Data.verify_merge_report(report)
        record = stored(report)
        assert :ok = Data.verify_merge_report(record)

        absent = ["absent", Access.at(0)]
        refused = {:error, {:invalid_field, {{:absent, 0}, :reason}}}

        for own <- ["cache_read_failure", "cache_write_failure", "unclassified", "timeout"] do
          changed = record |> put_in(absent ++ ["reason"], own) |> pop_detail(absent)
          assert Data.verify_merge_report(changed) == refused
        end

        # The names are not those of schema 3.
        assert {:error, _reason} = Data.verify_merge_report(%{record | "schema_version" => 3})
      end
    end

    test "IONEX returns an older map with a warning", %{tmp_dir: root} do
      older = Date.add(@date, -1)

      client = fn url, _opts ->
        cond do
          String.contains?(url, @archive_host) -> {:ok, 503, [], ""}
          String.contains?(url, "2026192") -> {:ok, 200, [], :zlib.gzip(ionex(older))}
          true -> {:ok, 404, [], ""}
        end
      end

      opts = walk_opts(root, client)
      log = capture_log(fn -> assert {:ok, _path} = Data.fetch_ionex(:cod_rap, @date, @both ++ opts) end)
      assert log =~ "failure at a newer candidate" and log =~ "http_status at https://#{@archive_host}"

      # The same map without a failure.
      assert capture_log(fn -> assert {:ok, _path} = Data.fetch_ionex(:cod_rap, @date, opts) end) == ""

      none = by_host(%{@archive_host => {:ok, 503, [], ""}}, {:ok, 404, [], ""})
      opts = @both ++ walk_opts(Path.join(root, "none"), none)
      assert {:error, {:http_status, 503, _url}} = Data.fetch_ionex(:cod_rap, @date, opts)
    end

    test "a common issue is searched with the rule", %{tmp_dir: root} do
      client = fn issues ->
        recording(fn url, _headers ->
          file = ultra_file(url)

          cond do
            String.contains?(url, @archive_host) -> {:ok, 503, [], ""}
            file.date == @date and file.issue in issues[file.analysis_center] -> {:ok, 200, [], ultra(file)}
            true -> {:ok, 404, [], ""}
          end
        end)
      end

      centers = [:esa_ult, :igs_ult]
      opts = &([common_issue: &1] ++ @both ++ walk_opts(Path.join(root, "#{&1}-#{&2}"), client.(&3)))
      late = %{"esa_ult" => ["0600", "0000"], "igs_ult" => ["0000"]}

      # The center without the newest issue is asked for the older one.
      assert {:ok, _merged, report} = Data.fetch_merged_sp3(@target, centers, opts.(:all, 1, late))
      assert Enum.map(report.contributors, & &1.issue) == ["0000", "0000"]
      assert [_, %{acquisition: %{attempts: [_not_there, %{error_type: :http_status} | _]}}] = report.contributors
      # The second source is asked once.
      asked = for {url, _headers} <- requests(), url =~ @archive_host, do: ultra_file(url).analysis_center
      assert asked == ["igs_ult"]
      assert :ok = report |> stored() |> Data.verify_merge_report()

      # One that lacks the selected issue is absent with its failure, with :stop too.
      assert {:ok, _merged, report} = Data.fetch_merged_sp3(@target, centers, opts.(1, 2, late))
      assert [%{center: "igs_ult", reason: "http_status", http_status: 503, url: url}] = report.absent
      assert url =~ @archive_host and url =~ "0600"

      # Without a common issue.
      none = opts.(:all, 3, %{"esa_ult" => ["0600"], "igs_ult" => []})
      assert {:error, {:http_status, 503, _url}} = Data.fetch_merged_sp3(@target, centers, none)

      assert {:error, {:no_common_issue, [%{reason: "http_status"}, %{reason: "http_status"}]}} =
               Data.fetch_merged_sp3(@target, centers, [on_center_error: :record] ++ none)
    end

    # igs_ult lacks 0600, and its walk ends at 0000. esa_ult has 0600, which is selected.
    for {name, second, older, expected} <- [
          {"after an absence", {:ok, 404, [], ""}, {:ok, 400, [], ""}, {"http_status", 400}},
          {"after a failure it went past", {:ok, 503, [], ""}, :no_product, {"product_validation_failure", nil}}
        ] do
      @tag second: second, older: older, expected: expected
      test "a center states the failure that ended its walk #{name}", %{tmp_dir: root} = context do
        older = if context.older == :no_product, do: {:ok, 200, [], :zlib.gzip("no product")}, else: context.older

        client =
          client_for(fn url, file ->
            cond do
              file.analysis_center == "esa_ult" and file.issue == "0600" -> {:ok, 200, [], ultra(file)}
              file.analysis_center == "esa_ult" -> {:ok, 404, [], ""}
              String.contains?(url, @archive_host) -> context.second
              file.issue == "0600" -> {:ok, 404, [], ""}
              true -> older
            end
          end)

        # With a common issue, and with the newest issue of each center.
        for {name, search} <- [{"all", [common_issue: :all]}, {"newest", []}] do
          opts = search ++ @both ++ walk_opts(Path.join(root, name), client)
          record = [on_center_error: :record] ++ opts
          assert {:ok, _merged, report} = Data.fetch_merged_sp3(@target, [:igs_ult, :esa_ult], record)
          assert [%{center: "esa_ult", issue: "0600"}] = report.contributors
          assert [%{center: "igs_ult", filename: filename, url: url} = absent] = report.absent
          assert {absent.reason, absent.http_status} == context.expected
          assert filename =~ "20261930000" and url =~ "20261930000"
          assert :ok = report |> stored() |> Data.verify_merge_report()

          assert {:error, reason} = Data.fetch_merged_sp3(@target, [:igs_ult, :esa_ult], opts)
          assert Distribution.describe_failure(reason).type == absent.reason
        end
      end
    end
  end

  # --- the source and the attempts of an absent center -----------------------

  describe "an absent center" do
    # What the cataloged archive and the other source answer for every candidate.
    for {name, first, second, reason, source} <- [
          {"A", {:ok, 404, [], ""}, {:ok, 503, [], ""}, "http_status", :nasa_cddis},
          {"B", {:error, :timeout}, {:ok, 404, [], ""}, "transport_failure", :direct},
          {"C", {:ok, 404, [], ""}, {:ok, 401, [], ""}, "authentication_required", :nasa_cddis},
          {"D", {:ok, 404, [], ""}, :login, "authentication_failed", :nasa_cddis},
          {"E", {:ok, 404, [], ""}, {:ok, 404, [], ""}, "product_not_published", nil},
          {"F", {:ok, 503, [], ""}, {:ok, 503, [], ""}, "http_status", :direct}
        ] do
      @tag case: {name, first, second}, expected: {reason, source}
      test "states the source of its failure and every attempt, case #{name}", %{tmp_dir: root} = context do
        {name, first, second} = context.case
        {reason, source} = context.expected
        login = redirect("https://#{@login_host}/oauth/authorize?a=1")
        auth = if name == "D", do: [earthdata_auth: EarthdataAuth.netrc(Path.join(root, "none"))], else: []

        client =
          recording(fn url, _headers ->
            cond do
              not String.contains?(url, @archive_host) -> first
              second == :login -> login
              true -> second
            end
          end)

        opts = @both ++ auth ++ walk_opts(Path.join(root, "cache"), client)
        record = [on_center_error: :record] ++ opts
        assert {:error, {:no_products, [absent]}} = Data.fetch_merged_sp3(@target, [:esa_ult], record)
        assert {absent.reason, absent.source} == {reason, source}
        asked = for {url, _headers} <- requests(), do: if(url =~ @archive_host, do: :nasa_cddis, else: :direct)
        assert Enum.map(absent.attempts, & &1.source) == asked
        assert Enum.take(asked, 2) == [:direct, :nasa_cddis]
        older = Enum.drop(asked, 2)

        case name do
          "F" -> assert older == []
          "E" -> assert length(older) > 1 and Enum.uniq(older) == [:direct, :nasa_cddis]
          # The source that failed is not asked again.
          _ -> assert older != [] and source not in older
        end

        stopped = Data.fetch_merged_sp3(@target, [:esa_ult], opts)

        if is_nil(source) do
          assert stopped == {:error, {:no_products, [absent]}}
        else
          assert {:error, error} = stopped
          assert Distribution.describe_failure(error).type == reason
        end
      end
    end

    test "with one source states it if it failed", %{tmp_dir: root} do
      for {answer, sources, reason, source} <- [
            {{:ok, 404, [], ""}, nil, "product_not_published", nil},
            {{:ok, 404, [], ""}, [:nasa_cddis], "product_not_published", nil},
            {{:ok, 410, [], ""}, nil, "retired_endpoint", :direct},
            {{:ok, 503, [], ""}, nil, "http_status", :direct},
            {{:ok, 401, [], ""}, [:nasa_cddis], "authentication_required", :nasa_cddis}
          ] do
        client = recording(fn _url, _headers -> answer end)
        opts = [sources: sources, on_center_error: :record] ++ walk_opts(root, client)
        assert {:error, {:no_products, [absent]}} = Data.fetch_merged_sp3(@target, [:esa_ult], opts)
        assert {absent.reason, absent.source} == {reason, source}
        assert length(absent.attempts) == length(requests())
        assert Enum.all?(absent.attempts, &(&1.source == hd(sources || [:direct])))
        assert length(absent.attempts) == 1 == not is_nil(source)
      end
    end

    test "that a source does not carry states the source", %{tmp_dir: root} do
      opts = [sources: [:nasa_cddis], on_center_error: :record, cache_dir: root]
      assert {:error, {:no_products, [absent]}} = Data.fetch_merged_sp3(@target, [:wum_nrt], opts)
      assert %{reason: "unsupported_distribution", source: :nasa_cddis} = absent
      assert [%{error_type: :unsupported_distribution, source: :nasa_cddis, url: nil}] = absent.attempts
      # It has no address there, and that of the FTP archive is another source's.
      assert %{filename: "WUM0MGXNRT_" <> _, pattern: "primary_02D_05M", url: nil} = absent
    end

    # The catalog has no address of igs22376.sp3 at the direct archive, only at the other source.
    for sources <- [nil, [:direct], [:nasa_cddis], [:direct, :nasa_cddis], [:nasa_cddis, :direct]] do
      @tag sources: sources
      test "without an address at a source has none in its entry, #{inspect(sources)}", context do
        %{tmp_dir: root, sources: sources} = context
        esa = :zlib.gzip(ExactSp3Fixture.build(@old_date, agency: "ESOC"))
        carried? = :nasa_cddis in (sources || [])
        listed = if sources, do: [sources: sources], else: []

        fetch = fn root, answer, centers, opts ->
          client = recording(fn url, _headers -> if url == @old_url, do: answer, else: {:ok, 200, [], esa} end)
          result = Data.fetch_merged_sp3(@old_date, centers, opts ++ walk_opts(root, client))
          {result, for({url, _headers} <- requests(), not (url =~ "ESA0MGNFIN"), do: url)}
        end

        # The center is recorded and the other one still contributes.
        entry = fn
          {:ok, _merged, report} ->
            assert [%{center: "esa"}] = report.contributors
            assert :ok = Data.verify_merge_report(report)
            assert :ok = report |> stored() |> Data.verify_merge_report()
            hd(report.absent)

          {:error, {:no_products, [absent | _]}} ->
            assert sources == [:nasa_cddis]
            absent
        end

        record = [on_center_error: :record] ++ listed
        none = {:direct, :unsupported_distribution, nil}

        for {status, reason, type} <- [
              {404, "product_not_published", :product_not_published},
              {503, "http_status", :http_status}
            ] do
          answer = {:ok, status, [], ""}
          {result, asked} = fetch.(Path.join(root, "#{status}"), answer, [:igs, :esa], record)
          absent = entry.(result)
          assert %{center: "igs", filename: "igs22376.sp3", pattern: "canonical"} = absent
          attempts = Enum.map(absent.attempts, &{&1.source, &1.error_type, &1.url})

          if carried? do
            assert asked == [@old_url]
            assert {absent.reason, absent.url, absent.http_status} == {reason, @old_url, status}
            made = %{direct: none, nasa_cddis: {:nasa_cddis, type, @old_url}}
            assert attempts == Enum.map(sources, &made[&1])
          else
            assert asked == []
            assert {absent.reason, absent.url, absent.source} == {"unsupported_distribution", nil, :direct}
            assert attempts == [none]
          end

          if absent.source do
            {stopped, _asked} = fetch.(Path.join(root, "stop#{status}"), answer, [:igs], listed)
            assert {:error, error} = stopped
            assert Distribution.describe_failure(error).type == absent.reason
          end
        end

        # Without network access the source has no address either.
        folder = Path.join(root, "offline")
        {{:ok, _merged, _report}, []} = fetch.(folder, {:ok, 404, [], ""}, [:esa], [])
        {result, []} = fetch.(folder, {:ok, 404, [], ""}, [:igs, :esa], [offline: true] ++ record)
        absent = entry.(result)

        assert {absent.reason, absent.url} ==
                 if(carried?, do: {"offline_cache_miss", @old_url}, else: {"unsupported_distribution", nil})

        # The source that has the product gives it, to a merge and to the fetch of one.
        bytes = @old_fixture |> File.read!() |> String.replace(~r/\s+/, "") |> Base.decode64!()
        folder = Path.join(root, "there")
        client = recording(fn _url, _headers -> {:ok, 200, [], bytes} end)
        {:ok, product} = Data.mgex_sp3(:igs, @old_date)
        fetched = Data.fetch(product, listed ++ walk_opts(folder, client))

        if carried? do
          assert {:ok, path} = fetched
          assert Path.basename(path) == "igs22376.sp3"
          assert [{@old_url, _headers}] = requests()
          {result, []} = fetch.(folder, {:ok, 404, [], ""}, [:igs], listed)
          assert {:ok, _merged, %{absent: [], contributors: [igs]} = report} = result

          assert Enum.map(igs.acquisition.attempts, &{&1.source, &1.error_type, &1.url}) ==
                   if(hd(sources) == :direct, do: [none], else: [])

          assert :ok = report |> stored() |> Data.verify_merge_report()
        else
          assert {:error, {:unsupported_product, _detail}} = fetched
          assert requests() == []
        end
      end
    end

    test "offline has the attempts at the cache", %{tmp_dir: root} do
      opts = issue_opts(root, %{"igs_ult" => ["0600"], "esa_ult" => []})
      assert {:ok, _merged, _report} = Data.fetch_merged_sp3(@target, [:igs_ult], opts)
      offline = [offline: true] ++ @both ++ opts
      assert {:ok, _merged, report} = Data.fetch_merged_sp3(@target, [:igs_ult, :esa_ult], offline)
      assert [%{center: "esa_ult", reason: "offline_cache_miss", source: nil} = absent] = report.absent
      assert length(absent.attempts) > 2
      assert Enum.uniq(for made <- absent.attempts, do: made.error_type) == [:offline_cache_miss]
      assert Enum.uniq(for made <- absent.attempts, do: made.source) == [:direct, :nasa_cddis]
      assert :ok = report |> stored() |> Data.verify_merge_report()
    end

    test "with a product that is none has the attempt that says so", %{tmp_dir: root} do
      client = fn _url, _opts -> {:ok, 200, [], :zlib.gzip("no product")} end
      opts = [on_center_error: :record] ++ @both ++ walk_opts(root, client)
      assert {:error, {:no_products, [absent]}} = Data.fetch_merged_sp3(@target, [:esa_ult], opts)
      assert %{reason: "product_validation_failure", source: :direct} = absent
      assert [%{source: :direct, error_type: :product_validation_failed}] = absent.attempts
    end
  end

  describe "schemas 5 and 6 of the merge report" do
    setup %{tmp_dir: root} do
      client =
        client_for(fn url, file ->
          cond do
            file.analysis_center == "igs_ult" -> {:ok, 200, [], ultra(file)}
            url =~ @archive_host -> {:ok, 404, [], ""}
            true -> {:ok, 503, [], ""}
          end
        end)

      opts = @both ++ [on_center_error: :record] ++ walk_opts(root, client)
      assert {:ok, _merged, report} = Data.fetch_merged_sp3(@target, [:igs_ult, :esa_ult], opts)
      record = stored(report)
      assert :ok = Data.verify_merge_report(record)
      {:ok, record: record}
    end

    test "has a reason that follows from the attempts", %{record: record} do
      for schema <- [5, 6], do: reasons_follow(with_outcomes(%{record | "schema_version" => schema}))
    end

    defp reasons_follow(record) do
      assert [%{"source" => "direct", "attempts" => [failed, missing | _]} = absent] = record["absent"]
      login = %{missing | "error_type" => "authentication_required", "status" => 401}
      checksum = %{missing | "error_type" => "checksum_mismatch", "status" => nil}

      not_there = %{
        "reason" => "product_not_published",
        "http_status" => 404,
        "source" => nil,
        "url" => missing["url"],
        "attempts" => [missing]
      }

      nothing = Map.new(~w(filename pattern url http_status source), &{&1, nil})
      no_candidate = Map.put(nothing, "reason", "no_candidate")
      no_address = %{failed | "error_type" => "unsupported_distribution", "status" => nil, "url" => nil}

      not_carried = %{
        "reason" => "unsupported_distribution",
        "http_status" => nil,
        "url" => nil,
        "attempts" => [no_address]
      }

      unnamed = Map.merge(not_carried, %{"filename" => nil, "pattern" => nil})
      verify = &Data.verify_merge_report(with_outcomes(%{record | "absent" => [Map.merge(absent, &1)]}))

      for accepted <- [
            %{},
            not_there,
            %{"attempts" => [missing, failed]},
            %{"attempts" => [%{failed | "url" => nil}]},
            not_carried,
            unnamed,
            Map.put(no_candidate, "attempts", []),
            # The center may have been asked for issues that a source gave.
            Map.put(no_candidate, "attempts", [failed])
          ] do
        assert verify.(accepted) == :ok
      end

      attempts = {:error, {:invalid_field, {{:absent, 0}, :attempts}}}
      source = {:error, {:invalid_field, {{:absent, 0}, :source}}}
      candidate = {:error, {:invalid_field, {{:absent, 0}, :candidate}}}

      for {refused, error} <- [
            {%{"source" => nil}, source},
            {%{"source" => "nasa_cddis"}, attempts},
            {%{"source" => "elsewhere"}, {:error, :invalid_distribution_source}},
            {%{"attempts" => []}, attempts},
            {%{"attempts" => nil}, attempts},
            {%{"attempts" => [missing]}, attempts},
            {%{"attempts" => [%{failed | "status" => 500}]}, attempts},
            {%{"attempts" => [%{failed | "url" => failed["url"] <> "x"}]}, attempts},
            # The first failure is the reason.
            {%{"attempts" => [login, failed]}, attempts},
            # The source is not asked again after this failure.
            {%{"attempts" => [failed, %{missing | "source" => "direct"}]}, attempts},
            # A wrong checksum ends the walk and is its result.
            {%{"attempts" => [failed, checksum]}, attempts},
            {%{"attempts" => [checksum, failed]}, attempts},
            {%{"attempts" => [%{failed | "status" => 600}]},
             {:error, {:invalid_field, {{:attempt, {:absent, 0}, 0}, :status}}}},
            {%{"pattern" => nil}, candidate},
            {%{"url" => nil}, candidate},
            {%{"url" => nil, "attempts" => [%{failed | "url" => nil}]}, candidate},
            {%{not_there | "url" => nil, "attempts" => [%{missing | "url" => nil}]}, candidate},
            # A source that does not carry the product has no address for it.
            {%{not_carried | "url" => failed["url"]}, attempts},
            {%{not_carried | "attempts" => [%{no_address | "url" => failed["url"]}]}, attempts},
            {Map.put(not_carried, "pattern", nil), candidate},
            {Map.put(not_carried, "filename", nil), candidate},
            {%{unnamed | "url" => failed["url"]}, candidate},
            {%{"filename" => nil, "pattern" => nil, "url" => nil}, {:error, {:invalid_field, {{:absent, 0}, :reason}}}},
            {%{not_there | "source" => "nasa_cddis"}, source},
            {%{not_there | "attempts" => [missing, failed]}, attempts},
            # The last candidate says that the product is not there.
            {%{not_there | "attempts" => [missing, %{missing | "url" => missing["url"] <> "x"}]}, attempts},
            {Map.put(no_candidate, "attempts", [checksum]), attempts}
          ] do
        assert verify.(refused) == error
      end

      # A rejected attempt ended every walk up to schema 5. Since schema 6 the walk goes on
      # if the first source lacks the candidate.
      wrong = Map.delete(%{checksum | "source" => "nasa_cddis"}, "outcome")
      missing = %{missing | "source" => "direct"}
      offline = %{missing | "error_type" => "offline_cache_miss", "status" => nil}
      late = %{failed | "source" => "direct"}
      other = %{missing | "source" => "nasa_cddis"}
      new? = record["schema_version"] == 6

      rejected = %{
        "reason" => "checksum_mismatch",
        "http_status" => nil,
        "source" => "nasa_cddis",
        "url" => wrong["url"]
      }

      for {list, right?} <- [
            {[wrong], true},
            {[missing, wrong], true},
            {[missing, missing, wrong], true},
            {[missing, wrong, missing], new?},
            {[missing, wrong, missing, wrong], new?},
            {[offline, wrong, offline, wrong], new?},
            {[missing, wrong, late, other], new?},
            {[missing, wrong, late, wrong], new?},
            {[wrong, missing], false},
            {[late, wrong, other], false},
            {[missing, wrong, %{wrong | "error_type" => "cache_read_failure"}], false}
          ] do
        assert verify.(Map.put(rejected, "attempts", list)) == if(right?, do: :ok, else: attempts)
      end

      assert verify.(%{not_there | "attempts" => [missing, wrong, missing]}) == attempts

      for key <- ["source", "attempts"] do
        assert {:error, {:missing_field, {:absent, 0}, _}} =
                 Data.verify_merge_report(%{record | "absent" => [Map.delete(absent, key)]})
      end
    end

    test "has fields that schema 4 does not have", %{record: record} do
      former =
        %{record | "schema_version" => 4}
        |> update_in(["absent", Access.at(0)], &Map.drop(&1, ~w(source attempts)))
        |> with_outcomes()

      assert :ok = Data.verify_merge_report(former)

      for {key, value} <- [{"source", "direct"}, {"attempts", []}] do
        changed = put_in(former, ["absent", Access.at(0), key], value)
        assert {:error, {:unknown_or_duplicate_field, {:absent, 0}, ^key}} = Data.verify_merge_report(changed)
      end
    end
  end

  describe "the outcome of an attempt" do
    test "is stated in schema 6 alone and is that of its failure", %{tmp_dir: root} do
      client = walk_client(%{"0000" => :product}, {:ok, 401, [], ""})
      assert {:ok, _merged, report} = Data.fetch_merged_sp3(@target, [:esa_ult], @both ++ walk_opts(root, client))
      record = stored(report)
      path = acquisition(0, "attempts") ++ [Access.at(1)]
      assert get_in(record, path ++ ["outcome"]) == "login_failed"

      assert [%{outcome: "not_published"}, %{outcome: "login_failed"} | _] =
               hd(report.contributors).acquisition.attempts

      for value <- ["rejected", "", 1, nil] do
        assert {:error, {:invalid_field, {{:attempt, 0, 1}, :outcome}}} =
                 Data.verify_merge_report(put_in(record, path ++ ["outcome"], value))
      end

      assert {:error, {:missing_field, {:attempt, 0, 1}, _}} =
               Data.verify_merge_report(update_in(record, path, &Map.delete(&1, "outcome")))

      former = with_outcomes(%{record | "schema_version" => 5})
      assert :ok = Data.verify_merge_report(former)

      assert {:error, {:unknown_or_duplicate_field, {:attempt, 0, 1}, "outcome"}} =
               Data.verify_merge_report(put_in(former, path ++ ["outcome"], "login_failed"))
    end
  end

  # --- common issue ---------------------------------------------------------

  describe "a common issue" do
    test "is the newest one every center has", %{tmp_dir: root} do
      opts = issue_opts(root, %{"esa_ult" => ["0600", "0000"], "igs_ult" => ["0000"]})
      centers = [:esa_ult, :igs_ult]

      assert {:ok, _merged, report} = Data.fetch_merged_sp3(@target, centers, opts)
      assert Enum.map(report.contributors, & &1.issue) == ["0600", "0000"]

      assert {:ok, _merged, report} = Data.fetch_merged_sp3(@target, centers, [common_issue: :all] ++ opts)
      assert Enum.map(report.contributors, &{&1.center, &1.issue}) == [{"esa_ult", "0000"}, {"igs_ult", "0000"}]
      assert report.absent == []
    end

    test "is searched at the near-real-time center too, which has hourly issues", %{tmp_dir: root} do
      opts = issue_opts(root, %{"wum_nrt" => ["0700", "0600"], "igs_ult" => ["0600"]})
      # 0600 is the newest in common, 0700 is that of wum_nrt alone.
      target = ~N[2026-07-12 07:30:00]
      opts = [common_issue: :all] ++ opts

      assert {:ok, _merged, report} = Data.fetch_merged_sp3(target, [:wum_nrt, :igs_ult], opts)
      assert Enum.map(report.contributors, &{&1.center, &1.issue}) == [{"wum_nrt", "0600"}, {"igs_ult", "0600"}]
      assert :ok = Data.verify_merge_report(report)
      assert :ok = report |> stored() |> Data.verify_merge_report()

      # The same products out of the cache.
      assert {:ok, _merged, cached} = Data.fetch_merged_sp3(target, [:wum_nrt, :igs_ult], opts)
      assert Enum.all?(cached.contributors, & &1.acquisition.cache_hit)
      assert :ok = cached |> stored() |> Data.verify_merge_report()
    end

    test "leaves out a center without it when enough others have it", %{tmp_dir: root} do
      opts = issue_opts(root, %{"esa_ult" => ["0600", "0000"], "gfz_ult" => ["0600"], "igs_ult" => ["0000"]})
      centers = [:igs_ult, :esa_ult, :gfz_ult]

      assert {:ok, _merged, report} = Data.fetch_merged_sp3(@target, centers, [common_issue: 2] ++ opts)
      assert Enum.map(report.contributors, &{&1.center, &1.issue}) == [{"esa_ult", "0600"}, {"gfz_ult", "0600"}]
      assert [%{center: "igs_ult", reason: "product_not_published", http_status: 404}] = report.absent
    end

    test "that does not exist names the newest absence of each center", %{tmp_dir: root} do
      opts = issue_opts(root, %{"esa_ult" => ["0600"], "igs_ult" => ["0000"]})

      assert {:error, {:no_common_issue, absent}} =
               Data.fetch_merged_sp3(@target, [:esa_ult, :igs_ult], [common_issue: :all] ++ opts)

      assert Enum.map(absent, & &1.center) == ["esa_ult", "igs_ult"]
      assert Enum.all?(absent, &(&1.reason == "product_not_published"))
      # The newest issue is 0600: the second center was asked for it and lacks it.
      assert List.last(absent).filename =~ "20261930600"
    end

    test "that does not exist names every center with separate issues", %{tmp_dir: root} do
      opts = issue_opts(root, %{"esa_ult" => ["0600", "0000"], "igs_ult" => []})
      # The first has every issue of the day, the last has no separate issues.
      centers = [:esa_ult, :igs_ult, :cod]

      assert {:error, {:no_common_issue, [esa, igs]}} =
               Data.fetch_merged_sp3(~N[2026-07-12 06:30:00], centers, [common_issue: :all] ++ opts)

      assert {esa.center, igs.center} == {"esa_ult", "igs_ult"}

      for absent <- [esa, igs] do
        assert absent.source == nil
        assert absent.attempts != []
        assert Enum.all?(absent.attempts, &match?(%{source: :direct, error_type: :product_not_published}, &1))
        # Its attempts at the issues asked for later are there too.
        assert issues(absent.attempts) == Enum.uniq(issues(absent.attempts))
      end

      assert hd(igs.attempts).url == igs.url
      # The second is asked only for issues that the first has.
      assert length(igs.attempts) == 2
    end

    test "leaves out a center without it with every attempt at the center", %{tmp_dir: root} do
      client =
        client_for(fn url, file ->
          cond do
            file.analysis_center == "igs_ult" and url =~ @archive_host -> {:ok, 401, [], ""}
            file.analysis_center == "igs_ult" -> {:ok, 404, [], ""}
            file.issue == "0000" and file.date == @date -> {:ok, 200, [], ultra(file)}
            true -> {:ok, 404, [], ""}
          end
        end)

      opts = [common_issue: 2, on_center_error: :record] ++ @both ++ walk_opts(root, client)
      assert {:ok, _merged, report} = Data.fetch_merged_sp3(@target, [:igs_ult, :esa_ult, :gfz_ult], opts)
      assert Enum.map(report.contributors, & &1.issue) == ["0000", "0000"]
      assert [%{center: "igs_ult", reason: "authentication_required", source: :nasa_cddis} = absent] = report.absent

      assert [
               %{source: :direct, error_type: :product_not_published},
               %{source: :nasa_cddis, error_type: :authentication_required, status: 401}
               | older
             ] = absent.attempts

      # The second source is not asked again.
      assert Enum.all?(older, &(&1.source == :direct))
      assert older != []
      assert :ok = report |> stored() |> Data.verify_merge_report()
    end

    test "a recorded failure takes its center out of the search", %{tmp_dir: root} do
      broken =
        client_for(fn _url, identity ->
          cond do
            identity.analysis_center == "igs_ult" -> {:ok, 500, [], ""}
            identity.issue == "0600" -> {:ok, 200, [], ultra(identity)}
            true -> {:ok, 404, [], ""}
          end
        end)

      opts = [common_issue: :all, cache_dir: root, http_client: broken, retries: 1]
      centers = [:igs_ult, :esa_ult]
      assert {:error, {:http_status, 500, _url}} = Data.fetch_merged_sp3(@target, centers, opts)

      assert {:ok, _merged, report} = Data.fetch_merged_sp3(@target, centers, [on_center_error: :record] ++ opts)
      assert [%{center: "esa_ult", issue: "0600"}] = report.contributors
      assert [%{center: "igs_ult", reason: "http_status"}] = report.absent
    end

    test "is refused without a target time, beside an issue, and for a number no search can meet", %{tmp_dir: root} do
      opts = [cache_dir: root, http_client: fn _url, _opts -> flunk("asked") end]
      refused = {:error, {:invalid_option, :common_issue}}

      assert Data.fetch_merged_sp3(@date, [:esa_ult], [common_issue: :all] ++ opts) == refused
      assert Data.fetch_merged_sp3(@target, [:esa_ult], [common_issue: :all, issue: "0600"] ++ opts) == refused
      assert Data.fetch_merged_sp3(@target, [:cod], [common_issue: :all] ++ opts) == refused

      for requirement <- [0, 2, -1, 1.0, :most, Integer.pow(2, 80)] do
        assert Data.fetch_merged_sp3(@target, [:esa_ult], [common_issue: requirement] ++ opts) == refused
      end
    end
  end

  # --- stored reports with an FTP center ------------------------------------

  @wum_dir "/pub/gps/products/mgex/2427"
  @wum_name "WUM0MGXNRT_20261930600_02D_05M_ORB.SP3"
  @wum_url "ftp://igs.gnsswhu.cn#{@wum_dir}/#{@wum_name}.gz"

  describe "the stored report of a merge with an FTP center" do
    setup %{tmp_dir: root} do
      opts = issue_opts(root, %{"wum_nrt" => ["0600"], "igs_ult" => ["0600"]})
      # The newest issue of wum_nrt, 0700, is not there: the record keeps the attempt.
      assert {:ok, _merged, report} = Data.fetch_merged_sp3(~N[2026-07-12 07:30:00], [:wum_nrt, :igs_ult], opts)
      record = stored(report)
      assert :ok = Data.verify_merge_report(record)
      assert get_in(record, acquisition(0, "original_url")) == @wum_url
      assert get_in(record, acquisition(0, "final_url")) == @wum_url
      {:ok, record: record}
    end

    test "is refused at an address that is not a public one of the catalog", %{record: record} do
      for url <- [
            "ftp://ftp.example.org#{@wum_dir}/#{@wum_name}.gz",
            "ftp://igs.gnsswhu.cn.example.org#{@wum_dir}/#{@wum_name}.gz",
            "ftp://igs.gnsswhu.cn:2121#{@wum_dir}/#{@wum_name}.gz",
            "ftp://user@igs.gnsswhu.cn#{@wum_dir}/#{@wum_name}.gz",
            "sftp://igs.gnsswhu.cn#{@wum_dir}/#{@wum_name}.gz"
          ] do
        for field <- [:original_url, :final_url] do
          assert record |> put_in(acquisition(0, Atom.to_string(field)), url) |> Data.verify_merge_report() ==
                   {:error, {:invalid_field, {:acquisition, 0, field}}}
        end

        assert record |> with_attempt(0, url) |> Data.verify_merge_report() ==
                 {:error, {:invalid_field, {{:attempt, 0, 0}, :url}}}
      end
    end

    test "is refused at an address that is not that of the product", %{record: record} do
      earlier = String.replace(@wum_url, "0600_", "0500_")

      for url <- [
            String.replace(@wum_url, "ftp:", "https:"),
            String.replace(@wum_url, "/2427/", "/2426/"),
            String.replace(@wum_url, ".gz", ""),
            earlier
          ] do
        assert record |> put_in(acquisition(0, "original_url"), url) |> Data.verify_merge_report() ==
                 {:error, {:contributor_mismatch, 0, :original_url}}

        assert record |> put_in(acquisition(0, "final_url"), url) |> Data.verify_merge_report() ==
                 {:error, {:contributor_mismatch, 0, :final_url}}

        # A failed attempt may be at another issue of the catalog.
        expected = if url == earlier, do: :ok, else: {:error, {:contributor_mismatch, 0, :attempts}}
        assert record |> with_attempt(0, url) |> Data.verify_merge_report() == expected
      end
    end

    test "is refused with another issue, class, source, digest or a missing address", %{record: record} do
      artifact = &["contributors", Access.at(0), "artifact_identity" | &1]

      assert record |> put_in(["contributors", Access.at(0), "issue"], "0500") |> Data.verify_merge_report() ==
               {:error, {:contributor_mismatch, 0, :issue}}

      assert {:error, {:contributor_mismatch, 0, :catalog}} =
               record
               |> put_in(artifact.(["requested_identity", "solution_class"]), "ultra_rapid")
               |> put_in(artifact.(["resolved_identity", "solution_class"]), "ultra_rapid")
               |> Data.verify_merge_report()

      assert record |> put_in(artifact.(["distribution_source"]), "nasa_cddis") |> Data.verify_merge_report() ==
               {:error, {:contributor_mismatch, 0, :distribution_source}}

      assert record |> put_in(acquisition(0, "original_url"), nil) |> Data.verify_merge_report() ==
               {:error, {:contributor_mismatch, 0, :original_url}}

      assert {:error, :merge_input_identity_mismatch} =
               record
               |> put_in(artifact.(["product_sha256"]), String.duplicate("0", 64))
               |> Data.verify_merge_report()
    end

    test "is refused when another center states the FTP address", %{record: record} do
      assert record |> put_in(acquisition(1, "original_url"), @wum_url) |> Data.verify_merge_report() ==
               {:error, {:contributor_mismatch, 1, :original_url}}

      assert record |> put_in(acquisition(1, "final_url"), @wum_url) |> Data.verify_merge_report() ==
               {:error, {:contributor_mismatch, 1, :final_url}}

      assert record |> with_attempt(1, @wum_url) |> Data.verify_merge_report() ==
               {:error, {:contributor_mismatch, 1, :attempts}}
    end

    test "states the issue 0000 of a center with separate issues", %{tmp_dir: root} do
      opts = issue_opts(Path.join(root, "midnight"), %{"igs_ult" => ["0000"]})
      assert {:ok, _merged, report} = Data.fetch_merged_sp3(~N[2026-07-12 03:30:00], [:igs_ult], opts)
      record = stored(report)
      assert [%{"issue" => "0000"}] = record["contributors"]
      assert :ok = Data.verify_merge_report(record)

      assert record |> put_in(["contributors", Access.at(0), "issue"], nil) |> Data.verify_merge_report() ==
               {:error, {:contributor_mismatch, 0, :issue}}
    end

    test "names the catalog address of an absent product", %{tmp_dir: root} do
      opts = issue_opts(Path.join(root, "absent"), %{"wum_nrt" => [], "igs_ult" => ["0600"]})
      assert {:ok, _merged, report} = Data.fetch_merged_sp3(~N[2026-07-12 07:30:00], [:wum_nrt, :igs_ult], opts)
      record = stored(report)
      assert [%{"center" => "wum_nrt", "url" => "ftp://igs.gnsswhu.cn/" <> _ = url}] = record["absent"]
      assert :ok = Data.verify_merge_report(record)
      refused = {:error, {:invalid_field, {:absent, 0, :url}}}
      moved = {:error, {:invalid_field, {{:absent, 0}, :url}}}

      for {old, new, expected} <- [
            {"igs.gnsswhu.cn", "ftp.example.org", refused},
            {"ftp:", "https:", moved},
            {"/mgex/", "/other/", moved}
          ] do
        changed = put_in(record, ["absent", Access.at(0), "url"], String.replace(url, old, new))
        assert Data.verify_merge_report(changed) == expected
      end
    end
  end

  # --- cache paths ----------------------------------------------------------

  describe "the cache path of an identity" do
    test "names the entry a fetch commits", %{tmp_dir: root} do
      opts = [cache_dir: root]
      identity = final_identity()

      assert {:ok, path} = Distribution.cache_path(identity, :direct, opts)

      assert path ==
               Path.join([
                 root,
                 "products/v1/direct/sp3",
                 Distribution.identity_key(identity),
                 identity.official_filename
               ])

      assert Distribution.cache_layout_root(opts) == Path.join(root, "products/v1")
      assert Distribution.cache_layout_root() == Path.join(Data.default_cache_dir(), "products/v1")
      refute File.exists?(path)

      # A directory that is nil is the default one, not a path relative to the present one.
      assert Distribution.cache_layout_root(cache_dir: nil) == Distribution.cache_layout_root()
      assert {:ok, default} = Distribution.cache_path(identity, :direct)
      assert Distribution.cache_path(identity, :direct, cache_dir: nil) == {:ok, default}
      assert Path.type(default) == :absolute

      client = by_host(%{}, {:ok, 200, [], :zlib.gzip(sp3(@date))})
      {:ok, request} = Data.request(final_product(), [:direct])
      assert {:ok, result} = Data.acquire(request, [http_client: client] ++ opts)
      assert {:ok, %{product: product}} = ExactCache.committed_files(path, identity, :direct)
      assert product == result.path
    end

    test "is refused for an unknown source and an unknown product" do
      identity = final_identity()
      assert {:error, {:unsupported_distribution, :elsewhere, _}} = Distribution.cache_path(identity, :elsewhere)

      assert {:error, {:product_validation_failed, :requested_identity}} =
               Distribution.cache_path(%{identity | span: "02D"}, :direct)

      assert {:error, {:product_validation_failed, :requested_identity}} = Distribution.cache_path(:none, :direct)
    end
  end

  # --- format versions ------------------------------------------------------

  describe "an identity without a format version" do
    test "is satisfied by the one version that is available" do
      for {open, first, second} <- version_cases() do
        mismatch = &match?({:error, {:exact_product_set, _message}}, &1)

        assert Data.validate_exact_product_set([open], [first]) == :ok
        assert mismatch.(Data.validate_exact_product_set([first], [second]))
        assert mismatch.(Data.validate_exact_product_set([first], [open]))
        assert mismatch.(Data.validate_exact_product_set([open], [first, second]))
        assert mismatch.(Data.validate_exact_product_set([open, first], [first]))
        assert Data.validate_exact_product_set([open, first], [first, second]) == :ok
        assert Data.validate_exact_product_set([first, open], [second, first]) == :ok
      end
    end

    test "accepts the resolved identity of its own fetch", %{tmp_dir: root} do
      for {product, body} <- [{final_product(), sp3(@date)}, {rapid_ionex(), ionex(@date)}] do
        {:ok, request} = Data.request(product, [:direct])
        client = by_host(%{}, {:ok, 200, [], :zlib.gzip(body)})
        {:ok, result} = Data.acquire(request, cache_dir: root, http_client: client)

        assert is_nil(request.identity.format_version)
        assert is_binary(result.provenance.resolved_identity.format_version)
        assert Data.validate_exact_product_set([request.identity], [result.provenance.resolved_identity]) == :ok
      end
    end

    test "and the stated version find each other's cache entry", %{tmp_dir: root} do
      for {product, body} <- [{final_product(), sp3(@date)}, {rapid_ionex(), ionex(@date)}],
          first <- [:open, :stated] do
        {:ok, request} = Data.request(product, [:direct])
        client = by_host(%{}, {:ok, 200, [], :zlib.gzip(body)})
        dir = Path.join(root, "#{request.identity.family}-#{first}")
        {:ok, probe} = Data.acquire(request, cache_dir: Path.join(dir, "probe"), http_client: client)
        stated = %{request | identity: probe.provenance.resolved_identity}
        {stored, asked} = if first == :open, do: {request, stated}, else: {stated, request}

        {:ok, committed} = Data.acquire(stored, cache_dir: dir, http_client: client)
        assert {:ok, found} = Data.acquire(asked, cache_dir: dir, offline: true)
        assert found.path == committed.path
        assert found.provenance.cache_hit
        assert found.provenance.requested_identity == asked.identity
        assert found.provenance.resolved_identity == probe.provenance.resolved_identity

        # Another stated version is not served by it.
        other = if request.identity.family == "sp3", do: "SP3-c", else: "IONEX-1.0"
        other = %{asked | identity: %{asked.identity | format_version: other}}
        assert {:error, :offline_cache_miss} = Data.acquire(other, cache_dir: dir, offline: true)

        # A damaged entry is passed over and left as it is.
        File.write!(committed.path, "damaged")
        assert {:error, :offline_cache_miss} = Data.acquire(asked, cache_dir: dir, offline: true)
        assert File.read!(committed.path) == "damaged"
      end
    end

    test "is the same as one with an empty version", %{tmp_dir: root} do
      {:ok, request} = Data.request(final_product(), [:direct])
      client = by_host(%{}, {:ok, 200, [], :zlib.gzip(sp3(@date))})
      empty = %{request | identity: %{request.identity | format_version: ""}}
      assert {:ok, result} = Data.acquire(empty, cache_dir: root, http_client: client)
      assert result.provenance.requested_identity == request.identity
      assert {:ok, again} = Data.acquire(request, cache_dir: root, offline: true)
      assert again.path == result.path

      assert Distribution.cache_path(empty.identity, :direct, cache_dir: root) ==
               Distribution.cache_path(request.identity, :direct, cache_dir: root)
    end
  end

  # --- helpers --------------------------------------------------------------

  defp version_cases do
    {:ok, ionex_product} = Data.predicted_ionex(:cod_prd1, @date)
    {:ok, ionex_open} = Data.identity(ionex_product)
    {:ok, sp3_product} = Data.ops_ultra_sp3(:esa_ult, ~D[2026-10-30], issue: "1800")
    {:ok, sp3_open} = Data.identity(sp3_product)

    [
      {ionex_open, %{ionex_open | format_version: "IONEX-1.0"}, %{ionex_open | format_version: "IONEX-1.1"}},
      {sp3_open, %{sp3_open | format_version: "SP3-c"}, %{sp3_open | format_version: "SP3-d"}}
    ]
  end

  defp final_product do
    {:ok, product} = Data.mgex_sp3(:cod, @date)
    product
  end

  defp rapid_ionex do
    {:ok, product} = Data.rapid_ionex(@date)
    product
  end

  defp final_identity do
    {:ok, identity} = Data.identity(final_product())
    identity
  end

  defp acquire_cddis(root, client, auth) do
    {:ok, request} = Data.request(final_product(), [:nasa_cddis])
    Data.acquire(request, cache_dir: root, http_client: client, earthdata_auth: auth, retries: 1)
  end

  defp redirect(location), do: {:ok, 302, [{"location", location}], ""}
  defp redirect(location, cookie), do: {:ok, 302, [{"location", location}, {"set-cookie", cookie}], ""}

  # A client that answers with `answer.(url, headers)` and sends each request to the test.
  defp recording(answer) do
    parent = self()

    fn url, opts ->
      headers = Map.new(Keyword.fetch!(opts, :headers))
      send(parent, {:request, url, headers})
      answer.(url, headers)
    end
  end

  defp requests do
    receive do
      {:request, url, headers} -> [{url, headers} | requests()]
    after
      0 -> []
    end
  end

  defp assert_no_secret(value) do
    text = if is_binary(value), do: value, else: inspect(value, limit: :infinity)
    refute text =~ "secret"
  end

  defp by_host(answers, otherwise) do
    fn url, _opts -> Map.get(answers, URI.parse(url).host, otherwise) end
  end

  # A client that answers with `answer.(url, identity)`, the center and issue of the file asked for.
  defp client_for(answer) do
    fn url, _opts -> answer.(url, ultra_file(url)) end
  end

  @files %{
    "ESA0" => {"esa_ult", "ESOC"},
    "IGS0" => {"igs_ult", "IGS"},
    "GFZ0" => {"gfz_ult", "GFZ"},
    "WUM0" => {"wum_nrt", "WHU"}
  }

  defp ultra_file(url) do
    <<token::binary-size(4), _line::binary-size(7), year::binary-size(4), day::binary-size(3), issue::binary-size(4),
      "_", span::binary-size(3), "_", sample::binary-size(3), _rest::binary>> =
      url |> Path.basename() |> String.replace(~r/^(.{4}).*?_(\d{11})/, "\\1_______\\2")

    {center, agency} = Map.fetch!(@files, token)

    %{
      analysis_center: center,
      agency: agency,
      date: Date.add(Date.new!(String.to_integer(year), 1, 1), String.to_integer(day) - 1),
      issue: issue,
      span_s: String.to_integer(binary_part(span, 0, 2)) * 86_400,
      sample_s: String.to_integer(binary_part(sample, 0, 2)) * 60
    }
  end

  defp ultra(file) do
    :zlib.gzip(
      ExactSp3Fixture.build(file.date,
        issue: file.issue,
        span_s: file.span_s,
        sample_s: file.sample_s,
        agency: file.agency
      )
    )
  end

  defp walk_opts(root, client), do: [cache_dir: root, http_client: client, retries: 1]

  # The cataloged archive has the stated issues of the day, the other source gives `second`.
  defp walk_client(issues, second) do
    recording(fn url, _headers ->
      file = ultra_file(url)

      cond do
        String.contains?(url, @archive_host) -> second
        file.date == @date and Map.has_key?(issues, file.issue) -> {:ok, 200, [], ultra(file)}
        true -> {:ok, 404, [], ""}
      end
    end)
  end

  defp pop_detail(record, path), do: record |> pop_in(path ++ ["detail"]) |> elem(1)

  defp issues(attempts), do: Enum.map(attempts, &{&1.source, Path.basename(&1.url)})

  # Every attempt of a record with the outcome its schema wants.
  defp with_outcomes(%{"schema_version" => schema} = record) do
    state = fn
      %{} = attempt ->
        attempt = Map.delete(attempt, "outcome")

        if schema >= 6,
          do: Map.put(attempt, "outcome", outcome(attempt)),
          else: attempt

      other ->
        other
    end

    all = &if(is_list(&1), do: Enum.map(&1, state), else: &1)

    record
    |> update_in(["contributors", Access.all(), "acquisition_facts", "attempts"], all)
    |> update_in(["absent", Access.all()], fn absent ->
      if Map.has_key?(absent, "attempts"), do: Map.update!(absent, "attempts", all), else: absent
    end)
  end

  defp outcome(attempt) do
    status = if attempt["status"] in 100..599, do: attempt["status"]

    Sidereon.NIF.data_acquisition_failure_outcome(
      attempt["error_type"],
      attempt["source"],
      status,
      attempt["detail"],
      attempt["url"]
    )
  end

  defp stored(report), do: report |> Data.merge_report_to_map() |> Jason.encode!() |> Jason.decode!()

  defp acquisition(index, field), do: ["contributors", Access.at(index), "acquisition_facts", field]

  defp with_attempt(record, index, url) do
    failure = %{
      "source" => "direct",
      "error_type" => "transport_failure",
      "message" => "no",
      "detail" => "timeout",
      "url" => url,
      "status" => nil,
      "outcome" => "unavailable"
    }

    put_in(record, acquisition(index, "attempts"), [failure])
  end

  defp issue_opts(root, issues) do
    client =
      client_for(fn _url, file ->
        if file.issue in Map.fetch!(issues, file.analysis_center) and file.date == @date,
          do: {:ok, 200, [], ultra(file)},
          else: {:ok, 404, [], ""}
      end)

    # The archive of wum_nrt is an FTP server.
    ftp_client = fn url, opts ->
      case client.(url, opts) do
        {:ok, 200, [], body} -> {:ok, body}
        {:ok, 404, [], ""} -> {:error, {:not_found_on_archive, url}}
      end
    end

    [cache_dir: root, http_client: client, ftp_client: ftp_client, retries: 1, min_agree: 1]
  end

  defp sp3(date), do: ExactSp3Fixture.build(date, agency: "AIUB")

  defp ionex(date) do
    {lines, _map_count} =
      @ionex_fixture
      |> File.read!()
      |> String.split("\n")
      |> Enum.map_reduce(0, fn line, map_count ->
        if line |> String.trim_trailing() |> String.ends_with?("EPOCH OF CURRENT MAP") do
          prefix =
            [date.year, date.month, date.day, map_count, 0, 0]
            |> Enum.map_join(&(&1 |> Integer.to_string() |> String.pad_leading(6)))

          {prefix <> String.slice(line, 36..-1//1), map_count + 1}
        else
          {line, map_count}
        end
      end)

    Enum.join(lines, "\n")
  end
end

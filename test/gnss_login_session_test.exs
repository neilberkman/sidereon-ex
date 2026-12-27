defmodule Sidereon.GNSS.LoginSessionTest do
  # One login at CDDIS for each call of a fetch, and the walk behind it. Every
  # request is answered by a function of the test; there is no network.
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias Sidereon.GNSS.Data
  alias Sidereon.GNSS.Distribution
  alias Sidereon.GNSS.Distribution.EarthdataAuth
  alias Sidereon.TestSupport.ExactSp3Fixture

  @target ~N[2026-12-24 23:07:00]
  @centers [:esa_ult, :gfz_ult]
  @both [:direct, :nasa_cddis]
  @archive "https://cddis.nasa.gov/"
  @login "https://urs.earthdata.nasa.gov/oauth/authorize?client=a"
  @callback_url "https://cddis.nasa.gov/proxyauth?code=1"
  @wrong {:ok, 200, [], :zlib.gzip("no orbit file")}
  @missing {:ok, 404, [], ""}
  @moduletag :tmp_dir

  setup %{tmp_dir: root} do
    netrc = Path.join(root, "netrc")
    File.write!(netrc, "machine urs.earthdata.nasa.gov login someone password netrc-secret\n")
    {:ok, auth: EarthdataAuth.netrc(netrc), cache: Path.join(root, "cache")}
  end

  test "one login serves all centers and candidates", context do
    assert {:error, {:no_products, absent}} = merge(context, archive())
    assert logins() == 1
    assert length(asked()) == 24
    assert Enum.sum_by(absent, &length(&1.attempts)) == 48
    assert Enum.all?(absent, &(&1.reason == "product_not_published"))
    assert absent |> Enum.flat_map(& &1.attempts) |> Enum.all?(&(&1.outcome == "not_published"))
  end

  test "a wrong file at the second source keeps the older products of the first one", context do
    older = fn file -> if file.issue == "0600" and file.date == ~D[2026-12-24], do: {:ok, 200, [], product(file)} end
    client = archive(direct: older, cddis: fn _file -> @wrong end)
    assert {:ok, _merged, report} = merge(context, client)
    assert logins() == 1
    assert report.absent == []
    assert Enum.map(report.contributors, & &1.issue) == ["0600", "0600"]

    for contributor <- report.contributors do
      assert contributor.artifact_identity.distribution_source == :direct
      assert [_, _ | _] = attempts = contributor.acquisition.attempts

      assert attempts |> Enum.map(&{&1.source, &1.error_type, &1.outcome}) |> Enum.uniq() == [
               {:direct, :product_not_published, "not_published"},
               {:nasa_cddis, :product_validation_failed, "rejected"}
             ]
    end

    assert %{"schema_version" => 6} = record = stored(report)
    assert :ok = Data.verify_merge_report(record)

    # Without an older product the first failure is the result.
    client = archive(cddis: fn _file -> @wrong end)
    context = %{context | cache: context.cache <> "2"}
    assert {:error, {:no_products, absent}} = merge(context, client)
    assert logins() == 1
    assert Enum.map(absent, &{&1.reason, &1.source}) == List.duplicate({"product_validation_failure", :nasa_cddis}, 2)
    assert Enum.sum_by(absent, &length(&1.attempts)) == 48
    assert {:error, {:product_validation_failed, _}} = merge(context, client, on_center_error: :stop)
  end

  test "a session that ends in the middle is renewed", context do
    assert {:error, {:no_products, absent}} = merge(context, archive(files: 13))
    assert logins() == 2
    assert length(asked()) == 24
    assert Enum.all?(absent, &(&1.reason == "product_not_published"))
  end

  test "a cookie ends at its age or date", context do
    for {attributes, once?} <- [
          {"Max-Age=600", true},
          {"Max-Age=60x", true},
          {"Expires=Wed, 01 Jan 2098 00:00:00 GMT", true},
          {"Expires=Wednesday, 01-Jan-30 00:00:00 GMT", true},
          # An unreadable date is none.
          {"Expires=no date", true},
          {"Expires=Wed, 31 Feb 2020 00:00:00 GMT", true},
          {"Expires=Wed, 01 Jan 2020 25:00:00 GMT", true},
          {"Expires", true},
          # The age counts before the date.
          {"Expires=Wed, 01 Jan 2020 00:00:00 GMT; Max-Age=600", true},
          {"Max-Age=0; Expires=Wed, 01 Jan 2098 00:00:00 GMT", false},
          {"Max-Age=-1", false},
          {"Expires=Wed, 01 Jan 2020 00:00:00 GMT", false},
          {"Expires=Wednesday, 01-Jan-99 00:00:00 GMT", false}
        ] do
      result = merge(context, archive(attributes: "Path=/; Secure; " <> attributes))

      if once? do
        assert {:error, {:no_products, [%{reason: "product_not_published"} | _]}} = result
        assert {attributes, logins()} == {attributes, 1}
      else
        # The archive goes on asking for the login.
        assert {:error, {:no_products, [%{reason: "redirect_policy_failure"} | _]}} = result
      end
    end
  end

  test "a cookie that ends during the call is not sent again", context do
    # Only the first one ends during the call, however long the call takes.
    client = archive(attributes: &if(&1 == 1, do: "Path=/; Secure; Max-Age=2", else: "Path=/; Secure"))
    parent = self()

    slow = fn url, opts ->
      result = client.(url, opts)
      if String.starts_with?(url, "https://cddis.nasa.gov/archive") and logins() == 1, do: send(parent, :file)
      if Process.info(parent, :message_queue_len) == {:message_queue_len, 5}, do: Process.sleep(2100)
      result
    end

    assert {:error, {:no_products, _absent}} = merge(context, slow)
    assert logins() == 2
  end

  test "a failed login is not kept", context do
    assert {:error, {:no_products, [first, second]}} = merge(context, archive(refused: 1))
    assert %{reason: "authentication_failed", source: :nasa_cddis} = first
    assert Enum.count(first.attempts, &(&1.outcome == "login_failed")) == 1
    assert second.reason == "product_not_published"
    assert logins() == 2

    # Nor is the session after which the archive refuses.
    refuse = fn file -> if file.token == "ESA0" and file.issue == "1200", do: {:ok, 403, [], ""} end
    assert {:error, {:no_products, _absent}} = merge(context, archive(cddis: refuse))
    assert logins() == 2
  end

  test "a host that was unavailable is not asked again for the next center", context do
    for {answer, type, detail} <- [
          {{:ok, 503, [], ""}, :http_status, nil},
          {{:error, :timeout}, :transport, "timeout"},
          {{:error, :econnrefused}, :transport, "connection"}
        ] do
      context = %{context | cache: context.cache <> "-#{detail}"}
      client = archive(cddis: fn _file -> answer end)
      assert {:error, {:no_products, [first, second]}} = merge(context, client)
      # One file of the first center, and the addresses of `:direct` as before.
      assert [_one] = Enum.filter(asked(), &String.starts_with?(&1, @archive))

      for absent <- [first, second] do
        assert [failed] = Enum.reject(absent.attempts, &(&1.outcome == "not_published"))
        assert %{source: :nasa_cddis, outcome: "unavailable"} = failed
        assert {failed.error_type, failed.detail} == {type, detail}
        assert failed.url =~ @archive
      end

      assert hd(first.attempts).url != hd(second.attempts).url
    end

    # The cache of the next center is used, and a fetch of its own asks again.
    context = %{context | cache: context.cache <> "-kept"}
    give = fn file -> if file.token == "GFZ0", do: {:ok, 200, [], product(file)} end
    assert {:ok, _merged, _report} = merge(context, archive(cddis: give))
    down = archive(cddis: fn _file -> {:ok, 503, [], ""} end)
    assert {:ok, _merged, report} = merge(context, down)
    assert [%{center: "gfz_ult"}] = report.contributors
    assert {:error, _reason} = merge(%{context | cache: context.cache <> "2"}, down)
  end

  test "an entry for any other host does not replace the one of the login host", context do
    netrc = Path.join(Path.dirname(context.cache), "with-default")

    File.write!(
      netrc,
      "machine urs.earthdata.nasa.gov login someone password netrc-secret\ndefault login anonymous password other\n"
    )

    client = archive()

    checked = fn url, opts ->
      if String.starts_with?(url, @login) do
        headers = Map.new(Keyword.fetch!(opts, :headers))
        assert headers["authorization"] == "Basic " <> Base.encode64("someone:netrc-secret")
      end

      client.(url, opts)
    end

    assert {:error, {:no_products, _absent}} = merge(%{context | auth: EarthdataAuth.netrc(netrc)}, checked)
    assert logins() == 1
  end

  test "the netrc file: comments, quotes, missing values and more than one entry", context do
    for {name, text, expected} <- [
          {"a missing password at the end of the entry",
           "machine urs.earthdata.nasa.gov login bob\nmachine other login o password p\n", :authentication_failed},
          {"a password without a value before another host",
           "machine urs.earthdata.nasa.gov login bob password\nmachine other login o password secretp\n",
           :authentication_failed},
          {"a login without a value before the default entry",
           "machine urs.earthdata.nasa.gov password p login\ndefault login o password secretp\n",
           :authentication_failed},
          {"a password without a value at the end", "machine urs.earthdata.nasa.gov login bob password\n",
           :authentication_failed},
          {"a commented entry before",
           "# machine urs.earthdata.nasa.gov login old password oldpw\nmachine urs.earthdata.nasa.gov login bob password new\n",
           {:ok, "bob:new"}},
          {"a commented entry after",
           "machine urs.earthdata.nasa.gov login bob password new\n#machine urs.earthdata.nasa.gov login old password oldpw\n",
           {:ok, "bob:new"}},
          {"a commented entry behind an empty line",
           "machine urs.earthdata.nasa.gov login bob password new\n\n# machine urs.earthdata.nasa.gov login old password oldpw\n",
           {:ok, "bob:new"}},
          {"a comment behind an entry",
           "machine urs.earthdata.nasa.gov # the archive\n login bob # me\n password new\n", {:ok, "bob:new"}},
          {"two entries",
           "machine urs.earthdata.nasa.gov login a password b\nmachine urs.earthdata.nasa.gov login c password d\n",
           {:ok, "c:d"}},
          {"a password in quotes", "machine urs.earthdata.nasa.gov login bob password \"a b\"\n", {:ok, "bob:a b"}},
          {"a password that is a keyword in quotes", "machine urs.earthdata.nasa.gov login bob password \"machine\"\n",
           {:ok, "bob:machine"}},
          {"a backslash", "machine urs.earthdata.nasa.gov login bob password a\\b\n", {:ok, "bob:ab"}},
          {"a quote in a word", "machine urs.earthdata.nasa.gov login bob password \\\"a\"b\r\n", {:ok, "bob:\"a\"b"}},
          {"a quote that is not closed",
           "machine urs.earthdata.nasa.gov login bob password \"abc\nmachine other login o password secretp\n",
           :authentication_failed},
          {"a quote that is closed on another line",
           "machine urs.earthdata.nasa.gov login bob password \"abc\nmachine other login o password \"secretp\n",
           :authentication_failed},
          {"a commented machine line of another host",
           "machine urs.earthdata.nasa.gov\nlogin bob\npassword b\n#machine other\nlogin o\npassword secretp\n",
           :authentication_failed},
          {"a user beside a login", "machine urs.earthdata.nasa.gov login bob user o password secretp\n",
           :authentication_failed},
          {"a backslash at the end of a line",
           "machine urs.earthdata.nasa.gov login bob password abc\\\ndefault login o password secretp\n",
           :authentication_failed},
          {"a backslash at the end of the file", "machine urs.earthdata.nasa.gov login bob password abc\\",
           :authentication_failed},
          {"a comment with a backslash at its end",
           "machine urs.earthdata.nasa.gov login bob password b #dir\\\nmachine other\nlogin o password secretp\n",
           {:ok, "bob:b"}},
          {"empty quotes in the place of a keyword", "\"\" machine urs.earthdata.nasa.gov login bob password b\n",
           :authentication_failed},
          {"a macro",
           "macdef init\nmachine urs.earthdata.nasa.gov login m password m\n\nmachine urs.earthdata.nasa.gov login bob password new\n",
           {:ok, "bob:new"}},
          {"user and account", "machine urs.earthdata.nasa.gov user bob account x password new\n", {:ok, "bob:new"}},
          {"an unknown word", "machine urs.earthdata.nasa.gov login bob password a b\n", :authentication_failed},
          {"another host only", "machine other login o password p\ndefault login d password d\n",
           :authentication_required}
        ] do
      netrc = Path.join(Path.dirname(context.cache), "netrc-table")
      File.write!(netrc, text)
      test = self()
      client = archive()

      seen = fn url, opts ->
        if String.starts_with?(url, @login),
          do: send(test, {:sent, Map.new(Keyword.fetch!(opts, :headers))["authorization"]})

        client.(url, opts)
      end

      result = merge(%{context | auth: EarthdataAuth.netrc(netrc), cache: context.cache <> name}, seen)

      case expected do
        {:ok, login} ->
          assert_received {:sent, sent}, name
          assert sent == "Basic " <> Base.encode64(login), name

        reason ->
          assert {:error, {:no_products, [absent | _]}} = result
          assert absent.reason == Atom.to_string(reason), name
          refute_received {:sent, _}, name
      end

      flush_sent()
    end
  end

  defp flush_sent do
    receive do
      {:sent, _} -> flush_sent()
    after
      0 -> :ok
    end
  end

  test "two calls have two sessions, and the retries of one have one", context do
    client = archive()
    assert {:error, _} = merge(context, client)
    assert {:error, _} = merge(context, client)
    assert logins() == 2

    Process.put(:busy, 2)

    client =
      archive(
        cddis: fn file ->
          case Process.get(:busy) do
            0 -> {:ok, 200, [], product(file)}
            left -> Process.put(:busy, left - 1) && {:ok, 503, [], ""}
          end
        end
      )

    {:ok, product} = Data.ops_ultra_sp3(:esa_ult, ~D[2026-12-24], issue: "1200")
    {:ok, request} = Data.request(product, [:nasa_cddis])
    opts = [cache_dir: context.cache, http_client: client, earthdata_auth: context.auth, retries: 3, backoff_s: 0]
    assert {:ok, _result} = Data.acquire(request, opts)
    assert logins() == 1

    Process.put(:busy, 1)
    opts = [sources: @both] ++ Keyword.put(opts, :cache_dir, context.cache <> "2")
    assert {:ok, _path} = Data.fetch(product, opts)
    assert logins() == 2
  end

  test "a common issue and the days of a map need one login", context do
    assert {:error, {:no_common_issue, _absent}} = merge(context, archive(), common_issue: :all)
    assert logins() == 1

    client = archive()

    opts = [
      sources: @both,
      cache_dir: context.cache,
      http_client: client,
      earthdata_auth: context.auth,
      retries: 1,
      lookback: 3
    ]

    assert {:error, {:product_not_published, 404, _url}} = Data.fetch_ionex(:cod_prd1, ~D[2026-12-22], opts)
    assert logins() == 1
    assert length(asked()) == 4
  end

  test "no output has a cookie", context do
    log =
      capture_log(fn ->
        give = fn file -> if file.issue == "1200", do: {:ok, 200, [], product(file)} end
        assert {:ok, _merged, report} = merge(context, archive(cddis: give))
        assert_no_secret(report)
        assert_no_secret(stored(report))

        for answer <- [
              @missing,
              {:ok, 401, [], ""},
              {:ok, 503, [], ""},
              {:ok, 400, [], ""},
              {:ok, 200, [], "<html></html>"},
              {:error, :timeout},
              :raise
            ],
            policy <- [:stop, :record] do
          client = archive(cddis: fn _file -> if answer == :raise, do: raise("broken"), else: answer end)
          diagnostics = &assert_no_secret/1

          assert {:error, _reason} =
                   error =
                   merge(%{context | cache: context.cache <> "2"}, client,
                     on_center_error: policy,
                     http_client_exception_diagnostics: diagnostics
                   )

          assert_no_secret(error)
        end
      end)

    assert_no_secret(log)
    for path <- Path.wildcard(context.cache <> "*/**"), File.regular?(path), do: assert_no_secret(File.read!(path))
    jar = %Distribution.CookieJar{cookies: %{{"cddis.nasa.gov", "/", "s"} => %{value: "session-secret"}}}
    assert_no_secret(jar)

    # The session is gone at the end of a call, also after an exit, and no other
    # process can read it.
    parent = self()

    assert catch_exit(
             Distribution.with_login_session([], fn [login_session: session] ->
               send(parent, {:session, session})
               :ets.insert(session, {:jar, jar})
               task = Task.async(fn -> catch_error(:ets.lookup(session, :jar)) end)
               assert Task.await(task) == :badarg
               exit(:stop)
             end)
           ) == :stop

    assert_received {:session, session}
    assert :ets.info(session) == :undefined
  end

  # --- helpers --------------------------------------------------------------

  defp merge(context, client, opts \\ []) do
    opts =
      Keyword.merge(
        [
          sources: @both,
          on_center_error: :record,
          cache_dir: context.cache,
          http_client: client,
          earthdata_auth: context.auth,
          retries: 1,
          min_agree: 1
        ],
        opts
      )

    Data.fetch_merged_sp3(@target, @centers, opts)
  end

  # CDDIS behind its login, and direct archives without one. An address of CDDIS leads
  # to the login host unless the request has the cookie of the newest login. `:direct`
  # and `:cddis` answer for a file, `nil` if it is not there. A fetch runs in the
  # process of the test, so the state is there.
  defp archive(opts \\ []) do
    answer = fn source, url -> if(fun = opts[source], do: fun.(file(url))) || @missing end
    for key <- [:logins, :left, :wanted], do: Process.delete(key)
    Process.put(:asked, [])
    Process.put(:refused, Keyword.get(opts, :refused, 0))

    fn url, request ->
      headers = Map.new(Keyword.fetch!(request, :headers))
      refute Keyword.has_key?(request, :login_session)

      cond do
        String.starts_with?(url, @login) ->
          assert "Basic " <> _ = headers["authorization"]
          refute headers["cookie"]
          Process.put(:logins, logins() + 1)
          refused = Process.get(:refused)
          Process.put(:refused, max(refused - 1, 0))
          if refused > 0, do: {:ok, 401, [], ""}, else: redirect(@callback_url)

        url == @callback_url ->
          Process.put(:left, opts[:files])
          attributes = Keyword.get(opts, :attributes, "Path=/; Secure")
          attributes = if is_function(attributes), do: attributes.(logins()), else: attributes
          redirect(Process.get(:wanted), [{"set-cookie", "s=session-secret#{logins()}; #{attributes}"}])

        not String.starts_with?(url, @archive) ->
          refute headers["cookie"]
          answer.(:direct, url)

        headers["cookie"] != "s=session-secret#{logins()}" or Process.get(:left) == 0 ->
          Process.put(:wanted, url)
          redirect(@login)

        true ->
          Process.put(:asked, [url | Process.get(:asked)])
          if left = Process.get(:left), do: Process.put(:left, left - 1)
          answer.(:cddis, url)
      end
    end
  end

  defp logins, do: Process.get(:logins, 0)
  defp asked, do: Enum.uniq(Process.get(:asked))
  defp redirect(location, headers \\ []), do: {:ok, 302, [{"location", location} | headers], ""}

  defp file(url) do
    name = Path.basename(url)
    [_, day, span, sample | _] = String.split(name, "_")
    <<year::binary-size(4), day::binary-size(3), issue::binary-size(4)>> = day

    %{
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

  defp assert_no_secret(value) do
    text = if is_binary(value), do: value, else: inspect(value, limit: :infinity, printable_limit: :infinity)
    refute text =~ "secret"
  end
end

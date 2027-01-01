defmodule Sidereon.GNSS.DownloadDeadlineTest do
  # The limit for the whole time of one download. The FTP client is a setting of the
  # application, so the tests run one after the other.
  use ExUnit.Case, async: false

  alias Sidereon.GNSS.Data
  alias Sidereon.GNSS.Distribution
  alias Sidereon.GNSS.DownloadPolicy

  @moduletag :tmp_dir

  # An archive that sends a byte now and then and never ends.
  defmodule Dripping do
    @moduledoc false
    def open(_host, _opts), do: {:ok, spawn_link(fn -> Process.sleep(:infinity) end)}
    def user(_pid, _user, _password), do: :ok
    def type(_pid, _mode), do: :ok
    def recv_chunk_start(_pid, _path), do: :ok

    def recv_chunk(_pid) do
      Process.sleep(20)
      {:ok, "a"}
    end

    def close(_pid), do: :ok
  end

  setup do
    {:ok, product} = Data.ops_ultra_sp3(:esa_ult, ~D[2026-12-24], issue: "1200")
    {:ok, request} = Data.request(product, [:direct])
    {:ok, product: product, request: request}
  end

  test "a transfer ends at the end of the download, and its process with it" do
    Process.flag(:trap_exit, true)
    parent = self()
    {:ok, opts} = DownloadPolicy.begin(total_timeout_s: 1)

    assert DownloadPolicy.transfer(opts, fn ->
             send(parent, {:pid, self()})
             Process.sleep(:infinity)
           end) == :expired

    assert_received {:pid, pid}
    refute Process.alive?(pid)
    assert DownloadPolicy.expired?(opts)

    {:ok, opts} = DownloadPolicy.begin(total_timeout_s: 60)
    assert DownloadPolicy.transfer(opts, fn -> :done end) == {:ok, :done}
    assert_raise ArgumentError, "a", fn -> DownloadPolicy.transfer(opts, fn -> raise ArgumentError, "a" end) end
    assert catch_throw(DownloadPolicy.transfer(opts, fn -> throw(:b) end)) == :b
    refute_received _
  end

  test "a limit below one second sets the end of the download" do
    before = System.monotonic_time(:millisecond)
    assert {:ok, opts} = DownloadPolicy.begin(total_timeout_s: 0.3)
    assert opts[:download_end_ms] in (before + 300)..(System.monotonic_time(:millisecond) + 300)
  end

  test "a time longer than a wait of the runtime is cut to it" do
    for seconds <- [5_000_000, 5.0e6, 1.0e308] do
      assert {:ok, opts} = DownloadPolicy.begin(total_timeout_s: seconds, timeout_s: seconds)
      assert DownloadPolicy.timeout_ms(opts) == 4_294_967_295
      assert DownloadPolicy.transfer(opts, fn -> :done end) == {:ok, :done}
    end

    assert DownloadPolicy.timeout_ms(timeout: 5_000_000_000) == 4_294_967_295
    assert DownloadPolicy.timeout_ms(timeout_s: 1.5) == 1500
  end

  test "an FTP archive that goes on sending is given up" do
    old = Application.get_env(:sidereon, :ftp_module)
    Application.put_env(:sidereon, :ftp_module, Dripping)

    on_exit(fn ->
      if old, do: Application.put_env(:sidereon, :ftp_module, old), else: Application.delete_env(:sidereon, :ftp_module)
    end)

    url = "ftp://igs.gnsswhu.cn/pub/gps/products/mgex/2430/WUM0MGXNRT_20262150500_02D_05M_ORB.SP3.gz"
    started = System.monotonic_time(:millisecond)
    assert {:ok, opts} = DownloadPolicy.begin(total_timeout_s: 1)
    assert {:error, {:network, {:ftp, :timeout}} = reason} = Data.ftp_fetch(url, opts)
    assert (System.monotonic_time(:millisecond) - started) in 1000..5000
    assert %{type: "transport_failure", detail: "timeout"} = Distribution.describe_failure(reason)
  end

  test "what comes after the end is a timeout without another attempt", context do
    parent = self()

    client = fn _url, opts ->
      send(parent, {:asked, opts})
      Process.sleep(1200)
      {:ok, 503, [], ""}
    end

    opts = [cache_dir: context.tmp_dir, http_client: client, retries: 3, backoff_s: 0, total_timeout_s: 1]
    assert {:error, {:network, :total_timeout} = reason} = Data.fetch(context.product, opts)
    assert %{type: "transport_failure", detail: "timeout"} = Distribution.describe_failure(reason)
    assert_received {:asked, seen}
    refute Keyword.has_key?(seen, :download_end_ms)
    refute_received {:asked, _}

    assert {:error, {:transport, :timeout, "https://" <> _}} = Data.acquire(context.request, opts)
    assert_received {:asked, seen}
    refute Keyword.has_key?(seen, :download_end_ms)
    refute_received {:asked, _}
  end

  test "a wait that would reach the end of the download is not begun and no attempt follows", context do
    parent = self()

    client = fn url, _opts ->
      send(parent, {:asked, url})
      {:ok, 503, [], ""}
    end

    opts = [cache_dir: context.tmp_dir, http_client: client, retries: 3, backoff_s: 60, total_timeout_s: 50]
    started = System.monotonic_time(:millisecond)

    assert {:error, {:network, :total_timeout}} = Data.fetch(context.product, opts)
    assert_received {:asked, _url}
    refute_received {:asked, _url}

    assert {:error, {:transport, :timeout, _url}} = Data.acquire(context.request, opts)
    assert_received {:asked, _url}
    refute_received {:asked, _url}

    assert {:error, {:network, :total_timeout}} = Data.fetch_celestrak_gp({:group, "active"}, :json, opts)
    assert_received {:asked, _url}
    refute_received {:asked, _url}

    assert System.monotonic_time(:millisecond) - started < 20_000
  end

  test "no wait remains once its end reaches the end of the download" do
    {:ok, opts} = DownloadPolicy.begin(total_timeout_s: 2, backoff_s: 0.75)
    assert DownloadPolicy.wait(opts, 1) == :ok
    assert DownloadPolicy.wait(opts, 2) == :expired
    refute DownloadPolicy.expired?(opts)
    Process.sleep(1500)
    assert DownloadPolicy.wait(opts, 1) == :expired

    {:ok, opts} = DownloadPolicy.begin(total_timeout_s: :infinity, backoff_s: 0)
    assert DownloadPolicy.wait(opts, 1) == :ok
  end

  test "a redirect after the end of the download is not followed", context do
    parent = self()

    client = fn url, _opts ->
      send(parent, {:asked, url})
      Process.sleep(1200)
      {:ok, 302, [{"location", url}], ""}
    end

    opts = [cache_dir: context.tmp_dir, http_client: client, retries: 3, backoff_s: 0, total_timeout_s: 1]
    assert {:error, {:network, :total_timeout}} = Data.fetch(context.product, opts)
    assert_received {:asked, _url}
    refute_received {:asked, _url}
    assert {:error, {:transport, :timeout, _url}} = Data.acquire(context.request, opts)
    assert_received {:asked, _url}
    refute_received {:asked, _url}
  end

  test "the units of the timeouts are those of their names" do
    assert DownloadPolicy.timeout_ms(timeout: 30) == 30
    assert DownloadPolicy.timeout_ms(timeout: 30_000) == 30_000
    assert DownloadPolicy.timeout_ms(timeout_s: 1200) == 1_200_000
    assert DownloadPolicy.timeout_ms(timeout_s: 0.3) == 300
    assert DownloadPolicy.timeout_ms([]) == DownloadPolicy.stall_timeout_ms()

    for {key, value} <- [timeout: 0.3, timeout: 0, timeout_s: 0, timeout_s: "1", backoff_s: -1, backoff: "1"] do
      assert DownloadPolicy.begin([{key, value}]) == {:error, {:invalid_option, key}}
    end

    assert DownloadPolicy.begin(timeout: 1000, timeout_s: 1) ==
             {:error, {:incompatible_options, [:timeout, :timeout_s]}}

    assert DownloadPolicy.begin(backoff: 1, backoff_s: 1) == {:error, {:incompatible_options, [:backoff, :backoff_s]}}
  end

  test "`:infinity` states no limit, and other values are refused", context do
    client = fn _url, _opts -> {:ok, 404, [], ""} end
    opts = [cache_dir: context.tmp_dir, http_client: client]
    assert {:error, {:not_found_on_archive, _url}} = Data.fetch(context.product, [total_timeout_s: :infinity] ++ opts)

    for value <- [0, -1, 0.0, "60", :none] do
      assert {:error, reason} = Data.fetch(context.product, [total_timeout_s: value] ++ opts)
      assert inspect(reason) =~ "total_timeout_s"
      assert {:error, reason} = Data.acquire(context.request, [total_timeout_s: value] ++ opts)
      assert inspect(reason) =~ "total_timeout_s"
    end
  end
end

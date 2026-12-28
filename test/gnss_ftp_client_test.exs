defmodule Sidereon.GNSS.FtpClientTest do
  use ExUnit.Case, async: false

  alias Sidereon.GNSS.Data
  alias Sidereon.GNSS.Distribution
  alias Sidereon.GNSS.FtpClient
  alias Sidereon.TestSupport.FakeFtpServer

  # The client, with the archive's host name standing for the local server.
  defmodule LocalArchive do
    @moduledoc false
    def open(~c"igs.gnsswhu.cn", opts), do: FtpClient.open({127, 0, 0, 1}, opts)
    defdelegate user(pid, user, password), to: FtpClient
    defdelegate type(pid, mode), to: FtpClient
    defdelegate ls(pid, path), to: FtpClient
    defdelegate ls(pid, path, max_bytes), to: FtpClient
    defdelegate recv_chunk_start(pid, path), to: FtpClient
    defdelegate recv_chunk(pid), to: FtpClient
    defdelegate close(pid), to: FtpClient
  end

  @folder "/pub/gps/products/mgex/2430/"
  @file_path @folder <> "WUM0MGXNRT_20262150500_02D_05M_ORB.SP3.gz"
  @file_url "ftp://igs.gnsswhu.cn" <> @file_path

  setup do
    {:ok, server} =
      FakeFtpServer.start_link(
        files: %{
          "/some/file" => :crypto.strong_rand_bytes(10_000),
          "/chunked/file" => String.duplicate("0123456789", 5000)
        },
        listings: %{
          "/some/dir/" => "-rw-r--r-- 1 ftp ftp 1000 Jan 1 00:00 file1.dat\r\n"
        }
      )

    port = FakeFtpServer.port(server)

    on_exit(fn ->
      FakeFtpServer.stop(server)
    end)

    {:ok, server: server, port: port}
  end

  describe "unit tests" do
    test "file retrieval chunking", %{port: port} do
      old_port = Application.get_env(:sidereon, :ftp_port)
      Application.put_env(:sidereon, :ftp_port, port)

      on_exit(fn ->
        if old_port,
          do: Application.put_env(:sidereon, :ftp_port, old_port),
          else: Application.delete_env(:sidereon, :ftp_port)
      end)

      {:ok, pid} = FtpClient.open(~c"127.0.0.1", timeout: 2000, mode: :passive)
      assert :ok == FtpClient.user(pid, ~c"anonymous", ~c"anonymous@")
      assert :ok == FtpClient.type(pid, :binary)
      assert :ok == FtpClient.recv_chunk_start(pid, ~c"/chunked/file")

      chunks = read_all_chunks(pid, [])
      assert chunks != []
      full_data = IO.iodata_to_binary(chunks)
      assert byte_size(full_data) == 50_000
      assert full_data == String.duplicate("0123456789", 5000)

      assert :ok == FtpClient.close(pid)
    end

    test "LIST text", %{port: port} do
      old_port = Application.get_env(:sidereon, :ftp_port)
      Application.put_env(:sidereon, :ftp_port, port)

      on_exit(fn ->
        if old_port,
          do: Application.put_env(:sidereon, :ftp_port, old_port),
          else: Application.delete_env(:sidereon, :ftp_port)
      end)

      {:ok, pid} = FtpClient.open(~c"127.0.0.1", timeout: 2000, mode: :passive)
      assert :ok == FtpClient.user(pid, ~c"anonymous", ~c"anonymous@")
      assert :ok == FtpClient.type(pid, :binary)

      assert {:ok, listing} = FtpClient.ls(pid, ~c"/some/dir/")
      assert listing == "-rw-r--r-- 1 ftp ftp 1000 Jan 1 00:00 file1.dat\r\n"

      assert :ok == FtpClient.close(pid)
    end

    test "550 -> :epath on both ls and recv_chunk_start", %{port: port} do
      old_port = Application.get_env(:sidereon, :ftp_port)
      Application.put_env(:sidereon, :ftp_port, port)

      on_exit(fn ->
        if old_port,
          do: Application.put_env(:sidereon, :ftp_port, old_port),
          else: Application.delete_env(:sidereon, :ftp_port)
      end)

      {:ok, pid} = FtpClient.open(~c"127.0.0.1", timeout: 2000, mode: :passive)
      assert :ok == FtpClient.user(pid, ~c"anonymous", ~c"anonymous@")
      assert :ok == FtpClient.type(pid, :binary)

      assert {:error, :epath} == FtpClient.ls(pid, ~c"/nonexistent/dir/")
      assert {:error, :epath} == FtpClient.recv_chunk_start(pid, ~c"/nonexistent/file")

      assert :ok == FtpClient.close(pid)
    end

    test "timeout on a non-answering port" do
      {:ok, quiet_server} = FakeFtpServer.start_link(non_answering_control: true)
      quiet_port = FakeFtpServer.port(quiet_server)

      old_port = Application.get_env(:sidereon, :ftp_port)
      Application.put_env(:sidereon, :ftp_port, quiet_port)

      on_exit(fn ->
        FakeFtpServer.stop(quiet_server)

        if old_port,
          do: Application.put_env(:sidereon, :ftp_port, old_port),
          else: Application.delete_env(:sidereon, :ftp_port)
      end)

      assert {:error, :timeout} == FtpClient.open(~c"127.0.0.1", timeout: 100, mode: :passive)
    end

    test "a mode the client does not have is refused" do
      assert FtpClient.open(~c"127.0.0.1", mode: :active) == {:error, {:unsupported_option, :mode}}
      assert FtpClient.open(~c"127.0.0.1", mdoe: :passive) == {:error, {:invalid_option, :mdoe}}
    end

    test "a reply that goes on line by line ends at the timeout" do
      {port, _server} =
        serve({127, 0, 0, 1}, fn socket ->
          Enum.each(1..200, fn _ ->
            _ = :gen_tcp.send(socket, "220-more\r\n")
            Process.sleep(20)
          end)
        end)

      Application.put_env(:sidereon, :ftp_port, port)
      on_exit(fn -> Application.delete_env(:sidereon, :ftp_port) end)

      {microseconds, result} = :timer.tc(fn -> FtpClient.open(~c"127.0.0.1", timeout: 200) end)
      assert result == {:error, :timeout}
      assert microseconds < 2_000_000
    end

    test "a greeting with a code that FTP does not have is no reply" do
      {port, _server} = serve({127, 0, 0, 1}, &:gen_tcp.send(&1, "999 hi\r\n"))
      Application.put_env(:sidereon, :ftp_port, port)
      on_exit(fn -> Application.delete_env(:sidereon, :ftp_port) end)
      assert {:error, {:bad_reply, "999 hi\r\n"}} = FtpClient.open(~c"127.0.0.1", timeout: 2000)
    end

    test "over IPv6 the extended passive mode is asked for at once" do
      test = self()

      {port, _server} =
        serve({0, 0, 0, 0, 0, 0, 0, 1}, fn socket ->
          :ok = :gen_tcp.send(socket, "220 ready\r\n")
          {:ok, command} = :gen_tcp.recv(socket, 0, 2000)
          send(test, {:command, command})
          :gen_tcp.send(socket, "500 no\r\n")
        end)

      Application.put_env(:sidereon, :ftp_port, port)
      on_exit(fn -> Application.delete_env(:sidereon, :ftp_port) end)

      {:ok, pid} = FtpClient.open({0, 0, 0, 0, 0, 0, 0, 1}, timeout: 2000)
      assert {:error, {:ftp_error, 500, _}} = FtpClient.recv_chunk_start(pid, "/file")
      assert_received {:command, "EPSV\r\n"}
      FtpClient.close(pid)
    end

    test "multiline reply parsing" do
      {:ok, multi_server} =
        FakeFtpServer.start_link(
          greeting: "220-Header Line 1\r\n220-Header Line 2\r\n220 Ready\r\n",
          user_reply: "331-Please provide pass\r\n331 Pass needed\r\n",
          pass_reply: "230-Welcome back!\r\n230 User logged in\r\n"
        )

      multi_port = FakeFtpServer.port(multi_server)

      old_port = Application.get_env(:sidereon, :ftp_port)
      Application.put_env(:sidereon, :ftp_port, multi_port)

      on_exit(fn ->
        FakeFtpServer.stop(multi_server)

        if old_port,
          do: Application.put_env(:sidereon, :ftp_port, old_port),
          else: Application.delete_env(:sidereon, :ftp_port)
      end)

      {:ok, pid} = FtpClient.open(~c"127.0.0.1", timeout: 2000, mode: :passive)
      assert :ok == FtpClient.user(pid, ~c"anonymous", ~c"anonymous@")
      assert :ok == FtpClient.type(pid, :binary)
      assert :ok == FtpClient.close(pid)
    end
  end

  describe "integration test via Sidereon.GNSS.Data.ftp_fetch/2" do
    test "round-trip file, listing, and 550 not_found_on_archive mapping", %{port: port} do
      old_module = Application.get_env(:sidereon, :ftp_module)
      old_port = Application.get_env(:sidereon, :ftp_port)

      Application.put_env(:sidereon, :ftp_module, FtpClient)
      Application.put_env(:sidereon, :ftp_port, port)

      on_exit(fn ->
        if old_module,
          do: Application.put_env(:sidereon, :ftp_module, old_module),
          else: Application.delete_env(:sidereon, :ftp_module)

        if old_port,
          do: Application.put_env(:sidereon, :ftp_port, old_port),
          else: Application.delete_env(:sidereon, :ftp_port)
      end)

      # 1. File download round-trip
      file_url = "ftp://127.0.0.1/some/file"
      assert {:ok, file_bytes} = Data.ftp_fetch(file_url, [])
      assert byte_size(file_bytes) == 10_000

      # 2. Directory listing round-trip
      dir_url = "ftp://127.0.0.1/some/dir/"
      assert {:ok, listing_bytes} = Data.ftp_fetch(dir_url, [])
      assert listing_bytes == "-rw-r--r-- 1 ftp ftp 1000 Jan 1 00:00 file1.dat\r\n"

      # 3. 550 -> not_found_on_archive mapping
      missing_url = "ftp://127.0.0.1/nonexistent/file"
      assert {:error, {:not_found_on_archive, ^missing_url}} = Data.ftp_fetch(missing_url, [])
    end
  end

  describe "a download from the FTP archive of the catalog" do
    test "goes to the host of the control connection, whatever host the server names" do
      # Nothing listens on the named address.
      archive = archive(passive_host: "127,0,0,2")

      assert {:ok, "orbit" <> _} = Data.ftp_fetch(@file_url, timeout_s: 2)
      assert {:ok, "-rw" <> _} = Data.ftp_fetch("ftp://igs.gnsswhu.cn" <> @folder, timeout_s: 2)
      assert ("RETR " <> @file_path) in commands(archive)
    end

    test "logs in as anonymous with the password anonymous@" do
      archive = archive()
      assert {:ok, _bytes} = Data.ftp_fetch(@file_url, [])

      assert ["USER anonymous", "PASS anonymous@", "TYPE I", "PASV", "RETR " <> @file_path | _] = commands(archive)
    end

    test "reads a listing as text" do
      archive = archive()
      assert {:ok, _listing} = Data.ftp_fetch("ftp://igs.gnsswhu.cn" <> @folder, [])
      assert "TYPE A" in commands(archive)
    end

    test "takes the extended passive mode after a refusal of the passive mode" do
      for code <- [502, 550] do
        archive = archive(replies: %{"PASV" => "#{code} not here\r\n"})
        assert {:ok, "orbit" <> _} = Data.ftp_fetch(@file_url, [])
        assert "EPSV" in commands(archive)
      end
    end

    test "accepts a reply that comes before the start of the transfer" do
      archive(before_data: "200 ok\r\n")
      assert {:ok, "orbit" <> _} = Data.ftp_fetch(@file_url, [])
    end

    # The server's answers, the error of an exact acquisition, and how often it is tried.
    for {name, opts, kind, attempts} <- [
          {"a missing file", [missing_paths: ["WUM0"]], :absent, 1},
          {"a refusal at the greeting", [greeting: "550 no\r\n"], :ftp_perm, 1},
          {"a refused login", [replies: %{"PASS" => "530 no\r\n"}], :ftp_perm, 1},
          {"a refused type", [replies: %{"TYPE" => "504 no\r\n"}], :ftp_perm, 1},
          {"no passive mode", [replies: %{"PASV" => "502 no\r\n", "EPSV" => "502 no\r\n"}], :ftp_perm, 1},
          {"550 to the command RETR", [replies: %{"RETR" => "550 no\r\n"}], :absent, 1},
          {"550 to the command USER", [replies: %{"USER" => "550 no\r\n"}], :ftp_perm, 1},
          {"550 to the command PASS", [replies: %{"PASS" => "550 no\r\n"}], :ftp_perm, 1},
          {"550 to the command TYPE", [replies: %{"TYPE" => "550 no\r\n"}], :ftp_perm, 1},
          {"550 to the commands PASV and EPSV", [replies: %{"PASV" => "550 no\r\n", "EPSV" => "550 no\r\n"}], :ftp_perm,
           1},
          {"550 after the data", [after_data: "550 no\r\n"], :ftp_perm, 1},
          {"a disk error after the data", [after_data: "551 broken\r\n"], :ftp_perm, 1},
          {"too many users", [greeting: "421 busy\r\n"], :connection, 3},
          {"no data connection", [replies: %{"RETR" => "425 no\r\n"}], :connection, 3},
          {"a transfer the server gave up", [after_data: "426 broken\r\n"], :connection, 3},
          {"no reply after the data", [after_data: :close], :connection, 3},
          {"a reset while the data come", [reset_data: true], :connection, 3},
          {"a passive reply with an impossible port", [replies: %{"PASV" => "227 (127,0,0,1,300,1)\r\n"}], :connection,
           3},
          {"a passive reply without numbers", [replies: %{"PASV" => "227 (a,b,c,d,e,f)\r\n"}], :connection, 3},
          {"an extended reply with an impossible port",
           [replies: %{"PASV" => "502 no\r\n", "EPSV" => "229 (|||99999|)\r\n"}], :connection, 3},
          {"no FTP server", [greeting: "hello\r\n"], :connection, 3},
          {"a reply line without an end", [greeting: String.duplicate("2", 20_000)], :connection, 3},
          {"a reply without an end", [greeting: "220-" <> String.duplicate("\r\n and more", 20_000)], :connection, 3},
          {"silence", [replies: %{"RETR" => ""}], :timeout, 3}
        ] do
      @tag opts: opts, kind: kind, attempts: attempts
      test "#{name} is #{kind}, after #{attempts} of 3 attempts", %{opts: opts, kind: kind, attempts: attempts} do
        archive = archive(opts)
        cache = Path.join(System.tmp_dir!(), "ftp-archive-#{System.unique_integer([:positive])}")
        on_exit(fn -> File.rm_rf!(cache) end)

        {:ok, product} = Data.ops_ultra_sp3(:wum_nrt, ~D[2026-08-03], issue: "0500")
        {:ok, request} = Data.request(product, [Distribution.direct()])
        options = [cache_dir: cache, retries: 3, backoff_s: 0, timeout_s: 0.3]

        expected =
          if kind == :absent, do: {:product_not_published, 404, @file_url}, else: {:transport, kind, @file_url}

        assert {Data.acquire(request, options), connections(archive)} == {{:error, expected}, attempts}
      end
    end

    test "a refused listing is not asked for again" do
      archive = archive(replies: %{"PASS" => "530 no\r\n"})

      assert {:unreachable, "ftp://igs.gnsswhu.cn" <> @folder, {:network, {:ftp, {:ftp_error, 530, _}}}} =
               Data.publication_status(:wum_nrt, :sp3, now: ~U[2026-08-04 07:08:00Z])

      assert connections(archive) == 1
    end

    test "550 to the command LIST is a missing folder, and at any other step a refusal" do
      url = "ftp://igs.gnsswhu.cn" <> @folder
      archive(replies: %{"LIST" => "550 no\r\n"})
      assert Data.ftp_fetch(url, []) == {:error, {:not_found_on_archive, url}}

      for opts <-
            [[greeting: "550 no\r\n"], [after_data: "550 no\r\n"]] ++
              for(verb <- ["USER", "PASS", "TYPE"], do: [replies: %{verb => "550 no\r\n"}]) do
        archive(opts)
        assert {:error, {:network, {:ftp, {:ftp_error, 550, _reply}} = reason}} = Data.ftp_fetch(url, [])
        assert Data.ftp_refusal?(reason)
      end
    end

    # The client of OTP gives every 550 as `:epath`.
    test "a client that does not tell the steps apart gives the same" do
      defmodule Epath do
        @moduledoc false
        def open(_host, _opts), do: {:ok, self()}
        def user(_pid, _user, _password), do: at(:user)
        def type(_pid, _mode), do: at(:type)
        def recv_chunk_start(_pid, _path), do: at(:recv_chunk_start)
        def recv_chunk(_pid), do: at(:recv_chunk)
        def close(_pid), do: :ok
        defp at(step), do: if(Process.get(:epath) == step, do: {:error, :epath}, else: :ok)
      end

      old_module = Application.get_env(:sidereon, :ftp_module)
      Application.put_env(:sidereon, :ftp_module, Epath)

      on_exit(fn ->
        if old_module,
          do: Application.put_env(:sidereon, :ftp_module, old_module),
          else: Application.delete_env(:sidereon, :ftp_module)
      end)

      for step <- [:user, :type, :recv_chunk] do
        Process.put(:epath, step)
        assert {:error, {:network, {:ftp, {:ftp_error, 550, _reply}}}} = Data.ftp_fetch(@file_url, [])
      end

      Process.put(:epath, :recv_chunk_start)
      assert Data.ftp_fetch(@file_url, []) == {:error, {:not_found_on_archive, @file_url}}
    end

    test "a refused login does not lead to an older product" do
      archive = archive(replies: %{"PASS" => "550 no\r\n"})
      cache = Path.join(System.tmp_dir!(), "ftp-archive-#{System.unique_integer([:positive])}")
      on_exit(fn -> File.rm_rf!(cache) end)
      opts = [cache_dir: cache, retries: 1, timeout_s: 2]

      assert {:error, {:transport, :ftp_perm, "ftp://" <> _}} =
               Data.fetch_merged_sp3(~N[2026-08-03 05:30:00], [:wum_nrt], opts)

      assert connections(archive) == 1
    end

    # An FTP server answers LIST of a folder that does not exist with an empty listing.
    test "an empty listing is a folder in which nothing is published" do
      listing = File.read!(Path.join(__DIR__, "fixtures/listings/whu-mgex-2430-20260804.txt"))
      before = "/pub/gps/products/mgex/2429/"
      now = ~U[2026-08-04 07:08:00Z]

      archive = archive(listings: %{@folder => "", before => listing})
      assert {:published, %{issue: "0500", listing_url: url}} = Data.publication_status(:wum_nrt, :sp3, now: now)
      assert url == "ftp://igs.gnsswhu.cn" <> before
      assert for("LIST " <> folder <- commands(archive), do: folder) == [@folder, before]

      archive(listings: %{@folder => "", before => ""})
      assert {:nothing_published, [_, _]} = Data.publication_status(:wum_nrt, :sp3, now: now)

      # Over HTTP a missing folder is a 404, and an empty body is no listing.
      fetcher = fn _url, _opts -> {:ok, ""} end

      assert {:unreachable, "https://" <> _, _reason} =
               Data.publication_status(:gfz_ult, :sp3, now: now, listing_fetcher: fetcher)
    end

    test "stops at the size limit, for a listing as for a file" do
      archive(
        listings: %{@folder => String.duplicate("x", 200_000)},
        files: %{@file_path => String.duplicate("x", 200_000)}
      )

      for path <- [@folder, @file_path] do
        assert Data.ftp_fetch("ftp://igs.gnsswhu.cn" <> path, max_compressed_bytes: 1000) ==
                 {:error, {:download_size_exceeded, 1000}}
      end

      {:ok, pid} = FtpClient.open({127, 0, 0, 1}, timeout: 2000)
      :ok = FtpClient.user(pid, "anonymous", "anonymous@")
      assert FtpClient.ls(pid, @folder, 1000) == {:error, {:download_size_exceeded, 1000}}
      :ok = FtpClient.close(pid)
    end

    test "sends no command with a line break in it" do
      archive = archive()
      {:ok, pid} = FtpClient.open({127, 0, 0, 1}, timeout: 2000)

      assert {:error, :invalid_command} = FtpClient.user(pid, "anonymous\r\nDELE x", "anonymous@")
      assert {:error, :invalid_command} = FtpClient.recv_chunk_start(pid, "/a\r\nDELE x")
      assert {:error, :invalid_command} = FtpClient.ls(pid, "/a\nDELE x")
      assert {:error, :invalid_command} = FtpClient.ls(pid, "/a\r\n")
      assert {:error, :invalid_command} = FtpClient.recv_chunk_start(pid, "/a\r\n")
      :ok = FtpClient.close(pid)
      refute Enum.any?(commands(archive), &(&1 =~ ~r/DELE|LIST|RETR/))
    end
  end

  # One connection, answered by `answer`.
  defp serve(address, answer) do
    family = if tuple_size(address) == 8, do: [:inet6], else: []
    {:ok, listener} = :gen_tcp.listen(0, [:binary, packet: :line, active: false, ip: address] ++ family)
    {:ok, port} = :inet.port(listener)

    server =
      start_supervised!(
        {Task,
         fn ->
           {:ok, socket} = :gen_tcp.accept(listener)
           answer.(socket)
         end}
      )

    :ok = :gen_tcp.controlling_process(listener, server)
    {port, server}
  end

  # Starts a server that plays the archive.
  defp archive(opts \\ []) do
    defaults = [
      notify: self(),
      files: %{@file_path => String.duplicate("orbit", 2000)},
      missing_paths: []
    ]

    {:ok, server} = FakeFtpServer.start_link(Keyword.merge(defaults, opts))
    settings = [ftp_module: LocalArchive, ftp_port: FakeFtpServer.port(server)]
    before = for {key, _value} <- settings, do: {key, Application.fetch_env(:sidereon, key)}
    for {key, value} <- settings, do: Application.put_env(:sidereon, key, value)

    on_exit(fn ->
      FakeFtpServer.stop(server)

      for {key, value} <- before do
        case value do
          {:ok, value} -> Application.put_env(:sidereon, key, value)
          :error -> Application.delete_env(:sidereon, key)
        end
      end
    end)

    server
  end

  defp commands(_archive, seen \\ []) do
    receive do
      {:ftp_command, line} -> commands(nil, [line | seen])
    after
      100 -> Enum.reverse(seen)
    end
  end

  defp connections(_archive, count \\ 0) do
    receive do
      :ftp_connection -> connections(nil, count + 1)
    after
      100 -> count
    end
  end

  defp read_all_chunks(pid, acc) do
    case FtpClient.recv_chunk(pid) do
      :ok ->
        Enum.reverse(acc)

      {:ok, chunk} ->
        read_all_chunks(pid, [chunk | acc])

      {:error, reason} ->
        flunk("Unexpected recv_chunk error: #{inspect(reason)}")
    end
  end
end

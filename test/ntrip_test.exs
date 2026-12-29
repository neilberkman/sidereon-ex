defmodule Sidereon.GNSS.NtripTest do
  use ExUnit.Case, async: true

  alias Sidereon.GNSS.Ntrip
  alias Sidereon.GNSS.Ntrip.GgaPosition
  alias Sidereon.GNSS.SSR

  @moduletag timeout: 300_000

  # Bounds the wait for a message on a busy host. No test measures it.
  @wait_ms 30_000

  @core_fixtures Path.join(__DIR__, "fixtures")
  @table """
  STR;MOUNT;ID;RTCM 3.2;1004(1),1006(10);2;GPS;NET;USA;40.0;-105.0;1;0;GEN;none;B;N;9600;misc
  """

  test "sourcetable parser returns typed records and serializes through core" do
    assert {:ok, table} = Ntrip.parse_sourcetable(@table)
    assert [%Ntrip.StrRecord{} = stream] = table.records
    assert stream.mountpoint == "MOUNT"
    assert stream.nmea_required == true
    assert stream.authentication == :basic

    assert {:ok, text} = Ntrip.sourcetable_to_text(table)
    assert text =~ "STR;MOUNT;ID"
  end

  test "format_gga returns the complete canonical sentence" do
    assert {:ok, sentence} =
             Ntrip.format_gga(%GgaPosition{lat_deg: 40.0, lon_deg: -105.0, height_m: 1600.0}, 12_345.67)

    assert sentence ==
             "$GPGGA,032545.67,4000.0000000,N,10500.0000000,W,1,10,1.00,1600.0,M,,,,*2E\r\n"
  end

  test "format_gga uses the complete public default position" do
    position = %GgaPosition{}

    assert position ==
             %GgaPosition{
               lat_deg: 0.0,
               lon_deg: 0.0,
               height_m: 0.0,
               fix_quality: 1,
               num_satellites: 10,
               hdop: 1.0
             }

    assert {:ok, sentence} = Ntrip.format_gga(position, 0.0)

    expected =
      <<36>> <>
        "GPGGA,000000.00,0000.0000000,N,00000.0000000,E,1,10,1.00,0.0,M,,,,*0F" <>
        <<13, 10>>

    assert sentence == expected
  end

  test "format_gga preserves all position metadata and floors time to centiseconds" do
    position = %GgaPosition{
      lat_deg: -33.865143,
      lon_deg: -151.2099,
      height_m: 58.7,
      fix_quality: 4,
      num_satellites: 7,
      hdop: 0.75
    }

    assert {:ok, sentence} = Ntrip.format_gga(position, 86_399.999)

    assert sentence ==
             "$GPGGA,235959.99,3351.9085800,S,15112.5940000,W,4,07,0.75,58.7,M,,,,*3D\r\n"
  end

  test "format_gga returns core validation errors for coordinates and time" do
    assert {:error, "invalid input: GGA latitude outside [-90, 90]"} =
             Ntrip.format_gga(%GgaPosition{lat_deg: 90.0001}, 1.0)

    assert {:error, "invalid input: GGA time must be in [0, 86400)"} =
             Ntrip.format_gga(%GgaPosition{}, 86_400.0)
  end

  test "request_bytes exposes the core NTRIP request builder" do
    assert {:ok, request} =
             Ntrip.request_bytes("caster.invalid",
               mountpoint: "MOUNT",
               version: :rev1,
               credentials: {"user", "pass"},
               user_agent_product: "sidereon-test/1"
             )

    assert request =~ "GET /MOUNT HTTP/1.0\r\n"
    assert request =~ "User-Agent: NTRIP sidereon-test/1\r\n"
    assert request =~ "Authorization: Basic dXNlcjpwYXNz\r\n"
    assert String.ends_with?(request, "\r\n\r\n")

    assert {:ok, ^request} =
             Ntrip.ntrip_request_bytes("caster.invalid",
               mountpoint: "MOUNT",
               version: :rev1,
               credentials: {"user", "pass"},
               user_agent_product: "sidereon-test/1"
             )
  end

  test "request_bytes defaults its user agent to the core package version" do
    assert {:ok, request} = Ntrip.request_bytes("caster.invalid", mountpoint: "MOUNT", version: :rev1)
    package_version = Application.spec(:sidereon, :vsn) |> to_string()
    assert request =~ "User-Agent: NTRIP sidereon/#{package_version}\r\n"
  end

  test "sourcetable fetch can run over an injected raw transport" do
    transport = fn request, _opts ->
      assert request =~ "GET / HTTP/1.0"
      {:ok, ["SOURCETABLE 200 OK\r\n", @table]}
    end

    assert {:ok, table} = Ntrip.sourcetable("caster.invalid", version: :rev1, transport_fun: transport)
    assert [%Ntrip.StrRecord{mountpoint: "MOUNT"}] = table.records
  end

  test "a raw socket that is refused is a network error" do
    {:ok, listen} = :gen_tcp.listen(0, ip: {127, 0, 0, 1})
    {:ok, port} = :inet.port(listen)
    :ok = :gen_tcp.close(listen)

    assert {:error, {:network, :econnrefused}} = Ntrip.sourcetable("127.0.0.1", version: :rev1, port: port)
  end

  test "an exception the injected transport raises reaches the caller as itself" do
    fails = fn _request, _opts -> :erlang.error({:transport_down, :test}) end
    call = fn -> Ntrip.sourcetable("caster.invalid", version: :rev1, transport_fun: fails) end
    error = assert_raise ErlangError, call
    assert error.original == {:transport_down, :test}

    refuses = fn _request, _opts -> :erlang.error(:badarg) end
    assert_raise ArgumentError, fn -> Ntrip.sourcetable("caster.invalid", version: :rev1, transport_fun: refuses) end
  end

  test "stream process delivers payload from an injected transport" do
    owner = self()

    transport = fn request, _opts ->
      assert request =~ "GET /MOUNT HTTP/1.0"
      {:ok, ["ICY 200 OK\r\n\r\nabc"]}
    end

    assert {:ok, _pid} =
             Ntrip.Stream.start_link(
               host: "caster.invalid",
               mountpoint: "MOUNT",
               version: :rev1,
               sink: owner,
               transport_fun: transport
             )

    assert_receive {:ntrip, _ref, {:payload, "abc"}}, @wait_ms
    assert_receive {:ntrip, _ref, {:down, :normal}}, @wait_ms
  end

  test "long input gives one payload and the same messages, however the client cuts it" do
    frames =
      @core_fixtures
      |> Path.join("ssr/SSRA02IGS0_2026181234930_1060.hex")
      |> File.read!()
      |> hex_bytes()

    # Text between the frames, and bytes that look like the start of a frame.
    payload = :binary.copy(frames <> "noise" <> :binary.copy(<<0xD3>>, 40), 250)
    assert byte_size(payload) > 3 * 4096
    chunk = Integer.to_string(byte_size(payload), 16) <> "\r\n" <> payload <> "\r\n"
    http = "HTTP/1.1 200 OK\r\nContent-Type: gnss/data\r\nTransfer-Encoding: chunked\r\n\r\n"

    for {version, response} <- [rev1: "ICY 200 OK\r\n\r\n" <> payload, rev2: http <> chunk] do
      assert {:ok, _pid} =
               Ntrip.Stream.start_link(
                 host: "caster.invalid",
                 mountpoint: "MOUNT",
                 version: version,
                 sink: self(),
                 sink_mode: :rtcm,
                 transport_fun: fn _request, _opts -> {:ok, [response]} end
               )

      assert_receive {:ntrip, ref, {:payload, ^payload}}, @wait_ms
      assert_receive {:ntrip, ^ref, {:down, :normal}}, @wait_ms

      whole =
        for {:ok, message} <- Sidereon.NIF.rtcm_assembler_push(Sidereon.NIF.rtcm_assembler_new("strict"), payload),
            do: message

      assert length(whole) > 200
      assert received_messages(ref) == whole
      refute_received {:ntrip, ^ref, _}
    end
  end

  test "input after the head of a sourcetable completes it" do
    records = String.duplicate(@table, 200)
    response = "SOURCETABLE 200 OK\r\n" <> records <> "ENDSOURCETABLE\r\n"
    assert byte_size(response) > 3 * 4096

    assert {:ok, _pid} =
             Ntrip.Stream.start_link(
               host: "caster.invalid",
               version: :rev1,
               sink: self(),
               transport_fun: fn _request, _opts -> {:ok, [response]} end
             )

    assert_receive {:ntrip, _ref, {:sourcetable, table}}, @wait_ms
    assert length(table.records) == 200
  end

  test "fake caster reconnects with backoff after a stream disconnect" do
    caster =
      start_fake_caster([
        accept_stream("one"),
        accept_stream("two", 50)
      ])

    assert {:ok, pid} =
             Ntrip.Stream.start_link(
               host: "127.0.0.1",
               port: caster.port,
               mountpoint: "MOUNT",
               version: :rev1,
               sink: self(),
               stall_timeout_s: 30.0,
               reconnect: %{initial_s: 0.01, factor: 1.0, cap_s: 0.01, max_reconnects: 1}
             )

    on_exit(fn -> stop_stream(pid) end)

    assert_receive {:fake_caster, :accepted, 1}, @wait_ms
    assert_receive {:fake_caster, :request, 1, request1}, @wait_ms
    assert request1 =~ "GET /MOUNT HTTP/1.0"
    assert_receive {:ntrip, _ref, {:payload, "one"}}, @wait_ms
    assert_receive {:ntrip, _ref, {:reconnecting, :stream_ended, 1}}, @wait_ms

    assert_receive {:fake_caster, :accepted, 2}, @wait_ms
    assert_receive {:fake_caster, :request, 2, request2}, @wait_ms
    assert request2 =~ "GET /MOUNT HTTP/1.0"
    assert_receive {:ntrip, _ref, {:payload, "two"}}, @wait_ms
  end

  test "a whole number of seconds is read as seconds, whatever its size" do
    for {seconds, milliseconds} <- [{1000, 1_000_000}, {1001, 1_001_000}, {1200, 1_200_000}, {0.25, 250}, {0, 1}] do
      assert Ntrip.seconds_to_ms(seconds) == milliseconds
      assert Ntrip.seconds_to_ms(seconds / 1) == milliseconds
    end

    # The longest time a timer takes.
    assert Ntrip.seconds_to_ms(10_000_000) == 4_294_967_295
  end

  test "the delay between attempts grows up to its cap, whatever the factor and the count" do
    delays = fn initial, factor, cap -> Enum.map(0..3, &Ntrip.backoff_s(initial, factor, cap, &1)) end
    assert delays.(1.0, 2.0, 5.0) == [1.0, 2.0, 4.0, 5.0]
    assert delays.(1, 2, 60) == [1, 2, 4, 8]
    assert delays.(8.0, 0.5, 60.0) == [8.0, 4.0, 2.0, 1.0]
    assert delays.(9.0, 1.0, 5.0) == [5.0, 5.0, 5.0, 5.0]
    assert delays.(0, 2.0, 5.0) == [0, 0, 0, 0]
    assert delays.(1.0, 1.0e200, 60.0) == [1.0, 60.0, 60.0, 60.0]
    assert delays.(1.0, 1.0e200, 1.0e308) == [1.0, 1.0e200, 1.0e308, 1.0e308]

    for grown <- [1024, 1025, 1_000_000] do
      assert Ntrip.backoff_s(1.0, 2.0, 60.0, grown) == 60.0
      assert Ntrip.backoff_s(1.0, 1.0, 60.0, grown) == 1.0
    end
  end

  test "a stall time-out above 1000 s does not end a stream that pauses for a second" do
    caster = start_fake_caster([accept_stream("one", 1_600)])

    assert {:ok, pid} =
             Ntrip.Stream.start_link(
               host: "127.0.0.1",
               port: caster.port,
               mountpoint: "MOUNT",
               version: :rev1,
               sink: self(),
               connect_timeout_s: 1001,
               stall_timeout_s: 1001,
               reconnect: %{initial_s: 0.01, factor: 1.0, cap_s: 0.01, max_reconnects: 0}
             )

    on_exit(fn -> stop_stream(pid) end)

    assert_receive {:ntrip, _ref, {:payload, "one"}}, @wait_ms
    assert_receive {:ntrip, _ref, {:down, reason}}, @wait_ms
    assert reason == :stream_ended
  end

  test "fake caster observes immediate and paced GGA writes" do
    caster = start_fake_caster([accept_gga_probe()])
    test_process = self()
    position = %GgaPosition{lat_deg: 40.0, lon_deg: -105.0, height_m: 1600.0}

    assert {:ok, pid} =
             Ntrip.Stream.start_link(
               host: "127.0.0.1",
               port: caster.port,
               mountpoint: "VRS",
               version: :rev1,
               sink: self(),
               stall_timeout_s: 30.0,
               gga: %{
                 position: fn ->
                   send(test_process, {:gga_generated, System.monotonic_time(:millisecond)})
                   position
                 end,
                 interval_s: 0.1
               },
               reconnect: %{initial_s: 1.0, factor: 1.0, cap_s: 1.0, max_reconnects: 0}
             )

    on_exit(fn -> stop_stream(pid) end)

    assert_receive {:fake_caster, :accepted, 1}, @wait_ms
    assert_receive {:fake_caster, :gga, 1, first_gga, _first_delay_ms}, @wait_ms
    assert_receive {:fake_caster, :gga, 2, second_gga, _second_delay_ms}, @wait_ms
    assert_receive {:gga_generated, first_generated_ms}, @wait_ms
    assert_receive {:gga_generated, second_generated_ms}, @wait_ms

    assert first_gga =~ "$GPGGA,"
    assert second_gga =~ "$GPGGA,"
    assert second_generated_ms - first_generated_ms >= 75
  end

  test "fake caster payload can ingest decoded SSR messages into a store sink" do
    ssr_bytes =
      @core_fixtures
      |> Path.join("ssr/SSRA02IGS0_2026181234930_1060.hex")
      |> File.read!()
      |> hex_bytes()

    caster = start_fake_caster([accept_stream(ssr_bytes)])
    store = SSR.new()

    assert {:ok, pid} =
             Ntrip.Stream.start_link(
               host: "127.0.0.1",
               port: caster.port,
               mountpoint: "SSR",
               version: :rev1,
               sink: self(),
               sink_mode: :store,
               store: store,
               week_fun: fn -> {2425, 344_970.0} end,
               stall_timeout_s: 30.0,
               reconnect: %{initial_s: 1.0, factor: 1.0, cap_s: 1.0, max_reconnects: 0}
             )

    on_exit(fn -> stop_stream(pid) end)

    assert_receive {:fake_caster, :accepted, 1}, @wait_ms
    assert_receive {:ntrip, _ref, {:down, :stream_ended}}, @wait_ms
    assert {:ok, orbit} = SSR.orbit(store, "G30")
    assert is_float(orbit.radial_m)
  end

  test "fake caster sourcetable for a non-empty mountpoint is terminal" do
    caster =
      start_fake_caster([
        accept_sourcetable(),
        fn socket, parent, index ->
          send(parent, {:fake_caster, :unexpected_reconnect, index})
          recv_request(socket)
        end
      ])

    assert {:ok, pid} =
             Ntrip.Stream.start_link(
               host: "127.0.0.1",
               port: caster.port,
               mountpoint: "MISSING",
               version: :rev1,
               sink: self(),
               stall_timeout_s: 30.0,
               reconnect: %{initial_s: 0.01, factor: 1.0, cap_s: 0.01, max_reconnects: :infinity}
             )

    assert_receive {:fake_caster, :accepted, 1}, @wait_ms
    assert_receive {:ntrip, _ref, {:down, {:mountpoint_not_found, %Ntrip.Sourcetable{} = table}}}, @wait_ms
    assert [%Ntrip.StrRecord{mountpoint: "MOUNT"}] = table.records

    refute_receive {:fake_caster, :accepted, 2}, 150
    refute_receive {:fake_caster, :unexpected_reconnect, 2}, 0
    refute Process.alive?(pid)
  end

  test "public stream drains non-payload NTRIP messages across reconnects" do
    caster =
      start_fake_caster([
        accept_stream("one"),
        accept_stream("two", 50)
      ])

    chunks =
      Ntrip.stream(
        host: "127.0.0.1",
        port: caster.port,
        mountpoint: "MOUNT",
        version: :rev1,
        stall_timeout_s: 30.0,
        reconnect: %{initial_s: 0.01, factor: 1.0, cap_s: 0.01, max_reconnects: 1}
      )
      |> Enum.take(2)

    assert chunks == ["one", "two"]
    refute_receive {:ntrip, _ref, {:reconnecting, _reason, _attempt}}, 50
  end

  describe "a stream" do
    test "reconnects after a socket error and ignores messages of a closed socket" do
      caster = start_fake_caster([hold_stream("one"), accept_stream("two")])
      pid = start_stream(caster.port, reconnect: %{initial_s: 0.01, factor: 1.0, cap_s: 0.01, max_reconnects: 1})
      assert_receive {:ntrip, _ref, {:payload, "one"}}, @wait_ms

      closed = :socket_of_an_earlier_connection
      send(pid, {:tcp, closed, "late"})
      send(pid, {:ssl, closed, "late"})
      send(pid, {:tcp_error, closed, :etimedout})
      send(pid, {:ssl_error, closed, :etimedout})
      send(pid, {:tcp_closed, closed})
      send(pid, {:ssl_closed, closed})
      send(pid, {:tcp_error, :sys.get_state(pid).socket, :etimedout})
      send(caster.pid, :go)

      # The next message after "one": nothing came of the closed socket.
      assert_receive {:ntrip, _ref, message}, @wait_ms
      assert message == {:reconnecting, {:network, :etimedout}, 1}
      assert_receive {:ntrip, _ref, {:payload, "two"}}, @wait_ms
    end

    test "survives data that arrives after a corrupt chunk" do
      head = "HTTP/1.1 200 OK\r\nContent-Type: gnss/data\r\nTransfer-Encoding: chunked\r\n\r\n"

      corrupt = fn socket, _parent, _index ->
        {:ok, _request} = recv_request(socket)
        :ok = :gen_tcp.send(socket, [head, "3\r\nabc\r\n"])
        for _ <- 1..200, do: :gen_tcp.send(socket, "not a chunk size\r\n")
      end

      caster = start_fake_caster([corrupt, accept_stream("two")])
      policy = %{initial_s: 0.05, factor: 1.0, cap_s: 0.05, max_reconnects: 1}
      start_stream(caster.port, version: :rev2, reconnect: policy)
      assert_receive {:ntrip, _ref, {:reconnecting, {:protocol, _detail}, 1}}, @wait_ms
      assert_receive {:ntrip, _ref, {:payload, "two"}}, @wait_ms
    end

    test "starts frames and the stall clock anew after a reconnect" do
      frame =
        @core_fixtures |> Path.join("ssr/SSRA02IGS0_2026181234930_1060.hex") |> File.read!() |> hex_bytes()

      # The first connection ends in a frame of 1023 bytes.
      caster = start_fake_caster([hold_stream(<<0xD3, 3, 255>>), hold_stream(frame)])

      pid =
        start_stream(caster.port,
          sink_mode: :rtcm,
          reconnect: %{initial_s: 0.01, factor: 1.0, cap_s: 0.01, max_reconnects: 1}
        )

      assert_receive {:ntrip, _ref, {:payload, <<0xD3, 3, 255>>}}, @wait_ms
      now = System.monotonic_time(:millisecond)
      :sys.replace_state(pid, &%{&1 | last_rx: now - 3_600_000})
      send(caster.pid, :go)

      assert_receive {:fake_caster, :request, 2, _request}, @wait_ms
      assert :sys.get_state(pid).last_rx >= now
      assert_receive {:ntrip, _ref, {:rtcm, _message}}, @wait_ms
      send(caster.pid, :go)
    end

    test "from stream/1 ends its connection and leaves no message" do
      endless = fn socket, parent, index ->
        {:ok, _request} = recv_request(socket)
        :ok = :gen_tcp.send(socket, "ICY 200 OK\r\n\r\n")
        send_until_closed(socket, parent, index)
      end

      caster = start_fake_caster([endless])
      opts = [host: "127.0.0.1", port: caster.port, mountpoint: "MOUNT", version: :rev1]
      assert ["x" <> _] = opts |> Ntrip.stream() |> Enum.take(1)
      assert_receive {:fake_caster, :client_closed, 1}, @wait_ms
      refute_received {:ntrip, _ref, _message}
    end

    test "from stream/1 gives only its own payload" do
      [a, b] =
        for name <- ["a", "b"] do
          transport = fn _request, _opts -> {:ok, ["ICY 200 OK\r\n\r\n", name, name, name]} end
          Ntrip.stream(host: "caster.invalid", mountpoint: "MOUNT", version: :rev1, transport_fun: transport)
        end

      assert a |> Stream.zip(b) |> Enum.to_list() |> Enum.uniq() == [{"a", "b"}]
      refute_received {:ntrip, _ref, _message}
    end
  end

  describe "tls: true" do
    @tag :tmp_dir
    test "connects to a caster with a valid certificate", %{tmp_dir: dir} do
      {server, cacertfile} = tls_certificate(dir, "localhost")
      icy = ["ICY 200 OK\r\n\r\n", "one"]
      port = start_tls_caster(server, icy)
      start_stream(port, host: "localhost", tls: true, cacertfile: cacertfile)
      assert_receive {:ntrip, _ref, {:payload, "one"}}, @wait_ms

      port = start_tls_caster(server, ["SOURCETABLE 200 OK\r\n", @table, "ENDSOURCETABLE\r\n"])
      opts = [port: port, tls: true, cacertfile: cacertfile]
      assert {:ok, table} = Ntrip.sourcetable("localhost", [version: :rev1] ++ opts)
      assert [%Ntrip.StrRecord{mountpoint: "MOUNT"}] = table.records

      body = @table <> "ENDSOURCETABLE\r\n"
      head = "HTTP/1.1 200 OK\r\nContent-Type: gnss/sourcetable\r\nContent-Length: #{byte_size(body)}\r\n\r\n"
      opts = Keyword.put(opts, :port, start_tls_caster(server, [head, body]))
      assert {:ok, ^table} = put_handle(Ntrip.sourcetable("localhost", [version: :rev2] ++ opts), table)
    end

    @tag :tmp_dir
    @tag :capture_log
    test "refuses an unknown authority and a certificate for another name", %{tmp_dir: dir} do
      {server, cacertfile} = tls_certificate(dir, "localhost")
      port = start_tls_caster(server, "never sent")
      start_stream(port, host: "localhost", tls: true)
      assert_receive {:ntrip, _ref, {:down, {:network, {:tls_alert, {:unknown_ca, _text}}}}}, @wait_ms

      for version <- [:rev1, :rev2] do
        opts = [port: start_tls_caster(server, "never sent"), tls: true, version: version]
        assert {:error, _reason} = Ntrip.sourcetable("localhost", opts)
      end

      for {name, host} <- [{"caster.example", "localhost"}, {"localhost", "127.0.0.1"}] do
        {server, cacertfile} = tls_certificate(dir, name)
        port = start_tls_caster(server, "never sent")
        start_stream(port, host: host, tls: true, cacertfile: cacertfile)
        assert_receive {:ntrip, _ref, {:down, {:network, {:tls_alert, {_alert, text}}}}}, @wait_ms
        assert to_string(text) =~ "hostname_check_failed"

        for version <- [:rev1, :rev2] do
          opts = [port: start_tls_caster(server, "never sent"), tls: true, version: version, cacertfile: cacertfile]
          assert {:error, _reason} = Ntrip.sourcetable(host, opts)
        end
      end

      # An option of `:ssl` that would switch the checks off is refused.
      opts = [host: "127.0.0.1", mountpoint: "MOUNT", tls: true, cacertfile: cacertfile, verify: :verify_none]
      assert Ntrip.Stream.start_link([sink: self()] ++ opts) == {:error, {:invalid_option, :verify}}
      assert_raise ArgumentError, ~r/verify/, fn -> Ntrip.stream(opts) end
      refute_received {:tls_caster, :request}
    end
  end

  describe "an IPv6 address" do
    @loopback {0, 0, 0, 0, 0, 0, 0, 1}

    case :gen_tcp.listen(0, [:inet6, ip: @loopback]) do
      {:ok, listen} -> :gen_tcp.close(listen)
      {:error, reason} -> @describetag skip: "no listener on ::1: #{inspect(reason)}"
    end

    # A zone does not change where ::1 leads. With one, no HTTP client is used.
    @hosts ["::1", "[::1]", "::1%1", "[::1%1]"]

    test "is connected for a stream and for a table" do
      for host <- @hosts do
        caster = start_fake_caster([accept_stream("one")], @loopback)
        start_stream(caster.port, host: host, version: :rev2)
        host_line = "\r\nHost: [::1]:#{caster.port}\r\n"
        assert_receive {:fake_caster, :request, 1, request}, @wait_ms
        assert request =~ host_line
        assert_receive {:ntrip, _ref, {:payload, "one"}}, @wait_ms

        for {version, response} <- [rev1: icy_table(), rev2: http_table(), auto: http_table()] do
          caster = start_fake_caster([accept_response(response)], @loopback)
          assert {:ok, table} = Ntrip.sourcetable(host, version: version, port: caster.port)
          assert [%Ntrip.StrRecord{mountpoint: "MOUNT"}] = table.records
          assert_receive {:fake_caster, :request, 1, request}, @wait_ms
          if version != :rev1, do: assert(request =~ ~r/\r\nhost: \[::1\]:#{caster.port}\r\n/i)
          assert length(Regex.scan(~r/\r\nhost:/i, request)) == if(version == :rev1, do: 0, else: 1)
        end
      end
    end

    test "without a caster is a network error with the reason of the socket" do
      {:ok, listen} = :gen_tcp.listen(0, [:inet6, ip: @loopback])
      {:ok, port} = :inet.port(listen)
      :ok = :gen_tcp.close(listen)

      for host <- @hosts do
        assert Ntrip.sourcetable(host, version: :rev1, port: port) == {:error, {:network, :econnrefused}}
        assert {:error, {:network, reason}} = Ntrip.sourcetable(host, version: :rev2, port: port)
        assert reason == :econnrefused or reason.reason == :econnrefused
        start_stream(port, host: host)
        assert_receive {:ntrip, _ref, {:down, {:network, :econnrefused}}}, @wait_ms
      end

      for host <- ["fe80::1%no such interface", "fe80::1%4294967296", "fe80::1%-1", "fe80::1%\u4e00"],
          version <- [:rev1, :rev2] do
        assert {:error, {:network, reason}} = Ntrip.sourcetable(host, version: version, port: port)
        assert reason in [:enxio, :enodev, :einval]
      end
    end

    @tag :tmp_dir
    test "is checked against the certificate with TLS", %{tmp_dir: dir} do
      {server, cacertfile} = tls_certificate(dir, {:iPAddress, <<1::128>>})
      opts = [tls: true, cacertfile: cacertfile]

      for host <- @hosts do
        port = start_tls_caster(server, ["ICY 200 OK\r\n\r\n", "one"], @loopback)
        start_stream(port, [host: host] ++ opts)
        assert_receive {:ntrip, _ref, {:payload, "one"}}, @wait_ms

        for {version, response} <- [rev1: icy_table(), rev2: http_table()] do
          port = start_tls_caster(server, response, @loopback)
          assert {:ok, table} = Ntrip.sourcetable(host, [version: version, port: port] ++ opts)
          assert [%Ntrip.StrRecord{mountpoint: "MOUNT"}] = table.records
        end
      end
    end

    @tag :tmp_dir
    @tag :capture_log
    test "is refused with TLS for another certificate or an unknown authority", %{tmp_dir: dir} do
      {server, _cacertfile} = tls_certificate(dir, {:iPAddress, <<1::128>>})
      for host <- @hosts, do: refused_by_tls(server, host, [], "unknown_ca")

      # A name that reads as the address is no address.
      for name <- [
            {:iPAddress, <<2::128>>},
            {:iPAddress, <<127, 0, 0, 1>>},
            {:dNSName, ~c"localhost"},
            {:dNSName, ~c"::1"}
          ] do
        {server, cacertfile} = tls_certificate(dir, name)
        for host <- @hosts, do: refused_by_tls(server, host, [cacertfile: cacertfile], "hostname_check_failed")
      end

      refute_received {:tls_caster, :request}
    end

    defp refused_by_tls(server, host, opts, reason) do
      port = start_tls_caster(server, "never sent", @loopback)
      start_stream(port, [host: host, tls: true] ++ opts)
      assert_receive {:ntrip, _ref, {:down, {:network, {:tls_alert, alert}}}}, @wait_ms
      assert inspect(alert) =~ reason

      for version <- [:rev1, :rev2] do
        port = start_tls_caster(server, "never sent", @loopback)
        assert {:error, {:network, error}} = Ntrip.sourcetable(host, [version: version, port: port, tls: true] ++ opts)
        assert inspect(error) =~ reason
      end
    end
  end

  defp icy_table, do: ["SOURCETABLE 200 OK\r\n", @table, "ENDSOURCETABLE\r\n"]

  defp http_table do
    body = @table <> "ENDSOURCETABLE\r\n"
    ["HTTP/1.1 200 OK\r\nContent-Type: gnss/sourcetable\r\nContent-Length: #{byte_size(body)}\r\n\r\n", body]
  end

  defp accept_response(response) do
    fn socket, parent, index ->
      {:ok, request} = recv_request(socket)
      send(parent, {:fake_caster, :request, index, request})
      :ok = :gen_tcp.send(socket, response)
    end
  end

  defp start_stream(port, opts) do
    defaults = [
      host: "127.0.0.1",
      port: port,
      mountpoint: "MOUNT",
      version: :rev1,
      sink: self(),
      stall_timeout_s: 30.0,
      reconnect: %{max_reconnects: 0}
    ]

    {:ok, pid} = Ntrip.Stream.start_link(Keyword.merge(defaults, opts))
    on_exit(fn -> stop_stream(pid) end)
    pid
  end

  # The certificate of a server for a name or an address, and a file with the authority that
  # signed it.
  defp tls_certificate(dir, name) when is_binary(name), do: tls_certificate(dir, {:dNSName, String.to_charlist(name)})

  defp tls_certificate(dir, name) do
    key = [key: {:namedCurve, :secp256r1}, digest: :sha256]
    names = {:Extension, {2, 5, 29, 17}, false, [name]}
    chain = %{root: key, intermediates: [], peer: key}
    server_chain = %{chain | peer: [{:extensions, [names]} | key]}
    data = :public_key.pkix_test_data(%{server_chain: server_chain, client_chain: chain})
    path = Path.join(dir, "#{System.unique_integer([:positive])}.pem")
    pem = for der <- data.client_config[:cacerts], do: {:Certificate, der, :not_encrypted}
    File.write!(path, :public_key.pem_encode(pem))
    {Keyword.take(data.server_config, [:cert, :key]), path}
  end

  # Serves one connection.
  defp start_tls_caster(server, response, ip \\ {127, 0, 0, 1}) do
    options = [:binary, family(ip), active: false, ip: ip, log_level: :none] ++ server
    {:ok, listen} = :ssl.listen(0, options)
    {:ok, {_ip, port}} = :ssl.sockname(listen)
    parent = self()

    spawn_link(fn ->
      with {:ok, socket} <- :ssl.transport_accept(listen),
           {:ok, socket} <- :ssl.handshake(socket, @wait_ms),
           {:ok, _request} <- :ssl.recv(socket, 0, @wait_ms) do
        send(parent, {:tls_caster, :request})
        :ssl.send(socket, response)
        :ssl.close(socket)
      end
    end)

    port
  end

  defp put_handle({:ok, table}, %{handle: handle}), do: {:ok, %{table | handle: handle}}

  # Keeps the connection until the test sends `:go`.
  defp hold_stream(payload) do
    fn socket, parent, index ->
      accept_stream(payload).(socket, parent, index)
      receive(do: (:go -> :ok))
    end
  end

  defp send_until_closed(socket, parent, index) do
    case :gen_tcp.send(socket, "x") do
      :ok ->
        Process.sleep(1)
        send_until_closed(socket, parent, index)

      {:error, _reason} ->
        send(parent, {:fake_caster, :client_closed, index})
    end
  end

  defp received_messages(ref) do
    receive do
      {:ntrip, ^ref, {:rtcm, message}} -> [message | received_messages(ref)]
    after
      0 -> []
    end
  end

  defp family(ip), do: if(tuple_size(ip) == 8, do: :inet6, else: :inet)

  defp start_fake_caster(handlers, ip \\ {127, 0, 0, 1}) do
    {:ok, listen} = :gen_tcp.listen(0, [:binary, family(ip), active: false, packet: :raw, ip: ip])
    {:ok, port} = :inet.port(listen)
    parent = self()

    pid =
      spawn(fn ->
        handlers
        |> Enum.with_index(1)
        |> Enum.each(fn {handler, index} ->
          case :gen_tcp.accept(listen) do
            {:ok, socket} ->
              send(parent, {:fake_caster, :accepted, index})

              try do
                handler.(socket, parent, index)
              after
                :gen_tcp.close(socket)
              end

            {:error, _reason} ->
              :ok
          end
        end)
      end)

    on_exit(fn ->
      :gen_tcp.close(listen)
      if Process.alive?(pid), do: Process.exit(pid, :kill)
    end)

    %{port: port, pid: pid}
  end

  defp accept_stream(payload, hold_ms \\ 0) do
    fn socket, parent, index ->
      {:ok, request} = recv_request(socket)
      send(parent, {:fake_caster, :request, index, request})
      :ok = :gen_tcp.send(socket, ["ICY 200 OK\r\n\r\n", payload])
      if hold_ms > 0, do: Process.sleep(hold_ms)
    end
  end

  defp accept_gga_probe do
    fn socket, parent, _index ->
      {:ok, _request} = recv_request(socket)
      :ok = :gen_tcp.send(socket, "ICY 200 OK\r\n\r\n")
      started_ms = System.monotonic_time(:millisecond)

      {:ok, first_gga} = recv_until(socket, "\r\n", @wait_ms)
      first_delay_ms = System.monotonic_time(:millisecond) - started_ms
      send(parent, {:fake_caster, :gga, 1, first_gga, first_delay_ms})

      {:ok, second_gga} = recv_until(socket, "\r\n", @wait_ms)
      second_delay_ms = System.monotonic_time(:millisecond) - started_ms
      send(parent, {:fake_caster, :gga, 2, second_gga, second_delay_ms})

      Process.sleep(50)
    end
  end

  defp accept_sourcetable do
    fn socket, _parent, _index ->
      {:ok, _request} = recv_request(socket)
      :ok = :gen_tcp.send(socket, ["SOURCETABLE 200 OK\r\n", @table, "ENDSOURCETABLE\r\n"])
      Process.sleep(20)
    end
  end

  defp recv_request(socket), do: recv_until(socket, "\r\n\r\n", @wait_ms)

  defp recv_until(socket, marker, timeout_ms, acc \\ "") do
    if :binary.match(acc, marker) == :nomatch do
      case :gen_tcp.recv(socket, 0, timeout_ms) do
        {:ok, bytes} -> recv_until(socket, marker, timeout_ms, acc <> bytes)
        {:error, _reason} = error -> error
      end
    else
      {:ok, acc}
    end
  end

  defp stop_stream(pid) do
    Process.exit(pid, :kill)
  end

  defp hex_bytes(hex) do
    hex
    |> String.replace(~r/\s+/, "")
    |> Base.decode16!(case: :mixed)
  end
end

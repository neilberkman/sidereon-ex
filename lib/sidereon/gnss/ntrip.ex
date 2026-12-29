defmodule Sidereon.GNSS.Ntrip do
  @moduledoc """
  NTRIP client helpers and stream process.

  Protocol handling is delegated to the core sans-I/O machine through the NIF.
  This module owns transport, reconnect timing, and delivery of opaque payload
  bytes or decoded RTCM messages. User-supplied NTRIP endpoints are not checked
  against the archive host allowlist; redirects are classified as terminal
  protocol rejections and are never followed.

  Basic credentials over plain TCP are sent in cleartext. Use `tls: true` when
  the caster supports it. The certificate of the caster has to be valid for the host
  name and signed by an authority that the operating system trusts. For a caster with
  another authority, `cacertfile: path` names a PEM file of the authorities to trust
  instead. The checks cannot be switched off.
  """

  use Sidereon.Validation.OptionKeys

  alias Sidereon.GNSS.Ntrip
  alias Sidereon.GNSS.SSR
  alias Sidereon.NIF
  alias Sidereon.NifCall
  alias Sidereon.Validation.Numbers
  alias Sidereon.Validation.OptionKeys

  @default_port 2101
  @default_stall_timeout_s 30.0
  @tcp_options [:binary, active: false, packet: :raw]

  defmodule GgaPosition do
    @moduledoc """
    Position fields for NTRIP VRS GGA output.
    """
    defstruct lat_deg: 0.0,
              lon_deg: 0.0,
              height_m: 0.0,
              fix_quality: 1,
              num_satellites: 10,
              hdop: 1.0
  end

  defmodule Sourcetable do
    @moduledoc """
    Parsed NTRIP sourcetable resource and record list.
    """
    @enforce_keys [:handle, :records]
    defstruct [:handle, :records]

    @type t :: %__MODULE__{
            handle: term(),
            records: [term()]
          }
  end

  defmodule StrRecord do
    @moduledoc "NTRIP STR record."
    defstruct [
      :mountpoint,
      :identifier,
      :format,
      :format_details,
      :carrier,
      :nav_system,
      :network,
      :country,
      :lat_deg,
      :lon_deg,
      :nmea_required,
      :network_solution,
      :generator,
      :compression,
      :authentication,
      :fee,
      :bitrate,
      :misc
    ]
  end

  defmodule CasRecord do
    @moduledoc "NTRIP CAS record."
    defstruct [
      :host,
      :port,
      :identifier,
      :operator,
      :nmea_required,
      :country,
      :lat_deg,
      :lon_deg,
      :fallback_host,
      :fallback_port,
      :misc
    ]
  end

  defmodule NetRecord do
    @moduledoc "NTRIP NET record."
    defstruct [:identifier, :operator, :authentication, :fee, :web_net, :web_str, :web_reg, :misc]
  end

  defmodule OtherRecord do
    @moduledoc "Unknown NTRIP sourcetable record with fields preserved."
    defstruct [:type_tag, fields: []]
  end

  @type error_reason ::
          :unauthorized
          | :digest_not_supported
          | {:mountpoint_not_found, Sourcetable.t() | nil}
          | {:caster_error, String.t()}
          | {:http_status, non_neg_integer(), String.t()}
          | {:unexpected_content_type, String.t()}
          | {:protocol, term()}
          | {:network, term()}
          | {:stream_stalled, number()}
          | {:invalid_option, atom()}
          | Sidereon.argument_error()

  @doc """
  Build the raw NTRIP request bytes for a host and option set.

  The options match `sourcetable/2` and `Ntrip.Stream.start_link/1`: `:mountpoint`,
  `:port`, `:version`, `:credentials`, `:user_agent_product`, and `:gga`.
  This is the public sans-I/O request builder used by the stream and raw
  sourcetable flows.

  `:port` is an integer from 1 to 65535, 2101 by default. Any other value is refused with
  `{:error, {:invalid_option, :port}}`, here, in `sourcetable/2` and in
  `Ntrip.Stream.start_link/1`, also when `:transport_fun` or `:http_client` opens the
  connection.

  `host` is the name or the address of the caster without a port and without a path. An IPv6
  address is stated as `"2001:db8::1"` or in one pair of brackets, and one of a single link
  with its zone after a bare `%`, as in `"fe80::1%eth0"`. The `Host` line has it in brackets
  and without the zone. A name is ASCII: write an international one in its `xn--` form. An
  empty text, any other text with a colon, a bracket or a `/`, and one with white space, a
  control character, a character beyond ASCII or one of `@`, `?`, `#`, `%` and `\\` return
  `{:error, {:invalid_option, :host}}`. A zone may have a space and characters beyond ASCII,
  and none of the others. A name is connected over IPv4, an IPv6 address over IPv6.

  `:user_agent_product` is the product after `NTRIP ` in the `User-Agent` header. The
  default contains the version of the engine and changes with it; state a product for a
  header that stays the same.
  """
  @spec request_bytes(String.t(), keyword()) :: {:ok, binary()} | {:error, error_reason()}
  @option_keys [:credentials, :gga, :mountpoint, :port, :user_agent_product, :version]
  def request_bytes(host, opts \\ []) when is_binary(host) and is_list(opts) do
    with {:ok, config} <- config(host, opts) do
      NIF.ntrip_request_bytes(config)
    end
  rescue
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, :ntrip_request_bytes)
  end

  @doc """
  Alias for `request_bytes/2`, matching the canonical facade function name.
  """
  @spec ntrip_request_bytes(String.t(), keyword()) :: {:ok, binary()} | {:error, error_reason()}
  def ntrip_request_bytes(host, opts \\ []), do: request_bytes(host, opts)

  @doc """
  Fetch and parse a caster sourcetable.

  With `version: :rev1` or the `:gga` option the request goes over a raw socket,
  without them it is an HTTP request. A connection that cannot be opened, a request
  that cannot be sent and a connection that fails later return
  `{:error, {:network, reason}}`, such as `{:error, {:network, :econnrefused}}`.

  An `:http_client` gets an IPv6 address in brackets in its URL, with a zone as `%25eth0`,
  which `URI.parse/1` does not read.
  Without one, the request to an address with a zone goes over a raw socket.

  `:timeout_s` is the longest wait in seconds for the connection and for each part of the
  answer, 30 by default. A wait is at least 1 ms and at most 4294967.295 s, about 49 days:
  a time below or above counts as that limit.
  """
  @spec sourcetable(String.t(), keyword()) :: {:ok, Sourcetable.t()} | {:error, error_reason()}
  @option_keys [
    :cacertfile,
    :credentials,
    :gga,
    :http_client,
    :mountpoint,
    :port,
    :timeout_s,
    :tls,
    :transport_fun,
    :user_agent_product,
    :version
  ]
  def sourcetable(host, opts \\ []) when is_binary(host) do
    fun = Keyword.get(opts, :transport_fun)
    http? = fun == nil and Keyword.get(opts, :version, :auto) in [:auto, :rev2] and not Keyword.has_key?(opts, :gga)

    # The table is what a caster gives without a mountpoint.
    with :ok <- OptionKeys.idle(opts, [mountpoint: ""], :unsupported_option),
         :ok <- OptionKeys.idle(opts, if(http?, do: [], else: [:http_client])),
         :ok <- connection_in_use(host, opts) do
      opts = Keyword.put(opts, :mountpoint, "")

      cond do
        not http? -> raw_sourcetable(host, opts, fun)
        # The HTTP client takes no address with a zone.
        opts[:http_client] == nil and zone?(host) -> raw_sourcetable(host, Keyword.put(opts, :version, :rev2), nil)
        true -> http_sourcetable(host, opts)
      end
    end
  end

  @doc """
  Parse sourcetable bytes through the core parser.
  """
  def parse_sourcetable(bytes) when is_binary(bytes) do
    case NIF.ntrip_parse_sourcetable(bytes) do
      {:ok, table} -> {:ok, to_table(table)}
      {:error, reason} -> {:error, {:protocol, reason}}
    end
  rescue
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, :ntrip_parse_sourcetable)
  end

  @doc """
  Serialize a parsed sourcetable through the core serializer.
  """
  def sourcetable_to_text(%Sourcetable{handle: handle}), do: NIF.ntrip_sourcetable_to_text(handle)

  @doc """
  Format one NMEA GGA sentence for a VRS feed.

  `:fix_quality` and `:num_satellites` are integers from 0 to 255. Any other value is
  refused with `{:error, {:invalid_input, field}}`.
  """
  def format_gga(%GgaPosition{} = position, utc_seconds_of_day) when is_number(utc_seconds_of_day) do
    with {:ok, fields} <- gga_fields(position), do: NIF.ntrip_format_gga(fields, utc_seconds_of_day / 1.0)
  rescue
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, :ntrip_format_gga)
  end

  @doc """
  Return an Elixir stream of payload binaries from a started NTRIP stream process.

  Raises `ArgumentError` for options that `Ntrip.Stream.start_link/1` refuses, such as a
  `:port` outside 1 to 65535 or a `:host` that is no name and no address.

  The process and its connection end with the enumeration.
  """
  @option_keys {[
                  :host,
                  :port,
                  :mountpoint,
                  :version,
                  :credentials,
                  :user_agent_product,
                  :gga,
                  :tls,
                  :cacertfile,
                  :connect_timeout_s,
                  :stall_timeout_s,
                  :reconnect,
                  :sink_mode,
                  :store,
                  :week_fun,
                  :transport_fun
                ], raise: true}
  def stream(opts) when is_list(opts) do
    with {:error, reason} <- stream_settings_in_use(opts), do: raise(ArgumentError, refusal_text(reason))

    Stream.resource(
      fn ->
        ref = make_ref()
        {:ok, pid} = __MODULE__.Stream.start_link(Keyword.merge(opts, sink: self(), stream_ref: ref))
        {pid, ref}
      end,
      &stream_next/1,
      &stream_stop/1
    )
  end

  defp refusal_text({:invalid_option, :port}), do: "option with a value out of range: :port"
  defp refusal_text({:invalid_option, :host}), do: "option with a value that is no name and no address: :host"
  defp refusal_text(reason), do: OptionKeys.message(reason)

  defp stream_next({_pid, ref} = stream) do
    receive do
      {:ntrip, ^ref, {:payload, bytes}} -> {[bytes], stream}
      {:ntrip, ^ref, {:down, _reason}} -> {:halt, stream}
      {:ntrip, ^ref, _message} -> stream_next(stream)
    end
  end

  # The process can be waiting for a connection, so it is not asked to stop. Its
  # socket closes with it.
  defp stream_stop({pid, ref}) do
    monitor = Process.monitor(pid)
    Process.unlink(pid)
    Process.exit(pid, :kill)
    receive(do: ({:DOWN, ^monitor, :process, ^pid, _reason} -> :ok))
    stream_flush(pid, ref)
  end

  defp stream_flush(pid, ref) do
    receive do
      {:ntrip, ^ref, _message} -> stream_flush(pid, ref)
      {:EXIT, ^pid, _reason} -> stream_flush(pid, ref)
    after
      0 -> :ok
    end
  end

  defp http_sourcetable(host, opts) do
    with {:ok, config} <- config(host, Keyword.put(opts, :version, :rev2)),
         {:ok, {path, headers}} <- NIF.ntrip_request_headers(config),
         url = http_url(host, path, opts),
         {:ok, status, reason, response_headers, body} <- http_get(url, headers, opts) do
      case NIF.ntrip_classify_http_response(status, reason, response_headers) do
        {:sourcetable, _} -> parse_sourcetable(IO.iodata_to_binary(body))
        {:rejected, rejection} -> {:error, map_rejection(rejection, nil)}
        {:stream, _} -> {:error, {:protocol, :expected_sourcetable}}
      end
    end
  end

  # The transport - the caller's `:transport_fun` or the socket - runs outside
  # the rescues of `raw_machine/1` and `raw_sourcetable_events/2`, so an
  # exception it raises reaches the caller as itself.
  defp raw_sourcetable(host, opts, transport_fun) do
    version = opts |> Keyword.get(:version, :rev1) |> raw_version()

    with {:ok, config} <- config(host, Keyword.put(opts, :version, version)),
         {:ok, request, machine} <- raw_machine(config),
         {:ok, chunks} <- raw_exchange(host, request, opts, transport_fun) do
      raw_sourcetable_events(machine, chunks)
    end
  end

  defp raw_machine(config) do
    with {:ok, request} <- NIF.ntrip_request_bytes(config) do
      {:ok, request, NIF.ntrip_machine_new(config)}
    end
  rescue
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, :ntrip_request_bytes)
  end

  defp raw_sourcetable_events(machine, chunks) do
    events =
      chunks
      |> Enum.flat_map(&NIF.ntrip_machine_push(machine, IO.iodata_to_binary(&1)))
      |> Kernel.++(NIF.ntrip_machine_finish(machine))

    case Enum.find(events, &match?({:sourcetable, _}, &1)) do
      {:sourcetable, table} -> {:ok, to_table(table)}
      nil -> raw_terminal(events)
    end
  rescue
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, :ntrip_machine_push)
  end

  defp raw_terminal(events) do
    case Enum.find(events, &match?({:rejected, _}, &1)) do
      {:rejected, rejection} -> {:error, map_rejection(rejection, nil)}
      nil -> {:error, {:protocol, :no_sourcetable}}
    end
  end

  defp http_get(url, headers, opts) do
    case Keyword.get(opts, :http_client) do
      fun when is_function(fun, 2) ->
        normalize_http_response(fun.(url, Keyword.put(opts, :headers, headers)))

      nil ->
        req_get(url, headers, opts)
    end
  rescue
    e -> {:error, {:network, Exception.message(e)}}
  catch
    kind, reason -> {:error, {:network, {kind, reason}}}
  end

  defp req_get(url, headers, opts) do
    timeout_ms = seconds_to_ms(Keyword.get(opts, :timeout_s, @default_stall_timeout_s))

    authorities = opts |> Keyword.take([:cacertfile]) |> OptionKeys.stated()

    # A URL has a colon in its host only for an IPv6 address.
    family = if URI.parse(url).host =~ ":", do: [inet6: true, inet4: false], else: []

    # The pool of this library has the default authorities and IPv4. Others need one of their own.
    pool =
      case family ++ authorities do
        [] -> [finch: [name: :"Elixir.Sidereon.GNSS.Ntrip.Finch"]]
        transport_opts -> [connect_options: [transport_opts: transport_opts]]
      end

    case Req.get(
           [
             url: url,
             headers: headers,
             redirect: false,
             retry: false,
             receive_timeout: timeout_ms,
             decode_body: false
           ] ++ pool
         ) do
      {:ok, %Req.Response{status: status, headers: headers, body: body}} ->
        normalize_http_response({:ok, status, "OK", headers, body})

      {:error, reason} ->
        {:error, {:network, reason}}
    end
  end

  defp normalize_http_response({:ok, status, headers, body}) when status in 0..65_535,
    do: normalize_http_response({:ok, status, "OK", headers, body})

  defp normalize_http_response({:ok, status, reason, headers, body}) when status in 0..65_535,
    do: {:ok, status, to_string(reason), normalize_headers(headers), IO.iodata_to_binary(body)}

  defp normalize_http_response({:ok, %{status: status, headers: headers, body: body}}),
    do: normalize_http_response({:ok, status, "OK", headers, body})

  defp normalize_http_response({:error, reason}), do: {:error, {:network, reason}}
  defp normalize_http_response(other), do: {:error, {:network, {:bad_http_response, other}}}

  defp normalize_headers(headers) when is_map(headers), do: headers |> Map.to_list() |> normalize_headers()

  defp normalize_headers(headers) when is_list(headers),
    do: Enum.map(headers, fn {k, v} -> {to_string(k), to_string(v)} end)

  @doc false
  def config(host, opts) do
    with :ok <- host_in_use(host), :ok <- port_in_use(opts), do: checked_config(host, opts)
  end

  # What a connection is made with, in one order for a table and for a stream.
  defp connection_in_use(host, opts) do
    with :ok <- host_in_use(host), :ok <- port_in_use(opts), do: authorities_in_use(opts)
  end

  defp host_in_use(host) do
    if parsed_host(host) == :error, do: {:error, {:invalid_option, :host}}, else: :ok
  end

  # What a host states: a name or an IPv4 address, or an IPv6 address with its text and its
  # zone. A colon elsewhere is that of a port or of a scheme.
  defp parsed_host(host) when is_binary(host) do
    cond do
      not String.valid?(host) or host == "" -> :error
      String.starts_with?(host, "[") -> host |> String.split(["[", "]"]) |> bracketed_ipv6()
      String.contains?(host, ":") -> parsed_ipv6(host)
      host =~ ~r/[^\x21-\x7E]|[\/\\\[\]@?#%]/u -> :error
      true -> {:name, host}
    end
  end

  defp parsed_host(_host), do: :error

  defp bracketed_ipv6(["", literal, ""]), do: parsed_ipv6(literal)
  defp bracketed_ipv6(_parts), do: :error

  defp parsed_ipv6(literal) do
    [text | zone] = String.split(literal, "%", parts: 2)

    with true <- Enum.all?(zone, &(&1 != "" and not (&1 =~ ~r/[\p{Cc}\/\\\[\]@?#%:]/u))),
         {:ok, address} <- text |> String.to_charlist() |> :inet.parse_ipv6strict_address() do
      {:ipv6, address, text, List.first(zone)}
    else
      _ -> :error
    end
  end

  defp zone?(host), do: match?({:ipv6, _address, _text, zone} when is_binary(zone), parsed_host(host))

  # The host of a `Host` line, which has no zone.
  defp header_host(host) do
    case parsed_host(host) do
      {:ipv6, _address, text, _zone} -> "[" <> text <> "]"
      {:name, name} -> name
    end
  end

  # The host of a URL.
  defp url_host(host) do
    case parsed_host(host) do
      {:ipv6, _address, text, zone} when is_binary(zone) ->
        "[" <> text <> "%25" <> URI.encode(zone, &URI.char_unreserved?/1) <> "]"

      _without_zone ->
        header_host(host)
    end
  end

  defp port_in_use(opts) do
    with {:ok, _port} <-
           Numbers.integer(Keyword.get(opts, :port, @default_port), :u16,
             min: 1,
             on_error: fn _ -> {:invalid_option, :port} end
           ),
         do: :ok
  end

  # The fields of a position as the native functions take them.
  @doc false
  def gga_fields(%GgaPosition{} = position) do
    fields = Map.from_struct(position)

    Enum.find_value([:fix_quality, :num_satellites], {:ok, fields}, fn field ->
      with {:ok, _value} <- Numbers.integer(fields[field], :u8, on_error: fn _ -> {:invalid_input, field} end), do: nil
    end)
  end

  defp checked_config(host, opts) do
    credentials =
      case Keyword.get(opts, :credentials) do
        {username, password} -> {to_string(username), to_string(password)}
        nil -> {nil, nil}
      end

    {username, password} = credentials

    term = %{
      host: header_host(host),
      port: Keyword.get(opts, :port, @default_port),
      mountpoint: Keyword.get(opts, :mountpoint, "") |> to_string(),
      version: opts |> Keyword.get(:version, :rev2) |> version_string(),
      username: username,
      password: password,
      user_agent_product: Keyword.get(opts, :user_agent_product),
      gga_interval_s: gga_interval(opts)
    }

    case NIF.ntrip_config_new(term) do
      {:ok, handle} -> {:ok, handle}
      {:error, reason} -> {:error, {:protocol, reason}}
    end
  end

  defp gga_interval(opts) do
    case Keyword.get(opts, :gga) do
      %{interval_s: interval} -> interval / 1.0
      %{} -> 10.0
      _ -> nil
    end
  end

  defp raw_exchange(_host, request, opts, fun) when is_function(fun, 2) do
    case fun.(request, opts) do
      {:ok, chunks} when is_list(chunks) -> {:ok, chunks}
      {:ok, body} when is_binary(body) -> {:ok, [body]}
      {:error, reason} -> {:error, {:network, reason}}
      other -> {:error, {:network, {:bad_transport_response, other}}}
    end
  end

  defp raw_exchange(host, request, opts, nil) do
    transport = if Keyword.get(opts, :tls, false), do: :ssl, else: :gen_tcp
    port = Keyword.get(opts, :port, @default_port)
    timeout = seconds_to_ms(Keyword.get(opts, :timeout_s, @default_stall_timeout_s))

    with {:ok, socket} <- network(connect(transport, host, port, timeout, opts)) do
      result =
        with :ok <- network(send_bytes(transport, socket, request)), do: recv_all(transport, socket, timeout, [])

      close_socket(transport, socket)
      result
    end
  end

  defp network({:error, reason}), do: {:error, {:network, reason}}
  defp network(result), do: result

  # Without TLS no certificate is checked. A caller's transport reads the options itself.
  @doc false
  def authorities_in_use(opts) do
    if opts[:tls] == true or opts[:transport_fun] != nil, do: :ok, else: OptionKeys.idle(opts, [:cacertfile])
  end

  # The host, the port and the names of the `:reconnect` policy of a stream, beside the
  # authorities.
  @doc false
  def stream_settings_in_use(opts) do
    policy = Keyword.get(opts, :reconnect) || %{}

    cond do
      not is_map(policy) and not Keyword.keyword?(policy) -> {:error, {:invalid_option, :reconnect}}
      reason = unknown_reconnect(policy) -> {:error, reason}
      true -> connection_in_use(opts[:host], opts)
    end
  end

  defp unknown_reconnect(policy) do
    case OptionKeys.check(policy, [:initial_s, :factor, :cap_s, :max_reconnects], true) do
      {:error, reason} -> reason
      :ok -> nil
    end
  end

  @doc false
  def connect(:ssl, host, port, timeout, opts) do
    with {:ok, authorities} <- tls_authorities(Keyword.get(opts, :cacertfile)) do
      # `:ssl` checks the certificate against the host, a name or an address, that it connects to.
      match_fun = :public_key.pkix_verify_hostname_match_fun(:https)
      verify = [verify: :verify_peer, customize_hostname_check: [match_fun: match_fun]]
      options = [:binary, active: false] ++ verify ++ authorities

      case parsed_host(host) do
        {:name, name} -> :ssl.connect(String.to_charlist(name), port, options, timeout)
        {:ipv6, address, _text, nil} -> :ssl.connect(address, port, [:inet6 | options], timeout)
        {:ipv6, address, _text, zone} -> connect_tls_in_zone(address, zone, port, options, timeout)
      end
    end
  end

  def connect(:gen_tcp, host, port, timeout, _opts) do
    case parsed_host(host) do
      {:name, name} -> :gen_tcp.connect(String.to_charlist(name), port, @tcp_options, timeout)
      {:ipv6, address, _text, nil} -> :gen_tcp.connect(address, port, [:inet6 | @tcp_options], timeout)
      {:ipv6, address, _text, zone} -> connect_in_zone(address, zone, port, timeout)
    end
  end

  # `:ssl` takes no zone, so it goes over an open socket. It checks the certificate against the
  # address at the other end of it.
  defp connect_tls_in_zone(address, zone, port, options, timeout) do
    started = System.monotonic_time(:millisecond)

    with {:ok, socket} <- connect_in_zone(address, zone, port, timeout) do
      left = max(timeout - (System.monotonic_time(:millisecond) - started), 1)

      with {:error, _reason} = error <- :ssl.connect(socket, options, left) do
        :gen_tcp.close(socket)
        error
      end
    end
  end

  defp connect_in_zone(address, zone, port, timeout) do
    with {:ok, scope_id} <- scope_id(zone) do
      peer = %{family: :inet6, addr: address, port: port, scope_id: scope_id, flowinfo: 0}
      :gen_tcp.connect(peer, [:inet6 | @tcp_options], timeout)
    end
  end

  # A zone is the number of an interface or its name.
  defp scope_id(zone) do
    case Integer.parse(zone) do
      {number, ""} when number in 0..4_294_967_295 -> {:ok, number}
      _ -> zone |> String.to_charlist() |> :net.if_name2index()
    end
  rescue
    # A name that no interface can have, or a system without this function.
    _ in [ArgumentError, ErlangError] -> {:error, :einval}
  end

  defp tls_authorities(nil) do
    {:ok, [cacerts: :public_key.cacerts_get()]}
  rescue
    e in ErlangError -> {:error, e.original}
  end

  defp tls_authorities(path), do: {:ok, [cacertfile: path]}

  @doc false
  def send_bytes(:ssl, socket, bytes), do: :ssl.send(socket, bytes)

  @doc false
  def send_bytes(:gen_tcp, socket, bytes), do: :gen_tcp.send(socket, bytes)
  defp close_socket(:ssl, socket), do: :ssl.close(socket)
  defp close_socket(:gen_tcp, socket), do: :gen_tcp.close(socket)

  defp recv_all(transport, socket, timeout, acc) do
    recv =
      case transport do
        :ssl -> :ssl.recv(socket, 0, timeout)
        :gen_tcp -> :gen_tcp.recv(socket, 0, timeout)
      end

    case recv do
      {:ok, bytes} -> recv_all(transport, socket, timeout, [bytes | acc])
      {:error, :closed} -> {:ok, Enum.reverse(acc)}
      {:error, reason} -> {:error, {:network, reason}}
    end
  end

  defp http_url(host, path, opts) do
    scheme = if Keyword.get(opts, :tls, false), do: "https", else: "http"
    port = Keyword.get(opts, :port, @default_port)
    scheme <> "://" <> url_host(host) <> ":" <> Integer.to_string(port) <> path
  end

  @doc false
  def raw_version(:auto), do: :rev2

  def raw_version(version), do: version
  defp version_string(:rev1), do: "rev1"
  defp version_string(:rev2), do: "rev2"
  defp version_string("rev1"), do: "rev1"
  defp version_string("rev2"), do: "rev2"

  @doc false
  def to_table({handle, records}), do: %Sourcetable{handle: handle, records: Enum.map(records, &to_record/1)}
  defp to_record({:str, fields}), do: struct!(StrRecord, fields)
  defp to_record({:cas, fields}), do: struct!(CasRecord, fields)
  defp to_record({:net, fields}), do: struct!(NetRecord, fields)
  defp to_record({:other, fields}), do: struct!(OtherRecord, fields)

  @doc false
  def map_rejection(:unauthorized, _table), do: :unauthorized
  def map_rejection(:digest_not_supported, _table), do: :digest_not_supported
  def map_rejection(:mountpoint_not_found, table), do: {:mountpoint_not_found, table}
  def map_rejection({:caster_error, reason}, _table), do: {:caster_error, reason}
  def map_rejection({:unexpected_content_type, content_type}, _table), do: {:unexpected_content_type, content_type}
  def map_rejection({:http_status, status, reason}, _table), do: {:http_status, status, reason}
  def map_rejection({:malformed_handshake, prefix}, _table), do: {:protocol, {:malformed_handshake, prefix}}
  def map_rejection(other, _table), do: {:protocol, other}

  # The longest time that a timer and a socket call take, about 49 days.
  @longest_timer_ms 4_294_967_295

  @doc false
  def seconds_to_ms(seconds) when is_number(seconds),
    do: (seconds * 1000) |> round() |> max(1) |> min(@longest_timer_ms)

  # The delay after `grown` further attempts: `initial * factor ** grown`, at most `cap`.
  # It ends at the cap, so that no product leaves the range of a float.
  @doc false
  def backoff_s(initial, _factor, cap, _grown) when initial <= 0 or initial >= cap, do: min(initial, cap)
  def backoff_s(initial, factor, _cap, grown) when factor <= 1, do: initial * :math.pow(max(factor, 0), grown)
  def backoff_s(delay, _factor, _cap, 0), do: delay

  def backoff_s(delay, factor, cap, grown) do
    if delay >= cap / factor, do: cap, else: backoff_s(delay * factor, factor, cap, grown - 1)
  end

  defmodule Stream do
    @moduledoc """
    GenServer that owns an NTRIP stream connection.

    `:port` is an integer from 1 to 65535, 2101 by default. `start_link/1` returns
    `{:error, {:invalid_option, :port}}` for any other value, and
    `{:error, {:invalid_option, :host}}` for a `:host` that is no name and no address of the
    form that `Sidereon.GNSS.Ntrip.request_bytes/2` states.

    `:connect_timeout_s` is the longest wait in seconds for a connection, 10 by default,
    `:stall_timeout_s` that for data on an open one, 30 by default, and `:interval_s` of
    `:gga` the time between two positions. Each of these waits and each delay before a new
    connection is at least 1 ms and at most 4294967.295 s, about 49 days: a time below or
    above counts as that limit.

    After a failure of the connection it connects again. `:reconnect` is a map with
    `:initial_s`, `:factor` and `:cap_s`, the first delay in seconds, its growth per
    attempt and its largest value (1, 2 and 60 by default), and `:max_reconnects`, the
    number of attempts, without a limit by default. The attempts count over the life of
    the process: a connection that succeeds does not set the count back, for the delay
    either.
    """

    use Sidereon.Validation.OptionKeys
    use GenServer

    alias Sidereon.NIF

    @default_port 2101
    @default_stall_timeout_s 30.0

    # Input is processed in slices on the ordinary schedulers, because a call on
    # the dirty ones can wait for other long calls. Both slices take about 0.1 ms
    # at most in ordinary streams. A byte 0xD3 can start an RTCM frame, whose
    # checksum takes about 0.01 ms, so a slice full of them takes about 1 ms.
    @machine_slice_bytes 4096
    @assembler_slice_bytes 128

    @option_keys [
      :host,
      :port,
      :mountpoint,
      :version,
      :credentials,
      :user_agent_product,
      :gga,
      :tls,
      :cacertfile,
      :connect_timeout_s,
      :stall_timeout_s,
      :reconnect,
      :sink,
      :sink_mode,
      :store,
      :stream_ref,
      :week_fun,
      :transport_fun
    ]
    def start_link(opts) do
      with :ok <- Ntrip.stream_settings_in_use(opts), do: GenServer.start_link(__MODULE__, opts)
    end

    @impl true
    def init(opts) do
      state = %{
        opts: opts,
        sink: Keyword.get(opts, :sink),
        ref: Keyword.get_lazy(opts, :stream_ref, &make_ref/0),
        machine: nil,
        assembler: NIF.rtcm_assembler_new("strict"),
        socket: nil,
        transport: nil,
        attempt: 0,
        last_rx: now_ms(),
        stall_timer_ref: nil,
        gga_timer_ref: nil
      }

      {:ok, state, {:continue, :connect}}
    end

    @impl true
    def handle_continue(:connect, state), do: connect_stream(state)

    @impl true
    def handle_info({:tcp, socket, bytes}, %{socket: socket, transport: :gen_tcp} = state) do
      :inet.setopts(socket, active: :once)

      bytes
      |> process_bytes(%{state | last_rx: now_ms()})
      |> stream_reply()
    end

    def handle_info({:ssl, socket, bytes}, %{socket: socket, transport: :ssl} = state) do
      :ssl.setopts(socket, active: :once)

      bytes
      |> process_bytes(%{state | last_rx: now_ms()})
      |> stream_reply()
    end

    def handle_info({:tcp_closed, socket}, %{socket: socket, transport: :gen_tcp} = state),
      do: socket_closed(state, :stream_ended)

    def handle_info({:ssl_closed, socket}, %{socket: socket, transport: :ssl} = state),
      do: socket_closed(state, :stream_ended)

    def handle_info({tag, socket, reason}, %{socket: socket} = state) when tag in [:tcp_error, :ssl_error],
      do: reconnect(state, {:network, reason})

    # Messages of a socket that is closed already.
    def handle_info({tag, _socket}, state) when tag in [:tcp_closed, :ssl_closed], do: {:noreply, state}

    def handle_info({tag, _socket, _}, state) when tag in [:tcp, :ssl, :tcp_error, :ssl_error], do: {:noreply, state}

    def handle_info({:stall_check, ref}, %{stall_timer_ref: ref} = state), do: stall_check(state)
    def handle_info({:stall_check, _ref}, state), do: {:noreply, state}
    def handle_info(:connect_after_backoff, state), do: connect_stream(state)

    def handle_info({:gga_tick, ref}, %{gga_timer_ref: ref} = state) do
      state
      |> send_gga()
      |> case do
        {:ok, next} -> {:noreply, schedule_gga(next)}
        {:reconnect, next, reason} -> reconnect(next, reason)
        {:stop, next, reason} -> down(next, reason)
      end
    end

    def handle_info({:gga_tick, _ref}, state), do: {:noreply, state}

    defp connect_stream(state) do
      opts = state.opts
      host = Keyword.fetch!(opts, :host)
      version = opts |> Keyword.get(:version, :auto) |> Ntrip.raw_version()

      with {:ok, config} <- Ntrip.config(host, Keyword.put(opts, :version, version)),
           {:ok, request} <- NIF.ntrip_request_bytes(config) do
        machine = NIF.ntrip_machine_new(config)

        case Keyword.get(opts, :transport_fun) do
          fun when is_function(fun, 2) ->
            run_injected(fun, request, %{state | machine: machine})

          _ ->
            open_socket(request, %{state | machine: machine})
        end
      else
        {:error, reason} -> down(state, reason)
      end
    end

    defp run_injected(fun, request, state) do
      case fun.(request, state.opts) do
        {:ok, chunks} when is_list(chunks) ->
          chunks
          |> Enum.reduce_while({:ok, state}, fn chunk, {:ok, next} ->
            case process_bytes(IO.iodata_to_binary(chunk), next) do
              {:ok, next} -> {:cont, {:ok, next}}
              other -> {:halt, other}
            end
          end)
          |> stream_terminal(:normal)

        {:ok, body} when is_binary(body) ->
          body
          |> process_bytes(state)
          |> stream_terminal(:normal)

        {:error, reason} ->
          reconnect(state, {:network, reason})
      end
    end

    defp open_socket(request, state) do
      opts = state.opts
      transport = if Keyword.get(opts, :tls, false), do: :ssl, else: :gen_tcp
      timeout = Ntrip.seconds_to_ms(Keyword.get(opts, :connect_timeout_s, 10.0))
      host = Keyword.fetch!(opts, :host)
      port = Keyword.get(opts, :port, @default_port)

      case Ntrip.connect(transport, host, port, timeout, opts) do
        {:ok, socket} ->
          # The stall clock starts anew with each connection.
          state = schedule_stall(%{state | socket: socket, transport: transport, last_rx: now_ms()})

          with :ok <- Ntrip.send_bytes(transport, socket, request),
               :ok <- set_active_once(transport, socket) do
            {:noreply, state}
          else
            {:error, reason} -> reconnect(state, {:network, reason})
          end

        {:error, reason} ->
          reconnect(state, {:network, reason})
      end
    end

    defp set_active_once(:ssl, socket), do: :ssl.setopts(socket, active: :once)
    defp set_active_once(:gen_tcp, socket), do: :inet.setopts(socket, active: :once)

    defp process_bytes(bytes, state) do
      state.machine
      |> push_to_machine(bytes)
      |> join_payloads()
      |> process_events(state)
    end

    # A sourcetable is collected over many inputs, and the last one parses it,
    # which can take long.
    defp push_to_machine(machine, bytes) do
      case {NIF.ntrip_machine_state(machine), bytes} do
        {:sourcetable, _} ->
          NIF.ntrip_machine_push(machine, bytes)

        {_, <<slice::binary-size(@machine_slice_bytes), rest::binary>>} when rest != "" ->
          NIF.ntrip_machine_push_short(machine, slice) ++ push_to_machine(machine, rest)

        _ ->
          NIF.ntrip_machine_push_short(machine, bytes)
      end
    end

    # One input gives one payload, however it was cut.
    defp join_payloads([{:payload, _}, {:payload, _} | _] = events) do
      {payloads, rest} = Enum.split_while(events, &match?({:payload, _}, &1))
      [{:payload, IO.iodata_to_binary(for {:payload, bytes} <- payloads, do: bytes)} | join_payloads(rest)]
    end

    defp join_payloads([event | rest]), do: [event | join_payloads(rest)]
    defp join_payloads([]), do: []

    defp push_to_assembler(assembler, <<slice::binary-size(@assembler_slice_bytes), rest::binary>>) when rest != "",
      do: NIF.rtcm_assembler_push(assembler, slice) ++ push_to_assembler(assembler, rest)

    defp push_to_assembler(assembler, bytes), do: NIF.rtcm_assembler_push(assembler, bytes)

    defp process_events(events, state) do
      Enum.reduce_while(events, {:ok, state}, fn event, {:ok, next} ->
        case handle_event(event, next) do
          {:ok, next} -> {:cont, {:ok, next}}
          other -> {:halt, other}
        end
      end)
    end

    defp handle_event({:connected, _handshake}, state) do
      state
      |> send_gga()
      |> case do
        {:ok, next} -> {:ok, schedule_gga(next)}
        other -> other
      end
    end

    defp handle_event({:payload, bytes}, state) do
      if payload_sink_mode(state) != :store do
        deliver(state, {:payload, bytes})
      end

      case payload_sink_mode(state) do
        :rtcm ->
          state.assembler
          |> push_to_assembler(bytes)
          |> Enum.each(fn
            {:ok, message} -> deliver(state, {:rtcm, message})
            {:error, _reason} -> :ok
          end)

          {:ok, state}

        :store ->
          case ingest_store_payload(state, bytes) do
            :ok -> {:ok, state}
            {:error, reason} -> {:stop, state, reason}
          end

        _ ->
          {:ok, state}
      end
    end

    defp handle_event({:sourcetable, table}, state) do
      table = Ntrip.to_table(table)

      if Keyword.get(state.opts, :mountpoint, "") == "" do
        deliver(state, {:sourcetable, table})
        {:ok, state}
      else
        {:stop, state, {:mountpoint_not_found, table}}
      end
    end

    defp handle_event({:rejected, rejection}, state) do
      {:stop, state, Ntrip.map_rejection(rejection, nil)}
    end

    defp handle_event({:stream_corrupted, detail}, state) do
      {:reconnect, state, {:protocol, detail}}
    end

    defp handle_event(:stream_ended, state) do
      {:reconnect, state, :stream_ended}
    end

    defp stream_reply({:ok, state}), do: {:noreply, state}
    defp stream_reply({:reconnect, state, reason}), do: reconnect(state, reason)
    defp stream_reply({:stop, state, reason}), do: down(state, reason)

    defp stream_terminal({:ok, state}, reason), do: down(state, reason)
    defp stream_terminal({:reconnect, state, reason}, _normal), do: reconnect(state, reason)
    defp stream_terminal({:stop, state, reason}, _normal), do: down(state, reason)

    defp socket_closed(state, reason) do
      state = %{state | socket: nil, transport: nil, gga_timer_ref: nil}

      # Only a sourcetable has something left at the end. Its parser runs on a
      # dirty scheduler, for which other streams do not wait.
      if state.machine && NIF.ntrip_machine_state(state.machine) == :sourcetable do
        state.machine
        |> NIF.ntrip_machine_finish()
        |> process_events(state)
        |> case do
          {:ok, next} -> reconnect(next, reason)
          other -> stream_reply(other)
        end
      else
        reconnect(state, reason)
      end
    end

    defp reconnect(state, reason) do
      max_reconnects = get_in(state.opts, [:reconnect, :max_reconnects])

      if max_reconnects not in [nil, :infinity] and state.attempt >= max_reconnects do
        down(state, reason)
      else
        attempt = state.attempt + 1
        deliver(state, {:reconnecting, reason, attempt})
        backoff = backoff_ms(state.opts, attempt)
        if state.machine, do: NIF.ntrip_machine_reset(state.machine)
        close_state_socket(state)
        Process.send_after(self(), :connect_after_backoff, backoff)
        # The next connection does not continue a frame of this one.
        assembler = NIF.rtcm_assembler_new("strict")

        {:noreply, %{state | attempt: attempt, assembler: assembler, socket: nil, transport: nil, gga_timer_ref: nil}}
      end
    end

    defp stall_check(%{socket: nil} = state), do: {:noreply, state}

    defp stall_check(state) do
      timeout = Ntrip.seconds_to_ms(Keyword.get(state.opts, :stall_timeout_s, @default_stall_timeout_s))
      elapsed = now_ms() - state.last_rx

      if elapsed >= timeout do
        reconnect(state, {:stream_stalled, elapsed / 1000.0})
      else
        {:noreply, schedule_stall(state)}
      end
    end

    # A check of an earlier connection has another reference and is ignored.
    defp schedule_stall(state) do
      timeout = Ntrip.seconds_to_ms(Keyword.get(state.opts, :stall_timeout_s, @default_stall_timeout_s))
      ref = make_ref()
      Process.send_after(self(), {:stall_check, ref}, min(1_000, timeout))
      %{state | stall_timer_ref: ref}
    end

    defp now_ms, do: System.monotonic_time(:millisecond)

    defp backoff_ms(opts, attempt) do
      policy = opts |> Keyword.get(:reconnect, %{}) |> OptionKeys.stated() |> Map.new()
      initial = Map.get(policy, :initial_s, 1.0)
      factor = Map.get(policy, :factor, 2.0)
      cap = Map.get(policy, :cap_s, 60.0)
      initial |> Ntrip.backoff_s(factor, cap, attempt - 1) |> Ntrip.seconds_to_ms()
    end

    defp send_gga(%{machine: nil} = state), do: {:ok, state}
    defp send_gga(%{socket: nil} = state), do: {:ok, state}

    defp send_gga(state) do
      with {:ok, position} <- gga_position(state.opts),
           {:ok, fields} <- Ntrip.gga_fields(position),
           {:ok, sentence} <-
             NIF.ntrip_machine_gga(
               state.machine,
               monotonic_seconds(),
               fields,
               utc_seconds_of_day()
             ) do
        case sentence do
          nil ->
            {:ok, state}

          bytes ->
            case Ntrip.send_bytes(state.transport, state.socket, bytes) do
              :ok -> {:ok, state}
              {:error, reason} -> {:reconnect, state, {:network, reason}}
            end
        end
      else
        :none -> {:ok, state}
        {:error, reason} -> {:stop, state, {:protocol, reason}}
      end
    end

    defp schedule_gga(state) do
      case gga_interval_s(state.opts) do
        nil ->
          %{state | gga_timer_ref: nil}

        interval ->
          ref = make_ref()
          Process.send_after(self(), {:gga_tick, ref}, Ntrip.seconds_to_ms(interval))
          %{state | gga_timer_ref: ref}
      end
    end

    defp gga_interval_s(opts) do
      case Keyword.get(opts, :gga) do
        %{interval_s: interval} -> interval / 1.0
        %{} -> 10.0
        _ -> nil
      end
    end

    defp gga_position(opts) do
      case Keyword.get(opts, :gga) do
        %{position: fun} when is_function(fun, 0) -> normalize_gga_position(fun.())
        %{position: %Ntrip.GgaPosition{} = position} -> {:ok, position}
        %{position: position} when is_map(position) -> {:ok, struct!(Ntrip.GgaPosition, position)}
        %{} -> {:error, :missing_gga_position}
        _ -> :none
      end
    rescue
      e in ArgumentError -> {:error, Exception.message(e)}
    end

    defp normalize_gga_position(%Ntrip.GgaPosition{} = position), do: {:ok, position}
    defp normalize_gga_position(position) when is_map(position), do: {:ok, struct!(Ntrip.GgaPosition, position)}
    defp normalize_gga_position(position), do: {:error, {:bad_gga_position, position}}

    defp monotonic_seconds, do: System.monotonic_time(:microsecond) / 1_000_000.0

    defp utc_seconds_of_day do
      now = DateTime.utc_now()
      {microsecond, _precision} = now.microsecond
      Sidereon.NIF.civil_second_of_day(now.hour, now.minute, now.second / 1.0) + microsecond / 1_000_000.0
    end

    defp payload_sink_mode(state) do
      case Keyword.get(state.opts, :sink_mode) do
        nil ->
          case state.sink do
            {:store, _store, _week_fun} -> :store
            _ -> :payload
          end

        mode ->
          mode
      end
    end

    defp ingest_store_payload(state, bytes) do
      state.assembler
      |> push_to_assembler(bytes)
      |> Enum.reduce_while(:ok, fn
        {:ok, message}, :ok ->
          case ingest_store_message(state, message) do
            :ok -> {:cont, :ok}
            {:error, reason} -> {:halt, {:error, reason}}
          end

        {:error, _reason}, :ok ->
          {:cont, :ok}
      end)
    end

    defp ingest_store_message(state, message) do
      with {:ok, store, week_fun} <- store_sink(state),
           {:ok, {week, tow_s}} <- store_epoch(week_fun) do
        SSR.ingest(store, message, week, tow_s)
      end
    end

    defp store_sink(%{sink: {:store, %SSR{} = store, week_fun}}), do: {:ok, store, week_fun}

    defp store_sink(state) do
      case {Keyword.get(state.opts, :store), Keyword.get(state.opts, :week_fun)} do
        {%SSR{} = store, week_fun} when not is_nil(week_fun) -> {:ok, store, week_fun}
        _ -> {:error, :missing_store_sink}
      end
    end

    defp store_epoch(fun) when is_function(fun, 0), do: store_epoch(fun.())
    defp store_epoch({week, tow_s}) when is_integer(week) and is_number(tow_s), do: {:ok, {week, tow_s}}
    defp store_epoch(other), do: {:error, {:bad_store_epoch, other}}

    defp close_state_socket(%{socket: nil}), do: :ok
    defp close_state_socket(%{transport: nil}), do: :ok
    defp close_state_socket(%{transport: transport, socket: socket}), do: close_socket(transport, socket)

    defp close_socket(:ssl, socket), do: :ssl.close(socket)
    defp close_socket(:gen_tcp, socket), do: :gen_tcp.close(socket)

    defp deliver(%{sink: nil}, _message), do: :ok
    defp deliver(%{sink: pid, ref: ref}, message) when is_pid(pid), do: send(pid, {:ntrip, ref, message})
    defp deliver(_state, _message), do: :ok

    defp down(state, reason) do
      deliver(state, {:down, reason})
      close_state_socket(state)
      {:stop, :normal, %{state | socket: nil, transport: nil, gga_timer_ref: nil}}
    end
  end
end

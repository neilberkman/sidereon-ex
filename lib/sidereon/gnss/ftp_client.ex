defmodule Sidereon.GNSS.FtpClient do
  @moduledoc """
  Minimal anonymous-FTP client implementation over `:gen_tcp`.

  Replaces Erlang/OTP's legacy `:ftp` application (removed in OTP 30) for
  retrieving open GNSS archive files and listings over FTP.

  The data connection goes to the address of the control connection. The host that
  the server names in its passive reply is ignored, so a server cannot send the
  client to another machine.

  A reply that refuses a step is `{:error, {:ftp_error, code, reply}}`; 550 to a
  command is `{:error, :epath}`, a file or folder that is not there. A transfer has
  succeeded only when the server confirms it after the data.

  ## Test Seams

    * `:ftp_port` - Configured via `Application.get_env(:sidereon, :ftp_port, 21)`.
      Allows overriding the default control port (21) for local test servers.
  """

  use Sidereon.Validation.OptionKeys
  use GenServer

  alias Sidereon.GNSS.DownloadPolicy

  @default_port 21

  # The longest reply line and the longest reply that are read, in bytes.
  @max_line_bytes 8 * 1024
  @max_reply_bytes 64 * 1024

  defstruct [:control_socket, :data_socket, :host, :timeout]

  @type host :: charlist() | String.t() | :inet.ip_address()
  @type opt :: {:timeout, pos_integer()} | {:mode, :passive | :active}

  @doc """
  Opens an FTP control connection to `host`.
  """
  @spec open(host(), [opt()]) :: {:ok, pid()} | {:error, term()}
  @option_keys [:timeout, :mode]
  def open(host, opts) do
    # The client has no active mode.
    case Keyword.get(opts, :mode, :passive) do
      :passive -> open_passive(host, opts)
      _other -> {:error, {:unsupported_option, :mode}}
    end
  end

  defp open_passive(host, opts) do
    timeout = Keyword.get(opts, :timeout, DownloadPolicy.stall_timeout_ms())
    port = Application.get_env(:sidereon, :ftp_port, @default_port)

    host_target = normalize_host(host)
    # A line longer than the buffer arrives in pieces, which `recv_line/2` refuses.
    tcp_opts = [:binary, packet: :line, active: false, buffer: @max_line_bytes]

    case :gen_tcp.connect(host_target, port, tcp_opts, timeout) do
      {:ok, socket} ->
        # The name can stand for several servers; the data come from this one.
        with {:ok, code, _msg} when code in 200..299 <- read_reply(socket, timeout),
             {:ok, {address, _port}} <- :inet.peername(socket) do
          GenServer.start_link(__MODULE__, {socket, address, timeout})
        else
          {:ok, code, msg} ->
            :gen_tcp.close(socket)
            {:error, {:ftp_error, code, msg}}

          {:error, reason} ->
            :gen_tcp.close(socket)
            {:error, reason}
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc """
  Authenticates with the FTP server (typically anonymous).
  """
  @spec user(pid(), charlist() | String.t(), charlist() | String.t()) ::
          :ok | {:error, :epath} | {:error, term()}
  def user(pid, user, pass) do
    GenServer.call(pid, {:user, user, pass}, :infinity)
  end

  @doc """
  Sets transfer mode (e.g. `:binary` for `TYPE I`).
  """
  @spec type(pid(), :binary | :ascii) :: :ok | {:error, :epath} | {:error, term()}
  def type(pid, mode) do
    GenServer.call(pid, {:type, mode}, :infinity)
  end

  @doc """
  Lists contents of a directory.

  A listing of more than `max_bytes` bytes is given up with
  `{:error, {:download_size_exceeded, max_bytes}}`.
  """
  @spec ls(pid(), charlist() | String.t(), non_neg_integer() | :infinity) ::
          {:ok, binary()} | {:error, :epath} | {:error, term()}
  def ls(pid, path, max_bytes \\ :infinity) do
    GenServer.call(pid, {:ls, path, max_bytes}, :infinity)
  end

  @doc """
  Starts retrieving a file.
  """
  @spec recv_chunk_start(pid(), charlist() | String.t()) ::
          :ok | {:error, :epath} | {:error, term()}
  def recv_chunk_start(pid, path) do
    GenServer.call(pid, {:recv_chunk_start, path}, :infinity)
  end

  @doc """
  Retrieves the next chunk of the file or signals EOF (`:ok`).
  """
  @spec recv_chunk(pid()) :: :ok | {:ok, binary()} | {:error, :epath} | {:error, term()}
  def recv_chunk(pid) do
    GenServer.call(pid, :recv_chunk, :infinity)
  end

  @doc """
  Closes the FTP connection.
  """
  @spec close(pid()) :: :ok
  def close(pid) when is_pid(pid) do
    if Process.alive?(pid) do
      try do
        GenServer.stop(pid, :normal)
      catch
        :exit, _ -> :ok
      end
    end

    :ok
  end

  # --- GenServer Callbacks ---

  @impl true
  def init({socket, host, timeout}) do
    {:ok, %__MODULE__{control_socket: socket, host: host, timeout: timeout}}
  end

  @impl true
  def handle_call({:user, user, pass}, _from, state) do
    user_str = to_string(user)
    pass_str = to_string(pass)
    cmd = "USER #{user_str}\r\n"

    case send_and_read(state.control_socket, cmd, state.timeout) do
      {:ok, code, _msg} when code in 200..299 ->
        {:reply, :ok, state}

      {:ok, code, _msg} when code in 300..399 ->
        pass_cmd = "PASS #{pass_str}\r\n"

        case send_and_read(state.control_socket, pass_cmd, state.timeout) do
          {:ok, code, _msg} when code in 200..299 ->
            {:reply, :ok, state}

          {:ok, 550, _msg} ->
            {:reply, {:error, :epath}, state}

          {:ok, code, msg} ->
            {:reply, {:error, {:ftp_error, code, msg}}, state}

          {:error, reason} ->
            {:reply, {:error, reason}, state}
        end

      {:ok, 550, _msg} ->
        {:reply, {:error, :epath}, state}

      {:ok, code, msg} ->
        {:reply, {:error, {:ftp_error, code, msg}}, state}

      {:error, reason} ->
        {:reply, {:error, reason}, state}
    end
  end

  @impl true
  def handle_call({:type, mode}, _from, state) do
    type_str = if mode == :binary, do: "I", else: "A"
    cmd = "TYPE #{type_str}\r\n"

    case send_and_read(state.control_socket, cmd, state.timeout) do
      {:ok, code, _msg} when code in 200..299 ->
        {:reply, :ok, state}

      {:ok, 550, _msg} ->
        {:reply, {:error, :epath}, state}

      {:ok, code, msg} ->
        {:reply, {:error, {:ftp_error, code, msg}}, state}

      {:error, reason} ->
        {:reply, {:error, reason}, state}
    end
  end

  @impl true
  def handle_call({:ls, path, max_bytes}, _from, state) do
    with {:ok, data_socket} <- start_transfer(state, "LIST #{path}\r\n"),
         {:ok, listing} <- recv_all_closing(data_socket, state.timeout, max_bytes),
         :ok <- confirm_transfer(state) do
      {:reply, {:ok, listing}, state}
    else
      {:error, reason} -> {:reply, {:error, reason}, state}
    end
  end

  @impl true
  def handle_call({:recv_chunk_start, path}, _from, state) do
    state = close_data_socket(state)

    case start_transfer(state, "RETR #{path}\r\n") do
      {:ok, data_socket} -> {:reply, :ok, %{state | data_socket: data_socket}}
      {:error, reason} -> {:reply, {:error, reason}, state}
    end
  end

  @impl true
  def handle_call(:recv_chunk, _from, %{data_socket: nil} = state) do
    {:reply, {:error, :no_data_connection}, state}
  end

  def handle_call(:recv_chunk, _from, %{data_socket: data_socket} = state) do
    case :gen_tcp.recv(data_socket, 0, state.timeout) do
      {:ok, chunk} ->
        {:reply, {:ok, chunk}, state}

      {:error, :closed} ->
        :gen_tcp.close(data_socket)
        new_state = %{state | data_socket: nil}

        {:reply, confirm_transfer(new_state), new_state}

      {:error, reason} ->
        :gen_tcp.close(data_socket)
        new_state = %{state | data_socket: nil}
        {:reply, {:error, reason}, new_state}
    end
  end

  @impl true
  def terminate(_reason, state) do
    _ = close_data_socket(state)

    if state.control_socket do
      _ = :gen_tcp.send(state.control_socket, "QUIT\r\n")
      _ = :gen_tcp.close(state.control_socket)
    end

    :ok
  end

  # --- Internal Helpers ---

  defp normalize_host(host) when is_binary(host), do: String.to_charlist(host)
  defp normalize_host(host) when is_list(host), do: host
  defp normalize_host(host) when is_tuple(host), do: host

  defp send_and_read(socket, cmd, timeout) do
    # A line break inside a command would end it and start another one.
    if cmd |> String.replace_suffix("\r\n", "") |> String.match?(~r/[\x00-\x1F\x7F]/) do
      {:error, :invalid_command}
    else
      with :ok <- :gen_tcp.send(socket, cmd), do: read_reply(socket, timeout)
    end
  end

  # Opens the data connection and gives the command. Some servers send a 2xx before
  # the 1xx that starts the transfer.
  defp start_transfer(state, cmd) do
    with {:ok, port} <- enter_passive_mode(state),
         {:ok, data_socket} <- connect_data_socket(state.host, port, state.timeout) do
      reply =
        with {:ok, code, _msg} when code in 200..299 <- send_and_read(state.control_socket, cmd, state.timeout),
             do: read_reply(state.control_socket, state.timeout)

      case reply do
        {:ok, code, _msg} when code in 100..199 ->
          {:ok, data_socket}

        refused ->
          :gen_tcp.close(data_socket)
          refusal(refused)
      end
    end
  end

  # Only the reply after the data says that they are complete.
  defp confirm_transfer(state) do
    case read_reply(state.control_socket, state.timeout) do
      {:ok, code, _msg} when code in 200..299 -> :ok
      refused -> refusal(refused)
    end
  end

  defp refusal({:ok, 550, _msg}), do: {:error, :epath}
  defp refusal({:ok, code, msg}), do: {:error, {:ftp_error, code, msg}}
  defp refusal({:error, reason}), do: {:error, reason}

  defp recv_line(socket, deadline) do
    remaining = max(deadline - System.monotonic_time(:millisecond), 0)

    with {:ok, line} <- :gen_tcp.recv(socket, 0, remaining) do
      if String.ends_with?(line, "\n"), do: {:ok, line}, else: {:error, {:bad_reply, line}}
    end
  end

  @doc false
  @spec read_reply(:gen_tcp.socket(), pos_integer()) ::
          {:ok, integer(), String.t()} | {:error, term()}
  def read_reply(socket, timeout) do
    # The timeout holds for the whole reply, however many lines it has.
    deadline = System.monotonic_time(:millisecond) + timeout

    case recv_line(socket, deadline) do
      {:ok, line} ->
        case parse_reply_line(line) do
          {:single_line, code, rest} ->
            {:ok, code, rest}

          {:multiline_start, code, code_str, rest} ->
            read_multiline_reply(socket, deadline, code, code_str, [rest], byte_size(rest))

          {:invalid, line} ->
            {:error, {:bad_reply, line}}
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp read_multiline_reply(_socket, _deadline, _code, code_str, _acc, size) when size > @max_reply_bytes,
    do: {:error, {:bad_reply, code_str}}

  defp read_multiline_reply(socket, deadline, code, code_str, acc, size) do
    case recv_line(socket, deadline) do
      {:ok, line} ->
        case check_multiline_end(line, code_str) do
          {:end, rest} ->
            full_msg = Enum.reverse([rest | acc]) |> Enum.join()
            {:ok, code, full_msg}

          :cont ->
            read_multiline_reply(socket, deadline, code, code_str, [line | acc], size + byte_size(line))
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc false
  @spec parse_reply_line(String.t()) ::
          {:single_line, integer(), String.t()}
          | {:multiline_start, integer(), String.t(), String.t()}
          | {:invalid, String.t()}
  def parse_reply_line(line) do
    case line do
      <<c1, c2, c3, ?-, _rest::binary>> when c1 in ?1..?5 and c2 in ?0..?9 and c3 in ?0..?9 ->
        code = String.to_integer(<<c1, c2, c3>>)
        {:multiline_start, code, <<c1, c2, c3>>, line}

      <<c1, c2, c3, ?\s, _rest::binary>> when c1 in ?1..?5 and c2 in ?0..?9 and c3 in ?0..?9 ->
        code = String.to_integer(<<c1, c2, c3>>)
        {:single_line, code, line}

      <<c1, c2, c3, ?\r, ?\n>> when c1 in ?1..?5 and c2 in ?0..?9 and c3 in ?0..?9 ->
        code = String.to_integer(<<c1, c2, c3>>)
        {:single_line, code, line}

      <<c1, c2, c3, ?\n>> when c1 in ?1..?5 and c2 in ?0..?9 and c3 in ?0..?9 ->
        code = String.to_integer(<<c1, c2, c3>>)
        {:single_line, code, line}

      other ->
        {:invalid, other}
    end
  end

  defp check_multiline_end(line, code_str) do
    if String.starts_with?(line, code_str <> " ") or
         line == code_str <> "\r\n" or
         line == code_str <> "\n" do
      {:end, line}
    else
      :cont
    end
  end

  # The port of the data connection. The host in the reply is ignored. PASV is for
  # IPv4 alone.
  defp enter_passive_mode(%{host: host} = state) when tuple_size(host) == 8, do: enter_extended_passive_mode(state)

  defp enter_passive_mode(state) do
    case send_and_read(state.control_socket, "PASV\r\n", state.timeout) do
      {:ok, 227, msg} -> parse_pasv(msg)
      {:ok, code, _msg} when code != 550 -> enter_extended_passive_mode(state)
      refused -> refusal(refused)
    end
  end

  defp enter_extended_passive_mode(state) do
    case send_and_read(state.control_socket, "EPSV\r\n", state.timeout) do
      {:ok, 229, msg} -> parse_epsv(msg)
      refused -> refusal(refused)
    end
  end

  defp parse_pasv(msg) do
    with [_, high, low] <- Regex.run(~r/\d+,\d+,\d+,\d+,(\d{1,3}),(\d{1,3})(?!\d)/, msg),
         {high, low} when high <= 255 and low <= 255 <- {String.to_integer(high), String.to_integer(low)},
         port when port > 0 <- high * 256 + low do
      {:ok, port}
    else
      _ -> {:error, {:bad_pasv_response, msg}}
    end
  end

  defp parse_epsv(msg) do
    with [_, _delimiter, digits] <- Regex.run(~r/\(([^\d])\1\1(\d{1,5})\1\)/, msg),
         port when port in 1..65_535 <- String.to_integer(digits) do
      {:ok, port}
    else
      _ -> {:error, {:bad_epsv_response, msg}}
    end
  end

  defp connect_data_socket(host, port, timeout) do
    # Without `show_econnreset` a reset looks like the end of the data.
    tcp_opts = [:binary, packet: :raw, active: false, show_econnreset: true]
    :gen_tcp.connect(host, port, tcp_opts, timeout)
  end

  defp recv_all_closing(socket, timeout, max_bytes) do
    result = recv_all(socket, timeout, max_bytes, [], 0)
    :gen_tcp.close(socket)
    result
  end

  # A clean data-connection close is the ONLY successful end of a listing;
  # any other receive error (timeout, reset) must surface as an error, never
  # as a silently truncated listing that downstream code would read as "the
  # newest published objects".
  defp recv_all(socket, timeout, max_bytes, acc, size) do
    case :gen_tcp.recv(socket, 0, timeout) do
      {:ok, data} ->
        size = size + byte_size(data)

        # A number sorts before the atom `:infinity`.
        if size > max_bytes,
          do: {:error, {:download_size_exceeded, max_bytes}},
          else: recv_all(socket, timeout, max_bytes, [data | acc], size)

      {:error, :closed} ->
        {:ok, acc |> Enum.reverse() |> IO.iodata_to_binary()}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp close_data_socket(state) do
    if state.data_socket do
      _ = :gen_tcp.close(state.data_socket)
      %{state | data_socket: nil}
    else
      state
    end
  end
end

defmodule Sidereon.GNSS.DownloadPolicy do
  @moduledoc false

  # How often and how long a product request is tried. The defaults, the largest
  # number of attempts and the statuses that are worth another attempt are those
  # of the core.

  alias Sidereon.CoreDefaults
  alias Sidereon.NIF

  @doc "How many times one address is requested, the first request included."
  @spec attempts(keyword()) :: {:ok, non_neg_integer()} | {:error, {:invalid_option, :retries}}
  def attempts(opts) do
    case Keyword.get(opts, :retries, CoreDefaults.get(:downloads, :attempts)) do
      attempts when is_integer(attempts) and attempts >= 0 ->
        if attempts <= CoreDefaults.get(:downloads, :max_attempts),
          do: {:ok, attempts},
          else: {:error, {:invalid_option, :retries}}

      _other ->
        {:error, {:invalid_option, :retries}}
    end
  end

  @doc "Whether an answer with `status` is worth another request."
  @spec retryable_status?(term()) :: boolean()
  def retryable_status?(status) when is_integer(status) and status in 0..65_535,
    do: NIF.product_status_retryable(status)

  def retryable_status?(_status), do: false

  @doc "Wait after attempt number `attempt`. The wait doubles with each attempt."
  @spec sleep(keyword(), pos_integer()) :: :ok
  def sleep(opts, attempt) do
    seconds =
      Keyword.get(opts, :backoff, Keyword.get(opts, :backoff_s, CoreDefaults.get(:downloads, :retry_wait_s)))

    # No longer than the download may take. A number sorts before the atom `:infinity`.
    (seconds * :math.pow(2, attempt - 1) * 1000) |> round() |> min(left_ms(opts)) |> Process.sleep()
  end

  @doc """
  The options of one download, with the time at which it has to end.

  `:total_timeout_s` limits the whole download of an address, all attempts with their
  redirects and waits: seconds, or `:infinity`.
  """
  @spec begin(keyword()) :: {:ok, keyword()} | {:error, {:invalid_option, :total_timeout_s}}
  def begin(opts) do
    case Keyword.get(opts, :total_timeout_s, CoreDefaults.get(:downloads, :total_timeout_s)) do
      :infinity ->
        {:ok, Keyword.put(opts, :download_end_ms, :infinity)}

      seconds when is_number(seconds) and seconds > 0 ->
        {:ok, Keyword.put(opts, :download_end_ms, now_ms() + ceil(seconds * 1000))}

      _other ->
        {:error, {:invalid_option, :total_timeout_s}}
    end
  end

  @doc "Whether the time of a download is over."
  @spec expired?(keyword()) :: boolean()
  def expired?(opts), do: left_ms(opts) == 0

  @doc "The options for a client of the caller, without those of this module."
  @spec public(keyword()) :: keyword()
  def public(opts), do: Keyword.delete(opts, :download_end_ms)

  @doc """
  Runs a transfer in a process of its own and ends it when the time of the download is
  over: a limit for each read does not end one that gets a byte now and then.
  """
  @spec transfer(keyword(), (-> result)) :: {:ok, result} | :expired when result: term()
  def transfer(opts, fun) do
    case left_ms(opts) do
      :infinity -> {:ok, fun.()}
      left -> transfer_within(left, fun)
    end
  end

  defp transfer_within(left, fun) do
    task =
      Task.async(fn ->
        try do
          {:ok, fun.()}
        catch
          kind, reason -> {:raised, kind, reason, __STACKTRACE__}
        end
      end)

    result = Task.yield(task, left) || Task.shutdown(task, :brutal_kill)
    # A caller that traps exits gets no message of the process.
    Process.unlink(task.pid)

    receive do
      {:EXIT, pid, _reason} when pid == task.pid -> :ok
    after
      0 -> :ok
    end

    case result do
      {:ok, {:ok, value}} -> {:ok, value}
      {:ok, {:raised, kind, reason, stacktrace}} -> :erlang.raise(kind, reason, stacktrace)
      {:exit, reason} -> exit(reason)
      nil -> :expired
    end
  end

  defp left_ms(opts) do
    case Keyword.get(opts, :download_end_ms, :infinity) do
      :infinity -> :infinity
      end_ms -> max(end_ms - now_ms(), 0)
    end
  end

  defp now_ms, do: System.monotonic_time(:millisecond)

  @doc "Time without data after which a request is given up, in milliseconds."
  @spec timeout_ms(keyword()) :: non_neg_integer()
  def timeout_ms(opts) do
    case Keyword.get(opts, :timeout, Keyword.get(opts, :timeout_s)) do
      milliseconds when is_integer(milliseconds) and milliseconds > 1000 -> milliseconds
      seconds when is_number(seconds) -> round(seconds * 1000)
      _none -> stall_timeout_ms()
    end
  end

  @doc "The default of `timeout_ms/1`."
  @spec stall_timeout_ms() :: pos_integer()
  def stall_timeout_ms, do: round(CoreDefaults.get(:downloads, :stall_timeout_s) * 1000)

  @doc "Time to wait for the lock of a cache entry, in milliseconds."
  @spec cache_lock_timeout_ms(keyword()) :: term()
  def cache_lock_timeout_ms(opts),
    do: Keyword.get(opts, :cache_lock_timeout_ms, CoreDefaults.get(:downloads, :cache_lock_timeout_ms))
end

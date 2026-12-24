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

    Process.sleep(round(seconds * :math.pow(2, attempt - 1) * 1000))
  end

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

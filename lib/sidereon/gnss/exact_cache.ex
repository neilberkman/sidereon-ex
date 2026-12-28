defmodule Sidereon.GNSS.ExactCache do
  @moduledoc """
  Atomic exact-product cache transactions.

  The cache binds the complete distributor-independent product identity, the
  resolved distribution source, and digests and lengths for validated product,
  distributor archive, and provenance bytes. Native publication uses a bounded
  cross-process lock and one atomic reader-visible commit marker.

  Transport and product-format validation remain caller responsibilities. A
  cache hit returns authenticated bytes; callers must still parse the product
  and interpret the authenticated provenance before use.
  """

  alias Sidereon.CoreDefaults
  alias Sidereon.GNSS.Distribution.ProductIdentity
  alias Sidereon.NIF
  alias Sidereon.Validation.OptionKeys

  @control_directory ".sidereon-cache-v3"
  @max_duration_ms 18_446_744_073_709_551_615
  # The longest delay of a BEAM timer.
  @max_sleep_ms 4_294_967_295
  @single_flight_option_keys [
    :poll_interval_ms,
    :heartbeat_interval_ms,
    :liveness_timeout_ms,
    :wait_timeout_ms,
    :replace_entry,
    :replace_unreadable
  ]

  defmodule Owner do
    @moduledoc """
    Exclusive single-flight acquisition ownership for one exact cache miss.

    The native resource refreshes its lease automatically. Publish validated
    bytes through `Sidereon.GNSS.ExactCache.publish/4`, or explicitly release
    the acquisition with `Sidereon.GNSS.ExactCache.abandon/1`.
    """

    @derive {Inspect, except: [:handle]}
    @enforce_keys [:handle]
    defstruct [:handle]

    @opaque t :: %__MODULE__{handle: reference()}
  end

  @type entry :: %{
          product: String.t(),
          archive: String.t(),
          provenance: String.t(),
          entry_id: String.t(),
          product_bytes: binary(),
          archive_bytes: binary(),
          provenance_bytes: binary()
        }

  @type single_flight_option ::
          {:poll_interval_ms, pos_integer()}
          | {:heartbeat_interval_ms, pos_integer()}
          | {:liveness_timeout_ms, pos_integer()}
          | {:wait_timeout_ms, non_neg_integer()}
          | {:replace_entry, String.t() | nil}
          | {:replace_unreadable, boolean()}

  @type single_flight_open :: {:hit, entry()} | {:owner, Owner.t()}

  @type single_flight_error ::
          :single_flight_timeout
          | :single_flight_ownership_lost
          | {:invalid_option, atom()}
          | {:cache_read_failed, term()}
          | {:cache_write_failed, term()}

  @doc "Returns the shared cache protocol's control-directory name."
  @spec control_directory() :: String.t()
  def control_directory, do: @control_directory

  @doc """
  Runs an operation while holding the bounded cross-process writer lock.

  `timeout_ms` limits the wait for the lock, by default 30 minutes.
  """
  @spec with_lock(String.t(), ProductIdentity.t(), atom(), non_neg_integer(), (term() -> result)) :: result
        when result: term()
  def with_lock(path, identity, source, timeout_ms \\ default_lock_timeout_ms(), operation)
      when is_function(operation, 1) do
    fields = identity_fields(identity)

    case NIF.data_exact_cache_open(path, fields, Atom.to_string(source), timeout_ms) do
      {:ok, cache} ->
        try do
          operation.(cache)
        after
          NIF.data_exact_cache_close(cache)
        end

      {:error, reason} ->
        detail =
          if String.contains?(to_string(reason), "timed out") do
            {:lock_timeout, Path.basename(path)}
          else
            {:lock, reason}
          end

        {:error, {:cache_write_failed, detail}}
    end
  end

  @doc """
  Opens an exact cache with bounded single-flight acquisition.

  A `{:hit, entry}` result contains a complete digest-verified transaction and
  the caller must not fetch. A `{:owner, owner}` result grants this caller the
  exclusive right to fetch, validate, and publish through `publish/4`.

  Timing options are positive integer milliseconds. Defaults are 50 ms for
  `:poll_interval_ms`, 5 seconds for `:heartbeat_interval_ms`, 30 seconds for
  `:liveness_timeout_ms`, and 30 minutes for `:wait_timeout_ms`. The heartbeat
  interval must be shorter than the liveness timeout. The total wait counts
  from this call; `wait_timeout_ms: 0` makes one attempt and does not wait. The
  calling process sleeps between the attempts, so no scheduler is held.

  A caller that read a hit and does not accept it calls again with
  `:replace_entry`, the `:entry_id` of that hit, which then counts as a miss, and
  with what is left of its own `:wait_timeout_ms`. `replace_unreadable: true`
  also counts a committed entry that cannot be read or verified as a miss; by
  default it is an error.
  """
  @spec open_single_flight(String.t(), ProductIdentity.t(), atom(), [single_flight_option()]) ::
          single_flight_open() | {:error, single_flight_error()}
  def open_single_flight(path, identity, source, opts \\ []) do
    with {:ok, [poll, heartbeat, liveness, wait, replace_entry, replace_unreadable]} <- single_flight_options(opts),
         {:ok, flight} <-
           NIF.data_exact_cache_begin_single_flight(
             path,
             identity_fields(identity),
             Atom.to_string(source),
             poll,
             heartbeat,
             liveness,
             wait,
             replace_entry,
             replace_unreadable
           ) do
      poll_single_flight(flight)
    else
      {:error, {:invalid_option, _key}} = error -> error
      error -> decode_single_flight_open(error)
    end
  end

  defp poll_single_flight(flight) do
    case NIF.data_exact_cache_poll_single_flight(flight) do
      {:wait, delay_ms} ->
        Process.sleep(min(delay_ms, @max_sleep_ms))
        poll_single_flight(flight)

      step ->
        decode_single_flight_open(step)
    end
  end

  @doc "Reads a complete digest-verified entry through a lock-owning handle."
  @spec committed_files(term()) :: {:ok, entry()} | :miss | {:error, term()}
  def committed_files(cache) do
    decode_read(NIF.data_exact_cache_read(cache))
  end

  @doc "Reads a complete digest-verified entry without taking the writer lock."
  @spec committed_files(String.t(), ProductIdentity.t(), atom()) ::
          {:ok, entry()} | :miss | {:error, term()}
  def committed_files(path, identity, source) do
    decode_read(
      NIF.data_exact_cache_read_unlocked(
        path,
        identity_fields(identity),
        Atom.to_string(source)
      )
    )
  end

  @doc "Publishes validated bytes as one immutable transaction."
  @spec publish(term() | Owner.t(), binary(), binary(), binary()) :: {:ok, entry()} | {:error, term()}
  def publish(%Owner{handle: owner}, content, archive, provenance) do
    case decode_read(NIF.data_exact_cache_owner_publish(owner, content, archive, provenance)) do
      {:ok, files} -> {:ok, files}
      {:error, {:cache_read_failed, reason}} -> decode_single_flight_write_error(reason)
    end
  end

  def publish(cache, content, archive, provenance) do
    case decode_read(NIF.data_exact_cache_publish(cache, content, archive, provenance)) do
      {:ok, files} -> {:ok, files}
      {:error, {:cache_read_failed, reason}} -> {:error, {:cache_write_failed, reason}}
    end
  end

  @doc "Requests an immediate liveness heartbeat from a single-flight owner."
  @spec heartbeat(Owner.t()) :: :ok | {:error, single_flight_error()}
  def heartbeat(%Owner{handle: owner}) do
    case NIF.data_exact_cache_owner_heartbeat(owner) do
      :ok -> :ok
      {:error, :single_flight_ownership_lost} = error -> error
      {:error, reason} -> {:error, {:cache_write_failed, reason}}
    end
  end

  @doc "Abandons a single-flight acquisition without publishing."
  @spec abandon(Owner.t()) :: :ok | {:error, term()}
  def abandon(%Owner{handle: owner}) do
    case NIF.data_exact_cache_owner_abandon(owner) do
      :ok -> :ok
      {:error, reason} -> {:error, {:cache_write_failed, reason}}
    end
  end

  @doc "Removes unreferenced transaction artifacts while the writer lock is held."
  @spec cleanup_abandoned(term()) :: :ok | {:error, term()}
  def cleanup_abandoned(cache) do
    case NIF.data_exact_cache_cleanup(cache) do
      :ok -> :ok
      {:error, reason} -> {:error, {:cache_write_failed, reason}}
    end
  end

  @typedoc "The entry, the source and the SHA-256 digests and byte lengths that a commit record binds."
  @type commit :: %{
          entry_id: String.t(),
          identity_sha256: String.t(),
          distribution_source: String.t(),
          product_sha256: String.t(),
          product_byte_length: non_neg_integer(),
          archive_sha256: String.t(),
          archive_byte_length: non_neg_integer(),
          provenance_sha256: String.t(),
          provenance_byte_length: non_neg_integer()
        }

  @doc """
  Builds the commit record of an entry, which makes it visible to readers.

  A cache writes the record itself. This function and `verify_commit_record/6` are for a
  store of another kind that keeps the same record. `entry_id` is the name of the entry of 32
  lower-case hexadecimal digits.
  """
  @spec build_commit_record(ProductIdentity.t(), atom(), String.t(), binary(), binary(), binary()) ::
          {:ok, binary()} | {:error, term()}
  def build_commit_record(%ProductIdentity{} = identity, source, entry_id, product, archive, provenance) do
    NIF.data_exact_cache_build_commit(
      identity_fields(identity),
      Atom.to_string(source),
      entry_id,
      product,
      archive,
      provenance
    )
  end

  @doc """
  Checks a commit record against the product, archive and provenance bytes of its entry.

  A record of other bytes, another product or another source returns
  `{:error, {:invalid_commit, detail}}`.
  """
  @spec verify_commit_record(ProductIdentity.t(), atom(), binary(), binary(), binary(), binary()) ::
          {:ok, commit()} | {:error, term()}
  def verify_commit_record(%ProductIdentity{} = identity, source, record, product, archive, provenance) do
    NIF.data_exact_cache_verify_commit(
      identity_fields(identity),
      Atom.to_string(source),
      record,
      product,
      archive,
      provenance
    )
  end

  @doc "The SHA-256 digest of a product identity, under which a cache keeps the product."
  @spec identity_sha256(ProductIdentity.t()) :: {:ok, String.t()} | {:error, term()}
  def identity_sha256(%ProductIdentity{} = identity),
    do: identity |> identity_fields() |> NIF.data_exact_cache_identity_sha256()

  defp default_lock_timeout_ms, do: CoreDefaults.get(:downloads, :cache_lock_timeout_ms)

  @doc false
  @spec identity_fields(ProductIdentity.t()) :: [String.t()]
  def identity_fields(%ProductIdentity{} = identity) do
    [
      identity.family,
      identity.analysis_center,
      identity.publisher,
      identity.solution_class,
      identity.campaign,
      Integer.to_string(identity.filename_version),
      Integer.to_string(identity.date.year),
      Integer.to_string(identity.date.month),
      Integer.to_string(identity.date.day),
      identity.issue || "",
      identity.span,
      identity.sample,
      identity.official_filename,
      identity.format,
      identity.format_version || "",
      if(identity.prediction_horizon_days,
        do: Integer.to_string(identity.prediction_horizon_days),
        else: ""
      )
    ]
  end

  defp decode_read(:miss), do: :miss

  defp decode_read({:ok, product, archive, provenance, entry_id, product_bytes, archive_bytes, provenance_bytes}) do
    {:ok, entry(product, archive, provenance, entry_id, product_bytes, archive_bytes, provenance_bytes)}
  end

  defp decode_read({:error, reason}), do: {:error, {:cache_read_failed, reason}}

  defp decode_single_flight_open(
         {:hit, product, archive, provenance, entry_id, product_bytes, archive_bytes, provenance_bytes}
       ) do
    {:hit, entry(product, archive, provenance, entry_id, product_bytes, archive_bytes, provenance_bytes)}
  end

  defp decode_single_flight_open({:owner, owner}), do: {:owner, %Owner{handle: owner}}
  defp decode_single_flight_open({:error, :single_flight_timeout} = error), do: error

  defp decode_single_flight_open({:error, :invalid_single_flight_options}), do: {:error, {:invalid_option, :opts}}

  defp decode_single_flight_open({:error, :invalid_entry_id}), do: {:error, {:invalid_option, :replace_entry}}

  defp decode_single_flight_open({:error, reason}), do: {:error, {:cache_read_failed, reason}}

  defp decode_single_flight_write_error(:single_flight_ownership_lost), do: {:error, :single_flight_ownership_lost}

  defp decode_single_flight_write_error(reason), do: {:error, {:cache_write_failed, reason}}

  defp entry(product, archive, provenance, entry_id, product_bytes, archive_bytes, provenance_bytes) do
    %{
      product: product,
      archive: archive,
      provenance: provenance,
      entry_id: entry_id,
      product_bytes: product_bytes,
      archive_bytes: archive_bytes,
      provenance_bytes: provenance_bytes
    }
  end

  defp single_flight_options(opts) when is_list(opts) do
    if Keyword.keyword?(opts) do
      case OptionKeys.only(opts, @single_flight_option_keys) do
        {:ok, opts} -> duration_options(opts)
        {:unknown, key} -> {:error, {:invalid_option, key}}
      end
    else
      {:error, {:invalid_option, :opts}}
    end
  end

  defp single_flight_options(_opts), do: {:error, {:invalid_option, :opts}}

  defp duration_options(opts) do
    with {:ok, poll_interval_ms} <-
           duration_option(opts, :poll_interval_ms, CoreDefaults.get(:single_flight, :poll_interval_ms)),
         {:ok, heartbeat_interval_ms} <-
           duration_option(opts, :heartbeat_interval_ms, CoreDefaults.get(:single_flight, :heartbeat_interval_ms)),
         {:ok, liveness_timeout_ms} <-
           duration_option(opts, :liveness_timeout_ms, CoreDefaults.get(:single_flight, :liveness_timeout_ms)),
         {:ok, wait_timeout_ms} <-
           duration_option(opts, :wait_timeout_ms, CoreDefaults.get(:single_flight, :wait_timeout_ms), 0),
         :ok <- validate_liveness(heartbeat_interval_ms, liveness_timeout_ms),
         {:ok, replace_entry} <- typed_option(opts, :replace_entry, nil, &(is_nil(&1) or is_binary(&1))),
         {:ok, replace_unreadable} <- typed_option(opts, :replace_unreadable, false, &is_boolean/1) do
      {:ok,
       [
         poll_interval_ms,
         heartbeat_interval_ms,
         liveness_timeout_ms,
         wait_timeout_ms,
         replace_entry,
         replace_unreadable
       ]}
    end
  end

  defp typed_option(opts, key, default, valid?) do
    value = Keyword.get(opts, key, default)
    if valid?.(value), do: {:ok, value}, else: {:error, {:invalid_option, key}}
  end

  defp duration_option(opts, key, default, minimum \\ 1) do
    case Keyword.get(opts, key, default) do
      value when is_integer(value) and value >= minimum and value <= @max_duration_ms -> {:ok, value}
      _value -> {:error, {:invalid_option, key}}
    end
  end

  defp validate_liveness(heartbeat_interval_ms, liveness_timeout_ms) when heartbeat_interval_ms < liveness_timeout_ms,
    do: :ok

  defp validate_liveness(_heartbeat_interval_ms, _liveness_timeout_ms),
    do: {:error, {:invalid_option, :heartbeat_interval_ms}}
end

defmodule Sidereon.GNSS.Distribution do
  @moduledoc """
  Exact GNSS product acquisition from explicit public distributors.

  Product identity is independent from transport. An ordered source list may
  contain the cataloged direct archive, NASA CDDIS/Earthdata, a local file, or
  caller-provided bytes. Switching source never changes center, solution class,
  issue, cadence, date, family, or official filename.

  This module owns authenticated HTTP and cache IO. The Rust core and NIF remain
  network-free and continue to own catalog derivation and SP3/IONEX parsing.
  `Sidereon.GNSS.Data` delegates `identity/1`, `request/2`, `cddis_url/1`, and
  `acquire/2` here.
  """

  use Sidereon.Validation.OptionKeys

  alias Sidereon.GNSS.ArchiveCompression
  alias Sidereon.GNSS.ArchiveIngress
  alias Sidereon.GNSS.Data
  alias Sidereon.GNSS.DownloadPolicy
  alias Sidereon.GNSS.ExactCache
  alias Sidereon.GNSS.Ionosphere
  alias Sidereon.GNSS.SP3
  alias Sidereon.NIF

  @default_max_archive_bytes 64 * 1024 * 1024
  @default_max_product_bytes 500 * 1024 * 1024
  @earthdata_login_host "urs.earthdata.nasa.gov"

  defmodule Source do
    @moduledoc "One explicit public distributor or caller-provided input."
    @enforce_keys [:type]
    @derive {Inspect, except: [:content]}
    defstruct [:type, :path, :content, compression: :auto]

    @type source_type :: :direct | :nasa_cddis | :local_file | :in_memory
    @type t :: %__MODULE__{
            type: source_type(),
            path: String.t() | nil,
            content: binary() | nil,
            compression: :auto | :none | :gzip | :unix_compress
          }
  end

  defmodule ProductIdentity do
    @moduledoc "Exact public GNSS product identity, independent of distributor."
    @enforce_keys [
      :family,
      :analysis_center,
      :publisher,
      :solution_class,
      :campaign,
      :filename_version,
      :date,
      :issue,
      :span,
      :sample,
      :official_filename,
      :format
    ]
    defstruct [
      :family,
      :analysis_center,
      :publisher,
      :solution_class,
      :campaign,
      :filename_version,
      :date,
      :issue,
      :span,
      :sample,
      :official_filename,
      :format,
      :format_version,
      :prediction_horizon_days
    ]

    @type t :: %__MODULE__{
            family: String.t(),
            analysis_center: String.t(),
            publisher: String.t(),
            solution_class: String.t(),
            campaign: String.t(),
            filename_version: non_neg_integer(),
            date: Date.t(),
            issue: String.t() | nil,
            span: String.t(),
            sample: String.t(),
            official_filename: String.t(),
            format: String.t(),
            format_version: String.t() | nil,
            prediction_horizon_days: non_neg_integer() | nil
          }
  end

  defmodule Request do
    @moduledoc "Exact product identity and ordered acceptable distributors."
    @enforce_keys [:identity, :sources]
    defstruct [:identity, :sources]

    @type t :: %__MODULE__{identity: ProductIdentity.t(), sources: [Source.t()]}
  end

  defmodule EarthdataAuth do
    @moduledoc "Caller-supplied Earthdata bearer-token or netrc mechanism."
    @derive {Inspect, except: [:bearer_token, :netrc_path]}
    defstruct [:bearer_token, :netrc_path, use_netrc: false]

    @type t :: %__MODULE__{
            bearer_token: String.t() | nil,
            netrc_path: String.t() | nil,
            use_netrc: boolean()
          }

    @spec bearer(String.t()) :: t()
    def bearer(token) when is_binary(token) and byte_size(token) > 0, do: %__MODULE__{bearer_token: token}

    @spec netrc(String.t() | nil) :: t()
    def netrc(path \\ nil), do: %__MODULE__{use_netrc: true, netrc_path: path}
  end

  defmodule SourceFailure do
    @moduledoc """
    Sanitized structured failure from one explicitly allowed source.

    `:outcome` says how the attempt counts for the next source and the next
    candidate, see `Sidereon.GNSS.Data.fetch_merged_sp3/3`: `"not_published"`,
    `"offline_miss"`, `"retired"`, `"not_carried"`, `"unavailable"`, `"rejected"`,
    `"login_failed"` or `"cache_failed"`. It follows from the other fields.
    """
    @enforce_keys [:source, :error_type, :message]
    defstruct [:source, :error_type, :message, :url, :status, :detail, :outcome]

    @type t :: %__MODULE__{
            source: Source.source_type(),
            error_type: atom(),
            message: String.t(),
            url: String.t() | nil,
            status: integer() | nil,
            detail: String.t() | nil,
            outcome: String.t() | nil
          }
  end

  defmodule CookieJar do
    @moduledoc false
    # The cookies of a download or of a login session. Their values are secrets:
    # no inspected text has them.
    @derive {Inspect, only: []}
    defstruct cookies: %{}

    @type t :: %__MODULE__{}
  end

  defmodule Walk do
    @moduledoc false
    # The candidates a walk was given and the attempts at them, newest first,
    # with the position of the first failure once the walk has gone past it.
    defstruct candidates: [], attempts: [], failure: nil

    @type t :: %__MODULE__{}

    defmodule Attempt do
      @moduledoc false
      # `outcome` is the core's name, `nil` for the attempt that gave the product.
      defstruct [:candidate, :source_index, :source, :product, :reason, :outcome]

      @type t :: %__MODULE__{}
    end
  end

  defmodule Provenance do
    @moduledoc "Reproducible, secret-free provenance for a successful acquisition."
    @enforce_keys [
      :requested_identity,
      :resolved_identity,
      :publisher,
      :distribution_source,
      :official_filename,
      :retrieved_at,
      :byte_length,
      :sha256,
      :cache_hit,
      :archive_compression,
      :archive_byte_length,
      :archive_sha256
    ]
    defstruct [
      :requested_identity,
      :resolved_identity,
      :publisher,
      :distribution_source,
      :official_filename,
      :original_url,
      :final_url,
      :retrieved_at,
      :byte_length,
      :sha256,
      :etag,
      :last_modified,
      :cache_hit,
      :archive_compression,
      :archive_byte_length,
      :archive_sha256,
      attempts: []
    ]

    @type t :: %__MODULE__{
            requested_identity: ProductIdentity.t(),
            resolved_identity: ProductIdentity.t(),
            publisher: String.t(),
            distribution_source: Source.source_type(),
            official_filename: String.t(),
            original_url: String.t() | nil,
            final_url: String.t() | nil,
            retrieved_at: String.t(),
            byte_length: non_neg_integer(),
            sha256: String.t(),
            etag: String.t() | nil,
            last_modified: String.t() | nil,
            cache_hit: boolean(),
            archive_compression: :none | :gzip | :unix_compress,
            archive_byte_length: non_neg_integer(),
            archive_sha256: String.t(),
            attempts: [SourceFailure.t()]
          }
  end

  defmodule Result do
    @moduledoc "Verified local product path plus acquisition provenance."
    @enforce_keys [:path, :provenance]
    defstruct [:path, :provenance]

    @type t :: %__MODULE__{path: String.t(), provenance: Provenance.t()}
  end

  @type error_reason ::
          :offline_cache_miss
          | {:invalid_option, :max_archive_bytes | :max_product_bytes}
          | {:unsupported_distribution, atom(), String.t()}
          | {:authentication_required, integer() | nil, String.t()}
          | {:authentication_failed, integer() | nil, String.t()}
          | {:authorization_denied, integer(), String.t()}
          | {:product_not_published, integer(), String.t()}
          | {:retired_endpoint, integer(), String.t()}
          | {:redirect_policy_failure, integer(), String.t()}
          | {:malformed_url, String.t()}
          | {:transport, atom(), String.t()}
          | {:http_client_failure, atom(), String.t()}
          | {:http_status, integer(), String.t()}
          | {:invalid_content_type, String.t(), String.t()}
          | {:error_document, String.t()}
          | {:content_length_mismatch, term(), non_neg_integer(), String.t()}
          | {:download_size_exceeded, non_neg_integer()}
          | {:decompression_failed, term()}
          | {:checksum_mismatch, String.t(), String.t()}
          | {:product_validation_failed, term()}
          | {:cache_read_failed, term()}
          | {:cache_write_failed, term()}
          | {:all_distributors_failed, [SourceFailure.t()]}

  @typedoc "A failure as the reports of a fetch name it. See `describe_failure/1`."
  @type failure_description :: %{
          type: String.t(),
          detail: String.t() | nil,
          url: String.t() | nil,
          http_status: 100..599 | nil
        }

  @doc """
  The name, the detail, the address and the HTTP status of a failed fetch.

  Takes the reason of an `{:error, reason}` of this module and of the fetches of
  `Sidereon.GNSS.Data`. `:type` is the name that the
  report of `Sidereon.GNSS.Data.fetch_merged_sp3/3` gives the same failure, as the type
  of an attempt and as the reason of an absent center:

    * login: `"authentication_required"` (no credentials for the login host),
      `"authentication_failed"`, `"authorization_denied"`
    * the archive: `"product_not_published"`, `"retired_endpoint"`, `"http_status"`,
      `"redirect_policy_failure"`, `"unsupported_distribution"` (the source does not
      carry the product)
    * the connection: `"transport_failure"`, `"http_client_failure"` (the client given
      as `:http_client`), `"malformed_url"`
    * the content: `"invalid_content_type"`, `"error_document"`,
      `"content_length_mismatch"`, `"download_size_exceeded"`, `"checksum_mismatch"`,
      `"decompression_failure"`, `"product_validation_failure"`
    * the own cache: `"cache_read_failure"`, `"cache_write_failure"` (also a lock that
      was not free in time, and the `:single_flight_timeout` and
      `:single_flight_ownership_lost` of `Sidereon.GNSS.ExactCache`),
      `"offline_cache_miss"`

  Any other term is `"unclassified_failure"`.

  `:url` is the address in the reason without user, password, query and fragment, or
  `nil` if the reason has no `https`, `http` or `ftp` address.

  Three types have a `:detail`, for all others it is `nil`:

    * `"transport_failure"`: `"timeout"`, `"connection"`, `"ftp_perm"` (an FTP server
      refused for good), `"http_<number>"` for a number that is no HTTP status, or
      `"other"`
    * `"http_client_failure"`: `"raised"`, `"thrown"`, `"exited"`,
      `"reported_failure"`, `"invalid_response"` or `"invalid_option"`
    * `"unclassified_failure"`: the inspected term

  Five types differ from the atom in the reason of this module: `:transport`,
  `:decompression_failed`, `:product_validation_failed`, `:cache_read_failed` and
  `:cache_write_failed`.

      iex> Sidereon.GNSS.Distribution.describe_failure({:transport, :timeout, "https://example.org/a"})
      %{type: "transport_failure", detail: "timeout", url: "https://example.org/a", http_status: nil}

      iex> Sidereon.GNSS.Distribution.describe_failure({:retired_endpoint, 410, "https://example.org/a"})
      %{type: "retired_endpoint", detail: nil, url: "https://example.org/a", http_status: 410}
  """
  @spec describe_failure(term()) :: failure_description()
  def describe_failure(reason) do
    {type, message, url, status} = failure_fields(reason)
    %{type: failure_name(type), detail: failure_detail(type, message), url: public_address(url), http_status: status}
  end

  defp public_address(url) when is_binary(url) do
    url = sanitize_url(url)
    if String.starts_with?(url, ["https://", "http://", "ftp://"]), do: url
  end

  defp public_address(_none), do: nil

  @doc false
  # The details of an `http_client_failure`.
  @spec http_client_failures() :: [String.t()]
  def http_client_failures, do: ~w(raised thrown exited reported_failure invalid_response invalid_option)

  @doc false
  # An error type of this module as reports name it.
  @spec failure_name(atom()) :: String.t()
  def failure_name(:transport), do: "transport_failure"
  def failure_name(:decompression_failed), do: "decompression_failure"
  def failure_name(:product_validation_failed), do: "product_validation_failure"
  def failure_name(:cache_read_failed), do: "cache_read_failure"
  def failure_name(:cache_write_failed), do: "cache_write_failure"
  def failure_name(type) when is_atom(type), do: Atom.to_string(type)

  @doc """
  The types that `describe_failure/1` returns, each with whether the cause is on the own host.
  """
  @spec failure_types() :: [{String.t(), boolean()}]
  def failure_types, do: NIF.data_acquisition_failure_kinds()

  @doc """
  The failure type of the final HTTP status of a request, `nil` for a status that is none.

  `credentials_stated` tells whether the request had credentials: without them a 401 asks
  for some, and with them it refuses them.
  """
  @spec failure_type_of_status(0..65_535, boolean()) :: String.t() | nil
  def failure_type_of_status(status, credentials_stated) when status in 0..65_535 and is_boolean(credentials_stated),
    do: NIF.data_acquisition_failure_from_status(status, credentials_stated)

  @doc "Whether another attempt at the same address can succeed after this HTTP status."
  @spec retryable_status?(0..65_535) :: boolean()
  def retryable_status?(status) when status in 0..65_535, do: NIF.data_is_retryable_product_status(status)

  @doc """
  How a failure at a source counts for an acquisition with several sources.

  Returns the name of the outcome: whether the product is absent there, the next source is
  tried or the acquisition ends. `source` is a source code such as `:direct`.
  """
  @spec failure_outcome(term(), atom()) :: String.t()
  def failure_outcome(reason, source) when is_atom(source), do: source_outcome(source, reason)

  @doc "Whether the cause of a failure is on the own host, as that of a cache is."
  @spec own_host_failure?(term()) :: boolean()
  def own_host_failure?(reason), do: {describe_failure(reason).type, true} in NIF.data_acquisition_failure_kinds()

  @doc "Cataloged direct analysis-center distribution."
  @spec direct() :: Source.t()
  def direct, do: %Source{type: :direct, compression: :auto}

  @doc "Official NASA CDDIS/Earthdata HTTPS distribution."
  @spec nasa_cddis() :: Source.t()
  def nasa_cddis, do: %Source{type: :nasa_cddis, compression: :gzip}

  @doc "Caller-provided local file source."
  @spec local_file(String.t(), keyword()) :: Source.t()
  @option_keys {[:compression], raise: true}
  def local_file(path, opts \\ []) when is_binary(path) do
    %Source{type: :local_file, path: path, compression: Keyword.get(opts, :compression, :auto)}
  end

  @doc "Caller-provided in-memory product bytes."
  @spec in_memory(binary(), keyword()) :: Source.t()
  @option_keys {[:compression], raise: true}
  def in_memory(content, opts \\ []) when is_binary(content) do
    %Source{type: :in_memory, content: content, compression: Keyword.get(opts, :compression, :auto)}
  end

  @doc "Resolve an existing data product to exact distributor-independent identity."
  @spec identity(Data.Product.t()) :: {:ok, ProductIdentity.t()} | {:error, error_reason() | term()}
  def identity(%Data.Product{filename: nil} = product) do
    date = product.date

    with %Date{} <- date,
         {:ok, fields} <-
           core(
             NIF.data_product_identity(
               product.center,
               product.product_type,
               date.year,
               date.month,
               date.day,
               product.sample,
               product.issue
             )
           ),
         {:ok, identity} <- decode_core_product_identity(fields) do
      {:ok, identity}
    else
      {:error, _reason} = error -> error
      _ -> {:error, {:product_validation_failed, :requested_identity}}
    end
  end

  def identity(%Data.Product{filename: declared} = product) do
    # One catalog: the core derives every identity field exactly as it does
    # for a filename-less product. A declared filename (ultra candidates
    # carry one) is VERIFIED against the core-derived official filename,
    # never parsed into identity fields by a second interface-side grammar -
    # a duplicated parser is how the 0.36.0 WHU NRT candidates died at
    # identity parsing while the core knew the line perfectly well.
    with :ok <- validate_filename(declared),
         {:ok, identity} <- identity(%{product | filename: nil}) do
      if declared == identity.official_filename do
        {:ok, identity}
      else
        {:error, {:product_validation_failed, :official_filename}}
      end
    end
  end

  @doc "Build an exact request from an ordered list of acceptable distributors."
  @spec request(Data.Product.t(), [Source.t() | Source.source_type()]) ::
          {:ok, Request.t()} | {:error, error_reason() | term()}
  def request(%Data.Product{} = product, sources) when is_list(sources) do
    with {:ok, identity} <- identity(product),
         :ok <- validate_request_identity(identity),
         {:ok, normalized} <- normalize_sources(sources),
         true <- normalized != [] do
      {:ok, %Request{identity: identity, sources: normalized}}
    else
      false -> {:error, {:unsupported_distribution, :none, "source list is empty"}}
      {:error, _} = error -> error
    end
  end

  @doc """
  Require available identities to be exactly the declared product set.

  The expected set must be non-empty. Both lists reject duplicates; missing and
  undeclared identities fail. Comparison includes every identity field, not
  only the official filename. An expected identity without a format version
  accepts the one available identity that is equal in every other field. For SP3
  observed/predicted timing, use
  `Sidereon.GNSS.SP3.prediction_summary/1`; catalog fields and issue times are
  not substitutes for product record flags.
  """
  @spec validate_exact_product_set([ProductIdentity.t()], [ProductIdentity.t()]) ::
          :ok | {:error, error_reason() | term()}
  def validate_exact_product_set(expected, available) when is_list(expected) and is_list(available) do
    with {:ok, expected} <- identity_fields(expected),
         {:ok, available} <- identity_fields(available) do
      NIF.data_validate_exact_product_set(expected, available)
    end
  end

  def validate_exact_product_set(_expected, _available),
    do: {:error, {:exact_product_set, "expected and available must be lists"}}

  @doc "Resolve an official distribution location for a complete exact identity."
  @spec location(ProductIdentity.t(), Source.source_type() | String.t()) ::
          {:ok,
           %{
             source: Source.source_type(),
             original_url: String.t() | nil,
             archive_filename: String.t(),
             compression: :none | :gzip | :unix_compress
           }}
          | {:error, error_reason() | term()}
  def location(%ProductIdentity{} = identity, source) when is_atom(source) or is_binary(source) do
    source_code = to_string(source)

    with :ok <- validate_core_identity(identity),
         {:ok, {resolved_source, original_url, archive_filename, compression}} <-
           core(
             NIF.data_distribution_location_for_identity(
               ExactCache.identity_fields(identity),
               source_code
             )
           ),
         {:ok, resolved_source} <- decode_source(resolved_source),
         {:ok, compression} <- decode_compression(compression) do
      {:ok,
       %{
         source: resolved_source,
         original_url: original_url,
         archive_filename: archive_filename,
         compression: compression
       }}
    end
  end

  def location(_identity, source), do: {:error, {:unsupported_distribution, source, "invalid exact product identity"}}

  @doc "Build the official CDDIS URL for an exact SP3 or IONEX identity."
  @spec cddis_url(ProductIdentity.t()) :: {:ok, String.t()} | {:error, error_reason() | term()}
  def cddis_url(%ProductIdentity{} = identity) do
    with :ok <- validate_request_identity(identity),
         {:ok, %{original_url: url}} <- location(identity, :nasa_cddis),
         true <- is_binary(url) do
      {:ok, url}
    else
      false -> {:error, {:unsupported_distribution, :nasa_cddis, identity.family}}
      {:error, _reason} = error -> error
    end
  end

  @typedoc "A redacted diagnostic emitted for a raised custom HTTP client."
  @type http_client_exception_diagnostic :: %{
          exception_class: module(),
          client_callsite: {module(), atom(), non_neg_integer()},
          stack_frames: [{module(), atom(), non_neg_integer()}]
        }

  @doc """
  Acquire an exact product from only its ordered, caller-selected sources.

  Raised custom HTTP client failures remain terminal and return the same typed
  failure. To opt in to safe diagnostics, pass
  `:http_client_exception_diagnostics`, a unary callback receiving a map with
  `:exception_class`, `:client_callsite`, and up to eight MFA-only
  `:stack_frames`. Messages, arguments, request URLs and bodies are not
  included. Callback failures are ignored.
  """
  @spec acquire(Request.t(), keyword()) :: {:ok, Result.t()} | {:error, error_reason() | term()}
  @option_keys [
    :cache_dir,
    :offline,
    :sha256,
    :earthdata_auth,
    :cache_lock_timeout_ms,
    :max_archive_bytes,
    :max_product_bytes,
    :timeout,
    :timeout_s,
    :total_timeout_s,
    :retries,
    :backoff_s,
    :ftp_client,
    :http_client,
    :http_client_exception_diagnostics
  ]
  def acquire(%Request{} = request, opts \\ []) do
    request = %{request | identity: unstated_format_version(request.identity)}

    with :ok <- validate_request_identity(request.identity),
         :ok <- validate_size_limits(opts),
         :ok <- validate_cache_lock_timeout(opts),
         {:ok, sources} <- normalize_sources(request.sources),
         true <- sources != [] do
      with_login_session(opts, &do_acquire(%{request | sources: sources}, &1))
    else
      false -> {:error, {:unsupported_distribution, :none, "source list is empty"}}
      {:error, _reason} = error -> error
    end
  end

  @doc false
  # The `:sources` are asked in their order under the catalog rule: only a product
  # that must not be covered up by another source stops the list. A fetch that
  # ends without a product then returns `{:error, reason, attempts}`, the reason
  # of the attempt that decides and the failure of every source asked.
  @spec acquire_catalog_product(Data.Product.t(), keyword()) ::
          {:ok, Result.t()}
          | {:error, error_reason() | term()}
          | {:error, error_reason() | term(), [SourceFailure.t()]}
  def acquire_catalog_product(%Data.Product{} = product, opts \\ []) do
    {sources, opts} = Keyword.pop(opts, :sources)

    with {:ok, identity} <- catalog_product_identity(product),
         :ok <- validate_request_identity(identity),
         :ok <- validate_size_limits(opts),
         :ok <- validate_cache_lock_timeout(opts),
         {:ok, sources} <- catalog_sources(sources),
         sources = sources || [direct()],
         {:ok, locations} <- catalog_locations(product, identity, sources) do
      with_login_session(opts, &acquire_from_sources(identity, Enum.zip(sources, locations), &1, []))
    end
  end

  @doc false
  # Runs one call of a fetch with a login session: the cookies of the login at NASA
  # CDDIS serve all its candidates, centers and retries, and are gone at its end. A
  # redirect to the login host logs in again. The session belongs to the calling
  # process, no other one can read the table.
  #
  # With `skip_dead_hosts: true` a host that was unavailable fails the other downloads of
  # the call from the same source at once. A refused login does not: it can be that of
  # one file, and the next login can succeed.
  @spec with_login_session(keyword(), (keyword() -> result), keyword()) :: result when result: term()
  def with_login_session(opts, fun, session_opts \\ []) when is_function(fun, 1) do
    if Keyword.has_key?(opts, :login_session) do
      fun.(opts)
    else
      session = :ets.new(:login_session, [:private])
      :ets.insert(session, {:skip_dead_hosts, Keyword.get(session_opts, :skip_dead_hosts, false)})

      try do
        fun.(Keyword.put(opts, :login_session, session))
      after
        :ets.delete(session)
      end
    end
  end

  # Only the source with a login has a session. Every other download begins with
  # an empty jar.
  defp session_cookies(source, opts) do
    with session when source == :nasa_cddis and not is_nil(session) <- Keyword.get(opts, :login_session),
         [{:jar, jar}] <- :ets.lookup(session, :jar) do
      jar
    else
      _none -> %CookieJar{}
    end
  end

  defp keep_cookies(jar, source, opts) do
    session = Keyword.get(opts, :login_session)
    if source == :nasa_cddis and session, do: :ets.insert(session, {:jar, jar})
    jar
  end

  # The address of a product at every source, or the reason why it has none there.
  # A product that is not the catalog's is refused before a source is asked.
  defp catalog_locations(product, identity, sources) do
    locations = Enum.map(sources, &catalog_location(product, identity, &1.type))

    Enum.find(locations, {:ok, locations}, fn
      {:ok, _location} -> false
      {:error, reason} -> describe_failure(reason).type != "unsupported_distribution"
    end)
  end

  @doc false
  # The source list of a catalog fetch: distributors with an address, each once.
  @spec catalog_sources(term()) :: {:ok, [Source.t()] | nil} | {:error, {:invalid_option, :sources}}
  def catalog_sources(nil), do: {:ok, nil}

  def catalog_sources([_ | _] = sources) do
    with {:ok, normalized} <- normalize_sources(sources),
         types = Enum.map(normalized, & &1.type),
         true <- Enum.all?(types, &(&1 in [:direct, :nasa_cddis])) and Enum.uniq(types) == types do
      {:ok, normalized}
    else
      _ -> {:error, {:invalid_option, :sources}}
    end
  end

  def catalog_sources(_sources), do: {:error, {:invalid_option, :sources}}

  defp acquire_from_sources(_identity, [], _opts, attempts) do
    attempts = Enum.reverse(attempts)

    index =
      attempts
      |> Enum.map(fn {_source, _reason, outcome} -> outcome end)
      |> NIF.data_summarize_catalog_sources()
      |> case do
        {:failed, index} ->
          index

        # The product is not there: a source that carries it says how.
        :absent ->
          Enum.find_index(attempts, fn {_source, _reason, outcome} -> outcome in ["not_published", "offline_miss"] end)
      end

    {_source, reason, _outcome} = Enum.at(attempts, index)
    {:error, reason, Enum.map(attempts, fn {source, reason, _outcome} -> source_failure(source, reason) end)}
  end

  defp acquire_from_sources(identity, [{source, location} | rest], opts, attempts) do
    failures = Enum.map(attempts, fn {type, reason, _outcome} -> source_failure(type, reason) end)

    case acquire_from_catalog(identity, source, failures, opts, location) do
      {:ok, %Result{} = result} ->
        {:ok, result}

      {:error, reason} ->
        outcome = source_outcome(source.type, reason)
        attempts = [{source.type, reason, outcome} | attempts]
        rest = if NIF.data_catalog_source_continues(outcome), do: rest, else: []
        acquire_from_sources(identity, rest, opts, attempts)
    end
  end

  @doc false
  # Walks over `products`, candidates from the newest to the oldest, after those
  # the walk had before. The core's rule names each candidate and source to ask.
  # A source that failed is not asked again, neither its archive nor its cache.
  #
  # `{:ok, result, walk}` is the first product. `{:absent, attempt, walk}` ends the
  # candidates: `attempt` is the first failure of the walk, or `nil` if no source
  # failed. `{:error, attempt, walk}` ends the walk with the failure of `attempt`.
  # `{:error, reason}` refuses an option.
  @spec walk_candidates([Data.Product.t()], keyword(), Walk.t()) ::
          {:ok, Result.t(), Walk.t()}
          | {:absent, Walk.Attempt.t() | nil, Walk.t()}
          | {:error, Walk.Attempt.t(), Walk.t()}
          | {:error, error_reason() | term()}
  def walk_candidates(products, opts, %Walk{} = walk \\ %Walk{}) do
    {sources, opts} = Keyword.pop(opts, :sources)

    with :ok <- validate_size_limits(opts),
         :ok <- validate_cache_lock_timeout(opts),
         {:ok, sources} <- catalog_sources(sources) do
      walk_step(%{walk | candidates: walk.candidates ++ products}, sources || [direct()], opts)
    end
  end

  defp walk_step(walk, sources, opts) do
    attempts = Enum.reverse(walk.attempts)
    asked = Enum.map(attempts, &{&1.candidate, &1.source_index, &1.outcome})

    case NIF.data_candidate_walk_step(length(walk.candidates), length(sources), asked) do
      {:ask, candidate, source_index} ->
        product = Enum.at(walk.candidates, candidate)
        source = Enum.at(sources, source_index)
        attempt = %Walk.Attempt{candidate: candidate, source_index: source_index, source: source.type, product: product}
        ask_candidate(walk, attempt, source, sources, opts)

      {:exhausted, position} ->
        failure = position && Enum.at(attempts, position)
        {:absent, failure, %{walk | failure: failure}}

      {:stopped, position} ->
        {:error, Enum.at(attempts, position), walk}
    end
  end

  defp ask_candidate(walk, attempt, source, sources, opts) do
    failures = for %{outcome: outcome} = made <- walk.attempts, outcome, made.candidate == attempt.candidate, do: made

    with {:ok, identity} <- catalog_product_identity(attempt.product),
         :ok <- validate_request_identity(identity) do
      location = catalog_location(attempt.product, identity, source.type)

      case acquire_from_catalog(identity, source, Enum.map(failures, &attempt_failure/1), opts, location) do
        {:ok, %Result{} = result} ->
          {:ok, result, %{walk | attempts: [attempt | walk.attempts]}}

        {:error, reason} ->
          attempt = %{attempt | reason: reason, outcome: source_outcome(source.type, reason)}
          walk_step(%{walk | attempts: [attempt | walk.attempts]}, sources, opts)
      end
    else
      {:error, reason} -> {:error, %{attempt | reason: reason}, walk}
    end
  end

  @doc false
  # The walk after the product that it gave last was rejected for `reason`. Go on
  # with `walk_candidates/3`, without further candidates if there are none.
  @spec reject_product(Walk.t(), error_reason()) :: Walk.t()
  def reject_product(%Walk{attempts: [%{outcome: nil} = attempt | earlier]} = walk, reason) do
    attempt = %{attempt | reason: reason, outcome: source_outcome(attempt.source, reason)}
    %{walk | attempts: [attempt | earlier]}
  end

  @doc false
  # The failures of a walk, in the order of the attempts.
  @spec walk_failures(Walk.t()) :: [SourceFailure.t()]
  def walk_failures(%Walk{attempts: attempts}),
    do: for(%{outcome: outcome} = attempt <- Enum.reverse(attempts), outcome, do: attempt_failure(attempt))

  @doc false
  # The same with the attempt that says why there is no product. The walk has it
  # already, except for a candidate that was refused before a source was asked.
  @spec walk_failures(Walk.t(), Walk.Attempt.t()) :: [SourceFailure.t()]
  def walk_failures(%Walk{attempts: attempts} = walk, %Walk.Attempt{} = stated) do
    if stated in attempts, do: walk_failures(walk), else: walk_failures(walk) ++ [attempt_failure(stated)]
  end

  @doc false
  # The attempt that says why the newest `count` candidates of a walk are not
  # there: the first of the last candidate at a source that could have it.
  @spec walk_absence(Walk.t(), non_neg_integer()) :: Walk.Attempt.t() | nil
  def walk_absence(%Walk{candidates: candidates, attempts: attempts}, count) do
    first = length(candidates) - count

    absences =
      for %{outcome: outcome} = attempt <- attempts,
          outcome in ["not_published", "offline_miss"] and attempt.candidate >= first,
          do: attempt

    case absences do
      [] -> nil
      [%{candidate: last} | _] -> absences |> Enum.take_while(&(&1.candidate == last)) |> List.last()
    end
  end

  defp attempt_failure(%Walk.Attempt{source: source, reason: reason}), do: source_failure(source, reason)

  # How the attempt at one source ended, as the core's source rule names it.
  defp source_outcome(source, reason) do
    failure = describe_failure(reason)

    NIF.data_acquisition_failure_outcome(
      failure.type,
      Atom.to_string(source),
      failure.http_status,
      failure.detail,
      failure.url
    )
  end

  # A source without an address for the product fails with that, offline too. Its
  # cache cannot have the product.
  defp acquire_from_catalog(_identity, _source, _attempts, _opts, {:error, _reason} = error), do: error

  defp acquire_from_catalog(identity, source, attempts, opts, {:ok, location}),
    do: acquire_from_source(identity, source, attempts, opts, location)

  defp acquire_from_source(identity, source, attempts, opts, location) do
    auth = Keyword.get(opts, :earthdata_auth, %EarthdataAuth{})

    with {:ok, path} <- cache_path(identity, source.type, Keyword.take(opts, [:cache_dir])) do
      ExactCache.with_lock(
        path,
        identity,
        source.type,
        DownloadPolicy.cache_lock_timeout_ms(opts),
        fn exact_cache ->
          :ok = ExactCache.cleanup_abandoned(exact_cache)
          acquire_locked(identity, source, path, auth, attempts, opts, exact_cache, location)
        end
      )
    end
  end

  defp do_acquire(request, opts) do
    request.sources
    |> Enum.reduce_while({[], nil, nil}, fn source, {attempts, _last_error, first_availability_error} ->
      case acquire_from_source(request.identity, source, attempts, opts, nil) do
        {:ok, %Result{} = success} ->
          {:halt, {:ok, success}}

        {:error, reason} ->
          case distributor_fallback_kind(reason) do
            nil ->
              {:halt, {:error, reason}}

            kind ->
              failure = source_failure(source.type, reason)

              first_availability_error =
                if kind == :availability and is_nil(first_availability_error),
                  do: reason,
                  else: first_availability_error

              {:cont, {[failure | attempts], reason, first_availability_error}}
          end
      end
    end)
    |> finish_acquisition()
  end

  defp finish_acquisition({:ok, %Result{} = result}), do: {:ok, result}
  defp finish_acquisition({:error, _reason} = error), do: error

  defp finish_acquisition({_attempts, _reason, first_availability_error}) when not is_nil(first_availability_error),
    do: {:error, first_availability_error}

  defp finish_acquisition({[_one], reason, nil}), do: {:error, reason}

  defp finish_acquisition({attempts, _reason, nil}), do: {:error, {:all_distributors_failed, Enum.reverse(attempts)}}

  defp distributor_fallback_kind(:offline_cache_miss), do: :absence
  defp distributor_fallback_kind({:product_not_published, 404, _url}), do: :absence
  defp distributor_fallback_kind({:retired_endpoint, 410, _url}), do: :absence
  defp distributor_fallback_kind(reason), do: if(retryable?(reason), do: :availability)

  defp acquire_locked(identity, source, path, auth, attempts, opts, exact_cache, location) do
    case load_cache(path, identity, source.type, attempts, opts, exact_cache) do
      {:ok, %Result{} = result} ->
        {:ok, result}

      :miss ->
        with :miss <- load_alternative_entry(identity, source.type, attempts, opts) do
          acquire_after_cache_miss(
            identity,
            source,
            path,
            auth,
            attempts,
            opts,
            nil,
            exact_cache,
            location
          )
        end

      {:error, {:cache_write_failed, _detail}} = error ->
        error

      {:error, cache_error} ->
        acquire_after_cache_miss(
          identity,
          source,
          path,
          auth,
          attempts,
          opts,
          cache_error,
          exact_cache,
          location
        )
    end
  end

  defp acquire_after_cache_miss(identity, source, path, auth, attempts, opts, cache_error, exact_cache, location) do
    network? = source.type in [:direct, :nasa_cddis]

    if network? and truthy?(Keyword.get(opts, :offline)) do
      {:error, cache_error || :offline_cache_miss}
    else
      case acquire_source(
             identity,
             source,
             path,
             auth,
             attempts,
             opts,
             exact_cache,
             location
           ) do
        {:ok, %Result{} = result} -> {:ok, result}
        {:error, _reason} when not is_nil(cache_error) -> {:error, cache_error}
        {:error, _reason} = error -> error
      end
    end
  end

  defp acquire_source(identity, source, _path, auth, attempts, opts, exact_cache, location) do
    with {:ok, fetched} <- read_source(identity, source, auth, opts, location),
         :ok <- enforce_size(fetched.archive, max_archive_bytes(opts)),
         {:ok, compression} <-
           resolve_compression(source_compression(source, fetched), fetched.archive),
         {:ok, content} <- decompress(fetched.archive, compression, max_product_bytes(opts)),
         :ok <- verify_checksum(content, Keyword.get(opts, :sha256)),
         {:ok, resolved_identity} <- validate_product(identity, content, fetched.original_url),
         provenance =
           provenance(
             identity,
             resolved_identity,
             source.type,
             fetched,
             compression,
             content,
             attempts
           ),
         {:ok, committed_path} <- commit_cache(exact_cache, content, fetched.archive, provenance) do
      {:ok, %Result{path: committed_path, provenance: provenance}}
    end
  end

  defp read_source(identity, %Source{type: type}, auth, opts, location) when type in [:direct, :nasa_cddis] do
    with {:ok, %{url: url, compression: compression}} <-
           if(location, do: {:ok, location}, else: source_location(identity, type)),
         {:ok, fetched} <- download(url, type, auth, opts) do
      {:ok, %{fetched | compression: compression}}
    end
  end

  defp read_source(_identity, %Source{type: :local_file, path: path}, _auth, opts, _location) when is_binary(path) do
    case ArchiveIngress.read_file(path, max_archive_bytes(opts)) do
      {:ok, bytes} -> {:ok, local_fetch(bytes)}
      {:error, {:download_size_exceeded, _limit}} = error -> error
      {:error, _reason} -> {:error, {:cache_read_failed, :local_file}}
    end
  end

  defp read_source(_identity, %Source{type: :in_memory, content: bytes}, _auth, _opts, _location) when is_binary(bytes),
    do: {:ok, local_fetch(bytes)}

  defp read_source(_identity, %Source{type: type}, _auth, _opts, _location),
    do: {:error, {:unsupported_distribution, type, "source input is invalid"}}

  defp source_location(identity, source) do
    with {:ok, %{original_url: url, compression: compression}} <- location(identity, source),
         true <- is_binary(url) do
      {:ok, %{url: url, compression: compression}}
    else
      false -> {:error, {:unsupported_distribution, source, identity.family}}
      {:error, _reason} = error -> error
    end
  end

  defp catalog_product_identity(product) do
    case identity(product) do
      {:ok, identity} ->
        {:ok, identity}

      {:error, _reason} ->
        {:error, {:product_validation_failed, :catalog_identity}}
    end
  end

  # The address of a catalog product at a source and its compression there.
  defp catalog_location(_product, identity, :nasa_cddis), do: source_location(identity, :nasa_cddis)
  defp catalog_location(%Data.Product{url: nil}, identity, :direct), do: source_location(identity, :direct)

  defp catalog_location(%Data.Product{} = product, _identity, :direct) do
    with true <- product.product_type == "sp3",
         true <- is_binary(product.issue),
         {:ok, rows} <-
           core(
             NIF.data_ultra_sp3_locations(
               product.center,
               product.date.year,
               product.date.month,
               product.date.day,
               product.issue
             )
           ),
         {_pattern, _span, _sample, _filename, _url, compression} <-
           Enum.find(rows, fn {pattern, span, sample, filename, url, row_compression} ->
             pattern == product.pattern and span == product.span and sample == product.sample and
               filename == product.filename and url == product.url and
               row_compression == product.compression
           end) do
      {:ok, %{url: product.url, compression: normalize_compression(compression)}}
    else
      _ -> {:error, {:product_validation_failed, :catalog_location}}
    end
  end

  defp local_fetch(bytes) do
    %{
      archive: bytes,
      original_url: nil,
      final_url: nil,
      headers: [],
      compression: :auto
    }
  end

  defp download(url, source, auth, opts) do
    with {:ok, attempts} <- DownloadPolicy.attempts(opts),
         {:ok, opts} <- DownloadPolicy.begin(opts),
         :ok <- host_alive(url, source, opts),
         {:error, reason} = error <- do_download(url, source, auth, opts, 1, attempts) do
      case source_outcome(source, reason) do
        # The next download begins with a new login.
        "login_failed" -> keep_cookies(%CookieJar{}, source, opts)
        "unavailable" -> keep_dead_host(url, source, reason, opts)
        _other -> :ok
      end

      error
    end
  end

  # The failure that the host of `url` had before in this call, at the new address.
  defp host_alive(url, source, opts) do
    host = URI.parse(url).host

    with session when not is_nil(session) <- Keyword.get(opts, :login_session),
         [{_key, {type, detail, failed_url}}] <- :ets.lookup(session, {:dead_host, source, host}) do
      url = if URI.parse(failed_url).host == host, do: sanitize_url(url), else: failed_url
      {:error, {type, detail, url}}
    else
      _none -> :ok
    end
  end

  defp keep_dead_host(url, source, {type, _detail, failed_url} = reason, opts)
       when type in [:transport, :http_status] and is_binary(failed_url) do
    session = Keyword.get(opts, :login_session)

    if session && :ets.lookup(session, :skip_dead_hosts) == [{:skip_dead_hosts, true}],
      do: :ets.insert_new(session, {{:dead_host, source, URI.parse(url).host}, reason})
  end

  defp keep_dead_host(_url, _source, _reason, _opts), do: :ok

  defp do_download(url, source, auth, opts, attempt, attempts) do
    result = download_once(url, source, auth, opts)

    # What comes after the end of the download says nothing about the address.
    case if(DownloadPolicy.expired?(opts), do: {:error, {:transport, :timeout, sanitize_url(url)}}, else: result) do
      {:error, reason} = error ->
        if retryable?(reason) and attempt < attempts and not DownloadPolicy.expired?(opts) do
          case DownloadPolicy.wait(opts, attempt) do
            :ok -> do_download(url, source, auth, opts, attempt + 1, attempts)
            :expired -> {:error, {:transport, :timeout, sanitize_url(url)}}
          end
        else
          error
        end

      success ->
        success
    end
  end

  # Cataloged-FTP exact acquisition: same bounded `:ftp` transport the Data
  # layer gained in 0.36.1, host-allowlisted through the catalog, with FTP
  # 550 mapped to the same typed absence as an HTTP 404 - a missing issue
  # must degrade a merge batch, never halt it. FTP has no redirects, so the
  # redirect policy is untouched.
  defp download_once("ftp://" <> _ = current, source, _auth, opts) do
    with :ok <- validate_ftp_url(current, source) do
      case Data.ftp_fetch(current, Keyword.put(opts, :max_compressed_bytes, max_archive_bytes(opts))) do
        {:ok, archive} ->
          with :ok <- enforce_size(archive, max_archive_bytes(opts)) do
            {:ok,
             %{
               archive: archive,
               original_url: sanitize_url(current),
               final_url: sanitize_url(current),
               headers: [],
               compression: :auto
             }}
          end

        {:error, {:not_found_on_archive, _url}} ->
          {:error, {:product_not_published, 404, sanitize_url(current)}}

        {:error, {:download_size_exceeded, limit}} ->
          {:error, {:download_size_exceeded, limit}}

        {:error, {:network, reason}} ->
          {:error, {:transport, ftp_transport_kind(reason), sanitize_url(current)}}

        {:error, _other} ->
          {:error, {:transport, :other, sanitize_url(current)}}
      end
    end
  end

  defp download_once(url, source, auth, opts) do
    with {:ok, target} <- request_target(url, source) do
      do_download_once(target, url, source, auth, opts, 0, session_cookies(source, opts))
    end
  end

  # A refusal for good is neither tried again nor a reason to ask the next source.
  defp ftp_transport_kind({:ftp, reason}) when reason in [:timeout, :etimedout], do: :timeout
  defp ftp_transport_kind({:ftp, _reason} = reason), do: if(Data.ftp_refusal?(reason), do: :ftp_perm, else: :connection)
  defp ftp_transport_kind(_reason), do: :other

  # `target` is an address the core has checked, with the credentials a request
  # to it may carry. The headers of every request are built anew from it.
  defp do_download_once(target, original, source, auth, opts, redirect_count, cookies) do
    current = target.url

    with {:ok, auth_headers} <- auth_headers(target.credentials, auth),
         headers = auth_headers ++ cookie_headers(cookies, current),
         {:ok, status, response_headers, body} <- request_http(current, headers, opts) do
      cookies = response_headers |> collect_cookies(cookies, current) |> keep_cookies(source, opts)
      handle_response(status, response_headers, body, current, original, source, auth, opts, redirect_count, cookies)
    end
  end

  defp request_http(url, headers, opts) do
    request_opts =
      opts
      |> DownloadPolicy.public()
      |> Keyword.drop([:earthdata_auth, :http_client, :http_client_exception_diagnostics, :login_session, :sha256])
      |> Keyword.put(:headers, headers)

    case Keyword.fetch(opts, :http_client) do
      {:ok, fun} when is_function(fun, 2) ->
        request_custom_http(fun, url, request_opts, Keyword.get(opts, :http_client_exception_diagnostics))

      {:ok, nil} ->
        request_req_http(url, headers, opts)

      :error ->
        request_req_http(url, headers, opts)

      {:ok, _invalid} ->
        http_client_failure(:invalid_option, url)
    end
  end

  defp request_custom_http(fun, url, request_opts, diagnostics_callback) do
    result =
      try do
        {:ok, fun.(url, request_opts)}
      rescue
        exception ->
          report_http_client_exception(diagnostics_callback, exception, __STACKTRACE__, fun)
          {:error, :raised}
      catch
        :throw, _reason -> {:error, :thrown}
        :exit, _reason -> {:error, :exited}
      end

    case result do
      {:ok, response} -> normalize_custom_http_response(response, url)
      {:error, kind} -> http_client_failure(kind, url)
    end
  end

  defp report_http_client_exception(callback, exception, stacktrace, client_fun) when is_function(callback, 1) do
    diagnostic = %{
      exception_class: exception.__struct__,
      client_callsite: safe_http_client_callsite(client_fun),
      stack_frames: safe_http_client_stack_frames(stacktrace)
    }

    callback.(diagnostic)
    :ok
  rescue
    _diagnostic_or_callback_exception -> :ok
  catch
    _kind, _reason -> :ok
  end

  defp report_http_client_exception(_callback, _exception, _stacktrace, _client_fun), do: :ok

  defp safe_http_client_callsite(fun) do
    module = fun |> Function.info(:module) |> elem(1)
    name = fun |> Function.info(:name) |> elem(1)
    arity = fun |> Function.info(:arity) |> elem(1)
    {module, name, arity}
  end

  defp safe_http_client_stack_frames(stacktrace) do
    stacktrace
    |> Enum.reject(&distribution_stack_frame?/1)
    |> Enum.reduce_while([], fn frame, acc ->
      case safe_http_client_stack_frame(frame) do
        nil ->
          {:cont, acc}

        safe_frame ->
          next = [safe_frame | acc]
          if length(next) >= 8, do: {:halt, next}, else: {:cont, next}
      end
    end)
    |> Enum.reverse()
  end

  defp distribution_stack_frame?({module, _function, _arity, _location}), do: module == __MODULE__
  defp distribution_stack_frame?(_frame), do: false

  defp safe_http_client_stack_frame({module, function, arity, _location})
       when is_atom(module) and is_atom(function) and is_integer(arity) and arity >= 0, do: {module, function, arity}

  defp safe_http_client_stack_frame({module, function, args, _location})
       when is_atom(module) and is_atom(function) and is_list(args), do: {module, function, length(args)}

  defp safe_http_client_stack_frame(_frame), do: nil

  defp normalize_custom_http_response({:ok, %{status: status, body: body} = response}, url) when is_integer(status),
    do: custom_http_success(status, Map.get(response, :headers, []), body, url)

  defp normalize_custom_http_response({:ok, status, headers, body}, url) when is_integer(status),
    do: custom_http_success(status, headers, body, url)

  defp normalize_custom_http_response({:ok, status, body}, url) when is_integer(status),
    do: custom_http_success(status, [], body, url)

  defp normalize_custom_http_response({:error, reason}, url) do
    case custom_retryable_transport_kind(reason) do
      {:ok, kind} -> {:error, {:transport, kind, sanitize_url(url)}}
      :error -> http_client_failure(:reported_failure, url)
    end
  end

  defp normalize_custom_http_response(_other, url), do: http_client_failure(:invalid_response, url)

  defp custom_http_success(status, headers, body, url) do
    {:ok, status, headers, IO.iodata_to_binary(body)}
  rescue
    _exception -> http_client_failure(:invalid_response, url)
  catch
    _kind, _reason -> http_client_failure(:invalid_response, url)
  end

  @connection_failures [:econnrefused, :nxdomain, :ehostunreach, :enetunreach, :ehostdown, :enetdown]

  defp custom_retryable_transport_kind(%Req.TransportError{} = reason), do: {:ok, transport_kind(reason)}

  defp custom_retryable_transport_kind(:timeout), do: {:ok, :timeout}
  defp custom_retryable_transport_kind(reason) when reason in @connection_failures, do: {:ok, :connection}
  defp custom_retryable_transport_kind({:tls_alert, _alert}), do: {:ok, :connection}
  defp custom_retryable_transport_kind(_reason), do: :error

  defp http_client_failure(kind, url), do: {:error, {:http_client_failure, kind, sanitize_url(url)}}

  defp request_req_http(url, headers, opts) do
    timeout_ms = DownloadPolicy.timeout_ms(opts)

    get = fn ->
      Req.get(
        url: url,
        headers: headers,
        redirect: false,
        retry: false,
        receive_timeout: timeout_ms,
        finch: [name: :"Elixir.Sidereon.GNSS.Data.Finch"],
        decode_body: false,
        into: ArchiveIngress.req_into(max_archive_bytes(opts))
      )
    end

    case DownloadPolicy.transfer(opts, get) do
      {:ok, {:ok, %Req.Response{status: status, headers: response_headers} = response}} ->
        with {:ok, body, overflow?} <- ArchiveIngress.finish_response(response, max_archive_bytes(opts)),
             :ok <- enforce_streamed_size(status, overflow?, max_archive_bytes(opts)) do
          {:ok, status, response_headers, body}
        end

      {:ok, {:error, reason}} ->
        {:error, {:transport, transport_kind(reason), sanitize_url(url)}}

      :expired ->
        {:error, {:transport, :timeout, sanitize_url(url)}}
    end
  rescue
    _exception -> {:error, {:transport, :other, sanitize_url(url)}}
  catch
    _kind, _reason -> {:error, {:transport, :other, sanitize_url(url)}}
  end

  defp enforce_streamed_size(status, true, limit) when status in 200..299,
    do: {:error, {:download_size_exceeded, limit}}

  defp enforce_streamed_size(_status, _overflow?, _limit), do: :ok

  defp handle_response(status, headers, _body, current, original, source, auth, opts, redirects, cookies)
       when status in 300..399 do
    location = header_value(headers, "location") || ""

    case NIF.data_resolve_product_redirect(Atom.to_string(source), current, location, redirects) do
      {:ok, target} ->
        if DownloadPolicy.expired?(opts),
          do: {:error, {:transport, :timeout, sanitize_url(current)}},
          else: do_download_once(checked_target(target), original, source, auth, opts, redirects + 1, cookies)

      {:error, _refusal} ->
        {:error, {:redirect_policy_failure, status, sanitize_url(current)}}
    end
  end

  defp handle_response(status, headers, body, current, original, _source, _auth, opts, _redirects, _cookies)
       when status in 200..299 do
    with :ok <- enforce_size(body, max_archive_bytes(opts)),
         :ok <- verify_content_length(headers, body, current),
         :ok <- reject_error_document(headers, body, current) do
      {:ok,
       %{
         archive: body,
         original_url: sanitize_url(original),
         final_url: sanitize_url(current),
         headers: headers,
         compression: :auto
       }}
    end
  end

  defp handle_response(status, _headers, _body, current, _original, _source, auth, _opts, _redirects, _cookies)
       when status in 100..599 do
    type = NIF.data_acquisition_failure_from_status(status, auth_configured?(auth))
    {:error, {String.to_existing_atom(type), status, sanitize_url(current)}}
  end

  # No HTTP status, see `failure_fields/1`.
  defp handle_response(status, _headers, _body, current, _original, _source, _auth, _opts, _redirects, _cookies),
    do: {:error, {:http_status, status, sanitize_url(current)}}

  defp request_target(url, source) do
    case NIF.data_product_request_target(Atom.to_string(source), url) do
      {:ok, target} -> {:ok, checked_target(target)}
      {:error, _refusal} -> {:error, {:malformed_url, sanitize_url(url)}}
    end
  end

  defp checked_target({url, _host, credentials, _upgraded_from_http}), do: %{url: url, credentials: credentials}

  # `ftp` is accepted only for the direct source and for hosts the core catalog
  # itself serves over anonymous FTP.
  defp validate_ftp_url(url, source) do
    uri = URI.parse(url)

    if source == :direct and is_nil(uri.userinfo) and is_binary(uri.host) and
         String.downcase(uri.host) in Data.ftp_hosts(),
       do: :ok,
       else: {:error, {:malformed_url, sanitize_url(url)}}
  end

  defp auth_headers("none", _auth), do: {:ok, []}

  defp auth_headers(scope, %EarthdataAuth{bearer_token: token})
       when scope in ["earthdata_archive", "earthdata_login"] and is_binary(token),
       do: {:ok, [{"authorization", "Bearer " <> token}]}

  defp auth_headers("earthdata_login", %EarthdataAuth{use_netrc: true} = auth) do
    with {:ok, {login, password}} <- read_netrc(auth) do
      {:ok, [{"authorization", "Basic " <> Base.encode64(login <> ":" <> password)}]}
    end
  end

  defp auth_headers(_scope, _auth), do: {:ok, []}

  defp read_netrc(auth) do
    path = auth.netrc_path || Path.join(System.user_home!(), ".netrc")

    # No request was made, so there is no status.
    with {:ok, contents} <- File.read(path),
         {:ok, entry} <- netrc_entry(contents, @earthdata_login_host),
         login when login not in [nil, ""] <- Map.get(entry, "login"),
         password when password not in [nil, ""] <- Map.get(entry, "password") do
      {:ok, {login, password}}
    else
      {:error, :not_found} -> {:error, {:authentication_required, nil, "https://#{@earthdata_login_host}/"}}
      _ -> {:error, {:authentication_failed, nil, "https://#{@earthdata_login_host}/"}}
    end
  end

  # The login and password of the last entry for `host`. A malformed file is refused
  # as a whole, because words at the wrong place can belong to another host: a word
  # that is no keyword in the place of one, a missing value, a value stated twice in
  # one entry, and a quote or a backslash at the end of a line.
  defp netrc_entry(text, host), do: text |> netrc_keyword() |> netrc_entry(host, {:error, :not_found})

  defp netrc_entry(:end, _host, found), do: found

  defp netrc_entry({"macdef", rest}, host, found) do
    # A macro ends with an empty line.
    rest |> String.split(~r/\r?\n\r?\n/, parts: 2) |> Enum.at(1, "") |> netrc_keyword() |> netrc_entry(host, found)
  end

  defp netrc_entry({"machine", rest}, host, found) do
    with {name, rest} <- netrc_value(rest),
         {entry, next} <- netrc_fields(netrc_keyword(rest), %{}),
         do: netrc_entry(next, host, if(name == host, do: {:ok, entry}, else: found))
  end

  defp netrc_entry({"default", rest}, host, found) do
    with {_entry, next} <- netrc_fields(netrc_keyword(rest), %{}), do: netrc_entry(next, host, found)
  end

  defp netrc_entry(_word, _host, _found), do: :malformed

  defp netrc_fields({"user", rest}, entry), do: netrc_fields({"login", rest}, entry)

  defp netrc_fields({key, _rest}, entry) when key in ["login", "password", "account"] and is_map_key(entry, key),
    do: :malformed

  defp netrc_fields({key, rest}, entry) when key in ["login", "password", "account"] do
    with {value, rest} <- netrc_value(rest), do: rest |> netrc_keyword() |> netrc_fields(Map.put(entry, key, value))
  end

  defp netrc_fields(next, entry), do: {entry, next}

  # A comment can stand in the place of a keyword.
  defp netrc_keyword(text) do
    case Regex.replace(~r/\A(?:[ \t\r\n]+|#[^\n]*)+/, text, "") do
      "" -> :end
      text -> with({word, _quoted?, rest} <- netrc_word(text), do: {word, rest})
    end
  end

  # A keyword that begins an entry is no value without quotes.
  defp netrc_value(text) do
    case netrc_word(text) do
      {word, false, _rest} when word in ["machine", "default", "macdef"] -> :malformed
      {word, _quoted?, rest} -> {word, rest}
      error -> error
    end
  end

  # The next word, whether it is in double quotes, and the rest. In quotes it can
  # contain spaces, and a backslash stands before a character that is taken as it is.
  defp netrc_word(text) do
    word = ~r/\A[ \t\r\n]*(?:"((?:[^"\\\r\n]|\\[^\r\n])*+)"|((?!")(?:[^\\ \t\r\n]|\\[^\r\n])++)(?![^ \t\r\n]))/

    case Regex.run(word, text) do
      nil -> :malformed
      [all, quoted] -> {netrc_plain(quoted), true, binary_slice(text, byte_size(all)..-1//1)}
      [all, "", bare] -> {netrc_plain(bare), false, binary_slice(text, byte_size(all)..-1//1)}
    end
  end

  defp netrc_plain(word), do: Regex.replace(~r/\\(.)/s, word, "\\1")

  defp auth_configured?(%EarthdataAuth{bearer_token: token, use_netrc: netrc?}), do: is_binary(token) or netrc?

  defp cookie_headers(%CookieJar{cookies: cookies}, _url) when map_size(cookies) == 0, do: []

  defp cookie_headers(%CookieJar{cookies: cookies}, url) do
    uri = URI.parse(url)
    host = uri.host && String.downcase(uri.host)
    path = uri.path || "/"
    now = System.os_time(:second)

    value =
      cookies
      |> Map.values()
      |> Enum.filter(&(&1.expires_at > now and cookie_available?(&1, host, path, uri.scheme)))
      |> Enum.sort_by(& &1.name)
      |> Enum.map_join("; ", &"#{&1.name}=#{&1.value}")

    if value == "", do: [], else: [{"cookie", value}]
  end

  defp collect_cookies(headers, %CookieJar{cookies: cookies}, url) do
    cookies =
      headers
      |> header_values("set-cookie")
      |> Enum.reduce(cookies, fn value, acc ->
        case parse_set_cookie(value, url) do
          {:put, key, cookie} -> Map.put(acc, key, cookie)
          {:delete, key} -> Map.delete(acc, key)
          :ignore -> acc
        end
      end)

    %CookieJar{cookies: cookies}
  end

  defp parse_set_cookie(value, url) do
    uri = URI.parse(url)
    request_host = uri.host && String.downcase(uri.host)
    request_path = uri.path || "/"
    [pair | attribute_parts] = String.split(value, ";")

    with [name, cookie_value] <- String.split(String.trim(pair), "=", parts: 2),
         true <- name != "" and is_binary(request_host),
         attributes = cookie_attributes(attribute_parts),
         {domain, host_only?} <- cookie_domain(attributes, request_host),
         true <- cookie_domain_matches?(request_host, domain, host_only?) do
      path = cookie_path(attributes, request_path)
      key = {domain, path, name}
      now = System.os_time(:second)
      expires_at = cookie_expiry(attributes, now)

      if expires_at <= now do
        {:delete, key}
      else
        {:put, key,
         %{
           name: name,
           value: cookie_value,
           domain: domain,
           path: path,
           host_only?: host_only?,
           secure?: Map.has_key?(attributes, "secure"),
           expires_at: expires_at
         }}
      end
    else
      _ -> :ignore
    end
  rescue
    _error -> :ignore
  end

  defp cookie_attributes(parts) do
    Enum.reduce(parts, %{}, fn part, attributes ->
      case String.split(String.trim(part), "=", parts: 2) do
        [name, value] -> Map.put(attributes, String.downcase(name), String.trim(value))
        [name] -> Map.put(attributes, String.downcase(name), true)
      end
    end)
  end

  # `Max-Age` counts before `Expires` (RFC 6265 section 5.3). Without a readable one
  # of them the cookie lasts as long as its session: an atom is after every number.
  defp cookie_expiry(attributes, now) do
    with :error <- cookie_max_age(attributes["max-age"], now), :error <- cookie_date(attributes["expires"]) do
      :session
    else
      {:ok, expires_at} -> expires_at
    end
  end

  defp cookie_max_age(value, now) when is_binary(value) do
    case Integer.parse(value) do
      {seconds, ""} -> {:ok, now + seconds}
      _unreadable -> :error
    end
  end

  defp cookie_max_age(_none, _now), do: :error

  # `Wed, 21 Oct 2026 07:28:00 GMT`, also with `-` in the date and a year of two digits.
  @cookie_date ~r/\b(\d{1,2})[ -](jan|feb|mar|apr|may|jun|jul|aug|sep|oct|nov|dec)[ -](\d{4}|\d{2}) (\d{2}):(\d{2}):(\d{2})\b/i
  @cookie_months ~w(jan feb mar apr may jun jul aug sep oct nov dec)

  defp cookie_date(value) when is_binary(value) do
    with [_match, day, month, year | time] <- Regex.run(@cookie_date, value),
         [day, year, hour, minute, second] = Enum.map([day, year | time], &String.to_integer/1),
         month = Enum.find_index(@cookie_months, &(&1 == String.downcase(month))) + 1,
         {:ok, date} <- Date.new(full_year(year), month, day),
         {:ok, time} <- Time.new(hour, minute, second),
         {:ok, expires_at} <- DateTime.new(date, time) do
      {:ok, DateTime.to_unix(expires_at)}
    else
      _unreadable -> :error
    end
  end

  defp cookie_date(_none), do: :error

  defp full_year(year) when year < 70, do: 2000 + year
  defp full_year(year) when year < 100, do: 1900 + year
  defp full_year(year), do: year

  defp cookie_domain(attributes, request_host) do
    case attributes["domain"] do
      domain when is_binary(domain) -> {domain |> String.trim_leading(".") |> String.downcase(), false}
      _ -> {request_host, true}
    end
  end

  defp cookie_path(attributes, request_path) do
    case attributes["path"] do
      "/" <> _ = path -> path
      _ -> default_cookie_path(request_path)
    end
  end

  defp default_cookie_path("/" <> _ = request_path) do
    String.split(request_path, "/")
    |> Enum.drop(-1)
    |> Enum.join("/")
    |> case do
      "" -> "/"
      path -> path
    end
  end

  defp default_cookie_path(_request_path), do: "/"

  defp cookie_available?(cookie, host, path, scheme) do
    is_binary(host) and cookie_domain_matches?(host, cookie.domain, cookie.host_only?) and
      cookie_path_matches?(path, cookie.path) and (not cookie.secure? or scheme == "https")
  end

  defp cookie_domain_matches?(host, domain, true), do: host == domain

  defp cookie_domain_matches?(host, domain, false), do: host == domain or String.ends_with?(host, "." <> domain)

  defp cookie_path_matches?(request_path, cookie_path) do
    request_path == cookie_path or
      (String.ends_with?(cookie_path, "/") and String.starts_with?(request_path, cookie_path)) or
      String.starts_with?(request_path, cookie_path <> "/")
  end

  defp verify_content_length(headers, body, url) do
    case header_value(headers, "content-length") do
      nil ->
        :ok

      declared ->
        case Integer.parse(declared) do
          {expected, ""} when expected == byte_size(body) -> :ok
          {expected, ""} -> {:error, {:content_length_mismatch, expected, byte_size(body), sanitize_url(url)}}
          _ -> {:error, {:content_length_mismatch, :invalid, byte_size(body), sanitize_url(url)}}
        end
    end
  end

  defp reject_error_document(headers, body, url) do
    content_type =
      (header_value(headers, "content-type") || "") |> String.split(";", parts: 2) |> hd() |> String.downcase()

    prefix = body |> binary_part(0, min(byte_size(body), 512)) |> String.trim_leading() |> String.downcase()

    cond do
      content_type in ["text/html", "application/xhtml+xml"] ->
        {:error, {:invalid_content_type, content_type, sanitize_url(url)}}

      Enum.any?(["<!doctype html", "<html", "<head", "<body"], &String.starts_with?(prefix, &1)) ->
        {:error, {:error_document, sanitize_url(url)}}

      true ->
        :ok
    end
  end

  defp header_value(headers, name), do: headers |> header_values(name) |> List.first()

  defp header_values(headers, name) when is_map(headers) do
    headers
    |> Enum.flat_map(fn {key, value} ->
      if String.downcase(to_string(key)) == name, do: List.wrap(value), else: []
    end)
    |> Enum.map(&IO.iodata_to_binary/1)
  end

  defp header_values(headers, name) when is_list(headers) do
    headers
    |> Enum.flat_map(fn
      {key, value} -> if String.downcase(to_string(key)) == name, do: List.wrap(value), else: []
      _ -> []
    end)
    |> Enum.map(&IO.iodata_to_binary/1)
  end

  defp header_values(_headers, _name), do: []

  defp resolve_compression(:auto, <<0x1F, 0x8B, _rest::binary>>), do: {:ok, :gzip}
  defp resolve_compression(:auto, <<0x1F, 0x9D, _rest::binary>>), do: {:ok, :unix_compress}
  defp resolve_compression(:auto, _bytes), do: {:ok, :none}

  defp resolve_compression(compression, _bytes) when compression in [:none, :gzip, :unix_compress],
    do: {:ok, compression}

  defp resolve_compression(compression, _bytes), do: {:error, {:decompression_failed, {:unknown, compression}}}

  defp normalize_compression("gzip"), do: :gzip
  defp normalize_compression("none"), do: :none
  defp normalize_compression("unix_compress"), do: :unix_compress
  defp normalize_compression(:gzip), do: :gzip
  defp normalize_compression(:none), do: :none
  defp normalize_compression(:unix_compress), do: :unix_compress
  defp normalize_compression(_), do: :auto

  defp source_compression(%Source{type: type}, %{compression: compression})
       when type in [:direct, :nasa_cddis] and compression in [:none, :gzip, :unix_compress], do: compression

  defp source_compression(%Source{compression: compression}, _fetched), do: compression

  defp decompress(bytes, compression, limit) do
    case ArchiveCompression.decompress(bytes, compression, limit) do
      {:ok, content} -> {:ok, content}
      {:error, {:unix_compress, detail}} -> {:error, {:decompression_failed, detail}}
      {:error, {:unsupported, detail}} -> {:error, {:decompression_failed, {:unknown, detail}}}
      {:error, detail} -> {:error, {:decompression_failed, detail}}
    end
  end

  defp verify_checksum(_bytes, nil), do: :ok

  defp verify_checksum(bytes, expected) when is_binary(expected) do
    got = sha256(bytes)
    expected = String.downcase(expected)
    if got == expected, do: :ok, else: {:error, {:checksum_mismatch, expected, got}}
  end

  defp verify_checksum(_bytes, expected), do: {:error, {:checksum_mismatch, inspect(expected), ""}}

  defp validate_product(%ProductIdentity{family: "sp3"} = identity, bytes, _original_url) do
    with {:ok, request} <- SP3.ExactRequest.from_identity(identity),
         {:ok, _sp3, _coverage} <- SP3.parse_exact(bytes, request),
         {:ok, version} <- sp3_version(bytes),
         resolved_version = "SP3-#{version}",
         :ok <- validate_requested_format_version(identity.format_version, resolved_version) do
      {:ok, %{identity | format_version: resolved_version}}
    else
      {:error, {:product_validation_failed, _} = reason} -> {:error, reason}
      {:error, reason} -> {:error, {:product_validation_failed, reason}}
    end
  end

  defp validate_product(%ProductIdentity{family: "ionex"} = identity, bytes, _original_url) do
    with {:ok, _handle} <- Ionosphere.parse_ionex(bytes),
         {:ok, version} <- ionex_version(bytes),
         :ok <- validate_ionex_metadata(identity, bytes),
         resolved_version = "IONEX-#{version}",
         :ok <- validate_requested_format_version(identity.format_version, resolved_version) do
      {:ok, %{identity | format_version: resolved_version}}
    else
      {:error, {:product_validation_failed, _} = reason} -> {:error, reason}
      {:error, reason} -> {:error, {:product_validation_failed, reason}}
    end
  end

  defp validate_product(identity, _bytes, _original_url),
    do: {:error, {:unsupported_distribution, :validation, identity.family}}

  defp validate_requested_format_version(nil, _resolved), do: :ok
  defp validate_requested_format_version(version, version), do: :ok

  defp validate_requested_format_version(_requested, _resolved),
    do: {:error, {:product_validation_failed, :format_version}}

  defp sp3_version(<<"#", version, _rest::binary>>) when version in ~c"aAbBcCdD",
    do: {:ok, <<version>> |> String.downcase()}

  defp sp3_version(_bytes), do: {:error, {:product_validation_failed, :sp3_version}}

  defp ionex_version(bytes) do
    first = bytes |> String.split("\n", parts: 2) |> hd()

    if String.contains?(first, "IONEX VERSION / TYPE") do
      version = first |> String.slice(0, 20) |> String.trim()
      if version == "", do: {:error, {:product_validation_failed, :ionex_version}}, else: {:ok, version}
    else
      {:error, {:product_validation_failed, :ionex_version}}
    end
  end

  defp validate_ionex_metadata(identity, bytes) do
    epochs =
      bytes
      |> String.split("\n")
      |> Enum.flat_map(fn line ->
        if line |> String.trim_trailing() |> String.ends_with?("EPOCH OF CURRENT MAP") do
          line
          |> String.slice(0, 36)
          |> String.split()
          |> Enum.take(5)
          |> Enum.map(&Integer.parse/1)
          |> case do
            [{year, ""}, {month, ""}, {day, ""}, {hour, ""}, {minute, ""}] ->
              [{year, month, day, hour, minute}]

            _ ->
              []
          end
        else
          []
        end
      end)

    with [{year, month, day, hour, minute} | _] <- epochs,
         {:ok, date} <- Date.new(year, month, day),
         true <- date == identity.date,
         true <- "#{pad2(hour)}#{pad2(minute)}" == identity.issue,
         :ok <- validate_ionex_cadence(identity.sample, epochs) do
      :ok
    else
      _ -> {:error, {:product_validation_failed, :ionex_identity_metadata}}
    end
  end

  defp validate_ionex_cadence(_sample, [_one]), do: :ok

  defp validate_ionex_cadence(sample, [first, second | _]) do
    with {:ok, first_dt} <- tuple_datetime(first),
         {:ok, second_dt} <- tuple_datetime(second),
         expected when is_integer(expected) <- sample_seconds(sample),
         true <- NaiveDateTime.diff(second_dt, first_dt, :second) == expected do
      :ok
    else
      _ -> {:error, {:product_validation_failed, :ionex_cadence}}
    end
  end

  defp tuple_datetime({year, month, day, hour, minute}), do: NaiveDateTime.new(year, month, day, hour, minute, 0)

  defp sample_seconds(<<digits::binary-size(2), unit>>) do
    case Integer.parse(digits) do
      {value, ""} ->
        case unit do
          ?S -> value
          ?M -> value * 60
          ?H -> value * 3600
          ?D -> value * 86_400
          _ -> nil
        end

      _ ->
        nil
    end
  end

  defp sample_seconds(_sample), do: nil
  defp pad2(value), do: value |> Integer.to_string() |> String.pad_leading(2, "0")

  defp provenance(identity, resolved, source, fetched, compression, content, attempts) do
    %Provenance{
      requested_identity: identity,
      resolved_identity: resolved,
      publisher: identity.publisher,
      distribution_source: source,
      official_filename: identity.official_filename,
      original_url: fetched.original_url,
      final_url: fetched.final_url,
      retrieved_at: DateTime.utc_now() |> DateTime.to_iso8601(),
      byte_length: byte_size(content),
      sha256: sha256(content),
      etag: header_value(fetched.headers, "etag"),
      last_modified: header_value(fetched.headers, "last-modified"),
      cache_hit: false,
      archive_compression: compression,
      archive_byte_length: byte_size(fetched.archive),
      archive_sha256: sha256(fetched.archive),
      attempts: Enum.reverse(attempts)
    }
  end

  @doc """
  The path of an exact product's cache entry for one source.

  `source` is the distributor the product comes from, `:direct`, `:nasa_cddis`,
  `:local_file` or `:in_memory`. `:cache_dir` sets the cache root as for
  `acquire/2`; without it the root is `Sidereon.GNSS.Data.default_cache_dir/0`.
  Below the root the path is
  `products/v1/<source>/<family>/<key>/<official filename>`.

  The path names the entry and normally no file: the committed files change with
  every commit, so read them with
  `Sidereon.GNSS.ExactCache.committed_files/3`, which takes this path. An identity
  with a format version and the same identity without one have different entries.
  No file is read or written here.
  """
  @spec cache_path(ProductIdentity.t(), Source.source_type(), keyword()) ::
          {:ok, String.t()} | {:error, error_reason() | term()}
  @option_keys [:cache_dir]
  def cache_path(identity, source, opts \\ [])

  def cache_path(%ProductIdentity{} = identity, source, opts)
      when source in [:direct, :nasa_cddis, :local_file, :in_memory] do
    identity = unstated_format_version(identity)

    with :ok <- validate_request_identity(identity),
         {:ok, relpath} <- NIF.data_cache_product_relpath(ExactCache.identity_fields(identity), Atom.to_string(source)) do
      {:ok, Path.join(cache_root(opts), relpath)}
    end
  end

  def cache_path(%ProductIdentity{}, source, _opts), do: {:error, {:unsupported_distribution, source, "unknown source"}}

  def cache_path(_identity, _source, _opts), do: {:error, {:product_validation_failed, :requested_identity}}

  @doc """
  The directory below which the exact product cache keeps all its entries.

  Takes `:cache_dir` as `cache_path/3` does.
  """
  @spec cache_layout_root(keyword()) :: String.t()
  @option_keys {[:cache_dir], raise: true}
  def cache_layout_root(opts \\ []), do: Path.join(cache_root(opts), NIF.data_cache_layout_root())

  defp cache_root(opts) do
    case Keyword.fetch(opts, :cache_dir) do
      {:ok, path} -> to_string(path)
      :error -> Data.default_cache_dir()
    end
  end

  # An empty format version is an unstated one.
  defp unstated_format_version(%ProductIdentity{format_version: ""} = identity), do: %{identity | format_version: nil}
  defp unstated_format_version(identity), do: identity

  @doc """
  Returns the stable cache key derived from every exact identity field.

  Raises `ArgumentError` for fields that are no cataloged product identity.
  """
  @spec identity_key(ProductIdentity.t()) :: String.t()
  def identity_key(%ProductIdentity{} = identity) do
    case NIF.data_product_identity_key(ExactCache.identity_fields(identity)) do
      {:ok, key} -> key
      {:error, reason} -> raise ArgumentError, "not a product identity: #{inspect(reason)}"
    end
  end

  defp load_cache(path, identity, source, attempts, opts, exact_cache) do
    case cache_files(path, identity, source, exact_cache) do
      :miss ->
        :miss

      {:error, _reason} ->
        {:error, {:cache_read_failed, Path.basename(path)}}

      {:ok, files, legacy?} ->
        with {:ok, content, provenance} <- verified_entry(files, identity, source, opts),
             {:ok, committed_path} <-
               maybe_migrate_cache(exact_cache, content, files, provenance, legacy?) do
          {:ok,
           %Result{
             path: committed_path,
             provenance: %{provenance | cache_hit: true, attempts: Enum.reverse(attempts)}
           }}
        else
          {:error, {:checksum_mismatch, _, _} = reason} -> {:error, reason}
          {:error, {:cache_write_failed, _detail}} = error -> error
          _ -> {:error, {:cache_read_failed, Path.basename(path)}}
        end
    end
  end

  # The format version is part of the cache key, so a product fetched without a
  # stated version has another entry than the same product fetched with one. The
  # core names the entries to read and their order; one that is damaged or that it
  # does not accept is passed over and left as it is. They are read without their
  # locks, because two callers could otherwise wait for each other's entry.
  defp load_alternative_entry(identity, source, attempts, opts) when source in [:direct, :nasa_cddis] do
    fields = ExactCache.identity_fields(identity)

    case NIF.data_cache_lookup_alternatives(fields) do
      {:ok, alternatives} ->
        Enum.find_value(alternatives, :miss, fn alternative_fields ->
          case read_alternative_entry(identity, fields, alternative_fields, source, attempts, opts) do
            {:ok, %Result{}} = hit -> hit
            _ -> nil
          end
        end)

      _ ->
        :miss
    end
  end

  defp load_alternative_entry(_identity, _source, _attempts, _opts), do: :miss

  defp read_alternative_entry(identity, fields, alternative_fields, source, attempts, opts) do
    with {:ok, alternative} <- decode_core_product_identity(alternative_fields),
         {:ok, path} <- cache_path(alternative, source, Keyword.take(opts, [:cache_dir])),
         {:ok, files} <- ExactCache.committed_files(path, alternative, source),
         {:ok, content, provenance} <- verified_entry(files, alternative, source, opts),
         {:ok, true} <-
           NIF.data_is_served_by_cached(
             fields,
             Atom.to_string(source),
             Atom.to_string(provenance.distribution_source),
             ExactCache.identity_fields(provenance.resolved_identity)
           ),
         {:ok, _resolved} <- validate_product(identity, content, provenance.original_url) do
      {:ok,
       %Result{
         path: files.product,
         provenance: %{
           provenance
           | requested_identity: identity,
             cache_hit: true,
             attempts: Enum.reverse(attempts)
         }
       }}
    end
  end

  # The product bytes and the provenance of a cache entry that states the same
  # identity, source and digests as its files have.
  defp verified_entry(files, identity, source, opts) do
    with {:ok, content} <- cache_content(files, :product),
         {:ok, archive} <- cache_content(files, :archive),
         {:ok, json} <- cache_provenance(files),
         {:ok, map} <- Jason.decode(json),
         {:ok, provenance} <- provenance_from_map(map),
         true <- provenance.requested_identity == identity,
         true <- provenance.distribution_source == source,
         true <- provenance.sha256 == sha256(content),
         true <- provenance.byte_length == byte_size(content),
         true <- provenance.archive_sha256 == sha256(archive),
         true <- provenance.archive_byte_length == byte_size(archive),
         :ok <- verify_checksum(content, Keyword.get(opts, :sha256)),
         {:ok, resolved} <- validate_product(identity, content, provenance.original_url),
         true <- resolved == provenance.resolved_identity do
      {:ok, content, provenance}
    end
  end

  defp cache_files(path, _identity, _source, exact_cache) do
    case ExactCache.committed_files(exact_cache) do
      {:ok, files} ->
        {:ok, files, false}

      :miss ->
        case File.stat(path) do
          {:ok, _stat} ->
            {:ok,
             %{
               product: path,
               archive: archive_path(path),
               provenance: provenance_path(path),
               product_bytes: nil,
               archive_bytes: nil,
               provenance_bytes: nil
             }, true}

          {:error, :enoent} ->
            :miss

          {:error, _reason} ->
            {:error, {:cache_read_failed, Path.basename(path)}}
        end

      {:error, _reason} ->
        {:error, {:cache_read_failed, Path.basename(path)}}
    end
  end

  defp maybe_migrate_cache(exact_cache, content, files, provenance, true) do
    with {:ok, archive} <- cache_content(files, :archive), do: commit_cache(exact_cache, content, archive, provenance)
  end

  defp maybe_migrate_cache(_exact_cache, _content, files, _provenance, false), do: {:ok, files.product}

  defp cache_content(%{product_bytes: bytes}, :product) when is_binary(bytes), do: {:ok, bytes}
  defp cache_content(%{archive_bytes: bytes}, :archive) when is_binary(bytes), do: {:ok, bytes}
  defp cache_content(files, kind), do: cache_read(Map.fetch!(files, kind))

  defp cache_read(path) do
    case File.read(path) do
      {:ok, bytes} -> {:ok, bytes}
      {:error, _reason} -> {:error, {:cache_read_failed, Path.basename(path)}}
    end
  end

  defp cache_provenance(%{provenance_bytes: bytes}) when is_binary(bytes), do: {:ok, bytes}
  defp cache_provenance(files), do: cache_read(files.provenance)

  defp commit_cache(exact_cache, content, archive, provenance) do
    provenance_json = Jason.encode!(provenance_to_map(provenance), pretty: true)

    case ExactCache.publish(exact_cache, content, archive, provenance_json) do
      {:ok, files} -> {:ok, files.product}
      {:error, _reason} = error -> error
    end
  end

  defp archive_path(path), do: path <> ".archive"
  defp provenance_path(path), do: path <> ".provenance.json"

  defp provenance_to_map(provenance) do
    %{
      "schema_version" => 1,
      "requested_identity" => identity_to_map(provenance.requested_identity),
      "resolved_identity" => identity_to_map(provenance.resolved_identity),
      "publisher" => provenance.publisher,
      "distribution_source" => Atom.to_string(provenance.distribution_source),
      "official_filename" => provenance.official_filename,
      "original_url" => provenance.original_url,
      "final_url" => provenance.final_url,
      "retrieved_at" => provenance.retrieved_at,
      "byte_length" => provenance.byte_length,
      "sha256" => provenance.sha256,
      "etag" => provenance.etag,
      "last_modified" => provenance.last_modified,
      "cache_hit" => provenance.cache_hit,
      "archive_compression" => Atom.to_string(provenance.archive_compression),
      "archive_byte_length" => provenance.archive_byte_length,
      "archive_sha256" => provenance.archive_sha256,
      "attempts" => Enum.map(provenance.attempts, &failure_to_map/1)
    }
  end

  defp provenance_from_map(map) do
    with {:ok, requested} <- identity_from_map(map["requested_identity"]),
         {:ok, resolved} <- identity_from_map(map["resolved_identity"]),
         {:ok, source} <- source_atom(map["distribution_source"]),
         {:ok, compression} <- compression_atom(map["archive_compression"]),
         {:ok, attempts} <- failures_from_maps(map["attempts"] || []) do
      {:ok,
       %Provenance{
         requested_identity: requested,
         resolved_identity: resolved,
         publisher: map["publisher"],
         distribution_source: source,
         official_filename: map["official_filename"],
         original_url: map["original_url"],
         final_url: map["final_url"],
         retrieved_at: map["retrieved_at"],
         byte_length: map["byte_length"],
         sha256: map["sha256"],
         etag: map["etag"],
         last_modified: map["last_modified"],
         cache_hit: map["cache_hit"],
         archive_compression: compression,
         archive_byte_length: map["archive_byte_length"],
         archive_sha256: map["archive_sha256"],
         attempts: attempts
       }}
    end
  rescue
    _error -> {:error, :invalid_provenance}
  end

  defp identity_to_map(identity) do
    %{
      "family" => identity.family,
      "analysis_center" => identity.analysis_center,
      "publisher" => identity.publisher,
      "solution_class" => identity.solution_class,
      "campaign" => identity.campaign,
      "filename_version" => identity.filename_version,
      "date" => Date.to_iso8601(identity.date),
      "issue" => identity.issue,
      "span" => identity.span,
      "sample" => identity.sample,
      "official_filename" => identity.official_filename,
      "format" => identity.format,
      "format_version" => identity.format_version,
      "prediction_horizon_days" => identity.prediction_horizon_days
    }
  end

  defp identity_from_map(map) when is_map(map) do
    with {:ok, date} <- Date.from_iso8601(map["date"]) do
      {:ok,
       %ProductIdentity{
         family: map["family"],
         analysis_center: map["analysis_center"],
         publisher: map["publisher"],
         solution_class: map["solution_class"],
         campaign: map["campaign"],
         filename_version: map["filename_version"],
         date: date,
         issue: map["issue"],
         span: map["span"],
         sample: map["sample"],
         official_filename: map["official_filename"],
         format: map["format"],
         format_version: map["format_version"],
         prediction_horizon_days: map["prediction_horizon_days"]
       }}
    end
  end

  defp identity_from_map(_map), do: {:error, :invalid_identity}

  defp failure_to_map(failure) do
    map = %{
      "source" => Atom.to_string(failure.source),
      "error_type" => Atom.to_string(failure.error_type),
      "message" => failure.message,
      "url" => failure.url,
      "status" => failure.status
    }

    # The entry of the cache states it for an unclassified failure alone, as before.
    if failure.error_type == :unclassified_failure, do: Map.put(map, "detail", failure.detail), else: map
  end

  defp failures_from_maps(maps) when is_list(maps) do
    maps
    |> Enum.reduce_while({:ok, []}, fn map, {:ok, failures} ->
      with {:ok, source} <- source_atom(map["source"]),
           {:ok, error_type} <- failure_atom(map["error_type"]) do
        failure =
          with_outcome(%SourceFailure{
            source: source,
            error_type: error_type,
            message: map["message"],
            url: map["url"],
            status: map["status"],
            detail: map["detail"]
          })

        {:cont, {:ok, [failure | failures]}}
      else
        _ -> {:halt, {:error, :invalid_failure}}
      end
    end)
    |> case do
      {:ok, failures} -> {:ok, Enum.reverse(failures)}
      error -> error
    end
  end

  defp failures_from_maps(_maps), do: {:error, :invalid_failures}

  defp source_failure(source, reason) do
    {type, message, url, status} = failure_fields(reason)

    with_outcome(%SourceFailure{
      source: source,
      error_type: type,
      message: message,
      url: url,
      status: status,
      detail: failure_detail(type, message)
    })
  end

  # The record of a cache entry can state anything in these fields.
  defp with_outcome(%SourceFailure{status: status, detail: detail, url: url} = failure) do
    outcome =
      NIF.data_acquisition_failure_outcome(
        failure_name(failure.error_type),
        Atom.to_string(failure.source),
        if(status in 100..599, do: status),
        if(is_binary(detail), do: detail),
        if(is_binary(url), do: url)
      )

    %{failure | outcome: outcome}
  end

  # The kind of a transport or client failure, and the inspected reason of an
  # unclassified one.
  defp failure_detail(:transport, "transport:" <> kind), do: kind
  defp failure_detail(:http_client_failure, "http_client_failure:" <> kind), do: kind
  defp failure_detail(:unclassified_failure, reason), do: reason
  defp failure_detail(_type, _message), do: nil

  # A response status outside 100-599 is no HTTP status (RFC 9110 section 15):
  # the failure is the transport's, and the value stays in the message.
  defp failure_fields({:http_status, status, url}) when is_integer(status) and status not in 100..599,
    do: {:transport, "transport:http_#{status}", url, nil}

  # The plain downloads of `Sidereon.GNSS.Data` state the bare status.
  defp failure_fields({:http_status, status, url}) when is_integer(status) do
    type = status |> NIF.data_acquisition_failure_from_status(false) |> String.to_existing_atom()
    {type, Atom.to_string(type), url, status}
  end

  defp failure_fields({type, status, url})
       when type in [
              :authentication_required,
              :authentication_failed,
              :authorization_denied,
              :product_not_published,
              :retired_endpoint,
              :redirect_policy_failure
            ] and (is_nil(status) or status in 100..599), do: {type, Atom.to_string(type), url, status}

  defp failure_fields({:transport, kind, url}), do: {:transport, "transport:#{kind}", url, nil}

  defp failure_fields({:http_client_failure, kind, url}),
    do: {:http_client_failure, "http_client_failure:#{kind}", url, nil}

  defp failure_fields({:not_found_on_archive, url}), do: failure_fields({:http_status, 404, url})
  defp failure_fields({:redirect_not_allowed, status, url}), do: failure_fields({:redirect_policy_failure, status, url})
  defp failure_fields({:network, reason}), do: failure_fields({:transport, network_kind(reason), nil})
  defp failure_fields({:decompress, detail}), do: failure_fields({:decompression_failed, detail})
  defp failure_fields({:cache_not_writable, detail}), do: failure_fields({:cache_write_failed, detail})

  defp failure_fields({:malformed_url, url}), do: {:malformed_url, "malformed_url", url, nil}

  defp failure_fields({type, _expected, _got}) when type in [:checksum_mismatch],
    do: {type, Atom.to_string(type), nil, nil}

  defp failure_fields({type, _source, _detail}) when type in [:unsupported_distribution],
    do: {type, Atom.to_string(type), nil, nil}

  defp failure_fields({type, _, _, url}) when type in [:content_length_mismatch],
    do: {type, Atom.to_string(type), url, nil}

  defp failure_fields({type, _, url}) when type in [:invalid_content_type], do: {type, Atom.to_string(type), url, nil}
  defp failure_fields({type, url}) when type in [:error_document], do: {type, Atom.to_string(type), url, nil}

  defp failure_fields({type, _detail})
       when type in [
              :download_size_exceeded,
              :decompression_failed,
              :product_validation_failed,
              :cache_read_failed,
              :cache_write_failed
            ], do: {type, Atom.to_string(type), nil, nil}

  # The catalog has no location for the product at the source.
  defp failure_fields({:unsupported_product, {:catalog_error, %{kind: kind}}})
       when kind in [:unsupported_distribution, :unsupported_distribution_era],
       do: {:unsupported_distribution, "unsupported_distribution", nil, nil}

  # `Sidereon.GNSS.ExactCache` gives these two for an entry that another process fills.
  defp failure_fields(reason) when reason in [:single_flight_timeout, :single_flight_ownership_lost],
    do: {:cache_write_failed, "cache_write_failed", nil, nil}

  defp failure_fields(:offline_cache_miss), do: {:offline_cache_miss, "offline_cache_miss", nil, nil}
  defp failure_fields(reason), do: {:unclassified_failure, inspect(reason), nil, nil}

  defp network_kind(:total_timeout), do: :timeout
  defp network_kind({:ftp, _reason} = reason), do: ftp_transport_kind(reason)
  defp network_kind(reason), do: transport_kind(reason)

  defp source_atom(value) when value in ["direct", "nasa_cddis", "local_file", "in_memory"],
    do: {:ok, String.to_existing_atom(value)}

  defp source_atom(_value), do: {:error, :invalid_source}

  defp compression_atom("gzip"), do: {:ok, :gzip}
  defp compression_atom("none"), do: {:ok, :none}
  defp compression_atom("unix_compress"), do: {:ok, :unix_compress}
  defp compression_atom(_value), do: {:error, :invalid_compression}

  @failure_atoms ~w(authentication_required authentication_failed authorization_denied product_not_published retired_endpoint redirect_policy_failure malformed_url transport http_client_failure http_status invalid_content_type error_document content_length_mismatch download_size_exceeded decompression_failed checksum_mismatch product_validation_failed cache_read_failed cache_write_failed offline_cache_miss unsupported_distribution unclassified_failure)a

  defp failure_atom(value) when is_binary(value) do
    atom = String.to_existing_atom(value)
    if atom in @failure_atoms, do: {:ok, atom}, else: {:error, :invalid_failure}
  rescue
    ArgumentError -> {:error, :invalid_failure}
  end

  defp normalize_sources(sources) when is_list(sources) do
    sources
    |> Enum.reduce_while({:ok, []}, fn source, {:ok, acc} ->
      case normalize_source(source) do
        {:ok, normalized} -> {:cont, {:ok, [normalized | acc]}}
        error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, normalized} -> {:ok, Enum.reverse(normalized)}
      error -> error
    end
  end

  defp normalize_sources(_sources), do: {:error, {:unsupported_distribution, :invalid, "source list is invalid"}}

  defp normalize_source(%Source{type: :direct, path: nil, content: nil, compression: :auto} = source), do: {:ok, source}

  defp normalize_source(%Source{type: :nasa_cddis, path: nil, content: nil, compression: :gzip} = source),
    do: {:ok, source}

  defp normalize_source(%Source{type: :local_file, path: path, content: nil, compression: compression} = source)
       when is_binary(path) and byte_size(path) > 0 and compression in [:auto, :none, :gzip, :unix_compress],
       do: {:ok, source}

  defp normalize_source(%Source{type: :in_memory, path: nil, content: content, compression: compression} = source)
       when is_binary(content) and compression in [:auto, :none, :gzip, :unix_compress], do: {:ok, source}

  defp normalize_source(%Source{type: type}), do: {:error, {:unsupported_distribution, type, "source input is invalid"}}

  defp normalize_source(:direct), do: {:ok, direct()}
  defp normalize_source(:nasa_cddis), do: {:ok, nasa_cddis()}
  defp normalize_source(type), do: {:error, {:unsupported_distribution, type, "unknown source"}}

  defp decode_core_product_identity([
         family,
         analysis_center,
         publisher,
         solution_class,
         campaign,
         filename_version,
         year,
         month,
         day,
         issue,
         span,
         sample,
         official_filename,
         format,
         format_version,
         prediction_horizon_days
       ]) do
    with {filename_version, ""} <- Integer.parse(filename_version),
         {year, ""} <- Integer.parse(year),
         {month, ""} <- Integer.parse(month),
         {day, ""} <- Integer.parse(day),
         {:ok, date} <- Date.new(year, month, day),
         {:ok, prediction_horizon_days} <- decode_optional_integer(prediction_horizon_days) do
      {:ok,
       %ProductIdentity{
         family: family,
         analysis_center: analysis_center,
         publisher: publisher,
         solution_class: solution_class,
         campaign: campaign,
         filename_version: filename_version,
         date: date,
         issue: empty_to_nil(issue),
         span: span,
         sample: sample,
         official_filename: official_filename,
         format: format,
         format_version: empty_to_nil(format_version),
         prediction_horizon_days: prediction_horizon_days
       }}
    else
      _ -> {:error, :invalid_core_product_identity}
    end
  end

  defp decode_core_product_identity(_fields), do: {:error, :invalid_core_product_identity}

  defp decode_optional_integer(""), do: {:ok, nil}

  defp decode_optional_integer(value) do
    case Integer.parse(value) do
      {integer, ""} -> {:ok, integer}
      _ -> {:error, :invalid_core_product_identity}
    end
  end

  defp empty_to_nil(""), do: nil
  defp empty_to_nil(value), do: value

  defp decode_source("direct"), do: {:ok, :direct}
  defp decode_source("nasa_cddis"), do: {:ok, :nasa_cddis}
  defp decode_source("local_file"), do: {:ok, :local_file}
  defp decode_source("in_memory"), do: {:ok, :in_memory}
  defp decode_source(_source), do: {:error, :invalid_core_distribution_source}

  defp decode_compression("gzip"), do: {:ok, :gzip}
  defp decode_compression("none"), do: {:ok, :none}
  defp decode_compression("unix_compress"), do: {:ok, :unix_compress}
  defp decode_compression(_compression), do: {:error, :invalid_core_compression}

  defp identity_fields(identities) do
    identities
    |> Enum.reduce_while({:ok, []}, fn
      %ProductIdentity{date: %Date{} = date} = identity, {:ok, fields} ->
        values = [
          identity.family,
          identity.analysis_center,
          identity.publisher,
          identity.solution_class,
          identity.campaign,
          to_string(identity.filename_version),
          to_string(date.year),
          to_string(date.month),
          to_string(date.day),
          identity.issue || "",
          identity.span,
          identity.sample,
          identity.official_filename,
          identity.format,
          identity.format_version || "",
          if(identity.prediction_horizon_days,
            do: to_string(identity.prediction_horizon_days),
            else: ""
          )
        ]

        case validate_core_identity(identity) do
          :ok ->
            if Enum.all?(values, &is_binary/1) do
              {:cont, {:ok, [values | fields]}}
            else
              {:halt, {:error, {:exact_product_set, "identity fields must use their declared types"}}}
            end

          {:error, _reason} = error ->
            {:halt, error}
        end

      _, _acc ->
        {:halt, {:error, {:exact_product_set, "entries must be ProductIdentity structs"}}}
    end)
    |> case do
      {:ok, fields} -> {:ok, Enum.reverse(fields)}
      error -> error
    end
  end

  defp validate_request_identity(%ProductIdentity{} = identity) do
    with true <- identity.family in ["sp3", "ionex"],
         :ok <- validate_core_identity(identity) do
      :ok
    else
      {:error, _reason} = error -> error
      _ -> {:error, {:unsupported_product, identity.family}}
    end
  rescue
    _error -> {:error, {:product_validation_failed, :requested_identity}}
  end

  defp validate_request_identity(_identity), do: {:error, {:product_validation_failed, :requested_identity}}

  defp validate_core_identity(%ProductIdentity{} = identity) do
    supported_combination = identity.analysis_center <> "/" <> identity.family

    with :ok <- validate_filename(identity.official_filename),
         fields = ExactCache.identity_fields(identity),
         true <- Enum.all?(fields, &is_binary/1),
         :ok <- NIF.data_validate_exact_product_set([fields], [fields]) do
      :ok
    else
      {:error, {:malformed_url, _message}} = error ->
        error

      {:error, {:unknown_center, _code}} = error ->
        error

      {:error, {:unsupported_product, ^supported_combination}} = error ->
        error

      {:error, _reason} ->
        {:error, {:product_validation_failed, :requested_identity}}

      _ ->
        {:error, {:product_validation_failed, :requested_identity}}
    end
  rescue
    _error -> {:error, {:product_validation_failed, :requested_identity}}
  end

  defp validate_filename(filename) when is_binary(filename) and filename not in ["", ".", ".."] do
    if Path.basename(filename) == filename and not String.contains?(filename, ["..", "\0", "/", "\\"]),
      do: :ok,
      else: {:error, {:malformed_url, "invalid official filename"}}
  end

  defp validate_filename(_filename), do: {:error, {:malformed_url, "invalid official filename"}}

  defp sanitize_url(nil), do: nil

  defp sanitize_url(url) when is_binary(url) do
    uri = URI.parse(url)

    if is_binary(uri.host) do
      URI.to_string(%{uri | userinfo: nil, query: nil, fragment: nil})
    else
      "<invalid-url>"
    end
  rescue
    _error -> "<invalid-url>"
  end

  defp enforce_size(bytes, limit) when byte_size(bytes) <= limit, do: :ok
  defp enforce_size(_bytes, limit), do: {:error, {:download_size_exceeded, limit}}

  defp retryable?({:transport, kind, _url}), do: kind != :ftp_perm
  defp retryable?({:http_status, status, _url}), do: DownloadPolicy.retryable_status?(status)
  defp retryable?(_reason), do: false

  defp transport_kind(%Req.TransportError{reason: reason}), do: transport_kind(reason)
  defp transport_kind(:timeout), do: :timeout

  defp transport_kind(reason) when reason in @connection_failures, do: :connection
  defp transport_kind({:tls_alert, _alert}), do: :connection
  defp transport_kind(_reason), do: :other

  defp max_archive_bytes(opts), do: Keyword.get(opts, :max_archive_bytes, @default_max_archive_bytes)
  defp max_product_bytes(opts), do: Keyword.get(opts, :max_product_bytes, @default_max_product_bytes)

  defp validate_size_limits(opts) do
    with :ok <- validate_positive_byte_limit(max_archive_bytes(opts), :max_archive_bytes) do
      validate_positive_byte_limit(max_product_bytes(opts), :max_product_bytes)
    end
  end

  defp validate_positive_byte_limit(value, _option) when is_integer(value) and value > 0, do: :ok
  defp validate_positive_byte_limit(_value, option), do: {:error, {:invalid_option, option}}

  defp validate_cache_lock_timeout(opts) do
    case DownloadPolicy.cache_lock_timeout_ms(opts) do
      value when is_integer(value) and value >= 0 -> :ok
      _ -> {:error, {:cache_write_failed, {:invalid_lock_timeout, :cache_lock_timeout_ms}}}
    end
  end

  defp truthy?(value), do: value in [true, "true", "1", 1]
  defp sha256(bytes), do: :crypto.hash(:sha256, bytes) |> Base.encode16(case: :lower)

  defp core({:ok, value}), do: {:ok, value}
  defp core({:error, reason}), do: {:error, reason}
  defp core(value), do: {:ok, value}
end

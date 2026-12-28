defmodule Sidereon.GNSS.Data do
  @moduledoc """
  Cache-first acquisition for GNSS products and DTED terrain tiles.

  This module performs transport, cache IO, checksum verification, and
  provenance recording. Product names, archive URLs, terrain cache paths, and HGT
  to DTED conversion are delegated to the core NIF, so cache files produced by
  another binding under the same root are verified by the same relative path and
  data-file digest.

  A cache file that is there and cannot be read ends a fetch with
  `{:error, {:cache_read_failed, reason}}`, and one that cannot be written with
  `{:error, {:cache_not_writable, reason}}`. In the exact product cache, which the
  fetches with `:sources` or several candidates use, an entry that cannot be read is
  downloaded again. It is a `:cache_read_failed` with `offline: true` and if the
  download fails. An entry that cannot be written there is a `:cache_write_failed`.

  Numeric modules do not fetch data. Fetch first, then pass the cached file or
  terrain root to the reader or solver.

  ## Quick Start

      {:ok, tile_path} = Sidereon.GNSS.Data.fetch_dted(36.75, -106.25)
      terrain_root = Path.dirname(Path.dirname(tile_path))
      {:ok, terrain} = Sidereon.Terrain.dted(terrain_root)
      {:ok, height_m} = Sidereon.Terrain.height(terrain, -106.25, 36.75)

  ## Bulk Terrain Workflow

      {:ok, report} =
        Sidereon.GNSS.Data.prefetch_dted_bbox({36.0, -107.0, 37.0, -106.0},
          cache_dir: "/tmp/sidereon-terrain"
        )

      {:ok, terrain} = Sidereon.Terrain.dted("/tmp/sidereon-terrain")
      {:ok, _height_m} = Sidereon.Terrain.height(terrain, -106.5, 36.5)

  C and WASM consumers use the pure core derivation and conversion functions
  directly and provide their own transport and cache policy.
  """

  use Sidereon.Validation.OptionKeys

  alias Sidereon.CCSDS.Error
  alias Sidereon.CoreDefaults
  alias Sidereon.Format.OMM
  alias Sidereon.Format.TLE
  alias Sidereon.GNSS.ArchiveCompression
  alias Sidereon.GNSS.ArchiveIngress
  alias Sidereon.GNSS.CachedFile
  alias Sidereon.GNSS.Data.Catalog.CatalogError
  alias Sidereon.GNSS.Distribution
  alias Sidereon.GNSS.Distribution.ProductIdentity
  alias Sidereon.GNSS.Distribution.SourceFailure
  alias Sidereon.GNSS.DownloadPolicy
  alias Sidereon.GNSS.FtpClient
  alias Sidereon.GNSS.OrbitResidualTolerance
  alias Sidereon.GNSS.SP3
  alias Sidereon.NIF
  alias Sidereon.NifCall
  alias Sidereon.SpaceWeather
  alias Sidereon.UtcDateTime
  alias Sidereon.Validation.Numbers
  alias Sidereon.Validation.OptionKeys
  alias Sidereon.Validation.Terms

  require Logger

  @default_max_compressed_bytes 64 * 1024 * 1024
  @default_max_decompressed_bytes 500 * 1024 * 1024
  # The failures that a report states a detail for.
  @detailed_failures ["transport_failure", "http_client_failure", "unclassified_failure"]
  @gp_formats [:tle, :three_line, :two_line, :xml, :kvn, :json, :json_pretty, :csv]
  @merge_option_keys [
    :systems,
    :epoch_interval_s,
    :position_tolerance_m,
    :clock_tolerance_s,
    :min_agree,
    :clock_min_common,
    :combine,
    :precedence_scope,
    :outlier_reject,
    :asserted_frame_label_sets,
    :helmert,
    :verify_continuity,
    :provenance
  ]
  # What the plain downloads read.
  @transfer_keys [
    :cache_dir,
    :offline,
    :sha256,
    :max_compressed_bytes,
    :timeout,
    :timeout_s,
    :total_timeout_s,
    :retries,
    :backoff,
    :backoff_s,
    :http_client
  ]
  @archive_keys [:ftp_client, :max_decompressed_bytes | @transfer_keys]
  # What the exact product cache reads besides.
  @exact_only_keys [
    :earthdata_auth,
    :cache_lock_timeout_ms,
    :max_archive_bytes,
    :max_product_bytes,
    :http_client_exception_diagnostics
  ]
  @exact_keys @archive_keys ++ @exact_only_keys
  @merged_sp3_keys [:sources, :sample, :issue, :catalog_variants, :on_center_error, :common_issue] ++
                     @merge_option_keys ++ @exact_keys
  @gp_selectors [:group, :catalog_number, :international_designator, :name, :special]

  @max_u64 18_446_744_073_709_551_615

  @typedoc """
  Result of `prune_exact_cache/1`. `:bytes_before` and `:bytes_after` count committed
  entries, `:bytes_retired` those retired by this call, `:bytes_removed` what it
  deleted from disk. `:bytes_over_limit` remains because entries were skipped or
  failed, `:bytes_uncommitted` is on disk in entries that are not committed.
  """
  @type prune_report :: %{
          dry_run: boolean(),
          entries_seen: non_neg_integer(),
          bytes_before: non_neg_integer(),
          bytes_after: non_neg_integer(),
          bytes_retired: non_neg_integer(),
          bytes_removed: non_neg_integer(),
          bytes_over_limit: non_neg_integer(),
          bytes_uncommitted: non_neg_integer(),
          items: [
            %{
              relative_path: String.t(),
              source: String.t(),
              bytes: non_neg_integer(),
              committed_at: DateTime.t() | nil,
              reason: :age | :total_size | :abandoned | :other,
              action: :retired | :removed | :skipped_locked | :skipped_in_flight | :skipped_changed | :failed | :other,
              detail: String.t() | nil
            }
          ],
          untouched: [%{relative_path: String.t(), detail: String.t()}]
        }

  @type error_reason ::
          CatalogError.t()
          | :offline_cache_miss
          | {:not_found_on_archive, String.t()}
          | {:http_status, integer(), String.t()}
          | {:gp_response, integer(), String.t(), CatalogError.t()}
          | {:invalid_format, term()}
          | {:invalid_selector, term()}
          | {:invalid_selector, term(), term()}
          | {:unsupported_system, term()}
          | {:redirect_not_allowed, integer(), String.t()}
          | {:network, term()}
          | {:checksum_mismatch, String.t(), String.t()}
          | {:download_size_exceeded, non_neg_integer()}
          | {:decompress, term()}
          | {:cache_not_writable, term()}
          | {:unknown_center, String.t()}
          | {:unsupported_product, term()}
          | {:invalid_coordinate, number(), number()}
          | {:invalid_tile_index, integer(), integer()}
          | {:invalid_tile_id, String.t()}
          | {:incompatible_sources, [String.t()], term()}
          | {:no_products, [AbsentCenter.t()]}
          | {:no_common_issue, [AbsentCenter.t()]}
          | {:invalid_option, atom()}
          | Distribution.error_reason()
          | {:no_coverage, String.t()}
          | {:unknown_product, term()}

  @typedoc "CelesTrak GP wire formats, represented as atoms that compare by value."
  @type celestrak_gp_format :: :tle | :three_line | :two_line | :xml | :kvn | :json | :json_pretty | :csv

  @typedoc "CelesTrak GP query selector and its value; tuples compare by value."
  @type celestrak_gp_query ::
          {:group, String.t()}
          | {:catalog_number, integer()}
          | {:international_designator, String.t()}
          | {:name, String.t()}
          | {:special, :gpz | :gpz_plus | :decaying}

  @typedoc "Source protocol, host and root URL; maps compare by value."
  @type catalog_source :: %{protocol: String.t(), host: String.t(), root_url: String.t()}

  defmodule Product do
    @moduledoc """
    Pure identity for one GNSS archive product.
    """
    @enforce_keys [:center, :product_type, :date, :sample]
    defstruct [
      :center,
      :product_type,
      :date,
      :sample,
      :issue,
      :span,
      :pattern,
      :filename,
      :cache_filename,
      :url,
      :compression
    ]

    @type t :: %__MODULE__{
            center: String.t(),
            product_type: String.t(),
            date: Date.t(),
            sample: String.t(),
            issue: String.t() | nil,
            span: String.t() | nil,
            pattern: String.t() | nil,
            filename: String.t() | nil,
            cache_filename: String.t() | nil,
            url: String.t() | nil,
            compression: String.t() | nil
          }
  end

  defmodule NominalIssue do
    @moduledoc """
    The next catalog issue nominally due, with its exact identity and nominal
    observed/predicted coverage.

    `due_at` and the half-open coverage interval endpoints are UTC datetimes.
    """
    @enforce_keys [:identity, :due_at, :covers]
    defstruct [:identity, :due_at, :covers]

    @type interval :: %{from: DateTime.t(), until: DateTime.t()}
    @type t :: %__MODULE__{
            identity: ProductIdentity.t(),
            due_at: DateTime.t(),
            covers: %{observed: interval() | nil, predicted: interval() | nil}
          }
  end

  defmodule Sp3ContentStartConvention do
    @moduledoc """
    Cataloged relationship between an SP3 filename epoch and its first content
    epoch.

    Add `content_start_offset_s` to the filename epoch to obtain the declared
    content start. The value is derived by the canonical core catalog.
    """

    @enforce_keys [:value, :content_start_offset_s]
    defstruct [:value, :content_start_offset_s]

    @type value :: :filename_epoch | :filename_epoch_minus_one_day
    @type t :: %__MODULE__{value: value(), content_start_offset_s: 0 | -86_400}
  end

  defmodule TerrainFetchReport do
    @moduledoc """
    Result partition for region and tile-list terrain prefetches.
    """
    defstruct fetched: [], cached: [], no_coverage: [], errors: []

    @type t :: %__MODULE__{
            fetched: [String.t()],
            cached: [String.t()],
            no_coverage: [String.t()],
            errors: [{term(), term()}]
          }
  end

  defmodule AbsentCenter do
    @moduledoc """
    SP3 center that did not contribute to a merge.

    `reason` is `"no_candidate"` (the catalog names no candidate for the center
    and date), `"catalog_unavailable"` (the center has no cataloged naming
    convention for the date), or the name of a failure as
    `Sidereon.GNSS.Distribution.describe_failure/1` gives it, such as
    `"product_not_published"`, `"transport_failure"` or `"authentication_failed"`.
    With a failure `filename`, `pattern` and `url` name the candidate it is about.
    `url` is the address of the attempt, or else that of the catalog at the same
    source. It is `nil` if that source does not carry the product, with the reason
    `"unsupported_distribution"`.
    `http_status` is its HTTP status if it has one, and `detail` is that of the
    description, such as `"timeout"` for a transport failure, or `nil`.

    A center that several candidates were tried for states the failure that ended its
    walk, else the first failure, or its oldest candidate if no source failed. A
    failure of the own cache has no reason here: it ends the fetch.

    `source` is the source at which the failure in `reason` happened, `:direct` or
    `:nasa_cddis`. It is `nil` if `reason` is not a failure: for `"no_candidate"`,
    `"catalog_unavailable"`, `"product_not_published"` and `"offline_cache_miss"`.
    `attempts` has every attempt at the center in its order, as a contributor's
    `acquisition.attempts`: for all candidates, and with `:common_issue` for all issues
    asked for. So it says which sources were asked. It is `[]` if none was.
    """
    @enforce_keys [:center, :reason]
    defstruct [:center, :filename, :pattern, :reason, :url, :http_status, :detail, :source, attempts: []]

    @type t :: %__MODULE__{
            center: String.t(),
            filename: String.t() | nil,
            pattern: String.t() | nil,
            reason: String.t(),
            url: String.t() | nil,
            http_status: 100..599 | nil,
            detail: String.t() | nil,
            source: :direct | :nasa_cddis | nil,
            attempts: [SourceFailure.t()]
          }
  end

  defmodule Contributor do
    @moduledoc """
    SP3 center that contributed a product to a merge.
    """
    @enforce_keys [:center, :filename, :date]
    defstruct [:center, :filename, :date, :issue, :pattern, :artifact_identity, :acquisition]

    @type t :: %__MODULE__{}
  end

  defmodule ArtifactIdentity do
    @moduledoc """
    Reproducible, secret-free identity of one exact merge input artifact.
    """
    @enforce_keys [
      :requested_identity,
      :resolved_identity,
      :distribution_source,
      :official_filename,
      :product_sha256,
      :product_byte_length,
      :archive_sha256,
      :archive_byte_length,
      :compression
    ]
    defstruct @enforce_keys

    @type t :: %__MODULE__{}
  end

  defmodule AcquisitionFacts do
    @moduledoc """
    Observations from one acquisition. These fields never affect merge identity.
    """
    @enforce_keys [:retrieved_at, :cache_hit]
    defstruct [
      :retrieved_at,
      :cache_hit,
      :original_url,
      :final_url,
      :etag,
      :last_modified,
      attempts: []
    ]

    @type t :: %__MODULE__{}
  end

  defmodule MergeReport do
    @moduledoc """
    Audit report for merged SP3 acquisition. `requested_centers` preserves the
    normalized caller order and authenticates the exact contributor/absent
    partition when a report is persisted and verified.
    """
    defstruct requested_centers: [],
              contributors: [],
              absent: [],
              source_count: 0,
              single_product: false,
              merged: false,
              merge_report: nil,
              input_identity_schema_version: nil,
              stable_input_identity: nil,
              merge_policy: nil

    @type t :: %__MODULE__{}
  end

  @doc """
  Default GNSS cache root.
  """
  @spec default_cache_dir() :: String.t()
  def default_cache_dir, do: default_cache_dir(:gnss)

  @doc """
  Default cache root for `:gnss` or `:terrain`.
  """
  @spec default_cache_dir(:gnss | :terrain) :: String.t()
  def default_cache_dir(kind) when kind in [:gnss, :terrain] do
    Path.join(user_cache_root(), Atom.to_string(kind))
  end

  @doc """
  Removes committed entries of the exact-product cache by age and total size.

  Options:

    * `:cache_dir` - the cache root of the exact fetch functions, by default
      `default_cache_dir/0`;
    * `:max_age_s` - selects the entries committed at least this long ago;
    * `:max_total_bytes` - then selects the oldest entries until the rest has at
      most this many bytes;
    * `:path_grace_s` - how long the files of a removed entry stay on disk for
      callers that hold only their path, by default one hour;
    * `:dry_run` - makes the same selection and changes nothing, by default `false`.

  Without `:max_age_s` and `:max_total_bytes` the result is `{:error, :no_limit}`.
  A selected entry is retired first: new fetches miss it, and the first prune after
  `:path_grace_s` deletes its files. The age is that of the commit, not of the last
  use. Entries that another process has locked or is fetching are skipped.

  Only `products/v1/<source>/<family>/<key>` below the root is read; other paths
  stay and are listed under `:untouched`.
  """
  @spec prune_exact_cache(keyword()) :: {:ok, prune_report()} | {:error, term()}
  @option_keys [:cache_dir, :max_age_s, :max_total_bytes, :path_grace_s, :dry_run]
  def prune_exact_cache(opts) do
    dry_run = CoreDefaults.option(opts, :dry_run, :cache_prune, :dry_run)
    max_bytes = Keyword.get(opts, :max_total_bytes)

    with {:ok, max_age_s} <- prune_seconds(Keyword.get(opts, :max_age_s), :max_age_s),
         :ok <-
           prune_valid(is_nil(max_bytes) or (is_integer(max_bytes) and max_bytes in 0..@max_u64), :max_total_bytes),
         {:ok, grace_s} <-
           prune_seconds(CoreDefaults.option(opts, :path_grace_s, :cache_prune, :path_grace_s), :path_grace_s),
         :ok <- prune_valid(is_boolean(dry_run), :dry_run),
         {:ok, report} <-
           NIF.data_exact_cache_prune(resolve_cache_dir(opts, :gnss), max_age_s, max_bytes, grace_s, dry_run) do
      {:ok, Map.update!(report, :items, fn items -> Enum.map(items, &prune_item/1) end)}
    end
  end

  defp prune_seconds(nil, _key), do: {:ok, nil}
  defp prune_seconds(value, key), do: age_seconds(value, key)

  defp age_seconds(value, key) do
    case Numbers.finite_float(value, on_error: fn _ -> {:invalid_option, key} end) do
      {:ok, seconds} when seconds < 0.0 -> {:error, {:invalid_option, key}}
      result -> result
    end
  end

  defp prune_valid(true, _key), do: :ok
  defp prune_valid(false, key), do: {:error, {:invalid_option, key}}

  @prune_labels Map.new(
                  [:age, :total_size, :abandoned] ++
                    [:retired, :removed, :skipped_locked, :skipped_in_flight, :skipped_changed, :failed] ++ [:other],
                  &{Atom.to_string(&1), &1}
                )

  defp prune_item(item) do
    {committed_at, item} = Map.pop!(item, :committed_at_unix_us)

    Map.merge(item, %{
      committed_at: committed_at && DateTime.from_unix!(committed_at, :microsecond),
      reason: Map.fetch!(@prune_labels, item.reason),
      action: Map.fetch!(@prune_labels, item.action)
    })
  end

  @doc """
  Supported analysis-center codes.
  """
  @spec centers() :: [String.t()]
  def centers, do: NIF.data_centers()

  @doc """
  Supported GNSS product type codes.
  """
  @spec content_types() :: [String.t()]
  def content_types, do: NIF.data_content_types()

  @doc """
  Archive hosts allowed by the core catalog.
  """
  @spec allowed_hosts() :: [String.t()]
  def allowed_hosts, do: NIF.data_allowed_hosts()

  defmodule CelestrakGpRecord do
    @moduledoc """
    A GP record. `record_index` is one-based; `line_number` is the optional
    one-based source line. `raw` holds the exact source bytes, `object_name`
    holds the optional name and `payload` is `{:tle, record}` or `{:omm, omm}`.
    Values compare structurally.
    """
    alias Sidereon.GNSS.Data.CelestrakTleRecord

    defstruct [
      :record_index,
      :line_number,
      :raw,
      :object_name,
      :payload
    ]

    @type t :: %__MODULE__{
            record_index: pos_integer(),
            line_number: pos_integer() | nil,
            raw: binary(),
            object_name: String.t() | nil,
            payload: {:tle, CelestrakTleRecord.t()} | {:omm, OMM.t()}
          }

    @typedoc """
    Core SGP4 elements. `epoch_jd` is a split Julian date, `bstar` is the
    drag term, and `mean_motion_dot` and `mean_motion_double_dot` are the
    optional TLE derivative fields in rev/day² and rev/day³ using the TLE
    half and one-sixth conventions. `eccentricity` is dimensionless;
    `argument_of_perigee_deg`, `inclination_deg`, `mean_anomaly_deg`, and
    `right_ascension_deg` are angles in degrees. `mean_motion_rev_per_day` is
    revolutions per day. `catalog_number` is the optional decoded identifier,
    and `omm_epoch_days` is the optional OMM-specific epoch value.
    """
    @type element_set :: %{
            epoch_jd: {float(), float()},
            bstar: float(),
            mean_motion_dot: float() | nil,
            mean_motion_double_dot: float() | nil,
            eccentricity: float(),
            argument_of_perigee_deg: float(),
            inclination_deg: float(),
            mean_anomaly_deg: float(),
            mean_motion_rev_per_day: float(),
            right_ascension_deg: float(),
            catalog_number: non_neg_integer() | nil,
            omm_epoch_days: float() | nil
          }
    @typedoc "A native TLE or OMM conversion refusal."
    @type conversion_error :: {:tle, Error.tle()} | {:omm, Error.omm()}

    @doc "Convert the native payload to the core SGP4 element set."
    @spec to_element_set(t()) :: {:ok, element_set()} | {:error, conversion_error()}
    def to_element_set(%__MODULE__{payload: {:tle, tle}}), do: wrap(Sidereon.NIF.tle_to_element_set(tle.elements), :tle)
    def to_element_set(%__MODULE__{payload: {:omm, omm}}), do: wrap(OMM.to_element_set(omm), :omm)

    @doc "Convert the native payload to an OMM."
    @spec to_omm(t()) :: {:ok, OMM.t()} | {:error, conversion_error()}
    def to_omm(%__MODULE__{payload: {:tle, tle}, object_name: name}), do: wrap(OMM.from_tle(tle.elements, name), :tle)
    def to_omm(%__MODULE__{payload: {:omm, omm}}), do: {:ok, omm}

    defp wrap({:error, reason}, kind), do: {:error, {kind, reason}}
    defp wrap(result, _kind), do: result
  end

  defmodule CelestrakTleRecord do
    @moduledoc """
    A parsed TLE. `elements` holds the native fields, `line1` and `line2` hold
    the original source lines, and `checksum_warnings` holds checksum findings.
    Values compare structurally.
    """
    defstruct [
      :elements,
      :line1,
      :line2,
      :checksum_warnings
    ]

    @typedoc """
    Native fixed-column TLE element fields.

    `catalog_number`, `classification`, and `international_designator` retain
    the source identity fields. `epoch_year` and `epoch_day_of_year` hold the
    resolved year and fractional day. `mean_motion_dot` and
    `mean_motion_double_dot` are the TLE derivative fields in rev/day² and
    rev/day³, using the TLE half and one-sixth conventions; the latter's
    `mean_motion_double_dot_text` preserves its source representation. `bstar`
    is the drag term and `bstar_text` preserves its source representation.
    `ephemeris_type`, `elset_number`, and `rev_number` are optional TLE
    bookkeeping fields. `inclination_deg`, `raan_deg`, `arg_perigee_deg`, and
    `mean_anomaly_deg` are angles in degrees. `eccentricity` is dimensionless,
    and `mean_motion` is in revolutions per day.
    """
    @type elements :: %{
            catalog_number: String.t(),
            classification: String.t(),
            international_designator: String.t(),
            epoch_year: integer(),
            epoch_day_of_year: float(),
            mean_motion_dot: float(),
            mean_motion_double_dot: float(),
            mean_motion_double_dot_text: String.t() | nil,
            bstar: float(),
            bstar_text: String.t() | nil,
            ephemeris_type: integer() | nil,
            elset_number: integer() | nil,
            inclination_deg: float(),
            raan_deg: float(),
            eccentricity: float(),
            arg_perigee_deg: float(),
            mean_anomaly_deg: float(),
            mean_motion: float(),
            rev_number: integer() | nil
          }

    @type t :: %__MODULE__{
            elements: elements(),
            line1: binary(),
            line2: binary(),
            checksum_warnings: [TLE.checksum_warning()]
          }
  end

  defmodule CelestrakGpRejectedRecord do
    @moduledoc """
    A rejected GP record. `record_index` and `line_number` locate it, `reason`
    carries the typed refusal, and `raw` contains exact source bytes. Values
    compare structurally.
    """
    defstruct [
      :record_index,
      :line_number,
      :reason,
      :raw
    ]

    @typedoc "A GP framing failure or an SGP4 element-set validation error."
    @type structural_error ::
            :unexpected_content
            | :incomplete_record
            | :invalid_tle_structure
            | {:invalid_element_set, Error.sgp4()}
    @typedoc "A TLE, OMM, or structural reason for rejecting a GP record."
    @type reason ::
            {:tle, Error.tle()}
            | {:omm, Error.omm()}
            | {:structural, structural_error()}
    @type t :: %__MODULE__{
            record_index: pos_integer(),
            line_number: pos_integer() | nil,
            reason: reason(),
            raw: binary()
          }
  end

  defmodule CelestrakGpResponse do
    @moduledoc "Accepted `records` and `rejected` GP records. Values compare structurally."
    alias Sidereon.GNSS.Data.CelestrakGpRecord
    alias Sidereon.GNSS.Data.CelestrakGpRejectedRecord

    defstruct records: [],
              rejected: []

    @type t :: %__MODULE__{
            records: [CelestrakGpRecord.t()],
            rejected: [CelestrakGpRejectedRecord.t()]
          }
  end

  defmodule CelestrakGpFormat do
    @moduledoc "CelesTrak GP formats, represented by atoms that compare by value."
    @type t :: :tle | :three_line | :two_line | :xml | :kvn | :json | :json_pretty | :csv

    @doc "Return the exact GP format wire value."
    @spec as_str(t()) :: String.t() | {:error, {:invalid_format, term()}}
    def as_str(format) when format in [:tle, :three_line, :two_line, :xml, :kvn, :json, :json_pretty, :csv],
      do: Sidereon.NIF.data_celestrak_gp_format_as_str(to_string(format))

    def as_str(format), do: {:error, {:invalid_format, format}}
  end

  defmodule CelestrakGpSpecial do
    @moduledoc "CelesTrak special selectors, represented by atoms that compare by value."
    @type t :: :gpz | :gpz_plus | :decaying

    @doc "Return the exact GP special selector wire value."
    @spec as_str(t()) :: String.t() | {:error, {:invalid_selector, :special, term()}}
    def as_str(special) when special in [:gpz, :gpz_plus, :decaying],
      do: Sidereon.NIF.data_celestrak_gp_special_as_str(to_string(special))

    def as_str(special), do: {:error, {:invalid_selector, :special, special}}
  end

  @doc "Return the CelesTrak GP source scheme, host and endpoint."
  @spec celestrak_gp_source_entry() :: catalog_source()
  def celestrak_gp_source_entry do
    {gp, _} = NIF.data_gp_sources()
    source_entry(gp)
  end

  @doc "Return the NAVCEN source scheme, host and page URL."
  @spec navcen_source_entry() :: catalog_source()
  def navcen_source_entry do
    {_, navcen} = NIF.data_gp_sources()
    source_entry(navcen)
  end

  defp source_entry({protocol, host, root_url}), do: %{protocol: protocol, host: host, root_url: root_url}

  @doc "Return the NAVCEN GPS constellation status URL."
  @spec navcen_constellation_url() :: String.t()
  def navcen_constellation_url, do: NIF.data_navcen_constellation_url()

  @doc "Build a GP URL from a `{selector, value}` pair and a format atom."
  @spec celestrak_gp_url(celestrak_gp_query(), celestrak_gp_format()) :: {:ok, String.t()} | {:error, term()}
  def celestrak_gp_url({selector, value}, format) when is_atom(selector) and is_atom(format) do
    cond do
      selector not in @gp_selectors -> {:error, {:invalid_selector, selector, value}}
      format not in @gp_formats -> {:error, {:invalid_format, format}}
      not (is_binary(value) or is_atom(value) or is_integer(value)) -> {:error, {:invalid_selector, selector, value}}
      true -> NIF.data_celestrak_gp_url(to_string(selector), to_string(value), to_string(format)) |> gp_catalog_result()
    end
  end

  def celestrak_gp_url({_selector, _value}, format) when not is_atom(format), do: {:error, {:invalid_format, format}}
  def celestrak_gp_url({selector, value}, _format), do: {:error, {:invalid_selector, selector, value}}
  def celestrak_gp_url(query, _format), do: {:error, {:invalid_selector, query}}

  @doc "Return the CelesTrak group for a GNSS system."
  def celestrak_group(system) do
    case gp_constellation(system, :json) do
      {:ok, group, _url} -> group
      error -> error
    end
  end

  @doc "Build the GP constellation URL for a GNSS system and format."
  def celestrak_constellation_url(system, format) do
    if format in @gp_formats do
      case gp_constellation(system, format) do
        {:ok, _group, url} -> {:ok, url}
        error -> error
      end
    else
      {:error, {:invalid_format, format}}
    end
  end

  defp gp_constellation(system, format) when is_atom(system) or is_binary(system) do
    case NIF.data_celestrak_constellation(to_string(system), to_string(format)) do
      {:error, "unsupported_system"} -> {:error, {:unsupported_system, system}}
      result -> gp_catalog_result(result)
    end
  end

  defp gp_constellation(system, _format), do: {:error, {:unsupported_system, system}}

  @doc "Parse a CelesTrak GP response, preserving accepted and rejected source bytes."
  @spec parse_celestrak_gp_response(binary(), celestrak_gp_format()) ::
          {:ok, CelestrakGpResponse.t()} | {:error, term()}
  def parse_celestrak_gp_response(bytes, format) when is_binary(bytes) and is_atom(format) do
    if format in @gp_formats do
      case NIF.data_parse_celestrak_gp_response(bytes, to_string(format)) do
        {:ok, records, rejected} ->
          records =
            Enum.map(records, fn {index, line, raw, name, payload} ->
              payload =
                case payload do
                  {"tle", elements, line1, line2, warnings} ->
                    {:tle,
                     %CelestrakTleRecord{elements: elements, line1: line1, line2: line2, checksum_warnings: warnings}}

                  {"omm", fields} ->
                    {:omm, OMM.from_native_fields(fields)}
                end

              %CelestrakGpRecord{record_index: index, line_number: line, raw: raw, object_name: name, payload: payload}
            end)

          rejected =
            Enum.map(rejected, fn {index, line, reason, raw} ->
              %CelestrakGpRejectedRecord{record_index: index, line_number: line, reason: gp_rejection(reason), raw: raw}
            end)

          {:ok, %CelestrakGpResponse{records: records, rejected: rejected}}

        error ->
          gp_catalog_result(error)
      end
    else
      {:error, {:invalid_format, format}}
    end
  end

  def parse_celestrak_gp_response(_bytes, format) when not is_atom(format), do: {:error, {:invalid_format, format}}
  def parse_celestrak_gp_response(bytes, _format), do: {:error, {:invalid_input, {:not_a_binary, bytes}}}

  defp gp_catalog_result({:error, {:unsupported_product, {:catalog_error, details}}}) do
    {:error, %CatalogError{kind: details.kind, fields: Map.drop(details, [:kind, :message]), message: details.message}}
  end

  defp gp_catalog_result(result), do: result

  defp gp_rejection({"tle", detail}), do: {:tle, detail}
  defp gp_rejection({"omm", detail}), do: {:omm, detail}
  defp gp_rejection({"structural", {"unexpected_content", _}}), do: {:structural, :unexpected_content}
  defp gp_rejection({"structural", {"incomplete_record", _}}), do: {:structural, :incomplete_record}
  defp gp_rejection({"structural", {"invalid_tle_structure", _}}), do: {:structural, :invalid_tle_structure}
  defp gp_rejection({"structural", {"invalid_element_set", error}}), do: {:structural, {:invalid_element_set, error}}

  @doc """
  Fetch, classify and cache a CelesTrak GP response.

  The format defaults to `:json`. Pass options as the second argument, with an
  optional `:format`, or pass the format followed by options. When CelesTrak
  reports an unchanged download, the error fields include `:cache_path` if a
  verified cached copy is available.
  """
  @spec fetch_celestrak_gp(celestrak_gp_query()) :: {:ok, CelestrakGpResponse.t()} | {:error, term()}
  @spec fetch_celestrak_gp(celestrak_gp_query(), celestrak_gp_format() | keyword()) ::
          {:ok, CelestrakGpResponse.t()} | {:error, term()}
  @spec fetch_celestrak_gp(celestrak_gp_query(), celestrak_gp_format(), keyword()) ::
          {:ok, CelestrakGpResponse.t()} | {:error, term()}
  @option_keys [:max_age_s | @transfer_keys]
  def fetch_celestrak_gp(query, format \\ :json, opts \\ [])

  def fetch_celestrak_gp(query, opts, []) when is_list(opts) do
    {format, opts} = Keyword.pop(opts, :format)
    fetch_celestrak_gp(query, format || :json, opts)
  end

  def fetch_celestrak_gp(query, format, opts) do
    with {:ok, url} <- celestrak_gp_url(query, format) do
      fetch_gp_url(url, format, opts)
    end
  end

  @doc """
  Fetch and parse the GP feed for a GNSS system.

  The format defaults to `:json`. Pass options as the second argument, with an
  optional `:format`, or pass the format followed by options.
  """
  @spec fetch_constellation(atom() | String.t()) :: {:ok, CelestrakGpResponse.t()} | {:error, term()}
  @spec fetch_constellation(atom() | String.t(), celestrak_gp_format() | keyword()) ::
          {:ok, CelestrakGpResponse.t()} | {:error, term()}
  @spec fetch_constellation(atom() | String.t(), celestrak_gp_format(), keyword()) ::
          {:ok, CelestrakGpResponse.t()} | {:error, term()}
  @option_keys [:max_age_s | @transfer_keys]
  def fetch_constellation(system, format \\ :json, opts \\ [])

  def fetch_constellation(system, opts, []) when is_list(opts) do
    {format, opts} = Keyword.pop(opts, :format)
    fetch_constellation(system, format || :json, opts)
  end

  def fetch_constellation(system, format, opts) do
    with {:ok, url} <- celestrak_constellation_url(system, format) do
      fetch_gp_url(url, format, opts)
    end
  end

  @doc "Fetch and cache the NAVCEN GPS constellation-status page as bytes."
  @spec fetch_navcen_constellation_status(keyword()) :: {:ok, binary()} | {:error, term()}
  @option_keys [:max_age_s | @transfer_keys]
  def fetch_navcen_constellation_status(opts \\ []) do
    fetch_cached_url(navcen_constellation_url(), opts, fn bytes -> {:ok, bytes} end, false)
  end

  defp fetch_gp_url(url, format, opts) do
    fetch_cached_url(url, opts, &parse_celestrak_gp_response(&1, format), true)
  end

  defp fetch_cached_url(url, opts, parse, gp?) do
    protocol = if gp?, do: celestrak_gp_source_entry().protocol, else: navcen_source_entry().protocol

    path =
      if gp? do
        Path.join([resolve_cache_dir(opts, :gnss), "celestrak-gp", sha256(url)])
      else
        Path.join([resolve_cache_dir(opts, :gnss), "navcen", "constellation.html"])
      end

    default_max_age = if gp?, do: 7200, else: 86_400

    case classify_space_weather(path, default_max_age, opts) do
      {:hit, bytes} ->
        parse.(bytes)

      {:error, reason} ->
        {:error, reason}

      cache_state ->
        if truthy?(Keyword.get(opts, :offline)) do
          {:error, :offline_cache_miss}
        else
          verified_path = if cache_state == {:stale, :expired}, do: path

          with :ok <- check_host(url, protocol),
               {:ok, bytes} <- fetch_catalog_response(url, opts, parse, gp?, 0, 1, verified_path),
               {:ok, parsed} <- attach_gp_cache_path(parse.(bytes), verified_path),
               :ok <- verify_sha256(bytes, Keyword.get(opts, :sha256)),
               :ok <-
                 commit_file(path, bytes, %{
                   source_url: url,
                   protocol: protocol,
                   compression: "none",
                   sha256_data: sha256(bytes),
                   size_data: byte_size(bytes),
                   sha256_downloaded: sha256(bytes),
                   size_downloaded: byte_size(bytes),
                   fetched_at: DateTime.utc_now() |> DateTime.to_iso8601(),
                   fetcher: "Sidereon.GNSS.Data"
                 }) do
            {:ok, parsed}
          end
        end
    end
  end

  defp attach_gp_cache_path({:error, %CatalogError{kind: :celestrak_gp_not_modified} = error}, path)
       when is_binary(path) do
    {:error, %{error | fields: Map.put(error.fields, :cache_path, path)}}
  end

  defp attach_gp_cache_path(result, _path), do: result

  defp fetch_catalog_response(url, opts, parse, gp?, redirects, attempt, verified_path) do
    with {:ok, attempts} <- DownloadPolicy.attempts(opts),
         {:ok, opts} <- DownloadPolicy.begin(opts),
         do: fetch_catalog_response(url, opts, parse, gp?, redirects, attempt, attempts, verified_path)
  end

  defp fetch_catalog_response(url, opts, parse, gp?, redirects, attempt, attempts, verified_path) do
    response =
      try do
        case Keyword.get(opts, :http_client) do
          fun when is_function(fun, 2) -> url |> fun.(DownloadPolicy.public(opts)) |> normalize_http_response(url)
          nil -> req_download(url, opts)
        end
      rescue
        error -> {:error, {:network, Exception.message(error)}}
      catch
        kind, reason -> {:error, {:network, {kind, reason}}}
      end

    case in_time(response, opts) do
      {:ok, status, _headers, body} when status in 200..299 ->
        if byte_size(body) > max_compressed_bytes(opts),
          do: {:error, {:download_size_exceeded, max_compressed_bytes(opts)}},
          else: {:ok, body}

      {:ok, status, headers, body} ->
        classification = if gp?, do: parse.(body), else: :not_gp

        case classification do
          {:error, %CatalogError{kind: kind} = error}
          when kind in [
                 :celestrak_gp_data_not_found,
                 :celestrak_gp_not_modified
               ] ->
            {:error, error} = attach_gp_cache_path({:error, error}, verified_path)

            {:error, {:gp_response, status, url, error}}

          _ when gp? and status in 300..399 ->
            {:error, {:http_status, status, url}}

          _ when not gp? and status == 404 ->
            {:error, {:not_found_on_archive, url}}

          _ when status in 300..399 ->
            with {:ok, target} <- redirect_url(url, status, headers, redirects),
                 {:ok, target} <- in_time({:ok, target}, opts) do
              fetch_catalog_response(target, opts, parse, gp?, redirects + 1, attempt, attempts, verified_path)
            end

          _ ->
            if attempt < attempts and DownloadPolicy.retryable_status?(status) do
              with :ok <- wait(opts, attempt),
                   do: fetch_catalog_response(url, opts, parse, gp?, redirects, attempt + 1, attempts, verified_path)
            else
              {:error, {:http_status, status, url}}
            end
        end

      {:error, {:network, reason}} = error ->
        if attempt < attempts and reason != :total_timeout do
          with :ok <- wait(opts, attempt),
               do: fetch_catalog_response(url, opts, parse, gp?, redirects, attempt + 1, attempts, verified_path)
        else
          error
        end

      error ->
        error
    end
  end

  @doc "Resolve an exact GNSS product identity independently from its distributor."
  defdelegate identity(product), to: Distribution

  @doc "Build an exact GNSS request with an ordered caller-controlled source list."
  defdelegate request(product, sources), to: Distribution

  @doc "Build the official NASA CDDIS URL for an exact SP3 or IONEX identity."
  defdelegate cddis_url(identity), to: Distribution

  @doc "Require available identities to be exactly the declared product set."
  defdelegate validate_exact_product_set(expected, available), to: Distribution

  @doc "Acquire an exact GNSS product and return its path plus public provenance."
  defdelegate acquire(request, opts \\ []), to: Distribution

  @doc "Return the solution class for a specific center/product family."
  @spec product_solution_class(term(), term()) :: {:ok, String.t()} | {:error, error_reason()}
  def product_solution_class(center, product_type) do
    core(NIF.data_product_solution_class(normalize_code(center), normalize_code(product_type)))
  end

  @doc """
  Return the cataloged first-content convention for one exact SP3 issue.

  Centers with issue times, the ultra-rapid ones and `wum_nrt`, require an official
  `HHMM` issue. Product lines without issue times require `nil`. The result
  comes directly from the core catalog, including historical publication transitions.
  """
  @spec sp3_content_start_convention(
          term(),
          Date.t() | NaiveDateTime.t() | tuple(),
          term() | nil
        ) :: {:ok, Sp3ContentStartConvention.t()} | {:error, error_reason()}
  def sp3_content_start_convention(center, date, issue \\ nil) do
    with {:ok, date} <- normalize_date(date),
         issue = if(!is_nil(issue), do: to_string(issue)),
         {:ok, {value, offset_s}} <-
           core(
             NIF.data_sp3_content_start_convention(
               normalize_code(center),
               date.year,
               date.month,
               date.day,
               issue
             )
           ) do
      decode_sp3_content_start_convention(value, offset_s)
    end
  end

  @doc "Return the catalog's compatibility sampling default without a product date."
  @spec default_sample(term(), term()) :: {:ok, String.t()} | {:error, error_reason()}
  def default_sample(center, product_type) do
    core(NIF.data_default_sample(normalize_code(center), normalize_code(product_type)))
  end

  @doc "Return the catalog sampling default for an exact product date."
  @spec default_sample_for_date(term(), term(), Date.t() | NaiveDateTime.t() | tuple()) ::
          {:ok, String.t()} | {:error, error_reason()}
  def default_sample_for_date(center, product_type, date) do
    with {:ok, date} <- normalize_date(date) do
      core(
        NIF.data_default_sample_for_date(
          normalize_code(center),
          normalize_code(product_type),
          date.year,
          date.month,
          date.day
        )
      )
    end
  end

  @doc """
  Return officially cataloged sampling tokens for one product date and issue.

  The result is product-, date-, and issue-aware. For an issue-based product
  line, omitting `issue` queries the `0000` issue; product construction still
  requires an explicit issue. Unsupported centers, products, eras, and issue
  values return `{:error, {:unsupported_product, reason}}`.
  """
  @spec supported_samples(
          term(),
          term(),
          Date.t() | NaiveDateTime.t() | tuple(),
          term() | nil
        ) :: {:ok, [String.t()]} | {:error, error_reason()}
  def supported_samples(center, product_type, date, issue \\ nil) do
    with {:ok, date} <- normalize_date(date) do
      issue = if(!is_nil(issue), do: to_string(issue))

      core(
        NIF.data_supported_samples(
          normalize_code(center),
          normalize_code(product_type),
          date.year,
          date.month,
          date.day,
          issue
        )
      )
    end
  end

  @doc """
  GPS week number for a date.
  """
  @spec gps_week(Date.t() | NaiveDateTime.t() | tuple()) :: {:ok, non_neg_integer()} | {:error, error_reason()}
  def gps_week(date) do
    with {:ok, date} <- normalize_date(date) do
      core(NIF.data_gps_week(date.year, date.month, date.day))
    end
  end

  @doc """
  Day-of-year for a date.
  """
  @spec day_of_year(Date.t() | NaiveDateTime.t() | tuple()) :: {:ok, non_neg_integer()} | {:error, error_reason()}
  def day_of_year(date) do
    with {:ok, date} <- normalize_date(date) do
      core(NIF.data_day_of_year(date.year, date.month, date.day))
    end
  end

  @doc """
  Build a product specification for any supported center/product/date.
  """
  @spec product(term(), term(), Date.t() | NaiveDateTime.t() | tuple(), keyword()) ::
          {:ok, Product.t()} | {:error, error_reason()}
  @option_keys [:issue, :sample]
  def product(center, product_type, date, opts \\ []) do
    center = normalize_code(center)
    product_type = normalize_code(product_type)

    with {:ok, date} <- normalize_date(date),
         issue = Keyword.get(opts, :issue),
         issue = if(!is_nil(issue), do: to_string(issue)),
         {:ok, sample} <- product_sample(center, product_type, date, issue, opts),
         product = %Product{center: center, product_type: product_type, date: date, sample: sample, issue: issue},
         {:ok, _filename} <- canonical_filename(product) do
      {:ok, product}
    end
  end

  @doc """
  Build an SP3 product.
  """
  def mgex_sp3(center, date, opts \\ []), do: product(center, :sp3, date, opts)

  @doc """
  Build a RINEX clock product.
  """
  def mgex_clk(center, date, opts \\ []), do: product(center, :clk, date, opts)

  @doc """
  Build a merged broadcast-navigation product.
  """
  def mgex_nav(center, date, opts \\ []), do: product(center, :nav, date, opts)

  @doc """
  Build an IONEX product.
  """
  def mgex_ionex(center, date, opts \\ []), do: product(center, :ionex, date, opts)

  @doc """
  Build the rapid IONEX product for a date.
  """
  def rapid_ionex(date, opts \\ []), do: product(:cod_rap, :ionex, date, opts)

  @doc """
  Build a predicted IONEX product.
  """
  def predicted_ionex(center, date, opts \\ []) do
    center = normalize_code(center)

    with {:ok, date} <- normalize_date(date),
         {:ok, offset} <- core(NIF.data_predicted_day_offset(center)) do
      product(center, :ionex, Date.add(date, offset), opts)
    end
  end

  @doc """
  Ordered cross-line candidates for one predicted IONEX map date.

  CODE publishes two predicted lines for every map date, both archived under
  `CODE/IONO/PRD/`: the one-day line `COD0OPSP0D_*` (`cod_prd1`) and the
  two-day line `COD0OPSP1D_*` (`cod_prd2`). The filename date is the map date
  in both lines, but the two-day line is produced a day earlier, so
  `cod_prd2`'s artifact for a map date is routinely published while
  `cod_prd1`'s is still absent whenever CODE runs behind. Candidates are
  ordered `cod_prd1` first, all cover the SAME map date (the walk never
  substitutes a neighboring day's map), and each keeps its own line identity
  so resolved provenance names the line actually served.

  The walk is opt-in: `predicted_ionex/3` and a plain `fetch_ionex/3` keep
  their fail-closed single-line behavior; pass `cross_line: true` to
  `fetch_ionex/3` to acquire through this walk in one call.
  """
  @option_keys [:sample]
  def predicted_ionex_line_candidates(map_date, opts \\ []) do
    sample = Keyword.get(opts, :sample)

    with {:ok, date} <- normalize_date(map_date),
         {:ok, rows} <-
           core(NIF.data_predicted_ionex_line_candidates(date.year, date.month, date.day, sample)) do
      candidates =
        for {center, {year, month, day}, row_sample, issue, filename, url} <- rows do
          {:ok, candidate_date} = Date.new(year, month, day)

          %Product{
            center: center,
            product_type: "ionex",
            date: candidate_date,
            sample: row_sample,
            issue: blank_to_nil(issue),
            filename: filename,
            url: url
          }
        end

      {:ok, candidates}
    end
  end

  @doc """
  Parse the object entries out of an archive listing body.

  Dialect detection is closed: a body that fits none of the recognized
  listing surfaces (Apache/XHTML autoindex, AIUB whole-tree CSV, FTP `LIST`)
  is `{:error, {:unrecognized_archive_listing, reason}}`, never a
  best-effort empty result - a silent empty parse would be indistinguishable
  from "nothing published". `observed_at` is the archive-reported
  modification text, verbatim; archives disagree on format and time zone, so
  it is never reinterpreted.
  """
  def parse_archive_listing(body) when is_binary(body) do
    with {:ok, rows} <- core(NIF.data_parse_archive_listing(body)) do
      {:ok, Enum.map(rows, fn {path, observed_at} -> %{path: path, observed_at: observed_at} end)}
    end
  end

  @doc """
  Newest published issue for a center + product line among listed objects.

  `{:ok, nil}` means the listing was readable but held no object of this
  line - deliberately distinct from an unreachable archive, which
  `publication_status/3` reports as `:unreachable`.
  """
  def newest_published_product(center, product_type, objects) when is_list(objects) do
    center = normalize_code(center)
    product_type = normalize_code(product_type)

    case core(NIF.data_newest_published_product(center, product_type, listing_object_rows(objects))) do
      {:ok, nil} ->
        {:ok, nil}

      {:ok, {year, month, day, issue, filename, observed_at}} ->
        {:ok, date} = Date.new(year, month, day)
        {:ok, %{date: date, issue: issue, filename: filename, observed_at: observed_at}}

      other ->
        other
    end
  end

  @doc """
  Bounded archive listing URLs answering "newest published issue".

  At most two URLs, newest directory first (or one whole-tree listing);
  never a polling loop.
  """
  def publication_listing_urls(center, product_type, around) do
    center = normalize_code(center)
    product_type = normalize_code(product_type)

    with {:ok, date} <- normalize_date(around) do
      core(NIF.data_publication_listing_urls(center, product_type, date.year, date.month, date.day))
    end
  end

  @doc """
  Whole minutes from a published issue's nominal epoch to `now`.

  The "N hours behind nominal" lag number: the newest published issue's
  filename epoch against the caller's clock. The verbatim `observed_at` text
  carries the archive's own modification claim where one exists.
  """
  def published_issue_age_minutes(%{date: %Date{} = date, issue: issue, filename: filename}, now) do
    %DateTime{} = now = normalize_datetime(now)

    core(
      NIF.data_published_issue_age_minutes(
        date.year,
        date.month,
        date.day,
        issue,
        filename,
        now.year,
        now.month,
        now.day,
        now.hour,
        now.minute,
        now.second
      )
    )
  end

  @doc """
  Return the first catalog issue nominally due at or after `now`.

  This is a network-free UTC schedule query. It returns the exact product
  identity plus half-open observed and predicted coverage intervals; it does
  not claim that an archive has published the issue.
  """
  # credo:disable-for-lines:2 Credo.Check.Warning.SpecWithStruct
  @spec next_issue_due(String.t() | atom(), String.t() | atom(), DateTime.t()) ::
          {:ok, %NominalIssue{}} | {:error, term()}
  def next_issue_due(center, content, %DateTime{time_zone: "Etc/UTC"} = now) do
    case NIF.data_next_issue_due(
           normalize_code(center),
           normalize_code(content),
           now.year,
           now.month,
           now.day,
           now.hour,
           now.minute,
           now.second
         ) do
      {:ok, issue} -> decode_nominal_issue(issue)
      {:error, reason} -> {:error, reason}
    end
  rescue
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, :data_next_issue_due)
  end

  def next_issue_due(_center, _content, %DateTime{}), do: {:error, {:invalid_datetime, :utc_required}}

  def next_issue_due(_center, _content, now), do: {:error, {:invalid_datetime, now}}

  @doc """
  Index of the first candidate whose exact archive object is listed.

  Candidates stay in preference order and keep their own identities, so the
  resolved index preserves the line actually served in provenance.
  """
  def resolve_first_published(candidates, objects) when is_list(candidates) and is_list(objects) do
    specs =
      for %Product{} = candidate <- candidates do
        {
          candidate.center,
          candidate.product_type,
          candidate.date.year,
          candidate.date.month,
          candidate.date.day,
          candidate.sample,
          candidate.issue
        }
      end

    core(NIF.data_resolve_first_published(specs, listing_object_rows(objects)))
  end

  @doc """
  One bounded query: the newest published issue for a center + product line,
  and how far behind nominal it runs.

  Fetches at most the bounded listing URLs from `publication_listing_urls/3`
  - never any product bytes - and never loops or polls. Two asymmetric rules
  are deliberate; do not "fix" them:

  - An authoritative HTTP 404/410 on the newer directory WALKS BACK to the
    older one: a 404 is the archive answering "this directory does not
    exist", which is exactly what a late archive looks like. An FTP server may
    answer the same question with an empty listing, which walks back too.
  - A transport failure (or a reachable archive serving an unrecognizable
    listing body) NEVER walks back and returns `{:unreachable, url, reason}`
    immediately: when the newer directory's state is unknown, an answer from
    the older directory is indistinguishable from real lag.

  The built-in fetch follows redirects with the acquisition transport's
  bounded, host-allowlisted policy (AIUB's whole-tree listing URL
  302-redirects to its object store); a 3xx is neither an authoritative 404
  nor a transport failure.

  Returns `{:published, %{date: date, issue: issue, filename: filename,
  observed_at: observed_at, listing_url: url, behind_nominal_minutes: m}}`,
  `{:nothing_published, urls}`, or `{:unreachable, url, reason}`. Options:
  `:now` (UTC `DateTime`, defaults to `DateTime.utc_now/0`), `:timeout`, `:timeout_s`, `:total_timeout_s`, and
  `:listing_fetcher` (a `fun(url, opts)` returning `{:ok, body}`,
  `{:not_posted, status}`, or `{:error, reason}`; tests inject recorded
  bodies here).
  """
  @option_keys [
    :now,
    :listing_fetcher,
    :http_client,
    :ftp_client,
    :timeout,
    :timeout_s,
    :total_timeout_s,
    :max_compressed_bytes
  ]
  def publication_status(center, product_type, opts \\ []) do
    center = normalize_code(center)
    product_type = normalize_code(product_type)
    now = opts |> Keyword.get(:now, DateTime.utc_now()) |> normalize_datetime()

    with {:ok, urls} <- publication_listing_urls(center, product_type, DateTime.to_date(now)) do
      walk_publication_listings(urls, urls, center, product_type, now, opts)
    end
  end

  defp walk_publication_listings([], all_urls, _center, _product_type, _now, _opts), do: {:nothing_published, all_urls}

  defp walk_publication_listings([url | rest], all_urls, center, product_type, now, opts) do
    case fetch_listing_body(url, opts) do
      {:ok, body} ->
        with {:ok, objects} <- parse_archive_listing(body),
             {:ok, newest} <- newest_published_product(center, product_type, objects) do
          case newest do
            nil ->
              walk_publication_listings(rest, all_urls, center, product_type, now, opts)

            newest ->
              {:ok, behind} = published_issue_age_minutes(newest, now)

              {:published, newest |> Map.put(:listing_url, url) |> Map.put(:behind_nominal_minutes, behind)}
          end
        else
          # A reachable archive serving a body this library cannot read
          # cannot answer the publication question.
          {:error, reason} -> {:unreachable, url, reason}
        end

      {:not_posted, _status} ->
        walk_publication_listings(rest, all_urls, center, product_type, now, opts)

      {:error, reason} ->
        {:unreachable, url, reason}
    end
  end

  # The built-in listing fetch goes through the same bounded transport the
  # acquisition path uses: a bounded number of validated redirects on the
  # cataloged host allowlist, streamed byte caps, and the same `:http_client`
  # injection point. Following a redirect does not bend the asymmetric
  # publication-status rules - a 3xx is neither an authoritative 404 (no
  # walk-back change) nor a transport failure; it is the archive saying where
  # the listing is, exactly as it does for product downloads (AIUB's
  # whole-tree CSV 302-redirects to its object store).
  defp fetch_listing_body(url, opts) do
    case Keyword.get(opts, :listing_fetcher) do
      nil ->
        with {:ok, opts} <- DownloadPolicy.begin(opts) do
          url |> download_once(opts) |> in_time(opts)
        end
        |> case do
          {:ok, body} ->
            body = IO.iodata_to_binary(body)

            # FTP servers answer LIST of a missing folder with no lines.
            if ftp_url?(url) and String.trim(body) == "",
              do: {:not_posted, 404},
              else: {:ok, body}

          {:error, {:not_found_on_archive, _url}} ->
            {:not_posted, 404}

          {:error, {:http_status, 410, _url}} ->
            {:not_posted, 410}

          {:error, reason} ->
            {:error, reason}
        end

      fetcher when is_function(fetcher, 2) ->
        fetcher.(url, opts)
    end
  end

  defp listing_object_rows(objects) do
    Enum.map(objects, fn
      %{path: path} = object -> {path, Map.get(object, :observed_at)}
      {path, observed_at} -> {path, observed_at}
    end)
  end

  defp blank_to_nil(""), do: nil
  defp blank_to_nil(value), do: value

  defp normalize_datetime(%DateTime{} = now), do: UtcDateTime.to_utc(now)
  defp normalize_datetime(%NaiveDateTime{} = now), do: DateTime.from_naive!(now, "Etc/UTC")

  @doc """
  Build the OPS SP3 product of a center with several issues a day: the ultra-rapid
  centers and the near-real-time center `wum_nrt`.

  When `:sample` is omitted, the core catalog selects the published cadence for
  the exact issue, including intraday cadence transitions.
  """
  @option_keys [:issue, :sample]
  def ops_ultra_sp3(center, target, opts \\ []) do
    center = normalize_code(center)

    with {:ok, {date, issue}} <- ultra_target(center, target, Keyword.get(opts, :issue)),
         {:ok, sample} <-
           ultra_sp3_default_sample(center, date, issue, Keyword.get(opts, :sample)) do
      product(center, :sp3, date, opts |> Keyword.put(:issue, issue) |> Keyword.put(:sample, sample))
    end
  end

  @doc """
  Canonical archive filename for a product.
  """
  @spec canonical_filename(Product.t()) :: {:ok, String.t()} | {:error, error_reason()}
  def canonical_filename(%Product{filename: filename}) when is_binary(filename), do: {:ok, filename}

  def canonical_filename(%Product{} = product) do
    date = product.date

    core(
      NIF.data_canonical_filename(
        product.center,
        product.product_type,
        date.year,
        date.month,
        date.day,
        product.sample,
        product.issue
      )
    )
  end

  def canonical_filename(center, product_type, date, opts \\ []) do
    with {:ok, product} <- product(center, product_type, date, opts) do
      canonical_filename(product)
    end
  end

  @doc """
  Full archive URL for a product.
  """
  @spec archive_url(Product.t()) :: {:ok, String.t()} | {:error, error_reason()}
  def archive_url(%Product{url: url}) when is_binary(url), do: {:ok, url}

  def archive_url(%Product{} = product) do
    date = product.date

    core(
      NIF.data_archive_url(
        product.center,
        product.product_type,
        date.year,
        date.month,
        date.day,
        product.sample,
        product.issue
      )
    )
  end

  def archive_url(center, product_type, date, opts \\ []) do
    with {:ok, product} <- product(center, product_type, date, opts) do
      archive_url(product)
    end
  end

  @doc """
  Derive the terrain tile index covering a coordinate.
  """
  def terrain_tile_index(lat_deg, lon_deg) when is_number(lat_deg) and is_number(lon_deg) do
    core(NIF.data_terrain_tile_index(lat_deg / 1.0, lon_deg / 1.0))
  end

  @doc """
  Derive a Skadi tile id.
  """
  def skadi_tile_id(lat_index, lon_index) when is_integer(lat_index) and is_integer(lon_index) do
    core(NIF.data_skadi_tile_id(lat_index, lon_index))
  end

  @doc """
  Derive a Skadi latitude band.
  """
  def skadi_band(lat_index) when is_integer(lat_index), do: core(NIF.data_skadi_band(lat_index))

  @doc """
  Derive a Skadi archive URL.
  """
  def skadi_archive_url(lat_index, lon_index) when is_integer(lat_index) and is_integer(lon_index) do
    core(NIF.data_skadi_archive_url(lat_index, lon_index))
  end

  @doc """
  Derive the DTED tile filename.
  """
  def dted_tile_filename(lat_index, lon_index) when is_integer(lat_index) and is_integer(lon_index) do
    core(NIF.data_dted_tile_filename(lat_index, lon_index))
  end

  @doc """
  Derive the DTED ten-degree block directory.
  """
  def dted_block_dir(lat_index, lon_index) when is_integer(lat_index) and is_integer(lon_index) do
    core(NIF.data_dted_block_dir(lat_index, lon_index))
  end

  @doc """
  Derive the DTED cache relative path.
  """
  def dted_cache_relpath(lat_index, lon_index) when is_integer(lat_index) and is_integer(lon_index) do
    core(NIF.data_dted_cache_relpath(lat_index, lon_index))
  end

  @doc """
  Convert a one-degree tile of SRTM heights (`.hgt`, uncompressed) into a DTED Level 2 file.

  `lat_index` and `lon_index` are the whole degrees of the south-west corner, as in
  `terrain_tile_index/2`. Terrain downloads convert their tiles in this way.
  """
  @spec hgt_to_dted(integer(), integer(), binary()) :: {:ok, binary()} | {:error, term()}
  def hgt_to_dted(lat_index, lon_index, hgt) when is_integer(lat_index) and is_integer(lon_index) and is_binary(hgt) do
    core(NIF.data_hgt_to_dted(lat_index, lon_index, hgt))
  end

  @doc """
  Derive a space-weather filename.
  """
  def space_weather_filename(product \\ :sw_all) do
    core(NIF.data_space_weather_filename(normalize_space_weather_product(product)))
  end

  @doc """
  Derive the space-weather archive URL.
  """
  def space_weather_archive_url(product \\ :sw_all) do
    core(NIF.data_space_weather_archive_url(normalize_space_weather_product(product)))
  end

  @doc """
  Derive the space-weather cache relative path.
  """
  def space_weather_cache_relpath(product \\ :sw_all) do
    core(NIF.data_space_weather_cache_relpath(normalize_space_weather_product(product)))
  end

  @typedoc """
  Earth-orientation or leap-second product catalog key:
  `:finals2000a_all`, `:finals2000a_daily`, `:finals_all`, `:eop_20_c04`,
  `:eop_14_c04`, `:iers_leap_seconds_list`, `:iana_leap_seconds_list`,
  `:iers_leap_second_dat`, or `:usno_tai_utc_dat` (or the matching string code).
  """
  @type earth_orientation_product ::
          :finals2000a_all
          | :finals2000a_daily
          | :finals_all
          | :eop_20_c04
          | :eop_14_c04
          | :iers_leap_seconds_list
          | :iana_leap_seconds_list
          | :iers_leap_second_dat
          | :usno_tai_utc_dat
          | String.t()

  @doc """
  Derive the official filename for an Earth-orientation or leap-second product.
  """
  @spec earth_orientation_filename(earth_orientation_product()) :: {:ok, String.t()} | {:error, term()}
  def earth_orientation_filename(product) do
    with {:ok, code} <- encode_earth_orientation_product(product) do
      core(NIF.data_earth_orientation_filename(code))
    end
  end

  @doc """
  Derive the official HTTPS archive URL for an Earth-orientation or leap-second product.
  """
  @spec earth_orientation_archive_url(earth_orientation_product()) :: {:ok, String.t()} | {:error, term()}
  def earth_orientation_archive_url(product) do
    with {:ok, code} <- encode_earth_orientation_product(product) do
      core(NIF.data_earth_orientation_archive_url(code))
    end
  end

  @doc """
  Derive the cache relative path for an Earth-orientation or leap-second product.
  """
  @spec earth_orientation_cache_relpath(earth_orientation_product()) :: {:ok, String.t()} | {:error, term()}
  def earth_orientation_cache_relpath(product) do
    with {:ok, code} <- encode_earth_orientation_product(product) do
      core(NIF.data_earth_orientation_cache_relpath(code))
    end
  end

  defp encode_earth_orientation_product(product) do
    Terms.code_label(product, fn other -> {:invalid_earth_orientation_product, other} end)
  end

  @doc """
  Parse a Skadi tile id.
  """
  def parse_skadi_tile_id(tile_id) when is_binary(tile_id), do: core(NIF.data_parse_skadi_tile_id(tile_id))

  @doc """
  Fetch a GNSS product and return the verified local file path.

  The product comes from its cataloged archive. `:sources`, an SP3 or IONEX
  product's ordered list of `:direct` and `:nasa_cddis`, asks these sources one
  after the other instead: the next one after a source that does not have the
  product, does not carry it, has withdrawn it or cannot be used now. A failed
  check of the bytes, a failed login, a refused redirect and a failed cache write
  end the fetch. With `:sources` the file is kept in the exact product cache of
  `Sidereon.GNSS.Distribution.acquire/2`, below `products/v1`, and the options of
  that function such as `:earthdata_auth` apply.
  """
  @spec fetch(Product.t(), keyword()) :: {:ok, String.t()} | {:error, error_reason()}
  @option_keys [:sources | @exact_keys]
  def fetch(%Product{} = product, opts \\ []) do
    case Keyword.get(opts, :sources) do
      nil ->
        with :ok <- OptionKeys.check(opts, [:sources | @archive_keys], false), do: fetch_from_archive(product, opts)

      _sources ->
        fetch_from_sources(product, opts)
    end
  end

  defp fetch_from_sources(product, opts) do
    case Distribution.acquire_catalog_product(product, exact_size_options(opts)) do
      {:ok, result} -> {:ok, result.path}
      {:error, reason, _attempts} -> {:error, reason}
      {:error, _reason} = error -> error
    end
  end

  defp fetch_from_archive(product, opts) do
    with {:ok, filename} <- canonical_filename(product),
         cache_filename = product.cache_filename || filename,
         {:ok, path} <- safe_cache_path(resolve_cache_dir(opts, :gnss), [cache_filename]),
         {:ok, url} <- archive_url(product),
         {:ok, protocol} <- product_protocol(product.center),
         {:ok, compression} <- product_archive_compression(product) do
      case classify_data_file(path, Keyword.get(opts, :sha256)) do
        {:hit, _path} ->
          {:ok, path}

        {:absent, _} ->
          fetch_on_miss(product, path, url, protocol, compression, opts)

        {:unverified, _} ->
          fetch_on_miss(product, path, url, protocol, compression, opts)

        {:stale, reason} ->
          if truthy?(Keyword.get(opts, :offline)),
            do: {:error, reason},
            else: download_and_cache_gnss(product, path, url, protocol, compression, opts)

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

  @doc """
  Fetch, verify, cache, and parse a space-weather product.
  """
  @spec fetch_space_weather(keyword()) :: {:ok, SpaceWeather.t()} | {:error, error_reason()}
  @option_keys [:product, :max_age_s | @archive_keys]
  def fetch_space_weather(opts \\ []) do
    product = Keyword.get(opts, :product, :sw_all) |> normalize_space_weather_product()

    with {:ok, relpath} <- space_weather_cache_relpath(product),
         {:ok, path} <- safe_terrain_path(resolve_cache_dir(opts, :gnss), relpath),
         {:ok, url} <- space_weather_archive_url(product),
         {protocol, _host, compression, _root_url} <- NIF.data_space_weather_source_entry() do
      case classify_space_weather(path, 86_400, opts) do
        {:hit, bytes} ->
          SpaceWeather.parse(bytes)

        {:absent, _} ->
          fetch_space_weather_on_miss(product, path, url, protocol, compression, opts)

        {:unverified, _} ->
          fetch_space_weather_on_miss(product, path, url, protocol, compression, opts)

        # Only with network access: without it an old table is a hit.
        {:stale, :expired} ->
          download_and_cache_space_weather(product, path, url, protocol, compression, opts)

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

  @doc """
  Fetch the newest available IONEX candidate for a target date.

  `:sources`, an ordered list of `:direct` and `:nasa_cddis`, names the sources
  each candidate is asked from, as in `fetch/2`; without it only the cataloged
  archive is asked. The next candidate is tried when a source does not have the
  product and none gives it, by the rule of the walk in `fetch_merged_sp3/3`. This
  function returns no report, so it logs a warning when it returns a map after a
  failure at a newer candidate.
  """
  @option_keys [:lookback, :cross_line, :sample, :sources | @exact_keys]
  def fetch_ionex(center, target, opts \\ []) do
    center = normalize_code(center)
    lookback = Keyword.get(opts, :lookback, 2)
    cross_line = Keyword.get(opts, :cross_line, false)

    with :ok <- validate_cross_line(center, cross_line),
         {:ok, date} <- normalize_date(target),
         {:ok, dates} <- core(NIF.data_gim_date_candidates(center, date.year, date.month, date.day, lookback)) do
      candidates = ionex_candidate_walk(center, dates, cross_line)
      Distribution.with_login_session(opts, &walk_ionex(candidates, &1, %Distribution.Walk{}, nil))
    end
  end

  defp validate_cross_line(_center, false), do: :ok
  defp validate_cross_line(center, true) when center in ["cod_prd1", "cod_prd2"], do: :ok

  defp validate_cross_line(center, true), do: {:error, {:unsupported_product, {:cross_line, center}}}

  # The dated candidates are file/map dates for the requested line. The
  # cross-line walk enumerates BOTH predicted lines for each map date,
  # preferred line first, before falling back a day - each line keeps its own
  # exact identity, so provenance and the cache never blur which artifact was
  # served, and the map date itself is never substituted by this step.
  defp ionex_candidate_walk(center, dates, false), do: for(date <- dates, do: {center, date})

  defp ionex_candidate_walk(center, dates, true) do
    lines = if center == "cod_prd2", do: ["cod_prd2", "cod_prd1"], else: ["cod_prd1", "cod_prd2"]
    for date <- dates, line <- lines, do: {line, date}
  end

  @doc """
  Fetch SP3 products from several centers and merge the contributors.

  Ultra-rapid centers try only officially cataloged dated variants after an
  archive miss. A second candidate exists only for an explicitly evidenced
  publication overlap. Each successful contributor records the satisfying
  `:pattern` in the report.

  All `Sidereon.GNSS.SP3.merge/2` options are forwarded, including `:combine`,
  `:min_agree`, `:precedence_scope`, and `:outlier_reject`. A single successful
  contributor also passes through `SP3.merge/2`, so filters, target cadence, and
  validation behave consistently; its report has `single_product: true` and
  `merged: true`.

  Merges from column-grid contributors keep records on the SP3 grid, including
  means, medians, and clock-datum adjustments. Higher-precision input records
  can still require the opt-in rounding writer. Agreement metrics use combined
  values before final column quantization.

  ## The walk over the candidates

  A center has several candidates, such as the issues of an ultra-rapid center at or
  before the target. They are asked for from the newest to the oldest:

    * The sources are asked for a candidate in their order. If an archive answers that
      it does not have the candidate and no source gives it, the walk goes on to the
      next candidate, also if another source failed. An older product is then returned,
      and the failure stands in the attempts of the report. The `:outcome` there names
      what each attempt was: `"not_published"` for this answer.
    * A source that failed with its login or was unavailable (timeout, no connection,
      HTTP status 408, 429 or 5xx) is not asked again in the walk of this center,
      neither its archive nor its cache. No entry says so for the later candidates. For
      them the source counts as failed. The walk of another center does not ask the host
      of an unavailable source again either: it takes the product from the cache, or
      else has the failure of that host as its own attempt. It logs in again. A
      failed login is HTTP status 401 or 403 of `:nasa_cddis`, missing or unreadable
      credentials, or a web page from the login host.
    * If no archive answers that it does not have the candidate, the walk ends. This
      includes the failure of an only source and a candidate that no source carries.
      With `:offline` the walk goes on if the cache lacks the candidate.
    * A rejected attempt is a wrong checksum or content, a refused redirect, a final
      refusal of an FTP server, or any other HTTP status except 410. If an earlier
      source answered that it does not have the candidate, or with `:offline` its cache
      lacks it, the walk goes on to the next candidate and asks both sources there.
      Otherwise it ends at once, and this failure is its result.
    * A cache that cannot be read, locked or written, also a damaged entry, ends the
      whole fetch, whatever `:on_center_error` says.
    * Otherwise, if no candidate gives a product, the result is the first failure. The
      product is absent only if no source failed.

  `Sidereon.GNSS.Distribution.describe_failure/1` names the failure in an error.

  ## Options of the fetch

    * `:sources` - ordered list of `:direct` and `:nasa_cddis` from which each
      center's product is asked, by the rule above. The attempts in the report name
      the source they were made at. Without it only the cataloged archive is asked.
      One login at NASA CDDIS serves all centers and candidates of a call; its cookies
      are kept in memory until the call ends.
    * `:on_center_error` - `:stop` (default) ends the fetch with the error of the
      first center whose walk ends with a failure. `:record` lists such a center in
      `:absent` of the report with its reason and goes on with the others. A center
      whose product is not there is listed there with either value. An invalid option,
      center or product, a failure of the own cache, and a failed merge, always end the
      fetch.
    * `:common_issue` - takes the product of every center with separate issues, the
      ultra-rapid ones and `wum_nrt` with its hourly issues, from the same issue: the
      newest one at or before the target that all of these centers (`:all`) or at
      least the stated number of them have. The target is a `NaiveDateTime` and
      `:issue` is not stated. A center without the selected issue is listed in
      `:absent`; centers without separate issues are fetched as usual and do not
      count. The rule above holds for each center over the whole search: a center at
      which one source failed and another does not have the issue is without this issue
      and is asked for the older ones. If it does not have the selected issue, it is
      absent with the failure that ended its walk as the reason, or else with its first
      failure. `:all` leaves out centers whose walk ended with a failure and was
      recorded. Without a common issue the result is the first failure with `:stop`,
      and else `{:error, {:no_common_issue, absent}}` with the same failure or the
      newest absence of each center with separate issues. A center that has every issue
      it was asked for, or was asked for none, is there with `"no_candidate"`.

  An absent center states in `:source` where it failed and in `:attempts` what every
  source answered, see `Sidereon.GNSS.Data.AbsentCenter`. The entries in
  `{:error, {:no_products, absent}}` and `{:error, {:no_common_issue, absent}}` do too.
  """
  @option_keys @merged_sp3_keys
  def fetch_merged_sp3(target, centers, opts \\ [])

  def fetch_merged_sp3(target, centers, opts) when is_list(centers) do
    normalized_centers = Enum.map(centers, &normalize_code/1)

    # The merge and its input identity both run after every fetch, so a policy
    # that they would refuse is refused before any product is fetched.
    with :ok <- validate_centers(normalized_centers),
         :ok <- validate_center_error_policy(Keyword.get(opts, :on_center_error, :stop)),
         {:ok, _sources} <- Distribution.catalog_sources(Keyword.get(opts, :sources)),
         :ok <- SP3.validate_merge(merge_opts(opts)) do
      # One login for all centers and candidates.
      # An archive that was unavailable for one center is not asked for the next one.
      Distribution.with_login_session(opts, &fetch_and_merge_sp3(normalized_centers, target, &1), skip_dead_hosts: true)
    end
  end

  def fetch_merged_sp3(_target, centers, _opts), do: {:error, {:unsupported_product, {:centers, centers}}}

  defp fetch_and_merge_sp3(normalized_centers, target, opts) do
    with {:ok, issue_results} <- fetch_common_issue(normalized_centers, target, opts) do
      normalized_centers
      |> Enum.reduce_while({:ok, [], []}, fn center, {:ok, contributors, absent} ->
        case Map.get_lazy(issue_results, center, fn -> fetch_center_sp3(center, target, opts) end) do
          {:ok, info, sp3} -> {:cont, {:ok, [{:ok, info, sp3} | contributors], absent}}
          {:absent, info} -> {:cont, {:ok, contributors, [info | absent]}}
          {:error, reason} -> {:halt, {:error, reason}}
        end
      end)
      |> case do
        {:ok, [], absent} ->
          {:error, {:no_products, Enum.reverse(absent)}}

        {:ok, contributors, absent} ->
          merge_sp3_contributors(
            Enum.reverse(contributors),
            Enum.reverse(absent),
            normalized_centers,
            opts
          )

        {:error, _reason} = error ->
          error
      end
    end
  end

  @doc """
  Fetch merged SP3 and write it to a file.
  """
  @option_keys [:gzip | @merged_sp3_keys]
  def fetch_merged_sp3_file(target, centers, path, opts \\ []) do
    with {:ok, written, _report} <-
           fetch_merged_sp3_file_with_report(target, centers, path, opts) do
      {:ok, written}
    end
  end

  @doc """
  Fetch and write merged SP3 while returning the complete acquisition report.
  """
  @option_keys [:gzip | @merged_sp3_keys]
  def fetch_merged_sp3_file_with_report(target, centers, path, opts \\ []) do
    {write_opts, opts} = Keyword.split(opts, [:gzip])

    with {:ok, sp3, report} <- fetch_merged_sp3(target, centers, opts),
         {:ok, written} <- write_sp3(sp3, path, write_opts) do
      {:ok, written, report}
    end
  end

  @doc """
  Convert a merged-SP3 report to a secret-free persistence map.

  The map never includes credentials, authorization headers, cache paths, or
  temporary paths. Recomputing `stable_input_identity` requires only the
  contributor artifact identities and `merge_policy` in this map.

  This writes schema version 6, in the record layout the sidereon Python
  package writes and verifies: each contributor's `acquisition_facts` and
  `artifact_identity` carry `schema_version: 1`, and `merge_policy` is policy
  schema 2 with `target_epoch_interval_s`, `nil` systems for no filter, an
  empty precedence list for a combining rule, and the `verify_continuity` and
  `provenance` options. The merge report carries `:dropped_input_epochs`,
  `:omitted_epochs`, `:arc_withheld`, `:clock_omissions`, and `:continuity`
  (with its attestation as `:attested`) and `:provenance`, each `nil` when the
  merge was not asked for it. Attempts and absent centers have the names of
  `Sidereon.GNSS.Distribution.describe_failure/1`, and a `detail` for the three that
  have one. An absent center has its `source` and its `attempts` in the form of a
  contributor's. Every attempt states its `outcome`. Versions before 4.12.0 refuse
  schema 6.
  """
  def merge_report_to_map(%MergeReport{} = report) do
    %{
      schema_version: 6,
      requested_centers: report.requested_centers,
      input_identity_schema_version: report.input_identity_schema_version,
      stable_input_identity: report.stable_input_identity,
      merge_policy: shared_merge_policy(report.merge_policy),
      source_count: report.source_count,
      single_product: report.single_product,
      merged: report.merged,
      contributors: Enum.map(report.contributors, &contributor_to_map/1),
      absent: Enum.map(report.absent, &absent_to_map/1),
      merge_report: merge_result_to_map(report.merge_report)
    }
  end

  @doc """
  Verify a merged-SP3 report or a decoded persistence map.

  This reconstructs no filename and reads no cache directory. It validates the
  complete persisted artifact records and merge policy through the shared Rust
  canonicalizer, then compares both the schema version and stable identity. All
  report and nested record schemas are exact: unknown, duplicated, coercive, or
  internally inconsistent fields fail closed. Records from version 3 on are read
  in the layout the sidereon Python package shares and checked against their
  agreement and policy. Version 6, which this version writes, has the outcome of every
  attempt, which has to be the one of its failure, and the source and the attempts of
  an absent center. Its reason has to follow from the attempts: a failure that ends the
  walk is the last attempt and the reason, otherwise the first failure is the reason.
  Without either, the attempts at the last candidate say it. The attempts do not name
  their candidate and the report does not name the listed sources, so the walk itself
  is not repeated. Version 5 has no outcome, and every rejected attempt ends the walk.
  Version 4 has the failure names of
  `Sidereon.GNSS.Distribution.describe_failure/1` for attempts and absent centers;
  version 3 is read with its own list of names. Version 1 and 2
  maps are read in the layout this binding wrote them in: a version 1 map,
  written before the merge report stated what it did not write, is verified
  without those four fields; a version 2 map carries them and is verified
  without the continuity report, the provenance and the two options that
  request them.
  Maps returned by `merge_report_to_map/1`, including a JSON encode/decode
  round-trip with string keys, are accepted.
  """
  @spec verify_merge_report(MergeReport.t() | map()) :: :ok | {:error, term()}
  def verify_merge_report(%MergeReport{} = report) do
    report
    |> merge_report_to_map()
    |> verify_merge_report()
  end

  def verify_merge_report(report) when is_map(report) do
    do_verify_merge_report(report)
  rescue
    ArithmeticError -> {:error, :invalid_numeric_arithmetic}
  end

  def verify_merge_report(_report), do: {:error, :invalid_merge_report}

  defp do_verify_merge_report(report) do
    fields = [
      :schema_version,
      :requested_centers,
      :input_identity_schema_version,
      :stable_input_identity,
      :merge_policy,
      :source_count,
      :single_product,
      :merged,
      :contributors,
      :absent,
      :merge_report
    ]

    with {:ok, values} <- exact_fields(report, fields, :report),
         {:ok, schema_version} <- persisted_schema_version(values.schema_version),
         true <- is_list(values.contributors) || {:error, {:invalid_field, :contributors}},
         true <- values.contributors != [] || {:error, {:invalid_field, :contributors}},
         {:ok, contributors, policy} <- persisted_layout(values.contributors, values.merge_policy, schema_version),
         {:ok, requested_centers} <- persisted_requested_centers(values.requested_centers),
         {:ok, artifacts, contributor_centers} <- persisted_contributors(contributors, schema_version),
         {:ok, opts, normalized_policy, precedence} <- persisted_merge_policy(policy, schema_version),
         :ok <- validate_persisted_precedence(artifacts, precedence, opts),
         {:ok, recomputed} <- SP3.merge_input_identity(artifacts, opts),
         :ok <- verify_report_identity(values, recomputed, normalized_policy, schema_version),
         :ok <- verify_report_counts(values, artifacts),
         {:ok, absent_centers} <- verify_absent(values.absent, contributor_centers, schema_version),
         :ok <- verify_requested_partition(requested_centers, contributor_centers, absent_centers),
         :ok <-
           verify_merge_result(values.merge_report, %{
             source_count: length(artifacts),
             policy: normalized_policy,
             schema_version: schema_version
           }) do
      :ok
    else
      {:error, _reason} = error -> error
      _other -> {:error, :invalid_merge_report}
    end
  end

  @doc """
  Write an SP3 product atomically.

  Nothing is written when the SP3 writer refuses the product; its refusal is
  returned as `Sidereon.GNSS.SP3.to_iodata/2` documents it.
  """
  @option_keys [:gzip]
  def write_sp3(%SP3{} = sp3, path, opts \\ []) when is_binary(path) do
    with {:ok, text} <- SP3.to_sp3_string(sp3),
         data = if(truthy?(Keyword.get(opts, :gzip)), do: :zlib.gzip(text), else: text),
         :ok <- ensure_dir(Path.dirname(Path.expand(path))),
         {:ok, tmp} <- write_temp(Path.dirname(Path.expand(path)), data),
         :ok <- rename_file(tmp, path) do
      {:ok, path}
    end
  end

  @doc """
  Write an SP3 product atomically with record-field rounding enabled.

  Returns `{:ok, path, report}`. The report contains maximum absolute changes
  in SI units; header fields and epochs retain the strict writer's exact checks.
  Pass `gzip: true` to compress the output.
  """
  @option_keys [:gzip]
  def write_sp3_with_rounding(%SP3{} = sp3, path, opts \\ []) when is_binary(path) do
    with {:ok, text, report} <- SP3.to_sp3_string_with_rounding(sp3),
         data = if(truthy?(Keyword.get(opts, :gzip)), do: :zlib.gzip(text), else: text),
         :ok <- ensure_dir(Path.dirname(Path.expand(path))),
         {:ok, tmp} <- write_temp(Path.dirname(Path.expand(path)), data),
         :ok <- rename_file(tmp, path) do
      {:ok, path, report}
    end
  end

  @doc """
  Write an SP3 product atomically with an explicit accuracy conversion policy.

  The required policy is :conservative. Returns {:ok, path, report}, with separate
  record-value and accuracy standard-deviation deltas. Pass gzip: true to compress
  the output. A writer refusal leaves an existing destination unchanged.
  """
  @spec write_sp3_with_accuracy_rounding(SP3.t(), String.t(), SP3.accuracy_rounding_policy(), keyword()) ::
          {:ok, String.t(), SP3.detailed_rounding_report()} | {:error, term()}
  @option_keys [:gzip]
  def write_sp3_with_accuracy_rounding(%SP3{} = sp3, path, policy, opts \\ []) when is_binary(path) do
    with {:ok, text, report} <- SP3.to_sp3_string_with_accuracy_rounding(sp3, policy),
         data = if(truthy?(Keyword.get(opts, :gzip)), do: :zlib.gzip(text), else: text),
         :ok <- ensure_dir(Path.dirname(Path.expand(path))),
         {:ok, tmp} <- write_temp(Path.dirname(Path.expand(path)), data),
         :ok <- rename_file(tmp, path) do
      {:ok, path, report}
    end
  end

  @doc """
  Fetch the DTED tile covering `lat_deg`, `lon_deg`.
  """
  @option_keys [:strict | @archive_keys]
  def fetch_dted(lat_deg, lon_deg, opts \\ []) when is_number(lat_deg) and is_number(lon_deg) do
    with {:ok, {lat_index, lon_index}} <- terrain_tile_index(lat_deg, lon_deg),
         {:ok, result} <- fetch_dted_tile({lat_index, lon_index}, opts) do
      case result do
        {:cached, path} -> {:ok, path}
        {:fetched, path} -> {:ok, path}
        {:no_coverage, tile_id} -> no_coverage_result(tile_id, opts)
      end
    end
  end

  @doc """
  Prefetch all terrain tiles in an inclusive bounding box.
  """
  @option_keys @archive_keys
  def prefetch_dted_bbox(bbox, opts \\ [])

  def prefetch_dted_bbox({min_lat, min_lon, max_lat, max_lon}, opts) do
    cond do
      not Enum.all?([min_lat, min_lon, max_lat, max_lon], &is_number/1) ->
        {:error, {:invalid_coordinate, min_lat, min_lon}}

      max_lat < min_lat or max_lon < min_lon ->
        {:error, {:invalid_bbox, {min_lat, min_lon, max_lat, max_lon}}}

      true ->
        with {:ok, {lat_min, lon_min}} <- terrain_tile_index(min_lat, min_lon),
             {:ok, {lat_max, lon_max}} <- terrain_tile_index(max_lat, max_lon) do
          tiles = for lat <- lat_min..lat_max, lon <- lon_min..lon_max, do: {lat, lon}
          prefetch_dted_tiles(tiles, opts)
        end
    end
  end

  def prefetch_dted_bbox(_bbox, _opts), do: {:error, {:invalid_bbox, :badarg}}

  @doc """
  Prefetch an explicit list of terrain tile indices or Skadi tile ids.
  """
  @option_keys @archive_keys
  def prefetch_dted_tiles(tiles, opts \\ [])

  def prefetch_dted_tiles(tiles, opts) when is_list(tiles) do
    report =
      Enum.reduce(tiles, %TerrainFetchReport{}, fn tile, report ->
        case normalize_tile(tile) do
          {:ok, {lat_index, lon_index, tile_id}} ->
            case fetch_dted_tile({lat_index, lon_index}, Keyword.put(opts, :strict, false)) do
              {:ok, {:cached, path}} -> %{report | cached: [path | report.cached]}
              {:ok, {:fetched, path}} -> %{report | fetched: [path | report.fetched]}
              {:ok, {:no_coverage, id}} -> %{report | no_coverage: [id | report.no_coverage]}
              {:error, reason} -> %{report | errors: [{tile_id, reason} | report.errors]}
            end

          {:error, reason} ->
            %{report | errors: [{tile, reason} | report.errors]}
        end
      end)

    {:ok,
     %TerrainFetchReport{
       fetched: Enum.reverse(report.fetched),
       cached: Enum.reverse(report.cached),
       no_coverage: Enum.reverse(report.no_coverage),
       errors: Enum.reverse(report.errors)
     }}
  end

  def prefetch_dted_tiles(_tiles, _opts), do: {:error, {:unsupported_product, :tiles_not_list}}

  @doc """
  Populate a terrain cache from a bbox tuple or tile list.
  """
  @option_keys @archive_keys
  def populate_terrain_cache(region, opts \\ [])

  def populate_terrain_cache({_, _, _, _} = bbox, opts), do: prefetch_dted_bbox(bbox, opts)
  def populate_terrain_cache(tiles, opts) when is_list(tiles), do: prefetch_dted_tiles(tiles, opts)
  def populate_terrain_cache(region, _opts), do: {:error, {:unsupported_product, {:region, region}}}

  defp fetch_on_miss(product, path, url, protocol, compression, opts) do
    if truthy?(Keyword.get(opts, :offline)) do
      {:error, :offline_cache_miss}
    else
      download_and_cache_gnss(product, path, url, protocol, compression, opts)
    end
  end

  defp fetch_space_weather_on_miss(product, path, url, protocol, compression, opts) do
    if truthy?(Keyword.get(opts, :offline)) do
      {:error, :offline_cache_miss}
    else
      download_and_cache_space_weather(product, path, url, protocol, compression, opts)
    end
  end

  defp download_and_cache_gnss(product, path, url, protocol, compression, opts) do
    with {:ok, downloaded} <- download(url, protocol, opts),
         {:ok, data} <- decompress_if_needed(downloaded, compression, max_decompressed_bytes(opts)),
         :ok <- verify_sha256(data, Keyword.get(opts, :sha256)),
         provenance = gnss_provenance(product, url, protocol, compression, downloaded, data),
         :ok <- commit_file(path, data, provenance) do
      {:ok, path}
    end
  end

  defp download_and_cache_space_weather(product, path, url, protocol, compression, opts) do
    with {:ok, downloaded} <- download(url, protocol, opts),
         {:ok, data} <- decompress_if_needed(downloaded, compression, max_decompressed_bytes(opts)),
         :ok <- verify_sha256(data, Keyword.get(opts, :sha256)),
         provenance = space_weather_provenance(product, url, protocol, compression, downloaded, data),
         :ok <- commit_file(path, data, provenance) do
      SpaceWeather.parse(data)
    end
  end

  # `failure` is the first failure of the walk so far. The candidates are given to
  # the walk one after the other, so none is built that is not asked for.
  defp walk_ionex([], _opts, _walk, %{reason: reason}), do: {:error, reason}

  defp walk_ionex([], _opts, walk, nil) do
    case Distribution.walk_absence(walk, length(walk.candidates)) do
      nil -> {:error, :offline_cache_miss}
      %{reason: reason} -> {:error, reason}
    end
  end

  defp walk_ionex([{center, {year, month, day}} | rest], opts, walk, failure) do
    sample = Keyword.get(opts, :sample)

    with {:ok, date} <- Date.new(year, month, day),
         {:ok, product} <- product(center, :ionex, date, sample: sample) do
      case Distribution.walk_candidates([product], exact_ionex_opts(opts), walk) do
        {:ok, result, _walk} ->
          if failure, do: warn_older_ionex(result, failure)
          {:ok, result.path}

        {:absent, failure, walk} ->
          walk_ionex(rest, opts, walk, failure)

        {:error, %{reason: reason}, _walk} ->
          {:error, reason}

        {:error, _reason} = error ->
          error
      end
    end
  end

  # There is no report that could state the failure.
  defp warn_older_ionex(result, %{product: product, reason: reason}) do
    failure = Distribution.describe_failure(reason)
    cause = [failure.type, failure.detail && ": #{failure.detail}", failure.url && " at #{failure.url}"]

    Logger.warning([
      "IONEX: returned #{result.provenance.official_filename} after a failure at a newer candidate, ",
      "#{product.center} #{product.date}: ",
      Enum.filter(cause, & &1)
    ])
  end

  defp exact_ionex_opts(opts) do
    opts
    |> Keyword.drop([:lookback, :cross_line, :sample])
    |> exact_size_options()
  end

  defp exact_size_options(opts) do
    opts
    |> rename_option(:max_compressed_bytes, :max_archive_bytes)
    |> rename_option(:max_decompressed_bytes, :max_product_bytes)
    |> rename_option(:backoff, :backoff_s)
  end

  defp rename_option(opts, old, new) do
    case Keyword.pop(opts, old) do
      {nil, opts} -> opts
      {value, opts} -> Keyword.put(opts, new, value)
    end
  end

  defp validate_center_error_policy(policy) when policy in [:stop, :record], do: :ok
  defp validate_center_error_policy(_policy), do: {:error, {:invalid_option, :on_center_error}}

  # The product of every center with issues, all from the issue the core selects.
  # The core names each center and issue to ask for; a repeated question is not
  # asked. Centers without issues are not in the result.
  defp fetch_common_issue(centers, target, opts) do
    case Keyword.get(opts, :common_issue) do
      nil ->
        {:ok, %{}}

      requirement ->
        with {:ok, at_least} <- common_issue_count(requirement),
             %NaiveDateTime{} <- target,
             nil <- Keyword.get(opts, :issue) do
          target = {target.year, target.month, target.day, target.hour, target.minute, target.second}
          search_common_issue(centers, target, at_least, opts, [])
        else
          _ -> {:error, {:invalid_option, :common_issue}}
        end
    end
  end

  defp common_issue_count(:all), do: {:ok, nil}
  defp common_issue_count(count) when is_integer(count) and count in 1..0xFFFFFFFF, do: {:ok, count}
  defp common_issue_count(_requirement), do: :error

  # `asked` holds the center, issue, outcome and result of each question, newest
  # first, and `walks` the walk of each center over the issues it was asked for.
  defp search_common_issue(centers, target, at_least, opts, asked, walks \\ %{}, first_failure \\ nil) do
    outcomes = asked |> Enum.reverse() |> Enum.map(fn {center, issue, outcome, _result} -> {center, issue, outcome} end)

    case NIF.data_common_issue_step(centers, target, at_least, outcomes) do
      {:probe, center, issue} ->
        case fetch_center_issue(center, issue, opts, Map.get(walks, center, %Distribution.Walk{})) do
          {:error, _reason} = error ->
            error

          {outcome, result, walk} ->
            asked = [{center, issue, outcome, result} | asked]
            walks = Map.put(walks, center, walk)
            search_common_issue(centers, target, at_least, opts, asked, walks, first_failure || walk.failure)
        end

      {:selected, issue, _available} ->
        {:ok, Map.new(issue_centers(centers), &{&1, issue_result(asked, walks, &1, issue)})}

      :exhausted ->
        with nil <- first_failure && walk_failure(first_failure, walks, opts) do
          absent = for center <- issue_centers(centers), do: newest_absence(asked, walks, center)
          {:error, {:no_common_issue, absent}}
        end

      {:error, reason} when reason in [:no_issue_centers, :invalid_requirement] ->
        {:error, {:invalid_option, :common_issue}}

      {:error, _reason} = error ->
        core(error)
    end
  end

  # The error that a failure ends the fetch with, or `nil` if it is recorded.
  defp walk_failure(%{product: %{center: center}} = attempt, walks, opts) do
    with {:absent, _info} <- center_failure(center, attempt, walks[center], opts), do: nil
  end

  # The outcome of one question as the core's search names it, its result, and
  # the walk after it.
  defp fetch_center_issue(center, issue, opts, walk) do
    sample = if Keyword.has_key?(opts, :sample), do: opts[:sample] && to_string(opts[:sample])

    with {:ok, candidates} <- build_sp3_candidates(center, [issue], sample, not Keyword.has_key?(opts, :sample)) do
      case walk_center(center, candidates, opts, walk) do
        {:ok, contributor, sp3, walk} ->
          {"available", {:ok, contributor, sp3}, walk}

        {:absent, _failure, walk} ->
          {"absent", {:absent, not_there(center, walk, length(candidates))}, walk}

        {:error, attempt, walk} ->
          with {:absent, _info} = result <- center_failure(center, attempt, walk, opts), do: {"failed", result, walk}

        {:error, _reason} = error ->
          error
      end
    end
  end

  defp issue_centers(centers) do
    Enum.filter(centers, fn center -> match?({:ok, %{issues: [_ | _]}}, center_entry(center)) end)
  end

  # The answer for the selected issue. A center that has it not is absent with its
  # failure, if it had one, and one that does not catalog the issue has no
  # candidate for it.
  defp issue_result(asked, walks, center, issue) do
    answers = for {^center, asked_issue, outcome, result} <- asked, do: {asked_issue, outcome, result}

    case List.keyfind(answers, issue, 0) do
      {_issue, "available", result} -> result
      answer -> {:absent, search_failure(asked, walks, center) || issue_absence(answer, walks, center)}
    end
  end

  defp issue_absence({_issue, _outcome, {:absent, info}}, walks, center), do: searched(info, walks, center)
  defp issue_absence(nil, walks, center), do: searched(nil, walks, center)

  # An absence in the search, with the attempts at the issues asked for later too.
  defp searched(info, walks, center) do
    info = info || %AbsentCenter{center: center, reason: "no_candidate"}
    %{info | attempts: walks |> Map.get(center, %Distribution.Walk{}) |> Distribution.walk_failures()}
  end

  defp newest_absence(asked, walks, center) do
    absences = for {^center, _issue, "absent", {:absent, info}} <- Enum.reverse(asked), do: info

    search_failure(asked, walks, center) || searched(List.first(absences), walks, center)
  end

  # The failure that ended the walk of a center, or else the first one that the walk
  # went past.
  defp search_failure(asked, walks, center) do
    ended = for {^center, _issue, "failed", {:absent, info}} <- asked, do: info

    case {ended, walks} do
      {[info | _], _walks} -> info
      {[], %{^center => %{failure: %{} = failure} = walk}} -> absent_center(center, failure, walk)
      _none -> nil
    end
  end

  defp fetch_center_sp3(center, target, opts) do
    case sp3_candidates(center, target, opts) do
      {:ok, candidates} ->
        case walk_center(center, candidates, opts, %Distribution.Walk{}) do
          {:ok, contributor, sp3, _walk} -> {:ok, contributor, sp3}
          {:absent, nil, walk} -> {:absent, not_there(center, walk, length(candidates))}
          {:absent, failure, walk} -> center_failure(center, failure, walk, opts)
          {:error, attempt, walk} -> center_failure(center, attempt, walk, opts)
          {:error, _reason} = error -> error
        end

      {:error, {:unsupported_product, reason} = error} ->
        if catalog_era_unavailable?(center, target, reason) do
          {:absent, %AbsentCenter{center: center, reason: "catalog_unavailable"}}
        else
          {:error, error}
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  # A center that supports SP3 generally but has no publicly verified catalog
  # convention for this date is a non-contributor to a multi-center request.
  # Keep all other unsupported-product errors terminal: an unsupported family,
  # bad issue, sample, or target remains a caller configuration failure.
  defp catalog_era_unavailable?(center, target, reason) when is_binary(reason) do
    case normalize_date(target) do
      {:ok, date} ->
        reason ==
          "#{center}/sp3 has no cataloged naming convention for #{Date.to_iso8601(date)}"

      {:error, _reason} ->
        false
    end
  end

  defp catalog_era_unavailable?(_center, _target, _reason), do: false

  # The walk of one center over `candidates`, after those that `walk` had before.
  defp walk_center(center, candidates, opts, walk) do
    with {:ok, result, walk} <- Distribution.walk_candidates(candidates, exact_sp3_opts(opts), walk),
         {:ok, bytes} <- CachedFile.read_committed(result.path, result.provenance.sha256) do
      case SP3.parse(bytes) do
        {:ok, sp3} ->
          [%{product: product} | _] = walk.attempts
          {filename, pattern} = contributor_candidate(product, result.provenance)

          {:ok,
           %Contributor{
             center: center,
             filename: filename,
             date: product.date,
             issue: product.issue,
             pattern: pattern,
             artifact_identity: artifact_identity(result.provenance),
             acquisition: acquisition_facts(result.provenance, Distribution.walk_failures(walk))
           }, sp3, walk}

        # The walk goes on after it by the rule for every other rejected content.
        {:error, reason} ->
          walk_center(center, [], opts, Distribution.reject_product(walk, {:product_validation_failed, reason}))
      end
    end
  end

  # A center without a product and without a failure, after `count` candidates.
  defp not_there(center, walk, count) do
    case Distribution.walk_absence(walk, count) do
      nil -> %AbsentCenter{center: center, reason: "no_candidate"}
      attempt -> absent_center(center, attempt, walk)
    end
  end

  # What the failure of one center does to the fetch over several. A refusal of
  # the caller's own options and a failure of the caller's own cache end it with
  # either policy.
  defp center_failure(center, %{reason: reason} = attempt, walk, opts) do
    if Keyword.get(opts, :on_center_error, :stop) == :record and not configuration_error?(reason) and
         not Distribution.own_host_failure?(reason),
       do: {:absent, absent_center(center, attempt, walk)},
       else: {:error, reason}
  end

  # A source that does not carry the product is none.
  defp configuration_error?({:unsupported_product, _detail} = reason),
    do: Distribution.describe_failure(reason).type != "unsupported_distribution"

  defp configuration_error?({type, _detail}), do: type in [:invalid_option, :unknown_center]
  defp configuration_error?({:http_client_failure, :invalid_option, _url}), do: true
  defp configuration_error?(_reason), do: false

  defp exact_sp3_opts(opts) do
    opts
    |> Keyword.drop([
      :systems,
      :epoch_interval_s,
      :position_tolerance_m,
      :clock_tolerance_s,
      :min_agree,
      :clock_min_common,
      :combine,
      :precedence_scope,
      :outlier_reject,
      :asserted_frame_label_sets,
      :helmert,
      :verify_continuity,
      :provenance,
      :sample,
      :issue,
      :catalog_variants,
      :gzip,
      :on_center_error,
      :common_issue
    ])
    |> exact_size_options()
  end

  defp contributor_candidate(%Product{issue: issue} = product, provenance) when is_binary(issue) do
    NIF.data_ultra_sp3_locations(
      product.center,
      product.date.year,
      product.date.month,
      product.date.day,
      issue
    )
    |> core()
    |> case do
      {:ok, rows} ->
        case Enum.find(rows, fn {_pattern, _span, _sample, _filename, url, _compression} ->
               url == provenance.original_url
             end) do
          {pattern, _span, _sample, filename, _url, _compression} -> {filename, pattern}
          nil -> {product.filename || provenance.official_filename, product.pattern || "canonical"}
        end

      {:error, _reason} ->
        {product.filename || provenance.official_filename, product.pattern || "canonical"}
    end
  end

  defp contributor_candidate(product, provenance),
    do: {product.filename || provenance.official_filename, product.pattern || "canonical"}

  defp merge_opts(opts), do: Keyword.take(opts, @merge_option_keys)

  defp merge_sp3_contributors(contributors, absent, requested_centers, opts) do
    sources = Enum.map(contributors, fn {:ok, _info, sp3} -> sp3 end)
    infos = Enum.map(contributors, fn {:ok, info, _sp3} -> info end)

    merge_opts = merge_opts(opts)

    case SP3.merge(sources, merge_opts) do
      {:ok, merged, merge_report} ->
        artifacts = Enum.map(infos, &Map.from_struct(&1.artifact_identity))

        with {:ok, input_identity} <- SP3.merge_input_identity(artifacts, merge_opts) do
          {:ok, merged,
           %MergeReport{
             requested_centers: requested_centers,
             contributors: infos,
             absent: absent,
             source_count: length(infos),
             single_product: length(infos) == 1,
             merged: true,
             merge_report: merge_report,
             input_identity_schema_version: input_identity.schema_version,
             stable_input_identity: input_identity.stable_id,
             merge_policy: input_identity.merge_policy
           }}
        end

      {:error, reason} ->
        {:error, {:incompatible_sources, Enum.map(infos, & &1.center), reason}}
    end
  end

  defp artifact_identity(provenance) do
    %ArtifactIdentity{
      requested_identity: provenance.requested_identity,
      resolved_identity: provenance.resolved_identity,
      distribution_source: provenance.distribution_source,
      official_filename: provenance.official_filename,
      product_sha256: provenance.sha256,
      product_byte_length: provenance.byte_length,
      archive_sha256: provenance.archive_sha256,
      archive_byte_length: provenance.archive_byte_length,
      compression: provenance.archive_compression
    }
  end

  defp acquisition_facts(provenance, attempts) do
    %AcquisitionFacts{
      retrieved_at: provenance.retrieved_at,
      cache_hit: provenance.cache_hit,
      original_url: provenance.original_url,
      final_url: provenance.final_url,
      etag: provenance.etag,
      last_modified: provenance.last_modified,
      attempts: attempts
    }
  end

  defp contributor_to_map(%Contributor{} = contributor) do
    %{
      center: contributor.center,
      filename: contributor.filename,
      date: Date.to_iso8601(contributor.date),
      issue: contributor.issue,
      pattern: contributor.pattern,
      artifact_identity: Map.put(artifact_identity_to_map(contributor.artifact_identity), :schema_version, 1),
      acquisition_facts:
        contributor.acquisition
        |> acquisition_to_map()
        |> Map.update!(:retrieved_at, &shared_timestamp/1)
        |> Map.update!(:attempts, fn attempts -> Enum.map(attempts, &shared_attempt/1) end)
        |> Map.put(:schema_version, 1)
    }
  end

  # An attempt as a shared record states it, with the detail only of a failure
  # that has one.
  defp shared_attempt(attempt) do
    attempt = Map.update!(attempt, :error_type, &Distribution.failure_name/1)
    if attempt.error_type in @detailed_failures, do: attempt, else: Map.delete(attempt, :detail)
  end

  # The retrieval time as a shared record states it: the UTC instant in ISO
  # 8601 with a `+00:00` offset, and microseconds only when there are any.
  # The instant is unchanged; a value that is not a timestamp is kept, for
  # verification to refuse.
  defp shared_timestamp(value) when is_binary(value) do
    case DateTime.from_iso8601(value) do
      {:ok, datetime, _offset} ->
        {microsecond, _precision} = datetime.microsecond
        seconds = datetime |> DateTime.truncate(:second) |> DateTime.to_naive() |> NaiveDateTime.to_iso8601()

        fraction =
          if microsecond == 0,
            do: "",
            else: "." <> String.pad_leading(Integer.to_string(microsecond), 6, "0")

        seconds <> fraction <> "+00:00"

      _error ->
        value
    end
  end

  defp shared_timestamp(value), do: value

  # A shared record states the retrieval time as an ISO 8601 instant with its
  # UTC offset, in the one form that restates it unchanged: whole
  # seconds, a six-digit fraction only when it is not zero, and a `+HH:MM`
  # offset (`+HH:MM:SS` when it has seconds).
  defp shared_timestamp_form(value, field) when is_binary(value) do
    with {:ok, datetime, offset} <- DateTime.from_iso8601(value),
         {microsecond, _precision} = datetime.microsecond,
         local = datetime |> DateTime.to_naive() |> NaiveDateTime.add(offset, :second),
         true <- canonical_timestamp(local, microsecond, offset) == value do
      :ok
    else
      _other -> {:error, {:invalid_field, field}}
    end
  end

  defp shared_timestamp_form(_value, field), do: {:error, {:invalid_field, field}}

  defp canonical_timestamp(local, microsecond, offset) do
    seconds = local |> NaiveDateTime.truncate(:second) |> NaiveDateTime.to_iso8601()
    fraction = if microsecond == 0, do: "", else: "." <> String.pad_leading(Integer.to_string(microsecond), 6, "0")
    sign = if offset < 0, do: "-", else: "+"
    magnitude = abs(offset)
    pad = &String.pad_leading(Integer.to_string(&1), 2, "0")
    hours_minutes = pad.(div(magnitude, 3600)) <> ":" <> pad.(div(rem(magnitude, 3600), 60))
    offset_seconds = if rem(magnitude, 60) == 0, do: "", else: ":" <> pad.(rem(magnitude, 60))
    seconds <> fraction <> sign <> hours_minutes <> offset_seconds
  end

  # The merge policy as a record states it from schema 3, in the layout the
  # Python package shares: policy schema 2, the target interval under
  # `target_epoch_interval_s`, `nil` systems for no filter and an empty
  # precedence list for a combining rule.
  defp shared_merge_policy(policy) do
    %{
      schema_version: 2,
      position_tolerance_m: policy.position_tolerance_m,
      clock_tolerance_s: policy.clock_tolerance_s,
      min_agree: policy.min_agree,
      clock_min_common: policy.clock_min_common,
      combine: policy.combine,
      precedence_scope: policy.precedence_scope,
      outlier_reject: policy.outlier_reject,
      target_epoch_interval_s: policy.epoch_interval_s,
      systems: if(policy.systems != [], do: policy.systems),
      asserted_frame_label_sets: policy.asserted_frame_label_sets,
      helmert: policy.helmert,
      precedence_artifact_sha256: policy.precedence_artifact_sha256 || [],
      verify_continuity: policy.verify_continuity,
      provenance: policy.provenance
    }
  end

  # The contributors and policy of a record from schema 3, in the shared layout, read
  # into the layout schema 1 and 2 records carry, which the rest of the
  # verification reads.
  defp persisted_layout(contributors, policy, schema_version) when schema_version < 3, do: {:ok, contributors, policy}

  defp persisted_layout(contributors, policy, _schema_version) do
    with {:ok, contributors} <- shared_contributors(contributors),
         {:ok, policy} <- shared_policy(policy) do
      {:ok, contributors, policy}
    end
  end

  @shared_artifact_fields [
    :requested_identity,
    :resolved_identity,
    :distribution_source,
    :official_filename,
    :product_sha256,
    :product_byte_length,
    :archive_sha256,
    :archive_byte_length,
    :compression
  ]

  @shared_acquisition_fields [:retrieved_at, :cache_hit, :original_url, :final_url, :etag, :last_modified, :attempts]

  defp shared_contributors(contributors) do
    contributors
    |> Enum.with_index()
    |> Enum.reduce_while({:ok, []}, fn {contributor, index}, {:ok, converted} ->
      fields = [:center, :filename, :date, :issue, :pattern, :artifact_identity, :acquisition_facts]

      result =
        with {:ok, values} <- exact_fields(contributor, fields, {:contributor, index}),
             {:ok, artifact} <-
               record_schema_1(values.artifact_identity, @shared_artifact_fields, {:artifact_identity, index}),
             {:ok, acquisition} <-
               record_schema_1(values.acquisition_facts, @shared_acquisition_fields, {:acquisition_facts, index}),
             :ok <- shared_timestamp_form(acquisition.retrieved_at, {:acquisition_facts, index, :retrieved_at}) do
          {:ok,
           values
           |> Map.delete(:acquisition_facts)
           |> Map.put(:artifact_identity, artifact)
           |> Map.put(:acquisition, acquisition)}
        end

      case result do
        {:ok, value} -> {:cont, {:ok, [value | converted]}}
        {:error, _reason} = error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, converted} -> {:ok, Enum.reverse(converted)}
      {:error, _reason} = error -> error
    end
  end

  defp record_schema_1(record, fields, context) do
    with {:ok, values} <- exact_fields(record, [:schema_version | fields], context),
         :ok <- exact_value(values.schema_version, 1, {context, :schema_version}) do
      {:ok, Map.delete(values, :schema_version)}
    end
  end

  defp shared_policy(policy) do
    fields = [
      :schema_version,
      :position_tolerance_m,
      :clock_tolerance_s,
      :min_agree,
      :clock_min_common,
      :combine,
      :precedence_scope,
      :outlier_reject,
      :target_epoch_interval_s,
      :systems,
      :asserted_frame_label_sets,
      :helmert,
      :precedence_artifact_sha256,
      :verify_continuity,
      :provenance
    ]

    with {:ok, values} <- exact_fields(policy, fields, :merge_policy),
         :ok <- exact_value(values.schema_version, 2, {:merge_policy, :schema_version}),
         {:ok, systems} <- shared_systems(values.systems),
         {:ok, precedence} <- shared_precedence(values.precedence_artifact_sha256, values.combine) do
      {:ok,
       values
       |> Map.drop([:schema_version, :target_epoch_interval_s])
       |> Map.merge(%{
         epoch_interval_s: values.target_epoch_interval_s,
         systems: systems,
         precedence_artifact_sha256: precedence
       })}
    end
  end

  defp shared_systems(nil), do: {:ok, []}
  defp shared_systems([_ | _] = systems), do: {:ok, systems}
  defp shared_systems(_systems), do: {:error, {:invalid_field, {:merge_policy, :systems}}}

  defp shared_precedence(digests, combine) when combine in [:precedence, "precedence"] and is_list(digests),
    do: {:ok, digests}

  defp shared_precedence([], _combine), do: {:ok, nil}

  defp shared_precedence(_digests, _combine),
    do: {:error, {:invalid_field, {:merge_policy, :precedence_artifact_sha256}}}

  defp artifact_identity_to_map(%ArtifactIdentity{} = artifact) do
    artifact
    |> Map.from_struct()
    |> Map.update!(:requested_identity, &product_identity_to_map/1)
    |> Map.update!(:resolved_identity, &product_identity_to_map/1)
  end

  defp product_identity_to_map(identity) do
    identity
    |> Map.from_struct()
    |> Map.update!(:date, &Date.to_iso8601/1)
  end

  defp acquisition_to_map(%AcquisitionFacts{} = acquisition) do
    acquisition
    |> Map.from_struct()
    |> Map.update!(:attempts, fn attempts ->
      Enum.map(attempts, fn attempt -> Map.from_struct(attempt) end)
    end)
  end

  defp absent_to_map(%AbsentCenter{} = absent) do
    absent =
      absent
      |> Map.from_struct()
      |> Map.update!(:attempts, fn attempts -> Enum.map(attempts, &(&1 |> Map.from_struct() |> shared_attempt())) end)

    if absent.reason in @detailed_failures, do: absent, else: Map.delete(absent, :detail)
  end

  defp merge_result_to_map(nil), do: nil

  defp merge_result_to_map(report) when is_map(report) do
    report
    |> Map.delete(:handle)
    |> Map.update(:continuity, nil, &persisted_continuity/1)
    |> Map.update!(:frame_reconciliations, fn reconciliations ->
      Enum.map(reconciliations, fn reconciliation ->
        Map.update!(reconciliation, :epoch_year_span, fn
          nil -> nil
          {first, last} -> [first, last]
          [first, last] -> [first, last]
        end)
      end)
    end)
  end

  defp merge_result_to_map(report), do: report

  # The shared record states the attestation as `attested`.
  defp persisted_continuity(nil), do: nil

  defp persisted_continuity(continuity) do
    continuity
    |> Map.delete(:attested?)
    |> Map.put(:attested, continuity.attested?)
  end

  defp persisted_contributors(contributors, schema_version) do
    contributors
    |> Enum.with_index()
    |> Enum.reduce_while({:ok, [], []}, fn {contributor, index}, {:ok, artifacts, centers} ->
      with {:ok, values} <-
             exact_fields(
               contributor,
               [:center, :filename, :date, :issue, :pattern, :artifact_identity, :acquisition],
               {:contributor, index}
             ),
           :ok <- nonempty_binary(values.center, {:contributor, index, :center}),
           :ok <- nonempty_binary(values.filename, {:contributor, index, :filename}),
           {:ok, date} <- persisted_date(values.date),
           :ok <- optional_binary(values.issue, {:contributor, index, :issue}),
           :ok <- nonempty_binary(values.pattern, {:contributor, index, :pattern}),
           {:ok, artifact} <- persisted_artifact(values.artifact_identity, index),
           {:ok, acquisition} <- persisted_acquisition(values.acquisition, index, schema_version),
           :ok <-
             verify_contributor_metadata(
               %{values | date: date},
               artifact,
               acquisition,
               index
             ) do
        {:cont, {:ok, [artifact | artifacts], [values.center | centers]}}
      else
        {:error, _} = error -> {:halt, error}
        _error -> {:halt, {:error, {:invalid_merge_contributor, index}}}
      end
    end)
    |> case do
      {:ok, artifacts, centers} ->
        artifacts = Enum.reverse(artifacts)
        centers = Enum.reverse(centers)

        if length(centers) == MapSet.size(MapSet.new(centers)),
          do: {:ok, artifacts, centers},
          else: {:error, :duplicate_contributor_center}

      {:error, _reason} = error ->
        error
    end
  end

  defp persisted_requested_centers(centers) when is_list(centers) and centers != [] do
    with true <-
           Enum.all?(centers, &(is_binary(&1) and &1 != "")) ||
             {:error, {:invalid_field, :requested_centers}},
         true <-
           length(centers) == MapSet.size(MapSet.new(centers)) ||
             {:error, :duplicate_requested_center},
         :ok <- validate_centers(centers) do
      {:ok, centers}
    end
  end

  defp persisted_requested_centers(_centers), do: {:error, {:invalid_field, :requested_centers}}

  defp persisted_artifact(artifact, index) when is_map(artifact) do
    fields = [
      :requested_identity,
      :resolved_identity,
      :distribution_source,
      :official_filename,
      :product_sha256,
      :product_byte_length,
      :archive_sha256,
      :archive_byte_length,
      :compression
    ]

    with {:ok, values} <- exact_fields(artifact, fields, {:artifact, index}),
         {:ok, requested} <- persisted_product_identity(values.requested_identity, {:artifact, index, :requested}),
         {:ok, resolved} <- persisted_product_identity(values.resolved_identity, {:artifact, index, :resolved}),
         {:ok, source} <- persisted_source(values.distribution_source),
         :ok <- nonempty_binary(values.official_filename, {:artifact, index, :official_filename}),
         :ok <- valid_digest(values.product_sha256, {:artifact, index, :product_sha256}),
         :ok <- positive_integer(values.product_byte_length, {:artifact, index, :product_byte_length}),
         :ok <- valid_digest(values.archive_sha256, {:artifact, index, :archive_sha256}),
         :ok <- positive_integer(values.archive_byte_length, {:artifact, index, :archive_byte_length}),
         {:ok, compression} <- persisted_compression(values.compression) do
      {:ok,
       %{
         requested_identity: requested,
         resolved_identity: resolved,
         distribution_source: source,
         official_filename: values.official_filename,
         product_sha256: values.product_sha256,
         product_byte_length: values.product_byte_length,
         archive_sha256: values.archive_sha256,
         archive_byte_length: values.archive_byte_length,
         compression: compression
       }}
    end
  end

  defp persisted_artifact(_artifact, index), do: {:error, {:invalid_field, {:artifact, index}}}

  defp persisted_product_identity(identity, context) when is_map(identity) do
    fields = [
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

    with {:ok, values} <- exact_fields(identity, fields, context),
         :ok <- nonempty_binary(values.family, {context, :family}),
         :ok <- nonempty_binary(values.analysis_center, {context, :analysis_center}),
         :ok <- nonempty_binary(values.publisher, {context, :publisher}),
         :ok <- nonempty_binary(values.solution_class, {context, :solution_class}),
         :ok <- nonempty_binary(values.campaign, {context, :campaign}),
         :ok <- nonnegative_integer(values.filename_version, {context, :filename_version}),
         {:ok, date} <- persisted_date(values.date),
         :ok <- optional_binary(values.issue, {context, :issue}),
         :ok <- nonempty_binary(values.span, {context, :span}),
         :ok <- nonempty_binary(values.sample, {context, :sample}),
         :ok <- nonempty_binary(values.official_filename, {context, :official_filename}),
         :ok <- nonempty_binary(values.format, {context, :format}),
         :ok <- optional_binary(values.format_version, {context, :format_version}),
         :ok <- optional_nonnegative_integer(values.prediction_horizon_days, {context, :prediction_horizon_days}) do
      {:ok, struct!(Distribution.ProductIdentity, %{values | date: date})}
    end
  rescue
    _error -> {:error, {:invalid_field, context}}
  end

  defp persisted_product_identity(_identity, context), do: {:error, {:invalid_field, context}}

  defp persisted_acquisition(acquisition, index, schema_version) when is_map(acquisition) do
    fields = [:retrieved_at, :cache_hit, :original_url, :final_url, :etag, :last_modified, :attempts]

    with {:ok, values} <- exact_fields(acquisition, fields, {:acquisition, index}),
         :ok <- valid_timestamp(values.retrieved_at, {:acquisition, index, :retrieved_at}),
         true <- is_boolean(values.cache_hit) || {:error, {:invalid_field, {:acquisition, index, :cache_hit}}},
         :ok <- public_url(values.original_url, {:acquisition, index, :original_url}),
         :ok <- public_url(values.final_url, {:acquisition, index, :final_url}),
         :ok <- optional_binary(values.etag, {:acquisition, index, :etag}),
         :ok <- optional_binary(values.last_modified, {:acquisition, index, :last_modified}),
         true <- is_list(values.attempts) || {:error, {:invalid_field, {:acquisition, index, :attempts}}},
         :ok <- persisted_attempts(values.attempts, index, schema_version) do
      {:ok, values}
    end
  end

  defp persisted_acquisition(_acquisition, index, _schema_version),
    do: {:error, {:invalid_field, {:acquisition, index}}}

  # The acquisition-failure vocabulary of a schema 3 record, one spelling per
  # case. That format is closed; a schema 4 record has the names of the core.
  @schema_3_failure_types ~w(
    authentication_required authentication_failed authorization_denied product_not_published retired_endpoint
    redirect_policy_failure malformed_url transport_failure http_client_failure http_status invalid_content_type
    error_document content_length_mismatch download_size_exceeded checksum_mismatch decompression_failure
    product_validation_failure cache_read_failure cache_write_failure offline_cache_miss unsupported_distribution
    unclassified_failure
  )

  # The spellings schema 1 and 2 records carry besides: this binding's own and
  # its catch-alls, and the Python package's class codes.
  @legacy_failure_types ~w(
    transport decompression_failed product_validation_failed cache_read_failed cache_write_failed acquisition unknown
    acquisition_error all_distributors_failed exact_product_set_error
  )

  # `owner` is the index of the contributor, or `{:absent, index}`.
  defp persisted_attempts(attempts, owner, schema_version) do
    failure_types = failure_types(schema_version)

    attempts
    |> Enum.with_index()
    |> Enum.reduce_while(:ok, fn {attempt, attempt_index}, :ok ->
      context = {:attempt, owner, attempt_index}

      type = label_string(map_value(attempt, :error_type))
      detailed = type in detailed_failures(schema_version)
      fields = [:source, :error_type, :message, :url, :status] ++ if(detailed, do: [:detail], else: [])
      fields = if schema_version >= 6, do: [:outcome | fields], else: fields

      with {:ok, values} <- exact_fields(attempt, fields, context),
           :ok <- if(detailed, do: failure_detail(type, values.detail, {context, :detail}), else: :ok),
           {:ok, _source} <- persisted_source(values.source),
           :ok <- failure_type(values.error_type, failure_types, context),
           # From schema 3 the status of an HTTP-status failure is stated.
           true <-
             (schema_version < 3 or label_string(values.error_type) != "http_status" or is_integer(values.status)) ||
               {:error, {:invalid_field, {context, :status}}},
           :ok <- nonempty_binary(values.message, {context, :message}),
           :ok <- public_url(values.url, {context, :url}),
           :ok <- optional_http_status(values.status, {context, :status}),
           true <-
             (schema_version < 6 or values.outcome == made_attempt(attempt).outcome) ||
               {:error, {:invalid_field, {context, :outcome}}} do
        {:cont, :ok}
      else
        {:error, _} = error -> {:halt, error}
      end
    end)
  end

  # An unclassified failure exists from schema 3.
  defp failure_types(version) when version < 3,
    do: (@schema_3_failure_types -- ["unclassified_failure"]) ++ @legacy_failure_types

  defp failure_types(3), do: @schema_3_failure_types
  defp failure_types(_version), do: for({type, _own_host} <- NIF.data_acquisition_failure_kinds(), do: type)

  # The failures that state a detail.
  defp detailed_failures(version) when version < 3, do: []
  defp detailed_failures(3), do: ["unclassified_failure"]
  defp detailed_failures(_version), do: @detailed_failures

  defp failure_detail("transport_failure", detail, context) do
    if is_binary(detail) and NIF.data_transport_failure_known(detail),
      do: :ok,
      else: {:error, {:invalid_field, context}}
  end

  defp failure_detail("http_client_failure", detail, context),
    do: if(detail in Distribution.http_client_failures(), do: :ok, else: {:error, {:invalid_field, context}})

  defp failure_detail(_type, detail, context), do: nonempty_binary(detail, context)

  defp failure_type(value, types, context) when is_atom(value) and not is_nil(value),
    do: failure_type(Atom.to_string(value), types, context)

  defp failure_type(value, types, context) when is_binary(value) do
    if value in types, do: :ok, else: {:error, {:invalid_field, {context, :error_type}}}
  end

  defp failure_type(_value, _types, context), do: {:error, {:invalid_field, {context, :error_type}}}

  defp verify_contributor_metadata(values, artifact, acquisition, index) do
    requested = artifact.requested_identity
    resolved = artifact.resolved_identity

    with true <- values.center == requested.analysis_center || {:error, {:contributor_mismatch, index, :center}},
         true <- values.center == resolved.analysis_center || {:error, {:contributor_mismatch, index, :center}},
         true <- values.date == requested.date || {:error, {:contributor_mismatch, index, :date}},
         true <- values.date == resolved.date || {:error, {:contributor_mismatch, index, :date}},
         {:ok, entry} <- center_entry(values.center),
         # A center without separate issues states none; the identity of its
         # products has the catalog's "0000".
         true <-
           values.issue == if(entry.issues != [], do: requested.issue) ||
             {:error, {:contributor_mismatch, index, :issue}},
         :ok <- verify_contributor_catalog(values, artifact, index),
         :ok <- verify_contributor_location(artifact, acquisition, index) do
      verify_contributor_addresses(values.center, acquisition, index)
    end
  end

  # The original address and the archive compression are those of the exact
  # product in the catalog, at the source the contributor names. A local file and
  # bytes in memory have no address, and their compression was read from them.
  defp verify_contributor_location(artifact, acquisition, index) do
    case Distribution.location(artifact.requested_identity, artifact.distribution_source) do
      {:ok, %{original_url: url, compression: compression}} ->
        cond do
          acquisition.original_url != url and acquisition.original_url != former_address(artifact, url) ->
            {:error, {:contributor_mismatch, index, :original_url}}

          is_binary(url) and compression != artifact.compression ->
            {:error, {:contributor_mismatch, index, :compression}}

          true ->
            :ok
        end

      {:error, _reason} ->
        {:error, {:contributor_mismatch, index, :distribution_source}}
    end
  end

  # The catalog of the versions before 0.33.0 had the final products of CODE on
  # another host, at the same path. Reports of those versions state it, and so do
  # later ones for a product from a cache that they filled.
  defp former_address(%{distribution_source: :direct, requested_identity: %{analysis_center: "cod"}}, url),
    do: String.replace_prefix(url, "https://www.aiub.unibe.ch/download/", "http://ftp.aiub.unibe.ch/")

  defp former_address(_artifact, url), do: url

  # An FTP transfer is not redirected, so the final address of a center with an
  # FTP archive is the original one. A failed attempt may be at an earlier
  # candidate, so its address is that of any product of the center. FTP addresses
  # belong to no other center.
  defp verify_contributor_addresses(center, acquisition, index) do
    with {:ok, entry} <- center_entry(center) do
      final_url = acquisition.final_url

      final? =
        if entry.protocol == "ftp",
          do: final_url in [nil, acquisition.original_url],
          else: not ftp_url?(final_url)

      cond do
        not final? ->
          {:error, {:contributor_mismatch, index, :final_url}}

        not attempt_addresses?(entry, center, acquisition.attempts) ->
          {:error, {:contributor_mismatch, index, :attempts}}

        true ->
          :ok
      end
    end
  end

  # An attempt at an FTP archive may be at an earlier candidate, so its address is
  # that of any product of the center. No other center has an FTP address.
  defp attempt_addresses?(%{protocol: protocol}, center, attempts) do
    Enum.all?(attempts, fn attempt ->
      url = map_value(attempt, :url)

      if protocol == "ftp" do
        is_nil(url) or
          (label_string(map_value(attempt, :source)) == "direct" and
             catalog_sp3_address?(center, url |> Path.basename() |> String.trim_trailing(".gz"), url))
      else
        not ftp_url?(url)
      end
    end)
  end

  defp ftp_url?(url), do: is_binary(url) and String.starts_with?(url, "ftp://")

  # Whether `url` is where the catalog places the center's SP3 file.
  defp catalog_sp3_address?(center, filename, url) do
    with {:ok, %{date: date, issue: issue}} <-
           newest_published_product(center, "sp3", [%{path: filename, observed_at: nil}]),
         {:ok, rows} <- core(NIF.data_ultra_sp3_locations(center, date.year, date.month, date.day, issue)) do
      Enum.any?(rows, fn {_pattern, _span, _sample, name, address, _compression} ->
        name == filename and address == url
      end)
    else
      _ -> false
    end
  end

  # A canonical contributor is a center's dated product and a requested-sample
  # one the product of a center with separate issues at the sample the request
  # named; the catalog derives either's identity and filename exactly.
  defp verify_contributor_catalog(%{pattern: pattern} = values, artifact, index)
       when pattern in ["canonical", "requested_sample"] do
    requested = artifact.requested_identity

    with {:ok, entry} <- center_entry(values.center),
         true <-
           pattern == "canonical" == (entry.issues == []) || {:error, {:contributor_mismatch, index, :pattern}} do
      product = %Product{
        center: values.center,
        product_type: "sp3",
        date: values.date,
        sample: requested.sample,
        issue: values.issue
      }

      with {:ok, identity} <- Distribution.identity(product),
           true <- identity == requested || {:error, {:contributor_mismatch, index, :requested_identity}} do
        if values.filename == identity.official_filename and values.filename == artifact.official_filename,
          do: :ok,
          else: {:error, :contributor_filename_mismatch}
      end
    end
  end

  defp verify_contributor_catalog(values, artifact, index) do
    identity = artifact.requested_identity

    with {:ok, %{issues: [_ | _]}} <- center_entry(identity.analysis_center),
         {:ok, solution_class} <- product_solution_class(identity.analysis_center, "sp3"),
         true <- identity.solution_class == solution_class,
         {:ok, rows} <-
           core(
             NIF.data_ultra_sp3_locations(
               identity.analysis_center,
               identity.date.year,
               identity.date.month,
               identity.date.day,
               identity.issue
             )
           ),
         {_pattern, _span, _sample, _filename, _url, _compression} <-
           Enum.find(rows, fn {pattern, span, sample, filename, _url, _compression} ->
             pattern == values.pattern and filename == values.filename and
               span == identity.span and sample == identity.sample
           end) do
      :ok
    else
      _ -> {:error, {:contributor_mismatch, index, :catalog}}
    end
  end

  defp persisted_merge_policy(policy, schema_version) when is_map(policy) do
    reporting_fields = if schema_version >= 3, do: [:verify_continuity, :provenance], else: []

    fields =
      [
        :position_tolerance_m,
        :clock_tolerance_s,
        :min_agree,
        :clock_min_common,
        :combine,
        :precedence_artifact_sha256,
        :precedence_scope,
        :outlier_reject,
        :epoch_interval_s,
        :systems,
        :asserted_frame_label_sets,
        :helmert
      ] ++ reporting_fields

    with {:ok, values} <- exact_fields(policy, fields, :merge_policy),
         {:ok, position_tolerance_m} <- persisted_nonnegative_float(values.position_tolerance_m, :position_tolerance_m),
         {:ok, clock_tolerance_s} <- persisted_nonnegative_float(values.clock_tolerance_s, :clock_tolerance_s),
         :ok <- positive_integer(values.min_agree, {:merge_policy, :min_agree}),
         :ok <- positive_integer(values.clock_min_common, {:merge_policy, :clock_min_common}),
         {:ok, combine} <- persisted_combine(values.combine),
         {:ok, precedence_scope} <- persisted_precedence_scope(values.precedence_scope),
         {:ok, outlier_reject, outlier_map} <- persisted_outlier_reject(values.outlier_reject),
         {:ok, epoch_interval_s} <- persisted_epoch_interval(values.epoch_interval_s),
         {:ok, systems} <- persisted_systems(values.systems),
         {:ok, label_sets} <- persisted_label_sets(values.asserted_frame_label_sets),
         true <- is_boolean(values.helmert) || {:error, {:invalid_field, {:merge_policy, :helmert}}},
         :ok <- persisted_precedence_list(values.precedence_artifact_sha256),
         {:ok, reporting_opts, reporting_policy} <- persisted_reporting_options(values, schema_version) do
      opts = [
        position_tolerance_m: position_tolerance_m,
        clock_tolerance_s: clock_tolerance_s,
        min_agree: values.min_agree,
        clock_min_common: values.clock_min_common,
        combine: combine,
        precedence_scope: precedence_scope,
        outlier_reject: outlier_reject,
        epoch_interval_s: epoch_interval_s,
        asserted_frame_label_sets: label_sets,
        helmert: values.helmert
      ]

      opts = opts ++ reporting_opts
      opts = if systems == [], do: opts, else: Keyword.put(opts, :systems, systems)

      normalized = %{
        position_tolerance_m: position_tolerance_m,
        clock_tolerance_s: clock_tolerance_s,
        min_agree: values.min_agree,
        clock_min_common: values.clock_min_common,
        combine: Atom.to_string(combine),
        precedence_artifact_sha256: values.precedence_artifact_sha256,
        precedence_scope: Atom.to_string(precedence_scope),
        outlier_reject: outlier_map,
        epoch_interval_s: epoch_interval_s,
        systems: systems,
        asserted_frame_label_sets: label_sets,
        helmert: values.helmert
      }

      {:ok, opts, Map.merge(normalized, reporting_policy), values.precedence_artifact_sha256}
    end
  end

  defp persisted_merge_policy(_policy, _schema_version), do: {:error, :invalid_merge_policy}

  # The options that ask a merge to report its continuity and provenance,
  # recorded from schema version 3. They change neither the product nor the
  # stable identity.
  defp persisted_reporting_options(_values, schema_version) when schema_version < 3, do: {:ok, [], %{}}

  defp persisted_reporting_options(values, _schema_version) do
    with {:ok, continuity_opt, continuity_policy} <- persisted_verify_continuity(values.verify_continuity),
         {:ok, provenance} <- persisted_provenance(values.provenance) do
      {:ok, [verify_continuity: continuity_opt, provenance: provenance],
       %{
         verify_continuity: continuity_policy,
         provenance: provenance && Atom.to_string(provenance)
       }}
    end
  end

  defp persisted_verify_continuity(nil), do: {:ok, false, nil}

  defp persisted_verify_continuity(value) when is_map(value) do
    context = {:merge_policy, :verify_continuity}
    # Written only for an explicit speed bound and for a tolerance that follows the
    # orbit, so the other policies keep their fields.
    optional = Enum.filter([:max_speed_m_s, :orbit_residual_tolerance], &has_field?(value, &1))
    fields = [:orbit_class, :residual_tolerance_m, :gap_threshold_factor] ++ optional

    with {:ok, values} <- exact_fields(value, fields, context),
         {:ok, orbit_class} <- persisted_orbit_class(values.orbit_class),
         max_speed = Map.get(values, :max_speed_m_s),
         :ok <- optional_nonnegative_float(max_speed, {context, :max_speed_m_s}),
         :ok <- persisted_speed_bound_consistency(orbit_class, max_speed),
         :ok <- optional_nonnegative_float(values.residual_tolerance_m, {context, :residual_tolerance_m}),
         {:ok, orbit_tolerance} <- persisted_orbit_tolerance(values),
         :ok <- persisted_gap_threshold_factor(values.gap_threshold_factor) do
      speed = if is_nil(max_speed), do: [orbit_class: orbit_class], else: [max_speed_m_s: max_speed]

      tolerance =
        if orbit_tolerance,
          do: [orbit_residual_tolerance: orbit_tolerance],
          else: [residual_tolerance_m: values.residual_tolerance_m]

      policy =
        values
        |> Map.put(:orbit_class, orbit_class && Atom.to_string(orbit_class))
        |> Map.merge(if(orbit_tolerance, do: %{orbit_residual_tolerance: orbit_tolerance}, else: %{}))

      {:ok, speed ++ tolerance ++ [gap_threshold_factor: values.gap_threshold_factor], policy}
    end
  end

  defp persisted_verify_continuity(_value), do: {:error, {:invalid_field, {:merge_policy, :verify_continuity}}}

  defp has_field?(map, field), do: Map.has_key?(map, field) or Map.has_key?(map, Atom.to_string(field))

  defp persisted_orbit_tolerance(%{orbit_residual_tolerance: stated, residual_tolerance_m: nil}) when is_map(stated) do
    field = {:merge_policy, :verify_continuity, :orbit_residual_tolerance}
    names = [:base_m, :bound_factor, :maximum_m, :built_in_limits, :systems, :satellites]

    with {:ok, values} <- exact_fields(stated, names, field),
         :ok <- nonnegative_float(values.base_m, {field, :base_m}),
         :ok <- nonnegative_float(values.bound_factor, {field, :bound_factor}),
         :ok <- nonnegative_float(values.maximum_m, {field, :maximum_m}) do
      with {:error, name} <- OrbitResidualTolerance.normalize(values), do: {:error, {:invalid_field, {field, name}}}
    end
  end

  defp persisted_orbit_tolerance(%{orbit_residual_tolerance: _stated}),
    do: {:error, {:invalid_field, {:merge_policy, :verify_continuity, :orbit_residual_tolerance}}}

  defp persisted_orbit_tolerance(_values), do: {:ok, nil}

  defp persisted_speed_bound_consistency(orbit_class, max_speed) when not is_nil(orbit_class) and not is_nil(max_speed),
    do: {:error, {:invalid_field, {:merge_policy, :verify_continuity, :max_speed_m_s}}}

  defp persisted_speed_bound_consistency(_orbit_class, _max_speed), do: :ok

  defp persisted_orbit_class(nil), do: {:ok, nil}
  defp persisted_orbit_class(value) when value in [:meo_gnss, "meo_gnss"], do: {:ok, :meo_gnss}
  defp persisted_orbit_class(value) when value in [:geosynchronous, "geosynchronous"], do: {:ok, :geosynchronous}
  defp persisted_orbit_class(value) when value in [:leo, "leo"], do: {:ok, :leo}
  defp persisted_orbit_class(_value), do: {:error, {:invalid_field, {:merge_policy, :verify_continuity, :orbit_class}}}

  # The core's interpolation options take a gap threshold factor greater than 1.
  defp persisted_gap_threshold_factor(nil), do: :ok

  defp persisted_gap_threshold_factor(value) when is_float(value) and value > 1.0,
    do: finite_float(value, {:merge_policy, :verify_continuity, :gap_threshold_factor})

  defp persisted_gap_threshold_factor(_value),
    do: {:error, {:invalid_field, {:merge_policy, :verify_continuity, :gap_threshold_factor}}}

  defp persisted_provenance(nil), do: {:ok, nil}
  defp persisted_provenance(value) when value in [:summary, "summary"], do: {:ok, :summary}
  defp persisted_provenance(value) when value in [:full, "full"], do: {:ok, :full}
  defp persisted_provenance(_value), do: {:error, {:invalid_field, {:merge_policy, :provenance}}}

  defp validate_persisted_precedence(_artifacts, nil, opts) do
    if Keyword.fetch!(opts, :combine) == :precedence,
      do: {:error, :merge_precedence_mismatch},
      else: :ok
  end

  defp validate_persisted_precedence(artifacts, precedence, opts) when is_list(precedence) do
    if Keyword.fetch!(opts, :combine) == :precedence and
         Enum.map(artifacts, & &1.product_sha256) == precedence,
       do: :ok,
       else: {:error, :merge_precedence_mismatch}
  end

  defp validate_persisted_precedence(_artifacts, _precedence, _opts), do: {:error, :invalid_merge_policy}

  defp persisted_outlier_reject(nil), do: {:ok, nil, nil}

  defp persisted_outlier_reject(value) when is_map(value) do
    with {:ok, values} <-
           exact_fields(value, [:position_tolerance_m, :clock_tolerance_s], {:merge_policy, :outlier_reject}),
         {:ok, position} <- persisted_nonnegative_float(values.position_tolerance_m, :outlier_position_tolerance_m),
         {:ok, clock} <- persisted_nonnegative_float(values.clock_tolerance_s, :outlier_clock_tolerance_s) do
      {:ok, %{position_tolerance_m: position, clock_tolerance_s: clock},
       %{position_tolerance_m: position, clock_tolerance_s: clock}}
    end
  end

  defp persisted_outlier_reject(_value), do: {:error, :invalid_outlier_reject}

  defp persisted_nonnegative_float(value, field) when is_float(value) do
    if value >= 0.0 and value - value == 0.0,
      do: {:ok, if(value == 0.0, do: 0.0, else: value)},
      else: {:error, {:invalid_field, {:merge_policy, field}}}
  end

  defp persisted_nonnegative_float(_value, field), do: {:error, {:invalid_field, {:merge_policy, field}}}

  defp persisted_epoch_interval(nil), do: {:ok, nil}

  # Persisted identities use the same exact 10 ns tick and strict range rule
  # as the core. The value is kept as recorded.
  defp persisted_epoch_interval(value) when is_float(value) do
    tick_count = value * 100_000_000.0

    if value > 0.0 and value < 100_000.0 and tick_count == Float.round(tick_count),
      do: {:ok, value},
      else: {:error, {:invalid_field, {:merge_policy, :epoch_interval_s}}}
  end

  defp persisted_epoch_interval(_value), do: {:error, {:invalid_field, {:merge_policy, :epoch_interval_s}}}

  defp persisted_systems(systems) when is_list(systems) do
    valid = Enum.all?(systems, fn system -> match?({:ok, ^system}, Sidereon.GNSS.System.letter(system)) end)
    canonical = systems |> Enum.uniq() |> Enum.sort()

    if valid and systems == canonical,
      do: {:ok, systems},
      else: {:error, {:invalid_field, {:merge_policy, :systems}}}
  end

  defp persisted_systems(_systems), do: {:error, {:invalid_field, {:merge_policy, :systems}}}

  defp persisted_label_sets(label_sets) when is_list(label_sets) do
    with true <-
           Enum.all?(label_sets, fn labels ->
             is_list(labels) and length(labels) >= 2 and
               Enum.all?(labels, &(is_binary(&1) and String.trim(&1) == &1 and &1 != "")) and
               labels == labels |> Enum.uniq() |> Enum.sort()
           end) || {:error, {:invalid_field, {:merge_policy, :asserted_frame_label_sets}}},
         true <-
           label_sets == Enum.sort(label_sets) ||
             {:error, {:invalid_field, {:merge_policy, :asserted_frame_label_sets}}},
         true <-
           length(label_sets) == MapSet.size(MapSet.new(label_sets)) ||
             {:error, {:invalid_field, {:merge_policy, :asserted_frame_label_sets}}} do
      {:ok, label_sets}
    end
  end

  defp persisted_label_sets(_label_sets), do: {:error, {:invalid_field, {:merge_policy, :asserted_frame_label_sets}}}

  defp persisted_precedence_list(nil), do: :ok

  defp persisted_precedence_list(values) when is_list(values) do
    if values != [] and Enum.all?(values, &valid_digest_value?/1),
      do: :ok,
      else: {:error, {:invalid_field, {:merge_policy, :precedence_artifact_sha256}}}
  end

  defp persisted_precedence_list(_values), do: {:error, {:invalid_field, {:merge_policy, :precedence_artifact_sha256}}}

  defp persisted_date(date) when is_binary(date), do: Date.from_iso8601(date)
  defp persisted_date(_date), do: {:error, :invalid_date}

  defp persisted_source(value) when value in [:direct, "direct"], do: {:ok, :direct}
  defp persisted_source(value) when value in [:nasa_cddis, "nasa_cddis"], do: {:ok, :nasa_cddis}
  defp persisted_source(value) when value in [:local_file, "local_file"], do: {:ok, :local_file}
  defp persisted_source(value) when value in [:in_memory, "in_memory"], do: {:ok, :in_memory}
  defp persisted_source(_value), do: {:error, :invalid_distribution_source}

  defp persisted_compression(value) when value in [:gzip, "gzip"], do: {:ok, :gzip}
  defp persisted_compression(value) when value in [:none, "none"], do: {:ok, :none}
  defp persisted_compression(value) when value in [:unix_compress, "unix_compress"], do: {:ok, :unix_compress}
  defp persisted_compression(_value), do: {:error, :invalid_compression}

  defp persisted_combine(value) when value in [:mean, "mean"], do: {:ok, :mean}
  defp persisted_combine(value) when value in [:median, "median"], do: {:ok, :median}
  defp persisted_combine(value) when value in [:precedence, "precedence"], do: {:ok, :precedence}
  defp persisted_combine(_value), do: {:error, :invalid_merge_policy}

  defp persisted_precedence_scope(value) when value in [:cell, "cell"], do: {:ok, :cell}
  defp persisted_precedence_scope(value) when value in [:satellite_arc, "satellite_arc"], do: {:ok, :satellite_arc}
  defp persisted_precedence_scope(_value), do: {:error, :invalid_merge_policy}

  defp verify_report_identity(values, recomputed, normalized_policy, schema_version) do
    # Before schema version 3 the policy did not record the two reporting
    # options, so the recomputed policy is compared without them.
    recomputed_policy =
      if schema_version >= 3,
        do: recomputed.merge_policy,
        else: Map.drop(recomputed.merge_policy, [:verify_continuity, :provenance])

    cond do
      not is_integer(values.input_identity_schema_version) -> {:error, {:invalid_field, :input_identity_schema_version}}
      not is_binary(values.stable_input_identity) -> {:error, {:invalid_field, :stable_input_identity}}
      recomputed.schema_version != values.input_identity_schema_version -> {:error, :merge_input_identity_mismatch}
      recomputed.stable_id != values.stable_input_identity -> {:error, :merge_input_identity_mismatch}
      recomputed_policy != normalized_policy -> {:error, :merge_policy_mismatch}
      true -> :ok
    end
  end

  defp verify_report_counts(values, artifacts) do
    count = length(artifacts)

    if is_integer(values.source_count) and values.source_count == count and
         is_boolean(values.single_product) and values.single_product == (count == 1) and
         values.merged == true do
      :ok
    else
      {:error, :merge_report_count_mismatch}
    end
  end

  defp verify_absent(absent, contributor_centers, schema_version) when is_list(absent) do
    absent
    |> Enum.with_index()
    |> Enum.reduce_while({:ok, []}, fn {entry, index}, {:ok, centers} ->
      reason = map_value(entry, :reason)
      # Schema 3 names it otherwise than an attempt.
      detailed = if schema_version == 3, do: ["unclassified"], else: detailed_failures(schema_version)
      detailed = reason in detailed

      fields =
        [:center, :filename, :pattern, :reason, :url, :http_status] ++
          if(detailed, do: [:detail], else: []) ++ if(schema_version >= 5, do: [:source, :attempts], else: [])

      with {:ok, values} <- exact_fields(entry, fields, {:absent, index}),
           :ok <- if(detailed, do: failure_detail(reason, values.detail, {:absent, index, :detail}), else: :ok),
           :ok <- nonempty_binary(values.center, {:absent, index, :center}),
           :ok <- optional_binary(values.filename, {:absent, index, :filename}),
           :ok <- optional_binary(values.pattern, {:absent, index, :pattern}),
           :ok <- nonempty_binary(values.reason, {:absent, index, :reason}),
           :ok <- public_url(values.url, {:absent, index, :url}),
           :ok <- optional_http_status(values.http_status, {:absent, index, :http_status}),
           :ok <- verify_absence_candidate(values, schema_version, {:absent, index}),
           :ok <- verify_absence_reason(values, schema_version, {:absent, index}),
           :ok <- verify_absence_address(values, {:absent, index}),
           :ok <- verify_absence_attempts(values, schema_version, {:absent, index}),
           true <- values.center not in contributor_centers || {:error, :absent_contributor_overlap} do
        {:cont, {:ok, [values.center | centers]}}
      else
        {:error, _} = error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, centers} ->
        centers = Enum.reverse(centers)

        if length(centers) == MapSet.size(MapSet.new(centers)),
          do: {:ok, centers},
          else: {:error, :duplicate_absent_center}

      {:error, _} = error ->
        error
    end
  end

  defp verify_absent(_absent, _contributor_centers, _schema_version), do: {:error, {:invalid_field, :absent}}

  # A named candidate carries its filename and URL together, and a pattern
  # only with a filename, from schema 5 always; a filename is never a path.
  defp verify_absence_candidate(values, schema_version, context) do
    pattern? =
      if schema_version >= 5,
        do: is_nil(values.filename) == is_nil(values.pattern),
        else: not is_nil(values.filename) or is_nil(values.pattern)

    # Since schema 5 a source that does not carry the product has no address for it.
    address? =
      is_nil(values.filename) == is_nil(values.url) or
        (is_nil(values.url) and not_carried?(values, schema_version))

    consistent =
      address? and pattern? and
        (is_nil(values.filename) or not String.contains?(values.filename, ["/", "\\"]))

    if consistent, do: :ok, else: {:error, {:invalid_field, {context, :candidate}}}
  end

  # As for a contributor, a center with an FTP archive states the catalog
  # address of the named product, and no other center states an FTP address.
  defp verify_absence_address(%{url: nil}, _context), do: :ok

  defp verify_absence_address(values, context) do
    with {:ok, entry} <- center_entry(values.center) do
      consistent =
        if entry.protocol == "ftp",
          do: catalog_sp3_address?(values.center, values.filename, values.url),
          else: not ftp_url?(values.url)

      if consistent, do: :ok, else: {:error, {:invalid_field, {context, :url}}}
    end
  end

  # The source and the attempts of an absent center, from schema 5. The attempts
  # follow a contributor's rules. The reason follows from them as the walk is
  # described at `fetch_merged_sp3/3`, as far as they tell: they do not name the
  # candidate, and the report does not name the listed sources.
  defp verify_absence_attempts(_values, schema_version, _context) when schema_version < 5, do: :ok

  defp verify_absence_attempts(%{attempts: attempts} = values, schema_version, context) when is_list(attempts) do
    failure? = {values.reason, true} in NIF.data_center_absence_reasons()

    with {:ok, source} <- if(is_nil(values.source), do: {:ok, nil}, else: persisted_source(values.source)),
         true <- not is_nil(source) == failure? || {:error, {:invalid_field, {context, :source}}},
         :ok <- persisted_attempts(attempts, context, schema_version),
         {:ok, entry} <- center_entry(values.center) do
      made = attempts |> Enum.map(&made_attempt/1) |> ending_attempts(schema_version)

      if attempt_addresses?(entry, values.center, attempts) and walk_order?(made) and
           absence_follows?(values, source, made, entry),
         do: :ok,
         else: {:error, {:invalid_field, {context, :attempts}}}
    end
  end

  defp verify_absence_attempts(_values, _schema_version, context), do: {:error, {:invalid_field, {context, :attempts}}}

  defp made_attempt(attempt) do
    made = %{
      type: label_string(map_value(attempt, :error_type)),
      source: label_string(map_value(attempt, :source)),
      status: map_value(attempt, :status),
      detail: map_value(attempt, :detail),
      url: map_value(attempt, :url)
    }

    Map.put(
      made,
      :outcome,
      NIF.data_acquisition_failure_outcome(made.type, made.source, made.status, made.detail, made.url)
    )
  end

  # Marks the rejected attempts that end the walk. Up to schema 5 every one does. Since
  # schema 6 the walk goes on if the first source, or its cache without network access,
  # lacks the candidate. Then the attempt there is the one before: there are two sources,
  # and every candidate is asked for at the first one first.
  defp ending_attempts(made, schema_version) do
    [nil | made]
    |> Enum.zip(made)
    |> Enum.map(fn {before, attempt} ->
      first = hd(made).source

      lacked =
        schema_version >= 6 and attempt.source != first and
          match?(%{source: ^first, outcome: outcome} when outcome in ["not_published", "offline_miss"], before)

      Map.put(attempt, :ends?, attempt.outcome == "rejected" and not lacked)
    end)
  end

  # A source that was unavailable or failed with its login is not asked again,
  # and nothing is asked after a failure that ends the walk. One of the cache ends
  # the fetch, which then has no report.
  defp walk_order?([]), do: true
  defp walk_order?([%{outcome: "cache_failed"} | _rest]), do: false
  defp walk_order?([%{ends?: true} | rest]), do: rest == []

  defp walk_order?([%{outcome: outcome, source: source} | rest]) do
    not (outcome in ["unavailable", "login_failed"] and Enum.any?(rest, &(&1.source == source))) and walk_order?(rest)
  end

  # With separate issues a center without a candidate may have been asked for others.
  defp absence_follows?(%{reason: "no_candidate"}, _source, made, entry),
    do: made == [] or (entry.issues != [] and not Enum.any?(made, &(&1.outcome == "rejected")))

  defp absence_follows?(%{reason: "catalog_unavailable"}, _source, made, _entry), do: made == []

  defp absence_follows?(values, source, made, entry) do
    stated = deciding_attempt(made)

    # The absence of an offline cache miss has no status.
    not is_nil(stated) and stated.type == values.reason and (is_nil(source) or stated.source == Atom.to_string(source)) and
      (stated.url == values.url or (is_nil(stated.url) and values.reason != "unsupported_distribution")) and
      stated.detail == Map.get(values, :detail) and
      (stated.status == values.http_status or values.reason == "offline_cache_miss") and
      attempt_addresses?(entry, values.center, [%{source: stated.source, url: values.url}])
  end

  # The attempt that says why there is no product: the one that ends the walk,
  # else the first failure. Without either every candidate was asked for at the
  # first source first, so the last attempt there begins the last candidate.
  defp deciding_attempt(made) do
    outcome = fn attempts, names -> Enum.find(attempts, &(&1.outcome in names)) end

    Enum.find(made, & &1.ends?) || outcome.(made, ["retired", "unavailable", "rejected", "login_failed"]) ||
      case made do
        [%{source: first} | _] ->
          {after_first, [begins | _]} = made |> Enum.reverse() |> Enum.split_while(&(&1.source != first))
          last = [begins | Enum.reverse(after_first)]
          outcome.(last, ["not_published"]) || outcome.(last, ["offline_miss"]) || begins

        [] ->
          nil
      end
  end

  # From schema 4 an absence has a reason of the core, and one that names a failure the
  # candidate it failed at. A schema 3 absence is one of the seven cases of that
  # format. Earlier records may also carry the spellings written
  # before the shared vocabulary, a status as a canonical decimal suffix.
  defp verify_absence_reason(values, schema_version, context) when schema_version < 3 do
    legacy =
      values.reason in ~w(no_candidate catalog_unavailable offline_cache_miss product_not_published checksum_mismatch
                          http_status offline_miss candidate_not_found checksum) or
        legacy_status_reason?(values.reason)

    if legacy, do: :ok, else: {:error, {:invalid_field, {context, :reason}}}
  end

  defp verify_absence_reason(values, schema_version, context) do
    reasons =
      if schema_version == 3,
        do: ~w(no_candidate catalog_unavailable offline_cache_miss product_not_published checksum_mismatch http_status
               unclassified),
        else: for({reason, _failure} <- NIF.data_center_absence_reasons(), do: reason)

    named = not is_nil(values.filename)

    consistent =
      case values.reason do
        reason when reason in ["no_candidate", "catalog_unavailable"] -> not named and is_nil(values.http_status)
        "offline_cache_miss" -> named and is_nil(values.http_status)
        "http_status" -> named and is_integer(values.http_status)
        # The catalog may have no filename either.
        _failure -> named or not_carried?(values, schema_version)
      end

    if values.reason in reasons and consistent, do: :ok, else: {:error, {:invalid_field, {context, :reason}}}
  end

  defp not_carried?(values, schema_version), do: schema_version >= 5 and values.reason == "unsupported_distribution"

  defp legacy_status_reason?(reason) do
    case String.split(reason, ":", parts: 2) do
      [prefix, status] when prefix in ["product_not_published", "http_status"] ->
        String.match?(status, ~r/\A[1-5][0-9]{2}\z/)

      _other ->
        false
    end
  end

  defp verify_requested_partition(requested, contributors, absent) do
    contributor_set = MapSet.new(contributors)
    absent_set = MapSet.new(absent)

    cond do
      not MapSet.disjoint?(contributor_set, absent_set) ->
        {:error, :requested_center_partition_overlap}

      MapSet.union(contributor_set, absent_set) != MapSet.new(requested) ->
        {:error, :requested_center_partition_mismatch}

      contributors != Enum.filter(requested, &MapSet.member?(contributor_set, &1)) ->
        {:error, :contributor_order_mismatch}

      absent != Enum.filter(requested, &MapSet.member?(absent_set, &1)) ->
        {:error, :absent_order_mismatch}

      true ->
        :ok
    end
  end

  defp verify_merge_result(report, %{source_count: source_count, policy: policy} = context) when is_map(report) do
    base_fields = [
      :frame_reconciliations,
      :quarantined,
      :single_source,
      :position_outliers,
      :clock_outliers,
      :agreement
    ]

    omission_fields = [:dropped_input_epochs, :omitted_epochs, :arc_withheld, :clock_omissions]
    reporting_fields = [:continuity, :provenance]

    fields =
      cond do
        context.schema_version >= 3 -> base_fields ++ omission_fields ++ reporting_fields
        context.schema_version == 2 -> base_fields ++ omission_fields
        true -> base_fields
      end

    with {:ok, values} <- exact_fields(report, fields, :merge_result),
         {:ok, reconciliations} <- verify_frame_reconciliations(values.frame_reconciliations, source_count),
         :ok <- verify_frame_reconciliation_consistency(reconciliations, policy),
         {:ok, quarantined} <- verify_flags(values.quarantined, source_count, :quarantined),
         {:ok, single_source} <- verify_flags(values.single_source, source_count, :single_source),
         {:ok, position_outliers} <- verify_flags(values.position_outliers, source_count, :position_outliers),
         {:ok, clock_outliers} <- verify_flags(values.clock_outliers, source_count, :clock_outliers),
         {:ok, agreement} <- verify_agreement(values.agreement, source_count),
         {:ok, audited} <- verify_merge_audit(values, context, agreement.cells) do
      verify_merge_result_consistency(
        quarantined,
        single_source,
        position_outliers,
        clock_outliers,
        agreement,
        source_count,
        policy,
        audited
      )
    end
  end

  defp verify_merge_result(_report, _source_count), do: {:error, {:invalid_field, :merge_result}}

  defp persisted_schema_version(version) when version in [1, 2, 3, 4, 5, 6], do: {:ok, version}
  defp persisted_schema_version(_version), do: {:error, {:invalid_field, :schema_version}}

  # --- What a merge did not write, its continuity and its provenance --------
  #
  # Schema 2 carries the four omission lists and schema 3 adds the continuity
  # report and the provenance. Each is checked against the accepted cells and
  # the policy. The epochs
  # they name are returned for the grid and system checks the accepted cells
  # face: the omitted epochs, the withheld and clock-omitted cells and the
  # provenance cells and transitions. A dropped input epoch is off the merge
  # grid by definition and is not returned.

  defp verify_merge_audit(_values, %{schema_version: 1}, _agreement_cells), do: {:ok, %{grid: [], records: []}}

  defp verify_merge_audit(values, %{schema_version: schema_version, source_count: source_count, policy: policy}, cells) do
    accepted_epochs = MapSet.new(cells, &{&1.jd_whole, &1.jd_fraction})
    orbit_keys = cells |> Enum.filter(&(&1.position_members > 0)) |> MapSet.new(&cell_key/1)
    clock_members = Map.new(cells, &{cell_key(&1), &1.clock_members})

    with :ok <- verify_dropped_input_epochs(values.dropped_input_epochs, source_count, policy),
         {:ok, omitted} <- verify_omitted_epochs(values.omitted_epochs, accepted_epochs),
         {:ok, withheld} <- verify_arc_withheld(values.arc_withheld, source_count, policy, orbit_keys),
         {:ok, clock_omissions} <-
           verify_clock_omissions(values.clock_omissions, source_count, policy, clock_members),
         {:ok, provenance_grid} <- verify_merge_reporting(values, schema_version, source_count, policy, cells),
         :ok <- verify_audit_time_scale(values, schema_version) do
      {:ok,
       %{
         grid: Enum.map(omitted ++ withheld ++ clock_omissions ++ provenance_grid, &split_record/1),
         records: Enum.map(values.arc_withheld ++ values.clock_omissions, &%{satellite: map_value(&1, :satellite)})
       }}
    end
  end

  defp split_record({jd_whole, jd_fraction}), do: %{jd_whole: jd_whole, jd_fraction: jd_fraction}

  # The default grid holds every input epoch; only an explicit target grid
  # leaves one off.
  defp verify_dropped_input_epochs(dropped, source_count, policy) do
    with {:ok, verified} <- verify_list(dropped, :dropped_input_epochs, &verify_dropped_epoch(&1, &2, source_count)),
         true <-
           (policy.epoch_interval_s != nil or Enum.all?(verified, &(label_string(&1.reason) != "off_target_grid"))) ||
             {:error, :dropped_epoch_without_target_grid} do
      if strictly_ascending?(Enum.map(verified, &{&1.source, &1.epoch_index})),
        do: :ok,
        else: {:error, {:invalid_field, :dropped_input_epochs}}
    end
  end

  defp verify_dropped_epoch(dropped, context, source_count) do
    with {:ok, values} <- exact_fields(dropped, [:source, :epoch_index, :epoch, :reason], context),
         :ok <- source_index(values.source, source_count, {context, :source}),
         true <-
           (is_integer(values.epoch_index) and values.epoch_index >= 0) ||
             {:error, {:invalid_field, {context, :epoch_index}}},
         {:ok, _split} <- merge_epoch_split(values.epoch, {context, :epoch}),
         :ok <- omission_reason(values.reason, [:off_target_grid, :not_on_tick_axis], {context, :reason}) do
      {:ok, values}
    end
  end

  # An omitted epoch is one at which the merge accepted no cell.
  defp verify_omitted_epochs(omitted, accepted_epochs) do
    with {:ok, splits} <- verify_list(omitted, :omitted_epochs, &merge_epoch_split/2),
         true <- strictly_ascending?(splits) || {:error, {:invalid_field, :omitted_epochs}},
         true <- Enum.all?(splits, &(not MapSet.member?(accepted_epochs, &1))) || {:error, :omitted_epoch_accepted} do
      {:ok, splits}
    end
  end

  # Cell precedence always prefers a source that carries the cell, so only
  # satellite-arc precedence withholds a position another source carried, and
  # the withheld position was not written.
  defp verify_arc_withheld(withheld, source_count, policy, orbit_keys) do
    with {:ok, verified} <- verify_list(withheld, :arc_withheld, &verify_withheld_cell(&1, &2, source_count)),
         true <-
           (verified == [] or (policy.combine == "precedence" and policy.precedence_scope == "satellite_arc")) ||
             {:error, :withheld_cells_without_satellite_arc_precedence},
         true <-
           Enum.all?(verified, &(not MapSet.member?(orbit_keys, &1.key))) || {:error, :withheld_position_written},
         true <- strictly_ascending?(Enum.map(verified, & &1.key)) || {:error, {:invalid_field, :arc_withheld}} do
      {:ok, Enum.map(verified, & &1.split)}
    end
  end

  defp verify_withheld_cell(cell, context, source_count) do
    with {:ok, values} <- exact_fields(cell, [:satellite, :epoch, :sources], context),
         :ok <- satellite_id(values.satellite, {context, :satellite}),
         {:ok, split} <- merge_epoch_split(values.epoch, {context, :epoch}),
         :ok <- source_indices(values.sources, source_count, {context, :sources}) do
      {:ok, %{split: split, key: satellite_cell_key(split, values.satellite)}}
    end
  end

  # Clock datums are estimated against source 0, a preference exists only
  # under precedence, and a merged cell carries a clock exactly when its
  # agreement counts clock members. A source's clock is written or omitted,
  # never both.
  defp verify_clock_omissions(omissions, source_count, policy, clock_members) do
    with {:ok, verified} <-
           verify_list(omissions, :clock_omissions, &verify_clock_omission(&1, &2, source_count, policy, clock_members)),
         true <-
           strictly_ascending?(Enum.map(verified, &{&1.key, &1.source})) ||
             {:error, {:invalid_field, :clock_omissions}} do
      overfull =
        verified
        |> Enum.frequencies_by(& &1.key)
        |> Enum.any?(fn {key, omitted} -> Map.get(clock_members, key, 0) + omitted > source_count end)

      if overfull,
        do: {:error, :clock_omissions_exceed_sources},
        else: {:ok, Enum.map(verified, & &1.split)}
    end
  end

  defp verify_clock_omission(omission, context, source_count, policy, clock_members) do
    fields = [:epoch, :satellite, :source, :reason, :preferred, :cell_has_clock]

    with {:ok, values} <- exact_fields(omission, fields, context),
         {:ok, split} <- merge_epoch_split(values.epoch, {context, :epoch}),
         :ok <- satellite_id(values.satellite, {context, :satellite}),
         :ok <- source_index(values.source, source_count, {context, :source}),
         :ok <-
           omission_reason(
             values.reason,
             [:datum_not_observable, :preferred_source_without_clock, :no_consensus],
             {context, :reason}
           ),
         :ok <- optional_source_index(values.preferred, source_count, {context, :preferred}),
         true <- is_boolean(values.cell_has_clock) || {:error, {:invalid_field, {context, :cell_has_clock}}} do
      reason = label_string(values.reason)
      key = satellite_cell_key(split, values.satellite)

      cond do
        reason == "preferred_source_without_clock" and policy.combine != "precedence" ->
          {:error, {:invalid_field, {context, :reason}}}

        reason != "preferred_source_without_clock" and values.preferred != nil ->
          {:error, {:invalid_field, {context, :preferred}}}

        reason == "datum_not_observable" and values.source == 0 ->
          {:error, {:invalid_field, {context, :source}}}

        values.cell_has_clock != Map.get(clock_members, key, 0) > 0 ->
          {:error, {:invalid_field, {context, :cell_has_clock}}}

        true ->
          {:ok, %{split: split, key: key, source: values.source}}
      end
    end
  end

  defp satellite_cell_key({jd_whole, jd_fraction}, satellite) do
    <<system::binary-size(1), prn::binary>> = satellite
    {jd_whole, jd_fraction, gnss_system_order(system), String.to_integer(prn)}
  end

  # Every epoch of one report is on the product's one time scale.
  defp verify_audit_time_scale(values, schema_version) do
    scales =
      values
      |> audit_epochs(schema_version)
      |> Enum.map(&map_value(&1, :time_scale))
      |> Enum.uniq()

    if length(scales) <= 1, do: :ok, else: {:error, :merge_report_time_scales_disagree}
  end

  defp audit_epochs(values, schema_version) do
    epochs =
      Enum.map(values.dropped_input_epochs, &map_value(&1, :epoch)) ++
        values.omitted_epochs ++
        Enum.map(values.arc_withheld ++ values.clock_omissions, &map_value(&1, :epoch))

    provenance = if schema_version >= 3, do: values.provenance

    if is_map(provenance) do
      epochs ++
        Enum.map(map_value(provenance, :cells) ++ map_value(provenance, :transitions), &map_value(&1, :epoch)) ++
        Enum.flat_map(map_value(provenance, :coverage), fn coverage ->
          Enum.reject([map_value(coverage, :first_epoch), map_value(coverage, :last_epoch)], &is_nil/1)
        end)
    else
      epochs
    end
  end

  defp verify_merge_reporting(_values, schema_version, _source_count, _policy, _cells) when schema_version < 3,
    do: {:ok, []}

  defp verify_merge_reporting(values, _schema_version, source_count, policy, cells) do
    with :ok <- verify_merge_continuity(values.continuity, policy.verify_continuity, source_count, policy) do
      verify_merge_provenance(values.provenance, policy.provenance, source_count, policy, cells)
    end
  end

  # Present exactly when the policy asked for it. The core attributes one
  # violation to each defect, in defect order, and the splices are the
  # violations that cross a contributor change.
  defp verify_merge_continuity(nil, nil, _source_count, _policy), do: :ok

  defp verify_merge_continuity(report, requested, source_count, policy) when is_map(report) and is_map(requested) do
    # `untested` names the samples counted in `residuals_skipped`. A record without it
    # was written while such samples did not keep a product from being attested.
    named = if has_field?(report, :untested), do: [:untested], else: []
    fields = [:defects, :attested, :pairs_checked, :residuals_checked, :residuals_skipped, :violations, :splices]

    with {:ok, values} <- exact_fields(report, fields ++ named, :continuity),
         {:ok, defects} <- verify_list(values.defects, :continuity_defects, &verify_continuity_defect/2),
         :ok <- nonnegative_integer(values.pairs_checked, {:continuity, :pairs_checked}),
         :ok <- nonnegative_integer(values.residuals_checked, {:continuity, :residuals_checked}),
         :ok <- nonnegative_integer(values.residuals_skipped, {:continuity, :residuals_skipped}),
         {:ok, untested} <- verify_untested(values),
         true <-
           values.attested === (defects == [] and untested == []) ||
             {:error, {:invalid_field, {:continuity, :attested}}},
         {:ok, violations} <-
           verify_list(
             values.violations,
             :continuity_violations,
             &verify_continuity_violation(&1, &2, source_count, policy)
           ),
         true <-
           Enum.map(violations, & &1.defect) == values.defects ||
             {:error, :continuity_violation_defect_mismatch},
         :ok <- verify_continuity_request(defects, untested, values, requested),
         true <- is_list(values.splices) || {:error, {:invalid_field, {:continuity, :splices}}} do
      splices =
        values.violations
        |> Enum.zip(violations)
        |> Enum.filter(fn {_violation, verified} -> verified.crosses_contributors end)
        |> Enum.map(&elem(&1, 0))

      if values.splices == splices, do: :ok, else: {:error, :continuity_splice_mismatch}
    end
  end

  defp verify_merge_continuity(_report, _requested, _source_count, _policy), do: {:error, {:invalid_field, :continuity}}

  # What the requested options allow, as the core's check runs them: without an
  # orbit class no pair is checked and no speed-gate finding exists, and every
  # speed-gate finding states the one class bound; without a residual tolerance
  # no residual is checked or skipped and no residual finding exists, and every
  # residual finding states the requested flat tolerance. A tolerance that follows
  # the orbit is its base or more, and only with it is a sample not judged for its
  # tolerance or for want of orbit limits. The core counts each pair
  # and residual it checks, so there are no more findings than checks.
  defp verify_continuity_request(defects, untested, values, requested) do
    speed = Enum.filter(defects, &(label_string(&1.kind) == "speed_bound"))
    residual = Enum.filter(defects, &(label_string(&1.kind) == "hold_out_residual"))
    tolerance = map_value(requested, :residual_tolerance_m)

    # Each finding is a pair or residual the check counted.
    orbit_class = map_value(requested, :orbit_class)
    max_speed = map_value(requested, :max_speed_m_s)

    speed_consistent =
      if is_nil(orbit_class) and is_nil(max_speed),
        do: speed == [] and values.pairs_checked == 0,
        else: canonical_speed_findings?(speed, orbit_class, max_speed, values.pairs_checked)

    orbit_tolerance = map_value(requested, :orbit_residual_tolerance)

    residual_consistent =
      cond do
        length(residual) > values.residuals_checked ->
          false

        orbit_tolerance != nil ->
          Enum.all?(residual, &(&1.tolerance_m >= map_value(orbit_tolerance, :base_m)))

        Enum.any?(untested, &(&1.reason in ["tolerance_above_maximum", "no_orbit_limits"])) ->
          false

        is_nil(tolerance) ->
          values.residuals_checked == 0 and values.residuals_skipped == 0

        true ->
          Enum.all?(residual, &(&1.tolerance_m === tolerance))
      end

    if speed_consistent and residual_consistent,
      do: :ok,
      else: {:error, :continuity_request_mismatch}
  end

  defp verify_untested(%{untested: samples, residuals_skipped: skipped}) when length(samples) == skipped,
    do: verify_list(samples, :continuity_untested, &verify_untested_sample/2)

  defp verify_untested(%{untested: _samples}), do: {:error, {:invalid_field, {:continuity, :untested}}}
  defp verify_untested(_values), do: {:ok, []}

  defp verify_untested_sample(sample, context) do
    with {:ok, values} <- exact_fields(sample, [:satellite, :epoch_j2000_s, :reason, :tolerance_m], context),
         :ok <- satellite_id(values.satellite, {context, :satellite}),
         :ok <- finite_float(values.epoch_j2000_s, {context, :epoch_j2000_s}),
         :ok <- optional_finite_float(values.tolerance_m, {context, :tolerance_m}),
         reason = label_string(values.reason),
         true <-
           reason in ["no_prediction", "outside_nodes", "tolerance_above_maximum", "no_orbit_limits"] ||
             {:error, {:invalid_field, {context, :reason}}},
         true <-
           is_nil(values.tolerance_m) == (reason != "tolerance_above_maximum") ||
             {:error, {:invalid_field, {context, :tolerance_m}}} do
      {:ok, %{values | reason: reason}}
    end
  end

  defp canonical_speed_findings?(speed, _orbit_class, max_speed, pairs_checked) when is_float(max_speed) do
    length(speed) <= pairs_checked and Enum.all?(speed, &(&1.bound_m_s === max_speed))
  end

  defp canonical_speed_findings?(speed, orbit_class, nil, pairs_checked) do
    with true <- length(speed) <= pairs_checked,
         {:ok, bound} <- NIF.sp3_orbit_class_speed_bound_m_s(orbit_class) do
      Enum.all?(speed, &(&1.bound_m_s === bound))
    else
      _other -> false
    end
  end

  defp canonical_speed_findings?(_speed, _orbit_class, _max_speed, _pairs_checked), do: false

  @continuity_defect_summary [:kind, :satellite, :from_j2000_s, :to_j2000_s, :magnitude, :bound]

  @continuity_defect_kind_fields %{
    "duplicate_epoch" => [:epoch_j2000_s, :occurrences],
    "single_sample_series" => [],
    "unusable_sample" => [:epoch_j2000_s, :sample_index, :reason],
    "speed_bound" => [:interval_s, :displacement_m, :implied_speed_m_s, :bound_m_s],
    "hold_out_residual" => [:epoch_j2000_s, :preceding_j2000_s, :residual_m, :tolerance_m, :node_epochs_j2000_s]
  }

  defp verify_continuity_defect(defect, context) when is_map(defect) do
    kind = label_string(map_value(defect, :kind))

    case Map.fetch(@continuity_defect_kind_fields, kind) do
      {:ok, kind_fields} ->
        with {:ok, values} <- exact_fields(defect, @continuity_defect_summary ++ kind_fields, context),
             :ok <- satellite_id(values.satellite, {context, :satellite}),
             :ok <- verify_defect_fields(kind, values, context) do
          {:ok, Map.put(values, :kind, kind)}
        end

      :error ->
        {:error, {:invalid_field, {context, :kind}}}
    end
  end

  defp verify_continuity_defect(_defect, context), do: {:error, {:invalid_field, context}}

  # The summary fields restate the kind's own fields as `check_continuity/2`
  # reports them, and the kind's own fields hold as the core forms them.
  defp verify_defect_fields("duplicate_epoch", values, context) do
    with :ok <- finite_float(values.epoch_j2000_s, {context, :epoch_j2000_s}),
         true <-
           (is_integer(values.occurrences) and values.occurrences >= 2) ||
             {:error, {:invalid_field, {context, :occurrences}}} do
      summary =
        {values.from_j2000_s, values.to_j2000_s, values.magnitude, values.bound} ===
          {values.epoch_j2000_s, values.epoch_j2000_s, values.occurrences * 1.0, nil}

      if summary, do: :ok, else: {:error, {:invalid_field, {context, :summary}}}
    end
  end

  defp verify_defect_fields("single_sample_series", values, context) do
    if {values.from_j2000_s, values.to_j2000_s, values.magnitude, values.bound} === {nil, nil, nil, nil},
      do: :ok,
      else: {:error, {:invalid_field, {context, :summary}}}
  end

  defp verify_defect_fields("unusable_sample", values, context) do
    with :ok <- optional_finite_float(values.epoch_j2000_s, {context, :epoch_j2000_s}),
         :ok <- nonnegative_integer(values.sample_index, {context, :sample_index}),
         true <-
           values.reason in [:epoch_not_placed, :non_finite_position, "epoch_not_placed", "non_finite_position"] ||
             {:error, {:invalid_field, {context, :reason}}},
         true <-
           values.reason in [:epoch_not_placed, "epoch_not_placed"] == is_nil(values.epoch_j2000_s) ||
             {:error, {:invalid_field, {context, :reason_epoch}}} do
      expected_summary = {values.epoch_j2000_s, values.epoch_j2000_s, nil, nil}

      if {values.from_j2000_s, values.to_j2000_s, values.magnitude, values.bound} === expected_summary,
        do: :ok,
        else: {:error, {:invalid_field, {context, :summary}}}
    end
  end

  defp verify_defect_fields("speed_bound", values, context) do
    with :ok <- finite_float(values.from_j2000_s, {context, :from_j2000_s}),
         :ok <- finite_float(values.to_j2000_s, {context, :to_j2000_s}),
         :ok <- finite_float(values.interval_s, {context, :interval_s}),
         :ok <- nonnegative_float(values.displacement_m, {context, :displacement_m}),
         :ok <- finite_float(values.implied_speed_m_s, {context, :implied_speed_m_s}),
         :ok <- nonnegative_float(values.bound_m_s, {context, :bound_m_s}),
         # The core forms the interval, and the speed from it, exactly so, and
         # records a pair only above the bound.
         true <-
           (values.interval_s > 0.0 and values.interval_s === values.to_j2000_s - values.from_j2000_s and
              values.implied_speed_m_s === values.displacement_m / values.interval_s and
              values.implied_speed_m_s > values.bound_m_s) ||
             {:error, {:invalid_field, {context, :implied_speed_m_s}}} do
      if {values.magnitude, values.bound} === {values.implied_speed_m_s, values.bound_m_s},
        do: :ok,
        else: {:error, {:invalid_field, {context, :summary}}}
    end
  end

  defp verify_defect_fields("hold_out_residual", values, context) do
    with :ok <- finite_float(values.epoch_j2000_s, {context, :epoch_j2000_s}),
         :ok <- finite_float(values.preceding_j2000_s, {context, :preceding_j2000_s}),
         :ok <- nonnegative_float(values.residual_m, {context, :residual_m}),
         :ok <- finite_float(values.tolerance_m, {context, :tolerance_m}),
         :ok <- ascending_epochs(values.node_epochs_j2000_s, {context, :node_epochs_j2000_s}),
         true <-
           (values.preceding_j2000_s < values.epoch_j2000_s and values.residual_m > values.tolerance_m) ||
             {:error, {:invalid_field, {context, :residual_m}}} do
      summary =
        {values.from_j2000_s, values.to_j2000_s, values.magnitude, values.bound} ===
          {values.preceding_j2000_s, values.epoch_j2000_s, values.residual_m, values.tolerance_m}

      if summary, do: :ok, else: {:error, {:invalid_field, {context, :summary}}}
    end
  end

  defp ascending_epochs(epochs, field) when is_list(epochs) do
    if Enum.all?(epochs, &(finite_float(&1, field) == :ok)) and strictly_ascending?(epochs),
      do: :ok,
      else: {:error, {:invalid_field, field}}
  end

  defp ascending_epochs(_epochs, field), do: {:error, {:invalid_field, field}}

  # The records a defect rests on, in time order as the core orders a
  # violation's cells (a stable sort by epoch): the held-out sample and each
  # node of its prediction, both ends of a speed-gated pair, or the repeated
  # epoch.
  defp defect_cells(%{kind: "hold_out_residual"} = defect) do
    Enum.sort_by(
      [{defect.epoch_j2000_s, "held_out"} | Enum.map(defect.node_epochs_j2000_s, &{&1, "interpolation_node"})],
      &elem(&1, 0)
    )
  end

  defp defect_cells(%{kind: "speed_bound"} = defect),
    do: [{defect.from_j2000_s, "pair_end"}, {defect.to_j2000_s, "pair_end"}]

  defp defect_cells(%{kind: "duplicate_epoch"} = defect), do: [{defect.epoch_j2000_s, "repeated_epoch"}]
  defp defect_cells(%{kind: "unusable_sample"}), do: []
  defp defect_cells(%{kind: "single_sample_series"}), do: []

  # A violation's cells are the records its defect rests on; its sources are
  # every source written to them, a speed-gated pair's end sources are those
  # written at its ends, and it crosses contributors when two consecutive
  # written cells were written from different sources.
  defp verify_continuity_violation(violation, context, source_count, policy) do
    fields = [:defect, :from_sources, :to_sources, :cells, :sources, :crosses_contributors]

    with {:ok, values} <- exact_fields(violation, fields, context),
         {:ok, defect} <- verify_continuity_defect(values.defect, {context, :defect}),
         :ok <- optional_source_indices(values.from_sources, source_count, {context, :from_sources}),
         :ok <- optional_source_indices(values.to_sources, source_count, {context, :to_sources}),
         :ok <- optional_source_indices(values.sources, source_count, {context, :sources}),
         {:ok, cells} <-
           verify_list(values.cells, {context, :cells}, &verify_continuity_cell(&1, &2, source_count, policy)),
         true <-
           Enum.map(cells, &{&1.epoch_j2000_s, &1.role}) == defect_cells(defect) ||
             {:error, {:invalid_field, {context, :cells}}},
         true <- is_boolean(values.crosses_contributors) || {:error, {:invalid_field, {context, :crosses_contributors}}} do
      written = cells |> Enum.map(& &1.written) |> Enum.reject(&is_nil/1)
      written_at = cells |> Enum.reject(&is_nil(&1.written)) |> Map.new(&{&1.epoch_j2000_s, &1.written})
      sources = written |> List.flatten() |> Enum.uniq() |> Enum.sort()
      crosses = written |> Enum.chunk_every(2, 1, :discard) |> Enum.any?(fn [a, b] -> a != b end)

      pair_sources =
        defect.kind != "speed_bound" or
          (values.from_sources == Map.get(written_at, defect.from_j2000_s, []) and
             values.to_sources == Map.get(written_at, defect.to_j2000_s, []))

      cond do
        not pair_sources -> {:error, {:invalid_field, {context, :pair_sources}}}
        values.sources != sources -> {:error, {:invalid_field, {context, :sources}}}
        values.crosses_contributors != crosses -> {:error, {:invalid_field, {context, :crosses_contributors}}}
        true -> {:ok, values}
      end
    end
  end

  defp verify_continuity_cell(cell, context, source_count, policy) do
    with {:ok, values} <- exact_fields(cell, [:epoch_j2000_s, :role, :selection], context),
         :ok <- finite_float(values.epoch_j2000_s, {context, :epoch_j2000_s}),
         :ok <-
           omission_reason(
             values.role,
             [:held_out, :interpolation_node, :pair_end, :repeated_epoch],
             {context, :role}
           ),
         {:ok, selection} <-
           verify_optional_selection(values.selection, {context, :selection}, source_count, policy) do
      {:ok,
       %{
         epoch_j2000_s: values.epoch_j2000_s,
         role: label_string(values.role),
         written: selection && selection.written
       }}
    end
  end

  # How the merge arrived at a written value: the one source it came from, or
  # the members a rule combined. A precedence pick is one agreeing member and
  # occurs only under precedence; a combined value is the policy's mean or
  # median of every member.
  defp verify_optional_selection(nil, _context, _source_count, _policy), do: {:ok, nil}

  defp verify_optional_selection(selection, context, source_count, policy) when is_map(selection) do
    case label_string(map_value(selection, :kind)) do
      "single_source" ->
        with {:ok, values} <- exact_fields(selection, [:kind, :source], context),
             :ok <- source_index(values.source, source_count, {context, :source}) do
          {:ok, %{kind: "single_source", selected: values.source, written: [values.source], members: [values.source]}}
        end

      "precedence" ->
        with {:ok, values} <- exact_fields(selection, [:kind, :source, :members], context),
             :ok <- source_indices(values.members, source_count, {context, :members}),
             true <-
               (values.source in values.members and policy.combine == "precedence") ||
                 {:error, {:invalid_field, {context, :source}}} do
          {:ok, %{kind: "precedence", selected: values.source, written: [values.source], members: values.members}}
        end

      "combined" ->
        with {:ok, values} <- exact_fields(selection, [:kind, :rule, :members], context),
             :ok <- source_indices(values.members, source_count, {context, :members}),
             true <-
               (label_string(values.rule) in ["mean", "median"] and label_string(values.rule) == policy.combine) ||
                 {:error, {:invalid_field, {context, :rule}}} do
          {:ok, %{kind: "combined", selected: nil, written: values.members, members: values.members}}
        end

      _other ->
        {:error, {:invalid_field, {context, :kind}}}
    end
  end

  defp verify_optional_selection(_selection, context, _source_count, _policy), do: {:error, {:invalid_field, context}}

  # Present exactly when the policy asked for it, in the mode it asked for.
  # Under both modes each source's coverage splits the accepted cells between
  # contributed and absent. Under "full" each accepted cell has one entry, in
  # the agreement's order, naming as many position and clock members as the
  # agreement counts, and the coverage and transitions are what the core
  # accumulates from those entries: a source contributes to a cell when it is a
  # member of its position or clock selection, is selected when it alone
  # supplied the cell's position (or, for a clock-only cell, its clock), and a
  # satellite's transitions are its first cell and each change of selected
  # source or selection kind, for a reason the change admits.
  defp verify_merge_provenance(nil, nil, _source_count, _policy, _agreement_cells), do: {:ok, []}

  defp verify_merge_provenance(provenance, requested, source_count, policy, agreement_cells)
       when is_map(provenance) and is_binary(requested) do
    with {:ok, values} <- exact_fields(provenance, [:mode, :cells, :transitions, :coverage], :provenance),
         true <- label_string(values.mode) == requested || {:error, {:invalid_field, {:provenance, :mode}}},
         {:ok, cells} <-
           verify_list(values.cells, :provenance_cells, &verify_provenance_cell(&1, &2, source_count, policy)),
         :ok <- verify_provenance_cells(requested, cells, agreement_cells),
         {:ok, transitions} <-
           verify_list(
             values.transitions,
             :provenance_transitions,
             &verify_provenance_transition(&1, &2, source_count)
           ),
         :ok <- verify_provenance_transition_cells(transitions, agreement_cells),
         :ok <- verify_provenance_transitions(requested, transitions, cells),
         :ok <-
           verify_provenance_coverage(
             values.coverage,
             requested,
             source_count,
             cells,
             length(agreement_cells),
             MapSet.new(Enum.map(agreement_cells, &{&1.jd_whole, &1.jd_fraction}))
           ) do
      {:ok, Enum.map(cells, & &1.split) ++ Enum.map(transitions, & &1.split)}
    end
  end

  defp verify_merge_provenance(_provenance, _requested, _source_count, _policy, _agreement_cells),
    do: {:error, {:invalid_field, :provenance}}

  defp verify_provenance_cell(cell, context, source_count, policy) do
    with {:ok, values} <- exact_fields(cell, [:epoch, :satellite, :position, :clock], context),
         {:ok, split} <- merge_epoch_split(values.epoch, {context, :epoch}),
         :ok <- satellite_id(values.satellite, {context, :satellite}),
         {:ok, position} <- verify_optional_selection(values.position, {context, :position}, source_count, policy),
         {:ok, clock} <- verify_optional_selection(values.clock, {context, :clock}, source_count, policy),
         true <- (position != nil or clock != nil) || {:error, {:invalid_field, {context, :selection}}} do
      {:ok, %{satellite: values.satellite, split: split, position: position, clock: clock}}
    end
  end

  defp verify_provenance_cells("summary", [], _agreement_cells), do: :ok

  defp verify_provenance_cells("full", cells, agreement_cells) when length(cells) == length(agreement_cells) do
    members = fn selection -> if selection, do: length(selection.members), else: 0 end

    matches =
      cells
      |> Enum.zip(agreement_cells)
      |> Enum.all?(fn {cell, agreement} ->
        cell.satellite == agreement.satellite and cell.split == {agreement.jd_whole, agreement.jd_fraction} and
          members.(cell.position) == agreement.position_members and
          members.(cell.clock) == agreement.clock_members
      end)

    if matches, do: :ok, else: {:error, :provenance_agreement_mismatch}
  end

  defp verify_provenance_cells(_mode, _cells, _agreement_cells), do: {:error, :provenance_agreement_mismatch}

  defp verify_provenance_transition(transition, context, source_count) do
    fields = [:satellite, :epoch, :from_source, :to_source, :reason]

    with {:ok, values} <- exact_fields(transition, fields, context),
         :ok <- satellite_id(values.satellite, {context, :satellite}),
         {:ok, split} <- merge_epoch_split(values.epoch, {context, :epoch}),
         :ok <- optional_source_index(values.from_source, source_count, {context, :from_source}),
         :ok <- optional_source_index(values.to_source, source_count, {context, :to_source}),
         :ok <-
           omission_reason(
             values.reason,
             [:sole_availability, :precedence, :outlier_rejection, :consensus_change],
             {context, :reason}
           ) do
      {:ok,
       %{
         satellite: values.satellite,
         split: split,
         from_source: values.from_source,
         to_source: values.to_source,
         reason: label_string(values.reason)
       }}
    end
  end

  defp verify_provenance_transitions("summary", _transitions, _cells), do: :ok

  defp verify_provenance_transitions("full", transitions, cells) do
    implied = implied_transitions(cells)

    matches =
      length(transitions) == length(implied) and
        transitions
        |> Enum.zip(implied)
        |> Enum.all?(fn {transition, {satellite, split, from_source, to_source, reasons}} ->
          transition.satellite == satellite and transition.split == split and
            transition.from_source == from_source and transition.to_source == to_source and
            transition.reason in reasons
        end)

    if matches, do: :ok, else: {:error, :provenance_transition_mismatch}
  end

  defp verify_provenance_transition_cells(transitions, agreement_cells) do
    accepted =
      agreement_cells
      |> MapSet.new(&{&1.satellite, {&1.jd_whole, &1.jd_fraction}})

    if Enum.all?(transitions, &MapSet.member?(accepted, {&1.satellite, &1.split})),
      do: :ok,
      else: {:error, :provenance_transition_mismatch}
  end

  # A satellite's first cell opens its arc; after it, a change of selected
  # source or of selection kind is a transition. A change away from a combined
  # value, or between a combination and one source, is a consensus change; a
  # change to another source that the previous one is not a member of is its
  # availability or its rejection, which the recorded members cannot tell
  # apart; any other change is precedence.
  defp implied_transitions(cells) do
    {implied, _previous} =
      Enum.reduce(cells, {[], %{}}, fn cell, {implied, previous} ->
        current = cell.position || cell.clock
        before = Map.get(previous, cell.satellite)

        transition =
          cond do
            before == nil ->
              {cell.satellite, cell.split, nil, current.selected, ["sole_availability"]}

            before.selected != current.selected or before.kind != current.kind ->
              reasons =
                cond do
                  before.selected == nil -> ["consensus_change"]
                  before.selected not in current.members -> ["sole_availability", "outlier_rejection"]
                  before.kind != current.kind -> ["consensus_change"]
                  true -> ["precedence"]
                end

              {cell.satellite, cell.split, before.selected, current.selected, reasons}

            true ->
              nil
          end

        implied = if transition, do: [transition | implied], else: implied
        {implied, Map.put(previous, cell.satellite, current)}
      end)

    Enum.reverse(implied)
  end

  defp verify_provenance_coverage(coverage, requested, source_count, cells, accepted_cells, accepted_epochs)
       when is_list(coverage) and length(coverage) == source_count do
    accumulated = accumulate_coverage(cells, source_count)

    coverage
    |> Enum.with_index()
    |> Enum.reduce_while(:ok, fn {entry, index}, :ok ->
      context = {:provenance_coverage, index}

      case verify_coverage_entry(entry, index, context, accepted_cells, accepted_epochs) do
        {:ok, stated} when requested == "full" ->
          if stated == Map.fetch!(accumulated, index),
            do: {:cont, :ok},
            else: {:halt, {:error, {:invalid_field, {context, :accumulated}}}}

        {:ok, _stated} ->
          {:cont, :ok}

        {:error, _reason} = error ->
          {:halt, error}
      end
    end)
  end

  defp verify_provenance_coverage(_coverage, _requested, _source_count, _cells, _accepted_cells, _accepted_epochs),
    do: {:error, {:invalid_field, :provenance_coverage}}

  defp verify_coverage_entry(entry, index, context, accepted_cells, accepted_epochs) do
    fields = [:source, :cells_contributed, :cells_selected, :first_epoch, :last_epoch, :cells_absent]

    with {:ok, values} <- exact_fields(entry, fields, context),
         true <- values.source === index || {:error, {:invalid_field, {context, :source}}},
         :ok <- nonnegative_integer(values.cells_contributed, {context, :cells_contributed}),
         :ok <- nonnegative_integer(values.cells_selected, {context, :cells_selected}),
         :ok <- nonnegative_integer(values.cells_absent, {context, :cells_absent}),
         true <-
           (values.cells_contributed + values.cells_absent == accepted_cells and
              values.cells_selected <= values.cells_contributed) ||
             {:error, {:invalid_field, {context, :counts}}},
         {:ok, span} <- coverage_span(values, context),
         true <- span_on_accepted_epochs?(span, accepted_epochs) || {:error, {:invalid_field, {context, :span}}} do
      {:ok, %{contributed: values.cells_contributed, selected: values.cells_selected, span: span}}
    end
  end

  defp coverage_span(%{cells_contributed: 0, first_epoch: nil, last_epoch: nil}, _context), do: {:ok, nil}

  defp coverage_span(%{cells_contributed: contributed} = values, context) when contributed > 0 do
    with {:ok, first} <- merge_epoch_split(values.first_epoch, {context, :first_epoch}),
         {:ok, last} <- merge_epoch_split(values.last_epoch, {context, :last_epoch}),
         true <- first <= last || {:error, {:invalid_field, {context, :span}}} do
      {:ok, {first, last}}
    end
  end

  defp coverage_span(_values, context), do: {:error, {:invalid_field, {context, :span}}}

  defp span_on_accepted_epochs?(nil, _accepted_epochs), do: true

  defp span_on_accepted_epochs?({first, last}, accepted_epochs),
    do: MapSet.member?(accepted_epochs, first) and MapSet.member?(accepted_epochs, last)

  defp accumulate_coverage(cells, source_count) do
    empty = Map.new(0..(source_count - 1)//1, &{&1, %{contributed: 0, selected: 0, span: nil}})

    Enum.reduce(cells, empty, fn cell, acc ->
      members =
        [cell.position, cell.clock]
        |> Enum.reject(&is_nil/1)
        |> Enum.flat_map(& &1.members)
        |> Enum.uniq()

      selected = (cell.position || cell.clock).selected

      acc =
        Enum.reduce(members, acc, fn source, acc ->
          Map.update!(acc, source, fn entry ->
            span =
              case entry.span do
                nil -> {cell.split, cell.split}
                {first, last} -> {min(first, cell.split), max(last, cell.split)}
              end

            %{entry | contributed: entry.contributed + 1, span: span}
          end)
        end)

      if selected == nil,
        do: acc,
        else: Map.update!(acc, selected, &%{&1 | selected: &1.selected + 1})
    end)
  end

  # The split Julian date of a persisted merge epoch, which must be canonical
  # on a known time scale. An integer-nanosecond epoch is split from the civil
  # midnight before the J2000 origin, as the core states an SP3 epoch line.
  @merge_time_scales ~w(UTC TAI TT TCG TDB TCB GPST GST BDT GLONASST QZSST)

  defp merge_epoch_split(epoch, context) when is_map(epoch) do
    nanos_form = Map.has_key?(epoch, :nanos_since_j2000) or Map.has_key?(epoch, "nanos_since_j2000")
    fields = if nanos_form, do: [:time_scale, :nanos_since_j2000], else: [:time_scale, :jd_whole, :jd_fraction]

    with {:ok, values} <- exact_fields(epoch, fields, context),
         true <- values.time_scale in @merge_time_scales || {:error, {:invalid_field, {context, :time_scale}}},
         {:ok, split} <- epoch_split(values, context),
         :ok <- canonical_epoch(elem(split, 0), elem(split, 1), context) do
      {:ok, split}
    end
  end

  defp merge_epoch_split(_epoch, context), do: {:error, {:invalid_field, context}}

  defp epoch_split(%{time_scale: scale, nanos_since_j2000: nanos}, context) when is_integer(nanos) do
    case NIF.instant_split_julian_date({:nanos, scale, nanos}) do
      {:ok, split} -> {:ok, split}
      {:error, _refusal} -> {:error, {:invalid_field, {context, :nanos_since_j2000}}}
    end
  end

  defp epoch_split(%{nanos_since_j2000: _nanos}, context), do: {:error, {:invalid_field, {context, :nanos_since_j2000}}}
  defp epoch_split(%{jd_whole: jd_whole, jd_fraction: jd_fraction}, _context), do: {:ok, {jd_whole, jd_fraction}}

  defp verify_list(items, kind, verify) when is_list(items) do
    items
    |> Enum.with_index()
    |> Enum.reduce_while({:ok, []}, fn {item, index}, {:ok, verified} ->
      case verify.(item, {kind, index}) do
        {:ok, value} -> {:cont, {:ok, [value | verified]}}
        {:error, _reason} = error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, verified} -> {:ok, Enum.reverse(verified)}
      {:error, _reason} = error -> error
    end
  end

  defp verify_list(_items, kind, _verify), do: {:error, {:invalid_field, kind}}

  defp optional_source_indices([], _source_count, _field), do: :ok
  defp optional_source_indices(indices, source_count, field), do: source_indices(indices, source_count, field)

  defp map_value(map, key) when is_map(map), do: Map.get(map, key, Map.get(map, Atom.to_string(key)))
  defp map_value(_value, _key), do: nil

  defp label_string(value) when is_atom(value) and not is_nil(value), do: Atom.to_string(value)
  defp label_string(value) when is_binary(value), do: value
  defp label_string(_value), do: nil

  defp source_index(value, source_count, _field) when is_integer(value) and value >= 0 and value < source_count, do: :ok

  defp source_index(_value, _source_count, field), do: {:error, {:invalid_field, field}}

  defp optional_source_index(nil, _source_count, _field), do: :ok
  defp optional_source_index(value, source_count, field), do: source_index(value, source_count, field)

  # A decoded JSON map carries a label as a string.
  defp omission_reason(reason, allowed, field) when is_atom(reason) do
    if reason in allowed, do: :ok, else: {:error, {:invalid_field, field}}
  end

  defp omission_reason(reason, allowed, field) when is_binary(reason) do
    if reason in Enum.map(allowed, &Atom.to_string/1), do: :ok, else: {:error, {:invalid_field, field}}
  end

  defp omission_reason(_reason, _allowed, field), do: {:error, {:invalid_field, field}}

  defp verify_flags(flags, source_count, kind) when is_list(flags) do
    flags
    |> Enum.with_index()
    |> Enum.reduce_while({:ok, []}, fn {flag, index}, {:ok, verified} ->
      context = {kind, index}

      with {:ok, values} <- exact_fields(flag, [:satellite, :jd_whole, :jd_fraction, :sources], context),
           :ok <- satellite_id(values.satellite, {context, :satellite}),
           :ok <- canonical_epoch(values.jd_whole, values.jd_fraction, context),
           :ok <- source_indices(values.sources, source_count, {context, :sources}) do
        {:cont, {:ok, [values | verified]}}
      else
        {:error, _} = error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, verified} ->
        verified = Enum.reverse(verified)

        if ordered_unique_cells?(verified),
          do: {:ok, verified},
          else: {:error, {:invalid_field, kind}}

      {:error, _reason} = error ->
        error
    end
  end

  defp verify_flags(_flags, _source_count, kind), do: {:error, {:invalid_field, kind}}

  defp verify_agreement(agreement, source_count) when is_map(agreement) do
    fields = [:position_rms_m, :position_max_m, :clock_rms_s, :clock_max_s, :cells, :epochs]

    with {:ok, values} <- exact_fields(agreement, fields, :agreement),
         :ok <- optional_nonnegative_float(values.position_rms_m, {:agreement, :position_rms_m}),
         :ok <- optional_nonnegative_float(values.position_max_m, {:agreement, :position_max_m}),
         :ok <- optional_nonnegative_float(values.clock_rms_s, {:agreement, :clock_rms_s}),
         :ok <- optional_nonnegative_float(values.clock_max_s, {:agreement, :clock_max_s}),
         {:ok, cells} <- verify_agreement_cells(values.cells, source_count),
         {:ok, epochs} <- verify_agreement_epochs(values.epochs),
         :ok <- verify_agreement_consistency(%{values | cells: cells, epochs: epochs}) do
      {:ok, %{values | cells: cells, epochs: epochs}}
    end
  end

  defp verify_agreement(_agreement, _source_count), do: {:error, {:invalid_field, :agreement}}

  defp verify_agreement_cells(cells, source_count) when is_list(cells) do
    cells
    |> Enum.with_index()
    |> Enum.reduce_while({:ok, []}, fn {cell, index}, {:ok, verified} ->
      context = {:agreement_cell, index}

      fields = [
        :satellite,
        :jd_whole,
        :jd_fraction,
        :position_members,
        :position_rms_m,
        :position_max_m,
        :clock_members,
        :clock_rms_s,
        :clock_max_s
      ]

      with {:ok, values} <- exact_fields(cell, fields, context),
           :ok <- satellite_id(values.satellite, {context, :satellite}),
           :ok <- canonical_epoch(values.jd_whole, values.jd_fraction, context),
           :ok <- bounded_count(values.position_members, source_count, {context, :position_members}, true),
           :ok <- optional_nonnegative_float(values.position_rms_m, {context, :position_rms_m}),
           :ok <- optional_nonnegative_float(values.position_max_m, {context, :position_max_m}),
           :ok <- bounded_count(values.clock_members, source_count, {context, :clock_members}, true),
           :ok <- optional_nonnegative_float(values.clock_rms_s, {context, :clock_rms_s}),
           :ok <- optional_nonnegative_float(values.clock_max_s, {context, :clock_max_s}),
           :ok <- verify_position_metric_presence(values, context),
           :ok <- verify_clock_metric_presence(values, context),
           true <-
             (values.position_members > 0 or values.clock_members > 0) ||
               {:error, {:invalid_field, {context, :members}}},
           :ok <- verify_cell_dispersion(values, context) do
        {:cont, {:ok, [values | verified]}}
      else
        {:error, _} = error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, verified} ->
        verified = Enum.reverse(verified)

        if ordered_unique_cells?(verified),
          do: {:ok, verified},
          else: {:error, {:invalid_field, :agreement_cells}}

      {:error, _reason} = error ->
        error
    end
  end

  defp verify_agreement_cells(_cells, _source_count), do: {:error, {:invalid_field, :agreement_cells}}

  # An accepted cell carries a position, a clock, or both. A cell with no position
  # is a clock-only record: no position members and no position metrics.
  defp verify_position_metric_presence(%{position_members: 0, position_rms_m: nil, position_max_m: nil}, _context),
    do: :ok

  defp verify_position_metric_presence(%{position_members: members, position_rms_m: rms, position_max_m: max}, _context)
       when members > 0 and is_float(rms) and is_float(max), do: :ok

  defp verify_position_metric_presence(_values, context), do: {:error, {:invalid_field, {context, :position_metrics}}}

  defp verify_clock_metric_presence(%{clock_members: 0, clock_rms_s: nil, clock_max_s: nil}, _context), do: :ok

  defp verify_clock_metric_presence(%{clock_members: members, clock_rms_s: rms, clock_max_s: max}, _context)
       when members > 0 and is_float(rms) and is_float(max), do: :ok

  defp verify_clock_metric_presence(_values, context), do: {:error, {:invalid_field, {context, :clock_metrics}}}

  defp verify_agreement_epochs(epochs) when is_list(epochs) do
    epochs
    |> Enum.with_index()
    |> Enum.reduce_while({:ok, []}, fn {epoch, index}, {:ok, verified} ->
      context = {:agreement_epoch, index}
      fields = [:jd_whole, :jd_fraction, :satellites, :position_rms_m, :position_max_m, :clock_rms_s, :clock_max_s]

      with {:ok, values} <- exact_fields(epoch, fields, context),
           :ok <- canonical_epoch(values.jd_whole, values.jd_fraction, context),
           :ok <- nonnegative_integer(values.satellites, {context, :satellites}),
           :ok <- optional_nonnegative_float(values.position_rms_m, {context, :position_rms_m}),
           :ok <- optional_nonnegative_float(values.position_max_m, {context, :position_max_m}),
           :ok <- optional_nonnegative_float(values.clock_rms_s, {context, :clock_rms_s}),
           :ok <- optional_nonnegative_float(values.clock_max_s, {context, :clock_max_s}),
           :ok <- verify_optional_metric_pair(values.position_rms_m, values.position_max_m, {context, :position}),
           :ok <- verify_optional_metric_pair(values.clock_rms_s, values.clock_max_s, {context, :clock}) do
        {:cont, {:ok, [values | verified]}}
      else
        {:error, _} = error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, verified} ->
        verified = Enum.reverse(verified)

        if ordered_unique_epochs?(verified),
          do: {:ok, verified},
          else: {:error, {:invalid_field, :agreement_epochs}}

      {:error, _reason} = error ->
        error
    end
  end

  defp verify_agreement_epochs(_epochs), do: {:error, {:invalid_field, :agreement_epochs}}

  defp verify_cell_dispersion(values, context) do
    with :ok <- verify_optional_metric_pair(values.position_rms_m, values.position_max_m, {context, :position}),
         :ok <-
           verify_member_metric_bound(
             values.position_rms_m,
             values.position_max_m,
             values.position_members,
             {context, :position_dispersion}
           ),
         true <-
           (values.position_members != 1 or
              (values.position_rms_m == 0.0 and values.position_max_m == 0.0)) ||
             {:error, {:invalid_field, {context, :position_dispersion}}},
         :ok <- verify_optional_metric_pair(values.clock_rms_s, values.clock_max_s, {context, :clock}),
         :ok <-
           verify_member_metric_bound(
             values.clock_rms_s,
             values.clock_max_s,
             values.clock_members,
             {context, :clock_dispersion}
           ),
         true <-
           (values.clock_members != 1 or
              (values.clock_rms_s == 0.0 and values.clock_max_s == 0.0)) ||
             {:error, {:invalid_field, {context, :clock_dispersion}}} do
      :ok
    end
  end

  defp verify_member_metric_bound(nil, nil, 0, _context), do: :ok

  defp verify_member_metric_bound(rms, max, members, context)
       when is_float(rms) and is_float(max) and is_integer(members) and members > 0 do
    verify_member_metric_bound(rms, max, members, members, context)
  end

  defp verify_member_metric_bound(_rms, _max, _members, context), do: {:error, {:invalid_field, context}}

  defp verify_member_metric_bound(rms, max, members, upper_terms, context)
       when is_float(rms) and is_float(max) and is_integer(members) and members > 0 and is_integer(upper_terms) and
              upper_terms >= 0 and upper_terms <= members do
    square = max * max
    upper_sum = repeated_float_sum(square, upper_terms)
    lower_rms = :math.sqrt(square / members)
    upper_rms = :math.sqrt(upper_sum / members)

    if finite_number?(lower_rms) and finite_number?(upper_rms) and rms >= lower_rms and rms <= upper_rms,
      do: :ok,
      else: {:error, {:invalid_field, context}}
  rescue
    ArithmeticError -> {:error, {:invalid_field, context}}
  end

  defp repeated_float_sum(_value, 0), do: 0.0
  defp repeated_float_sum(value, terms), do: Enum.reduce(1..terms, 0.0, fn _term, sum -> sum + value end)

  defp verify_metric_pair(rms, max, _context) when is_float(rms) and is_float(max), do: :ok
  defp verify_metric_pair(_rms, _max, context), do: {:error, {:invalid_field, context}}

  defp verify_optional_metric_pair(nil, nil, _context), do: :ok
  defp verify_optional_metric_pair(rms, max, context), do: verify_metric_pair(rms, max, context)

  defp verify_agreement_consistency(agreement) do
    expected = agreement_aggregate(agreement.cells)
    expected_epochs = agreement_epoch_aggregates(agreement.cells)

    aggregate_matches =
      Enum.all?([:position_rms_m, :position_max_m, :clock_rms_s, :clock_max_s], fn field ->
        exact_number?(Map.fetch!(agreement, field), Map.fetch!(expected, field))
      end)

    if aggregate_matches and agreement.epochs == expected_epochs,
      do: :ok,
      else: {:error, :merge_agreement_mismatch}
  end

  defp agreement_aggregate(cells) do
    %{
      position_rms_m:
        cells
        |> Enum.filter(&(&1.position_members >= 2))
        |> Enum.map(&{&1.position_rms_m, &1.position_members})
        |> pooled_rms(),
      position_max_m:
        cells
        |> Enum.filter(&(&1.position_members > 0))
        |> Enum.map(& &1.position_max_m)
        |> optional_max(),
      clock_rms_s:
        cells
        |> Enum.filter(&(&1.clock_members >= 2))
        |> Enum.map(&{&1.clock_rms_s, &1.clock_members})
        |> pooled_rms(),
      clock_max_s:
        cells
        |> Enum.filter(&(&1.clock_members > 0))
        |> Enum.map(& &1.clock_max_s)
        |> optional_max()
    }
  end

  defp agreement_epoch_aggregates(cells) do
    cells
    |> Enum.chunk_by(&epoch_key/1)
    |> Enum.map(fn epoch_cells ->
      first = hd(epoch_cells)
      multi_position = Enum.filter(epoch_cells, &(&1.position_members >= 2))
      multi_clock = Enum.filter(epoch_cells, &(&1.clock_members >= 2))

      %{
        jd_whole: first.jd_whole,
        jd_fraction: first.jd_fraction,
        satellites: length(multi_position),
        position_rms_m: pooled_rms(Enum.map(multi_position, &{&1.position_rms_m, &1.position_members})),
        position_max_m: optional_max(Enum.map(multi_position, & &1.position_max_m)),
        clock_rms_s: pooled_rms(Enum.map(multi_clock, &{&1.clock_rms_s, &1.clock_members})),
        clock_max_s: optional_max(Enum.map(multi_clock, & &1.clock_max_s))
      }
    end)
  end

  defp pooled_rms([]), do: nil

  defp pooled_rms(metrics) do
    {sum_squares, members} =
      Enum.reduce(metrics, {0.0, 0}, fn {rms, count}, {sum_squares, members} ->
        {sum_squares + rms * rms * count, members + count}
      end)

    :math.sqrt(sum_squares / members)
  end

  defp optional_max([]), do: nil
  defp optional_max(values), do: Enum.max(values)

  defp exact_number?(nil, nil), do: true
  defp exact_number?(left, right) when is_float(left) and is_float(right), do: left == right
  defp exact_number?(_left, _right), do: false

  defp verify_merge_result_consistency(
         quarantined,
         single_source,
         position_outliers,
         clock_outliers,
         agreement,
         source_count,
         policy,
         audited
       ) do
    cells = Map.new(agreement.cells, &{cell_key(&1), &1})
    quarantined_by_key = Map.new(quarantined, &{cell_key(&1), &1})
    single_by_key = Map.new(single_source, &{cell_key(&1), &1})
    position_by_key = Map.new(position_outliers, &{cell_key(&1), &1})
    clock_by_key = Map.new(clock_outliers, &{cell_key(&1), &1})

    accepted_keys = cells |> Map.keys() |> MapSet.new()
    quarantined_keys = quarantined_by_key |> Map.keys() |> MapSet.new()
    single_keys = single_by_key |> Map.keys() |> MapSet.new()
    position_keys = position_by_key |> Map.keys() |> MapSet.new()
    clock_keys = clock_by_key |> Map.keys() |> MapSet.new()

    # Clock consensus is reached independently of position. A cell whose
    # position is quarantined is still written, as a clock-only record, when its
    # clocks agree, and carries that clock's single-source or outlier flag; its
    # position is never also accepted or given a position outlier.
    quarantined_written = MapSet.intersection(quarantined_keys, accepted_keys)
    # A clock refusal writes no clock, so its flag can sit on a cell that was not
    # written at all.
    unwritten_clock_flags = MapSet.difference(clock_keys, accepted_keys)
    # A single-source flag on a cell with a position names that position, and a
    # clock-only record can add clocks from sources that gave no position, so
    # clock outliers can sit beside it. On a clock-only cell the flag names the
    # one clock, which then has no outlier.
    single_with_clock_outliers = MapSet.intersection(single_keys, clock_keys)

    with true <-
           Enum.all?(quarantined, &(length(&1.sources) >= 2)) ||
             {:error, :invalid_quarantined_flags},
         true <-
           (quarantined == [] or contested_minimum(policy) >= 2) ||
             {:error, :invalid_quarantined_consensus},
         true <-
           Enum.all?(single_source, &(length(&1.sources) == 1)) ||
             {:error, :invalid_single_source_flags},
         true <-
           (MapSet.disjoint?(quarantined_keys, position_keys) and
              Enum.all?(quarantined_written, &(Map.fetch!(cells, &1).position_members == 0))) ||
             {:error, :contradictory_quarantined_flags},
         true <-
           (MapSet.subset?(single_keys, accepted_keys) and
              MapSet.subset?(position_keys, accepted_keys) and
              Enum.all?(unwritten_clock_flags, &clock_refusal?(Map.fetch!(clock_by_key, &1), policy))) ||
             {:error, :orphaned_merge_flags},
         true <-
           (MapSet.disjoint?(single_keys, position_keys) and
              Enum.all?(single_with_clock_outliers, &(Map.fetch!(cells, &1).position_members == 1))) ||
             {:error, :contradictory_single_source_flags},
         :ok <- verify_agreement_policy(agreement.cells, policy),
         :ok <-
           verify_epoch_grid(
             quarantined ++
               single_source ++
               position_outliers ++ clock_outliers ++ agreement.cells ++ agreement.epochs ++ audited.grid,
             policy.epoch_interval_s
           ),
         :ok <-
           verify_precedence_flags(
             quarantined,
             single_source,
             position_outliers,
             clock_outliers,
             policy
           ),
         :ok <- verify_accepted_cell_flags(cells, single_by_key, position_by_key, clock_by_key, source_count, policy),
         :ok <-
           verify_single_source_report(
             source_count,
             cells,
             single_by_key,
             quarantined,
             position_outliers,
             clock_outliers
           ) do
      verify_report_systems(
        quarantined ++ single_source ++ position_outliers ++ clock_outliers ++ audited.records,
        agreement.cells,
        policy
      )
    end
  end

  defp verify_single_source_report(1, cells, single_source, quarantined, position_outliers, clock_outliers) do
    if quarantined == [] and position_outliers == [] and clock_outliers == [] and
         MapSet.new(Map.keys(cells)) == MapSet.new(Map.keys(single_source)) and
         Enum.all?(cells, fn {_key, cell} ->
           (cell.position_members == 1 and cell.clock_members <= 1) or
             (cell.position_members == 0 and cell.clock_members == 1)
         end),
       do: :ok,
       else: {:error, :invalid_single_product_merge_report}
  end

  defp verify_single_source_report(
         _source_count,
         _cells,
         _single_source,
         _quarantined,
         _position_outliers,
         _clock_outliers
       ), do: :ok

  defp verify_accepted_cell_flags(cells, single, position_outliers, clock_outliers, source_count, policy) do
    Enum.reduce_while(cells, :ok, fn {key, cell}, :ok ->
      single_flag = Map.get(single, key)
      position_flag = Map.get(position_outliers, key)
      clock_flag = Map.get(clock_outliers, key)

      with :ok <- verify_position_cell_flags(cell, single_flag, position_flag, clock_flag, source_count, policy),
           :ok <- verify_clock_cell_flags(cell, clock_flag, source_count, policy) do
        {:cont, :ok}
      else
        {:error, _reason} = error -> {:halt, error}
      end
    end)
  end

  # A clock-only cell carries no position, so no position flag describes it. Its
  # single-source flag names the one clock it was given, and a single clock with
  # neither that flag nor a clock outlier is unexplained.
  defp verify_position_cell_flags(%{position_members: 0} = cell, single, outlier, clock_outlier, _source_count, _policy) do
    cond do
      outlier != nil ->
        {:error, :invalid_position_outlier}

      single != nil and cell.clock_members != 1 ->
        {:error, :contradictory_single_source_flags}

      cell.clock_members == 1 and is_nil(single) and is_nil(clock_outlier) ->
        {:error, :unexplained_single_member_cell}

      true ->
        :ok
    end
  end

  defp verify_position_cell_flags(cell, single, outlier, _clock_outlier, source_count, policy) do
    required = contested_minimum(policy)

    cond do
      single != nil and (cell.position_members != 1 or outlier != nil) ->
        {:error, :contradictory_single_source_flags}

      outlier != nil and source_count < 2 ->
        {:error, :invalid_position_outlier}

      outlier != nil and cell.position_members + length(outlier.sources) > source_count ->
        {:error, :invalid_position_outlier}

      outlier != nil and cell.position_members < required ->
        {:error, :invalid_position_outlier_consensus}

      cell.position_members == 1 and is_nil(single) and is_nil(outlier) ->
        {:error, :unexplained_single_member_cell}

      cell.position_members > 1 and single != nil ->
        {:error, :invalid_single_source_flags}

      cell.position_members > 1 and cell.position_members < policy.min_agree ->
        {:error, :invalid_position_consensus}

      true ->
        :ok
    end
  end

  defp verify_clock_cell_flags(cell, outlier, source_count, policy) do
    required = contested_minimum(policy)

    cond do
      is_nil(outlier) ->
        if cell.clock_members > 1 and cell.clock_members < policy.min_agree,
          do: {:error, :invalid_clock_consensus},
          else: :ok

      source_count < 2 ->
        {:error, :invalid_clock_outlier}

      cell.clock_members > 0 and cell.clock_members + length(outlier.sources) > source_count ->
        {:error, :invalid_clock_outlier}

      cell.clock_members > 0 and cell.clock_members < required ->
        {:error, :invalid_clock_outlier_consensus}

      cell.clock_members == 0 and not clock_refusal?(outlier, policy) ->
        {:error, :invalid_clock_outlier}

      true ->
        :ok
    end
  end

  # Precedence with outlier rejection refuses a contested clock whose largest
  # agreeing cluster is too small, and flags every clock it was offered, two or
  # more. No clock is written for that cell.
  defp clock_refusal?(flag, policy) do
    policy.combine == "precedence" and not is_nil(policy.outlier_reject) and length(flag.sources) >= 2
  end

  defp contested_minimum(%{combine: "precedence", outlier_reject: outlier, min_agree: minimum})
       when not is_nil(outlier), do: max(minimum, 2)

  defp contested_minimum(%{min_agree: minimum}), do: minimum

  # Mean combination uses a naive floating sum/divide in core. Its roundoff can
  # scale with unpersisted absolute source coordinates, so a report alone cannot
  # prove a safe tolerance bound for the resulting dispersion.
  defp verify_agreement_policy(_cells, %{combine: "mean"}), do: :ok

  defp verify_agreement_policy(cells, %{combine: "precedence"} = policy) do
    {position_tolerance, clock_tolerance} = effective_agreement_tolerances(policy)

    Enum.reduce_while(cells, :ok, fn cell, :ok ->
      case verify_selected_member_dispersion(cell, true, true) do
        :ok ->
          cond do
            not is_nil(cell.position_max_m) and cell.position_max_m > position_tolerance ->
              {:halt, {:error, :position_agreement_exceeds_policy}}

            not is_nil(cell.clock_max_s) and cell.clock_max_s > clock_tolerance ->
              {:halt, {:error, :clock_agreement_exceeds_policy}}

            true ->
              {:cont, :ok}
          end

        {:error, _reason} = error ->
          {:halt, error}
      end
    end)
  end

  defp verify_agreement_policy(cells, %{combine: "median"} = policy) do
    Enum.reduce_while(cells, :ok, fn cell, :ok ->
      case verify_selected_member_dispersion(cell, false, rem(cell.clock_members, 2) == 1) do
        :ok ->
          cond do
            not is_nil(cell.position_max_m) and
                not within_scaled_relative_policy_bound?(
                  cell.position_max_m,
                  policy.position_tolerance_m,
                  :math.sqrt(3.0)
                ) ->
              {:halt, {:error, :position_agreement_exceeds_policy}}

            not is_nil(cell.clock_max_s) and
                not within_scaled_relative_policy_bound?(cell.clock_max_s, policy.clock_tolerance_s, 1.0) ->
              {:halt, {:error, :clock_agreement_exceeds_policy}}

            true ->
              {:cont, :ok}
          end

        {:error, _reason} = error ->
          {:halt, error}
      end
    end)
  end

  defp verify_selected_member_dispersion(cell, position_selects_member, clock_selects_member) do
    with :ok <- verify_selected_position_dispersion(cell, position_selects_member) do
      verify_selected_clock_dispersion(cell, clock_selects_member)
    end
  end

  defp verify_selected_position_dispersion(_cell, false), do: :ok
  defp verify_selected_position_dispersion(%{position_members: 0}, true), do: :ok

  defp verify_selected_position_dispersion(cell, true) do
    verify_member_metric_bound(
      cell.position_rms_m,
      cell.position_max_m,
      cell.position_members,
      cell.position_members - 1,
      :selected_position_dispersion
    )
  end

  defp verify_selected_clock_dispersion(_cell, false), do: :ok
  defp verify_selected_clock_dispersion(%{clock_members: 0}, true), do: :ok

  defp verify_selected_clock_dispersion(cell, true) do
    verify_member_metric_bound(
      cell.clock_rms_s,
      cell.clock_max_s,
      cell.clock_members,
      cell.clock_members - 1,
      :selected_clock_dispersion
    )
  end

  defp effective_agreement_tolerances(%{
         combine: "precedence",
         outlier_reject: %{position_tolerance_m: position, clock_tolerance_s: clock}
       }), do: {position, clock}

  defp effective_agreement_tolerances(policy), do: {policy.position_tolerance_m, policy.clock_tolerance_s}

  defp within_scaled_relative_policy_bound?(value, bound, _scale) when bound == 0.0, do: value == 0.0

  defp within_scaled_relative_policy_bound?(value, bound, scale) do
    value / (scale * (1.0 + 1.0e-12)) <= bound
  end

  defp verify_epoch_grid([], _interval), do: :ok

  defp verify_epoch_grid(records, interval) do
    keyed_epochs = Enum.map(records, &{j2000_second_key(&1), epoch_key(&1)})

    with :ok <- verify_epoch_aliases(keyed_epochs) do
      verify_epoch_cadence(keyed_epochs, interval)
    end
  end

  defp verify_epoch_aliases(keyed_epochs) do
    aliased =
      keyed_epochs
      |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
      |> Enum.any?(fn {_key, epochs} -> MapSet.size(MapSet.new(epochs)) > 1 end)

    if aliased, do: {:error, :merge_report_epoch_alias_mismatch}, else: :ok
  end

  defp verify_epoch_cadence(_keyed_epochs, nil), do: :ok

  defp verify_epoch_cadence(keyed_epochs, interval) do
    keys = Enum.map(keyed_epochs, &elem(&1, 0))
    anchor = hd(keys)
    step = round(interval)

    if Enum.all?(keys, &(rem(&1 - anchor, step) == 0)),
      do: :ok,
      else: {:error, :merge_report_epoch_grid_mismatch}
  end

  # `canonical_epoch/3` has admitted the pair, as a UTC label where it is one, so
  # it has a whole second.
  defp j2000_second_key(value) do
    {:ok, second} = NIF.instant_floor_j2000_second({:julian_date, "UTC", value.jd_whole, value.jd_fraction})
    second
  end

  defp verify_precedence_flags(_quarantined, _single_source, _position_outliers, _clock_outliers, %{combine: combine})
       when combine != "precedence", do: :ok

  defp verify_precedence_flags(quarantined, single_source, position_outliers, clock_outliers, policy) do
    if not is_nil(policy.outlier_reject) or
         Enum.all?(position_outliers ++ clock_outliers, &(0 not in &1.sources)) do
      verify_satellite_arc_flags(
        quarantined,
        single_source,
        position_outliers,
        clock_outliers,
        policy
      )
    else
      {:error, :precedence_outlier_contains_preferred_source}
    end
  end

  defp verify_satellite_arc_flags(_quarantined, _single_source, _position_outliers, _clock_outliers, %{
         precedence_scope: scope
       })
       when scope != "satellite_arc", do: :ok

  defp verify_satellite_arc_flags(quarantined, single_source, position_outliers, clock_outliers, policy) do
    all_flags = quarantined ++ single_source ++ position_outliers ++ clock_outliers

    single_source
    |> Enum.group_by(& &1.satellite)
    |> Enum.reduce_while(:ok, fn {satellite, flags}, :ok ->
      owners = flags |> Enum.map(&hd(&1.sources)) |> Enum.uniq()

      mentioned_sources =
        all_flags
        |> Enum.filter(&(&1.satellite == satellite))
        |> Enum.flat_map(& &1.sources)

      with [owner] <- owners,
           true <- Enum.all?(mentioned_sources, &(&1 >= owner)),
           true <-
             not is_nil(policy.outlier_reject) or
               Enum.all?(position_outliers ++ clock_outliers, fn flag ->
                 flag.satellite != satellite or owner not in flag.sources
               end) do
        {:cont, :ok}
      else
        _other -> {:halt, {:error, :satellite_arc_precedence_mismatch}}
      end
    end)
  end

  defp verify_report_systems(flags, cells, %{systems: []}), do: verify_report_systems(flags, cells, nil)
  defp verify_report_systems(_flags, _cells, nil), do: :ok

  defp verify_report_systems(flags, cells, %{systems: systems}) do
    if Enum.all?(flags ++ cells, &(String.first(&1.satellite) in systems)),
      do: :ok,
      else: {:error, :merge_report_system_mismatch}
  end

  defp verify_frame_reconciliations(reconciliations, source_count) when is_list(reconciliations) do
    reconciliations
    |> Enum.with_index()
    |> Enum.reduce_while({:ok, []}, fn {reconciliation, index}, {:ok, verified} ->
      case verify_frame_reconciliation(reconciliation, source_count, index) do
        {:ok, values} -> {:cont, {:ok, [values | verified]}}
        {:error, _} = error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, verified} ->
        verified = Enum.reverse(verified)

        if strictly_ascending?(Enum.map(verified, & &1.source_index)),
          do: {:ok, verified},
          else: {:error, {:invalid_field, :frame_reconciliations}}

      {:error, _reason} = error ->
        error
    end
  end

  defp verify_frame_reconciliations(_reconciliations, _source_count),
    do: {:error, {:invalid_field, :frame_reconciliations}}

  defp verify_frame_reconciliation(reconciliation, source_count, index) do
    context = {:frame_reconciliation, index}

    fields = [
      :source_index,
      :source_label,
      :target_label,
      :method,
      :asserted_label_set,
      :source_frame,
      :target_frame,
      :catalog_source_frame,
      :catalog_target_frame,
      :catalog_inverse,
      :reference_epoch_year,
      :parameters,
      :rates,
      :provenance,
      :epoch_year_span,
      :records_affected,
      :identity
    ]

    with {:ok, values} <- exact_fields(reconciliation, fields, context),
         :ok <- nonreference_source_index(values.source_index, source_count, {context, :source_index}),
         :ok <- trimmed_nonempty_binary(values.source_label, {context, :source_label}),
         :ok <- trimmed_nonempty_binary(values.target_label, {context, :target_label}),
         true <- values.source_label != values.target_label || {:error, {:invalid_field, {context, :labels}}},
         {:ok, method} <- reconciliation_method(values.method, {context, :method}),
         :ok <- optional_label_set(values.asserted_label_set, {context, :asserted_label_set}),
         :ok <- optional_terrestrial_frame(values.source_frame, {context, :source_frame}),
         :ok <- optional_terrestrial_frame(values.target_frame, {context, :target_frame}),
         :ok <- optional_terrestrial_frame(values.catalog_source_frame, {context, :catalog_source_frame}),
         :ok <- optional_terrestrial_frame(values.catalog_target_frame, {context, :catalog_target_frame}),
         true <- is_boolean(values.catalog_inverse) || {:error, {:invalid_field, {context, :catalog_inverse}}},
         :ok <- optional_float(values.reference_epoch_year, {context, :reference_epoch_year}),
         {:ok, parameters} <- persisted_transform(values.parameters, :parameters, context),
         {:ok, rates} <- persisted_transform(values.rates, :rates, context),
         :ok <- optional_binary(values.provenance, {context, :provenance}),
         :ok <- optional_epoch_span(values.epoch_year_span, {context, :epoch_year_span}),
         :ok <- nonnegative_integer(values.records_affected, {context, :records_affected}),
         true <- is_boolean(values.identity) || {:error, {:invalid_field, {context, :identity}}} do
      {:ok, %{values | method: method, parameters: parameters, rates: rates}}
    end
  end

  defp verify_frame_reconciliation_consistency(reconciliations, policy) do
    target_labels = reconciliations |> Enum.map(& &1.target_label) |> Enum.uniq()

    if length(target_labels) <= 1 do
      Enum.reduce_while(reconciliations, :ok, fn reconciliation, :ok ->
        case verify_frame_reconciliation_method(reconciliation, policy) do
          :ok -> {:cont, :ok}
          {:error, _reason} = error -> {:halt, error}
        end
      end)
    else
      {:error, :frame_reconciliation_target_mismatch}
    end
  end

  defp verify_frame_reconciliation_method(%{method: :asserted_equivalence} = value, policy) do
    empty_helmert_fields = [
      value.source_frame,
      value.target_frame,
      value.catalog_source_frame,
      value.catalog_target_frame,
      value.reference_epoch_year,
      value.parameters,
      value.rates,
      value.provenance,
      value.epoch_year_span
    ]

    expected_label_set =
      Enum.find(policy.asserted_frame_label_sets, fn labels ->
        value.source_label in labels and value.target_label in labels
      end)

    if is_list(value.asserted_label_set) and
         value.source_label in value.asserted_label_set and
         value.target_label in value.asserted_label_set and
         value.asserted_label_set == expected_label_set and
         Enum.all?(empty_helmert_fields, &is_nil/1) and
         value.catalog_inverse == false and value.identity == true do
      :ok
    else
      {:error, :invalid_asserted_frame_reconciliation}
    end
  end

  defp verify_frame_reconciliation_method(%{method: :helmert} = value, policy) do
    source_frame = sp3_frame_for_label(value.source_label)
    target_frame = sp3_frame_for_label(value.target_label)

    assertion_wins =
      Enum.any?(policy.asserted_frame_label_sets, fn labels ->
        value.source_label in labels and value.target_label in labels
      end)

    with true <- policy.helmert || {:error, :helmert_frame_reconciliation_not_enabled},
         true <- not assertion_wins || {:error, :helmert_frame_reconciliation_preempted},
         true <- (not is_nil(source_frame) and source_frame == value.source_frame) || {:error, :invalid_source_frame},
         true <- (not is_nil(target_frame) and target_frame == value.target_frame) || {:error, :invalid_target_frame},
         true <- is_nil(value.asserted_label_set) || {:error, :invalid_helmert_frame_reconciliation},
         true <- value.identity == (source_frame == target_frame) || {:error, :invalid_helmert_identity},
         true <-
           (value.records_affected == 0 or not is_nil(value.epoch_year_span)) ||
             {:error, :missing_helmert_epoch_span} do
      verify_helmert_catalog(value)
    else
      {:error, _reason} = error -> error
      _other -> {:error, :invalid_helmert_frame_reconciliation}
    end
  end

  defp verify_helmert_catalog(%{identity: true} = value) do
    fields = [
      value.catalog_source_frame,
      value.catalog_target_frame,
      value.reference_epoch_year,
      value.parameters,
      value.rates,
      value.provenance
    ]

    if value.catalog_inverse == false and Enum.all?(fields, &is_nil/1),
      do: :ok,
      else: {:error, :invalid_identity_helmert_catalog}
  end

  defp verify_helmert_catalog(%{identity: false} = value) do
    {catalog_from, catalog_to} =
      if value.catalog_inverse,
        do: {value.target_frame, value.source_frame},
        else: {value.source_frame, value.target_frame}

    with true <-
           (value.catalog_source_frame == catalog_from and value.catalog_target_frame == catalog_to) ||
             {:error, :invalid_helmert_catalog_orientation},
         {:ok, catalog} <- NIF.frame_catalog_entry(catalog_from, catalog_to),
         true <- value.reference_epoch_year == catalog.reference_epoch_year || {:error, :invalid_helmert_catalog},
         true <- value.parameters == catalog_parameters(catalog.parameters) || {:error, :invalid_helmert_catalog},
         true <- value.rates == catalog_rates(catalog.rates) || {:error, :invalid_helmert_catalog},
         true <- value.provenance == catalog.provenance || {:error, :invalid_helmert_catalog} do
      :ok
    else
      {:error, _reason} = error -> error
      _other -> {:error, :invalid_helmert_catalog}
    end
  end

  defp catalog_parameters(parameters) do
    %{
      translation_mm: Tuple.to_list(parameters.translation_mm),
      scale_ppb: parameters.scale_ppb,
      rotation_mas: Tuple.to_list(parameters.rotation_mas)
    }
  end

  defp catalog_rates(rates) do
    %{
      translation_mm_per_year: Tuple.to_list(rates.translation_mm_per_year),
      scale_ppb_per_year: rates.scale_ppb_per_year,
      rotation_mas_per_year: Tuple.to_list(rates.rotation_mas_per_year)
    }
  end

  defp sp3_frame_for_label(label) when label in ["ITRF2020", "ITRF20", "IGS20", "IGc20"], do: "ITRF2020"
  defp sp3_frame_for_label(label) when label in ["ITRF2014", "ITRF14", "IGS14", "IGb14"], do: "ITRF2014"
  defp sp3_frame_for_label(label) when label in ["ITRF2008", "ITRF08", "IGS08", "IGb08"], do: "ITRF2008"
  defp sp3_frame_for_label(_label), do: nil

  defp reconciliation_method(value, _field) when value in [:asserted_equivalence, "asserted_equivalence"],
    do: {:ok, :asserted_equivalence}

  defp reconciliation_method(value, _field) when value in [:helmert, "helmert"], do: {:ok, :helmert}

  defp reconciliation_method(_value, field), do: {:error, {:invalid_field, field}}

  defp optional_label_set(nil, _field), do: :ok

  defp optional_label_set(labels, field) when is_list(labels) do
    if length(labels) >= 2 and
         Enum.all?(labels, &(is_binary(&1) and &1 != "" and String.trim(&1) == &1)) and
         labels == labels |> Enum.uniq() |> Enum.sort(),
       do: :ok,
       else: {:error, {:invalid_field, field}}
  end

  defp optional_label_set(_labels, field), do: {:error, {:invalid_field, field}}

  defp persisted_transform(nil, _kind, _context), do: {:ok, nil}

  defp persisted_transform(transform, kind, context) when is_map(transform) do
    {translation, scale, rotation} =
      case kind do
        :parameters -> {:translation_mm, :scale_ppb, :rotation_mas}
        :rates -> {:translation_mm_per_year, :scale_ppb_per_year, :rotation_mas_per_year}
      end

    with {:ok, values} <- exact_fields(transform, [translation, scale, rotation], {context, kind}),
         :ok <- float_vector(Map.fetch!(values, translation), {context, kind, translation}),
         :ok <- finite_float(Map.fetch!(values, scale), {context, kind, scale}),
         :ok <- float_vector(Map.fetch!(values, rotation), {context, kind, rotation}) do
      {:ok, values}
    end
  end

  defp persisted_transform(_transform, kind, context), do: {:error, {:invalid_field, {context, kind}}}

  defp optional_epoch_span(nil, _field), do: :ok

  defp optional_epoch_span([first, last], field) do
    with :ok <- finite_float(first, field),
         :ok <- finite_float(last, field),
         true <-
           (first >= 0.0 and first < 10_000.0 and last >= 0.0 and last < 10_000.0 and first <= last) ||
             {:error, {:invalid_field, field}} do
      :ok
    end
  end

  defp optional_epoch_span(_span, field), do: {:error, {:invalid_field, field}}

  defp source_indices(indices, source_count, field) when is_list(indices) and indices != [] do
    if Enum.all?(indices, &(is_integer(&1) and &1 >= 0 and &1 < source_count)) and
         strictly_ascending?(indices),
       do: :ok,
       else: {:error, {:invalid_field, field}}
  end

  defp source_indices(_indices, _source_count, field), do: {:error, {:invalid_field, field}}

  defp nonreference_source_index(value, source_count, _field)
       when is_integer(value) and value > 0 and value < source_count, do: :ok

  defp nonreference_source_index(_value, _source_count, field), do: {:error, {:invalid_field, field}}

  defp bounded_count(value, maximum, _field, allow_zero)
       when is_integer(value) and value <= maximum and ((allow_zero and value >= 0) or value > 0), do: :ok

  defp bounded_count(_value, _maximum, field, _allow_zero), do: {:error, {:invalid_field, field}}

  defp canonical_epoch(jd_whole, jd_fraction, context) do
    with :ok <- finite_float(jd_whole, {context, :jd_whole}),
         true <-
           (jd_whole >= 1_721_059.5 and jd_whole <= 5_373_483.5 and
              jd_whole - Float.floor(jd_whole) == 0.5) ||
             {:error, {:invalid_field, {context, :jd_whole}}},
         :ok <- finite_float(jd_fraction, {context, :jd_fraction}),
         true <-
           ((jd_fraction >= 0.0 and jd_fraction < 1.0) or NIF.utc_split_is_leap_label(jd_whole, jd_fraction)) ||
             {:error, {:invalid_field, {context, :jd_fraction}}} do
      :ok
    end
  end

  defp ordered_unique_cells?(records), do: strictly_ascending?(Enum.map(records, &cell_key/1))
  defp ordered_unique_epochs?(records), do: strictly_ascending?(Enum.map(records, &epoch_key/1))

  defp cell_key(value) do
    <<system::binary-size(1), prn::binary>> = value.satellite
    {value.jd_whole, value.jd_fraction, gnss_system_order(system), String.to_integer(prn)}
  end

  defp epoch_key(value), do: {value.jd_whole, value.jd_fraction}

  defp gnss_system_order("G"), do: 0
  defp gnss_system_order("R"), do: 1
  defp gnss_system_order("E"), do: 2
  defp gnss_system_order("C"), do: 3
  defp gnss_system_order("J"), do: 4
  defp gnss_system_order("I"), do: 5
  defp gnss_system_order("S"), do: 6

  defp strictly_ascending?([]), do: true
  defp strictly_ascending?([_value]), do: true
  defp strictly_ascending?([first, second | rest]), do: first < second and strictly_ascending?([second | rest])

  defp satellite_id(value, _field) when is_binary(value) do
    case Regex.run(~r/^([GRECJIS])([0-9]{2})$/, value) do
      [^value, _system, prn] ->
        # The shared satellite-token range, `01`..`99` for every constellation.
        if String.to_integer(prn) in 1..99,
          do: :ok,
          else: {:error, :invalid_satellite_id}

      _other ->
        {:error, :invalid_satellite_id}
    end
  end

  defp satellite_id(_value, field), do: {:error, {:invalid_field, field}}

  defp float_vector(values, field) when is_list(values) and length(values) == 3 do
    if Enum.all?(values, &(finite_float(&1, field) == :ok)), do: :ok, else: {:error, {:invalid_field, field}}
  end

  defp float_vector(_values, field), do: {:error, {:invalid_field, field}}

  defp finite_float(value, _field) when is_float(value) and value - value == 0.0, do: :ok
  defp finite_float(_value, field), do: {:error, {:invalid_field, field}}
  defp optional_finite_float(nil, _field), do: :ok
  defp optional_finite_float(value, field), do: finite_float(value, field)

  defp finite_number?(value) when is_float(value), do: value - value == 0.0

  defp optional_float(nil, _field), do: :ok
  defp optional_float(value, field), do: finite_float(value, field)

  defp nonnegative_float(value, field) when is_float(value) and value >= 0.0, do: finite_float(value, field)
  defp nonnegative_float(_value, field), do: {:error, {:invalid_field, field}}

  defp optional_nonnegative_float(nil, _field), do: :ok
  defp optional_nonnegative_float(value, field), do: nonnegative_float(value, field)

  defp trimmed_nonempty_binary(value, field) do
    with :ok <- nonempty_binary(value, field),
         true <- String.trim(value) == value || {:error, {:invalid_field, field}} do
      :ok
    end
  end

  defp optional_terrestrial_frame(nil, _field), do: :ok

  defp optional_terrestrial_frame(value, _field) when value in ["ITRF2020", "ITRF2014", "ITRF2008"], do: :ok

  defp optional_terrestrial_frame(_value, field), do: {:error, {:invalid_field, field}}

  defp exact_fields(map, fields, context) when is_map(map) do
    allowed = MapSet.new(Enum.flat_map(fields, &[&1, Atom.to_string(&1)]))

    unknown =
      Enum.reduce_while(Map.keys(map), :none, fn key, :none ->
        if MapSet.member?(allowed, key), do: {:cont, :none}, else: {:halt, {:some, key}}
      end)

    duplicate = Enum.find(fields, &(Map.has_key?(map, &1) and Map.has_key?(map, Atom.to_string(&1))))

    if unknown == :none and is_nil(duplicate) do
      Enum.reduce_while(fields, {:ok, %{}}, fn field, {:ok, values} ->
        case Map.fetch(map, field) do
          {:ok, value} ->
            {:cont, {:ok, Map.put(values, field, value)}}

          :error ->
            case Map.fetch(map, Atom.to_string(field)) do
              {:ok, value} -> {:cont, {:ok, Map.put(values, field, value)}}
              :error -> {:halt, {:error, {:missing_field, context, field}}}
            end
        end
      end)
    else
      field = if match?({:some, _key}, unknown), do: elem(unknown, 1), else: duplicate
      {:error, {:unknown_or_duplicate_field, context, field}}
    end
  end

  defp exact_fields(_map, _fields, context), do: {:error, {:invalid_field, context}}

  defp exact_value(value, expected, _field) when value === expected, do: :ok
  defp exact_value(_value, _expected, field), do: {:error, {:invalid_field, field}}

  defp nonempty_binary(value, _field) when is_binary(value) and byte_size(value) > 0, do: :ok
  defp nonempty_binary(_value, field), do: {:error, {:invalid_field, field}}

  defp optional_binary(nil, _field), do: :ok
  defp optional_binary(value, field), do: nonempty_binary(value, field)

  defp positive_integer(value, _field) when is_integer(value) and value > 0, do: :ok
  defp positive_integer(_value, field), do: {:error, {:invalid_field, field}}

  defp nonnegative_integer(value, _field) when is_integer(value) and value >= 0, do: :ok
  defp nonnegative_integer(_value, field), do: {:error, {:invalid_field, field}}

  defp optional_nonnegative_integer(nil, _field), do: :ok

  defp optional_nonnegative_integer(value, _field) when is_integer(value) and value >= 0, do: :ok

  defp optional_nonnegative_integer(_value, field), do: {:error, {:invalid_field, field}}

  defp valid_digest(value, _field) when is_binary(value) do
    if valid_digest_value?(value), do: :ok, else: {:error, :invalid_digest}
  end

  defp valid_digest(_value, field), do: {:error, {:invalid_field, field}}

  defp valid_digest_value?(value) do
    is_binary(value) and String.match?(value, ~r/^[0-9a-f]{64}$/)
  end

  defp valid_timestamp(value, field) when is_binary(value) do
    case DateTime.from_iso8601(value) do
      {:ok, _datetime, _offset} -> :ok
      _ -> {:error, {:invalid_field, field}}
    end
  end

  defp valid_timestamp(_value, field), do: {:error, {:invalid_field, field}}

  defp public_url(nil, _field), do: :ok

  defp public_url(value, field) when is_binary(value) do
    if plain_http_url?(value) or catalog_ftp_url?(value), do: :ok, else: {:error, {:invalid_field, field}}
  end

  defp public_url(_value, field), do: {:error, {:invalid_field, field}}

  # Whether an address has the one plain form: scheme and host in
  # lower case, a port only as its plain number, no user information, query,
  # fragment, tab or line break.
  defp plain_http_url?(value) do
    case Regex.run(~r"\Ahttps?://([^/?\#@:\[\]\t\r\n]+)(?::([1-9][0-9]{0,4}|0))?(?:/[^?\#\t\r\n]*)?\z", value) do
      [_url, host] -> host == String.downcase(host)
      [_url, host, port] -> host == String.downcase(host) and String.to_integer(port) <= 65_535
      nil -> false
    end
  end

  # Whether an FTP address is on a host the catalog serves over FTP.
  defp catalog_ftp_url?(value),
    do: ftp_url?(value) and Enum.any?(ftp_hosts(), &String.starts_with?(value, "ftp://#{&1}/"))

  defp optional_http_status(nil, _field), do: :ok

  defp optional_http_status(value, _field) when is_integer(value) and value >= 100 and value <= 599, do: :ok

  defp optional_http_status(_value, field), do: {:error, {:invalid_field, field}}

  defp sp3_candidates(center, target, opts) do
    with {:ok, entry} <- center_entry(center),
         true <- "sp3" in entry.products || {:error, {:unsupported_product, "#{center}/sp3"}} do
      sample = if Keyword.has_key?(opts, :sample), do: opts[:sample] && to_string(opts[:sample])

      cond do
        entry.issues != [] and match?(%NaiveDateTime{}, target) and is_nil(Keyword.get(opts, :issue)) ->
          with {:ok, rows} <- ultra_issue_rows(center, target) do
            build_sp3_candidates(center, rows, sample, not Keyword.has_key?(opts, :sample))
          end

        entry.issues != [] ->
          with {:ok, date} <- normalize_date(target) do
            issue = Keyword.get(opts, :issue, "0000") |> to_string()

            build_sp3_candidates(
              center,
              [{date.year, date.month, date.day, issue}],
              sample,
              not Keyword.has_key?(opts, :sample)
            )
          end

        true ->
          with {:ok, date} <- normalize_date(target),
               product_opts = if(is_nil(sample), do: [], else: [sample: sample]),
               {:ok, product} <- product(center, :sp3, date, product_opts) do
            {:ok, [product]}
          end
      end
    end
  end

  defp build_sp3_candidates(center, rows, sample, use_catalog_variants) do
    rows
    |> Enum.reduce_while({:ok, []}, fn {year, month, day, issue}, {:ok, acc} ->
      with {:ok, date} <- Date.new(year, month, day),
           {:ok, products} <-
             sp3_products_for_issue(center, date, issue, sample, use_catalog_variants) do
        {:cont, {:ok, [products | acc]}}
      else
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
    |> case do
      {:ok, groups} ->
        products =
          groups
          |> Enum.reverse()
          |> List.flatten()
          |> Enum.uniq_by(fn product ->
            product.url || {product.date, product.issue, product.sample}
          end)

        {:ok, products}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp sp3_products_for_issue(center, date, issue, _sample, true) do
    center
    |> NIF.data_ultra_sp3_locations(date.year, date.month, date.day, issue)
    |> core()
    |> case do
      {:ok, locations} ->
        {:ok,
         Enum.map(locations, fn {pattern, span, candidate_sample, filename, url, compression} ->
           %Product{
             center: center,
             product_type: "sp3",
             date: date,
             sample: candidate_sample,
             issue: issue,
             span: span,
             pattern: pattern,
             filename: filename,
             url: url,
             compression: compression
           }
         end)}

      {:error, _} = error ->
        error
    end
  end

  defp sp3_products_for_issue(center, date, issue, sample, false) do
    case product(center, :sp3, date, sample: sample, issue: issue) do
      {:ok, product} -> {:ok, [%{product | pattern: "requested_sample"}]}
      {:error, _} = error -> error
    end
  end

  defp ultra_target(center, %NaiveDateTime{} = target, nil) do
    with {:ok, [{year, month, day, issue} | _]} <- ultra_issue_rows(center, target),
         {:ok, date} <- Date.new(year, month, day) do
      {:ok, {date, issue}}
    else
      {:ok, []} -> {:error, {:unsupported_product, :no_ultra_issue}}
      {:error, reason} -> {:error, reason}
    end
  end

  defp ultra_target(_center, target, issue) do
    with {:ok, date} <- normalize_date(target) do
      {:ok, {date, (issue || "0000") |> to_string()}}
    end
  end

  defp ultra_sp3_default_sample(_center, _date, _issue, sample) when not is_nil(sample), do: {:ok, to_string(sample)}

  defp ultra_sp3_default_sample(center, date, issue, nil) do
    center
    |> NIF.data_ultra_sp3_locations(date.year, date.month, date.day, issue)
    |> core()
    |> case do
      {:ok, [{_pattern, _span, sample, _filename, _url, _compression} | _]} ->
        {:ok, sample}

      {:ok, []} ->
        {:error, {:unsupported_product, :no_ultra_location}}

      {:error, _reason} = error ->
        error
    end
  end

  defp ultra_issue_rows(center, %NaiveDateTime{} = target) do
    core(
      NIF.data_ultra_issue_candidates(
        center,
        target.year,
        target.month,
        target.day,
        target.hour,
        target.minute,
        target.second
      )
    )
  end

  defp fetch_dted_tile({lat_index, lon_index}, opts) do
    with {:ok, tile_id} <- skadi_tile_id(lat_index, lon_index),
         {:ok, relpath} <- dted_cache_relpath(lat_index, lon_index),
         {:ok, path} <- safe_terrain_path(resolve_cache_dir(opts, :terrain), relpath),
         {:ok, url} <- skadi_archive_url(lat_index, lon_index),
         {protocol, _host, compression, _root_url} <- NIF.data_skadi_source_entry() do
      marker = no_coverage_marker_path(path)

      case classify_terrain(path, marker, tile_id, url, protocol, Keyword.get(opts, :sha256)) do
        {:hit, _path} ->
          {:ok, {:cached, path}}

        {:no_coverage, ^tile_id} ->
          {:ok, {:no_coverage, tile_id}}

        {:absent, _} ->
          fetch_dted_on_miss(path, marker, tile_id, url, protocol, compression, lat_index, lon_index, opts)

        {:unverified, _} ->
          fetch_dted_on_miss(path, marker, tile_id, url, protocol, compression, lat_index, lon_index, opts)

        {:stale, reason} ->
          if truthy?(Keyword.get(opts, :offline)),
            do: {:error, reason},
            else: download_and_cache_dted(path, marker, tile_id, url, protocol, compression, lat_index, lon_index, opts)

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

  defp fetch_dted_on_miss(path, marker, tile_id, url, protocol, compression, lat_index, lon_index, opts) do
    if truthy?(Keyword.get(opts, :offline)) do
      {:error, :offline_cache_miss}
    else
      download_and_cache_dted(path, marker, tile_id, url, protocol, compression, lat_index, lon_index, opts)
    end
  end

  defp download_and_cache_dted(path, marker, tile_id, url, protocol, compression, lat_index, lon_index, opts) do
    case download(url, protocol, opts) do
      {:ok, hgt_gz} ->
        with {:ok, hgt} <- decompress_if_needed(hgt_gz, compression, max_decompressed_bytes(opts)),
             {:ok, dt2} <- core(NIF.data_hgt_to_dted(lat_index, lon_index, hgt)),
             :ok <- verify_sha256(dt2, Keyword.get(opts, :sha256)),
             provenance =
               terrain_provenance(url, protocol, compression, tile_id, lat_index, lon_index, hgt_gz, hgt, dt2),
             :ok <- commit_file(path, dt2, provenance),
             :ok <- remove_file(marker) do
          {:ok, {:fetched, path}}
        end

      {:error, {:not_found_on_archive, _}} ->
        with :ok <- commit_no_coverage_marker(marker, tile_id, url, protocol) do
          {:ok, {:no_coverage, tile_id}}
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp classify_terrain(path, marker, tile_id, url, protocol, expected_sha256) do
    case classify_data_file(path, expected_sha256) do
      {:absent, _} ->
        classify_marker(marker, tile_id, url, protocol)

      other ->
        other
    end
  end

  defp classify_marker(marker, tile_id, url, protocol) do
    case read_json(marker) do
      {:ok, %{"status" => 404, "tile_id" => ^tile_id, "source_url" => ^url, "protocol" => ^protocol}} ->
        {:no_coverage, tile_id}

      {:error, _reason} = error ->
        error

      _ ->
        {:absent, nil}
    end
  end

  defp normalize_tile(tile_id) when is_binary(tile_id) do
    with {:ok, {lat_index, lon_index}} <- parse_skadi_tile_id(tile_id) do
      {:ok, {lat_index, lon_index, tile_id}}
    end
  end

  defp normalize_tile({lat_index, lon_index}) when is_integer(lat_index) and is_integer(lon_index) do
    with {:ok, tile_id} <- skadi_tile_id(lat_index, lon_index) do
      {:ok, {lat_index, lon_index, tile_id}}
    end
  end

  defp normalize_tile(tile), do: {:error, {:invalid_tile_id, inspect(tile)}}

  defp no_coverage_result(tile_id, opts) do
    if truthy?(Keyword.get(opts, :strict)),
      do: {:error, {:no_coverage, tile_id}},
      else: {:ok, {:no_coverage, tile_id}}
  end

  defp commit_no_coverage_marker(marker, tile_id, url, protocol) do
    payload = %{
      source_url: url,
      protocol: protocol,
      status: 404,
      tile_id: tile_id,
      fetched_at: DateTime.utc_now() |> DateTime.to_iso8601()
    }

    with :ok <- ensure_dir(Path.dirname(marker)),
         {:ok, tmp} <- write_temp(Path.dirname(marker), Jason.encode!(payload, pretty: true)) do
      rename_file(tmp, marker)
    end
  end

  defp no_coverage_marker_path(path), do: path <> ".no_coverage.json"

  defp classify_data_file(path, expected_sha256) do
    case CachedFile.read(path) do
      {:ok, data} ->
        got = sha256(data)

        cond do
          is_binary(expected_sha256) and got == String.downcase(expected_sha256) ->
            {:hit, data}

          is_binary(expected_sha256) ->
            {:stale, {:checksum_mismatch, String.downcase(expected_sha256), got}}

          true ->
            classify_with_provenance(path, data, got)
        end

      :absent ->
        {:absent, nil}

      {:error, _reason} = error ->
        error
    end
  end

  defp classify_space_weather(path, default_max_age_s, opts) do
    with {:ok, max_age_s} <- age_seconds(Keyword.get(opts, :max_age_s, default_max_age_s), :max_age_s),
         do: classify_space_weather(path, Keyword.get(opts, :sha256), max_age_s, opts)
  end

  defp classify_space_weather(path, expected_sha256, max_age_s, opts) do
    case CachedFile.read(path) do
      {:ok, data} ->
        got = sha256(data)

        cond do
          is_binary(expected_sha256) and got == String.downcase(expected_sha256) ->
            {:hit, data}

          is_binary(expected_sha256) ->
            {:error, {:checksum_mismatch, String.downcase(expected_sha256), got}}

          true ->
            classify_space_weather_with_provenance(path, data, got, max_age_s, truthy?(Keyword.get(opts, :offline)))
        end

      :absent ->
        {:absent, nil}

      {:error, _reason} = error ->
        error
    end
  end

  defp classify_space_weather_with_provenance(path, data, got, max_age_s, offline?) do
    case read_json(provenance_path(path)) do
      {:ok, provenance} ->
        expected = provenance["sha256_data"] || provenance["sha256_decompressed"]

        cond do
          is_binary(expected) and got != String.downcase(expected) ->
            {:error, {:checksum_mismatch, String.downcase(expected), got}}

          is_binary(expected) and (offline? or fresh_provenance?(provenance, max_age_s)) ->
            {:hit, data}

          is_binary(expected) ->
            {:stale, :expired}

          true ->
            {:unverified, path}
        end

      {:error, _reason} = error ->
        error

      :none ->
        {:unverified, path}
    end
  end

  defp fresh_provenance?(%{"fetched_at" => fetched_at}, max_age_s) when is_binary(fetched_at) do
    case DateTime.from_iso8601(fetched_at) do
      {:ok, dt, _offset} -> DateTime.diff(DateTime.utc_now(), dt, :second) <= max_age_s
      _ -> false
    end
  end

  defp fresh_provenance?(_provenance, _max_age_s), do: false

  defp classify_with_provenance(path, data, got) do
    case read_json(provenance_path(path)) do
      {:ok, provenance} ->
        expected = provenance["sha256_data"] || provenance["sha256_decompressed"]

        cond do
          is_binary(expected) and got == String.downcase(expected) ->
            {:hit, data}

          is_binary(expected) ->
            {:stale, {:checksum_mismatch, String.downcase(expected), got}}

          true ->
            {:unverified, path}
        end

      {:error, _reason} = error ->
        error

      :none ->
        {:unverified, path}
    end
  end

  # A provenance sidecar or a no-coverage marker. One that is no JSON object counts
  # as missing, and the next download writes it anew.
  defp read_json(path) do
    with {:ok, bytes} <- CachedFile.read(path),
         {:ok, %{} = json} <- Jason.decode(bytes) do
      {:ok, json}
    else
      {:error, {:cache_read_failed, _detail}} = error -> error
      _ -> :none
    end
  end

  defp download(url, protocol, opts) do
    with :ok <- check_host(url, protocol),
         {:ok, attempts} <- DownloadPolicy.attempts(opts),
         {:ok, opts} <- DownloadPolicy.begin(opts) do
      do_download(url, opts, 1, attempts)
    end
  end

  # What comes after the end of the download says nothing about the address.
  defp in_time(result, opts),
    do: if(DownloadPolicy.expired?(opts), do: {:error, {:network, :total_timeout}}, else: result)

  defp wait(opts, attempt) do
    case DownloadPolicy.wait(opts, attempt) do
      :ok -> :ok
      :expired -> {:error, {:network, :total_timeout}}
    end
  end

  defp do_download(url, opts, attempt, attempts) do
    url
    |> download_once(opts)
    |> in_time(opts)
    |> case do
      {:ok, body} ->
        if byte_size(body) > max_compressed_bytes(opts),
          do: {:error, {:download_size_exceeded, max_compressed_bytes(opts)}},
          else: {:ok, body}

      {:error, reason} = error ->
        if attempt < attempts and retryable?(reason) do
          with :ok <- wait(opts, attempt), do: do_download(url, opts, attempt + 1, attempts)
        else
          error
        end
    end
  end

  defp retryable?({:http_status, status, _url}), do: DownloadPolicy.retryable_status?(status)
  defp retryable?({:network, :total_timeout}), do: false
  defp retryable?({:network, reason}), do: not ftp_refusal?(reason)
  defp retryable?(_reason), do: false

  @doc false
  # Narrow cross-layer surface for `Sidereon.GNSS.Distribution`: the exact
  # acquisition path routes cataloged `ftp://` product URLs through this one
  # bounded anonymous-FTP transport instead of growing a second one. Returns
  # `{:ok, binary}` or the transport's typed errors
  # (`{:not_found_on_archive, url}` for FTP 550, `{:network, reason}`,
  # `{:download_size_exceeded, limit}`).
  def ftp_fetch("ftp://" <> _ = url, opts), do: ftp_download(url, opts)

  @doc false
  # Whether an FTP server refused for good. A reply below 500 can pass.
  def ftp_refusal?({:ftp, {:ftp_error, code, _reply}}), do: code >= 500
  def ftp_refusal?({:ftp, :invalid_command}), do: true
  def ftp_refusal?(_reason), do: false

  @doc false
  # Hosts the core catalog serves over anonymous FTP; the exact acquisition
  # path accepts the `ftp` scheme only for these.
  def ftp_hosts do
    for center <- centers(),
        {:ok, entry} <- [core(NIF.data_center_entry(center))],
        "ftp" == elem(entry, 0),
        do: elem(entry, 1)
  end

  defp download_once("ftp://" <> _ = url, opts), do: ftp_download(url, opts)
  defp download_once(url, opts), do: do_download_once(url, opts, 0)

  # OTP 30 removes the `:ftp` application. The default transport is our own
  # minimal passive-mode client (`Sidereon.GNSS.FtpClient`, live-verified
  # against the WHU archive), so this library carries no dependency on the
  # removed application. The `:ftp_module` seam remains for callers who
  # prefer OTP's client on OTP <= 29 or their own implementation. The client of
  # OTP 28 (`:ftp` 1.2.4) connects to the host that the server names; that of
  # OTP 29 (1.2.6) and ours do not.
  defp ftp_module, do: Application.get_env(:sidereon, :ftp_module, FtpClient)

  # Anonymous-FTP transport for cataloged `ftp://` archives (WHU's IGS data
  # center serves its open archive over FTP only; there is no HTTP surface).
  # Bounded exactly like the HTTP path: connect timeout, a streamed chunk cap
  # at `max_compressed_bytes`, and the `:ftp_client` injection point so tests
  # run without a network. A URL ending in `/` fetches the directory `LIST`
  # text (the core's closed-dialect listing parser owns interpretation); an
  # FTP 550 to the command that names the path is archive absence, mapped like an
  # HTTP 404, and a refusal at any other step.
  defp ftp_download(url, opts) do
    case Keyword.get(opts, :ftp_client) do
      fun when is_function(fun, 2) ->
        fun.(url, DownloadPolicy.public(opts))

      nil ->
        case DownloadPolicy.transfer(opts, fn -> ftp_download_via_otp(url, opts) end) do
          :expired -> {:error, {:network, {:ftp, :timeout}}}
          {:ok, result} -> result
        end
    end
  rescue
    e -> {:error, {:network, Exception.message(e)}}
  catch
    kind, reason -> {:error, {:network, {kind, reason}}}
  end

  defp ftp_download_via_otp(url, opts) do
    uri = URI.parse(url)

    timeout_ms = DownloadPolicy.timeout_ms(opts)

    limit = max_compressed_bytes(opts)

    case ftp_module().open(String.to_charlist(uri.host), timeout: timeout_ms, mode: :passive) do
      {:ok, pid} ->
        try do
          path = uri.path || "/"
          type = if String.ends_with?(path, "/"), do: :ascii, else: :binary

          with :ok <- ftp_step(ftp_module().user(pid, ~c"anonymous", ~c"anonymous@")),
               :ok <- ftp_step(ftp_module().type(pid, type)) do
            ftp_fetch_path(pid, path, url, limit)
          end
        after
          ftp_module().close(pid)
        end

      {:error, reason} ->
        ftp_error(reason)
    end
  end

  defp ftp_step(:ok), do: :ok
  defp ftp_step({:error, reason}), do: ftp_error(reason)

  # The client of OTP gives every 550 as `:epath`. Before the file or folder is named,
  # and after the data, it is a refusal.
  defp ftp_error(:epath), do: ftp_error({:ftp_error, 550, "550"})
  defp ftp_error(reason), do: {:error, {:network, {:ftp, reason}}}

  defp ftp_fetch_path(pid, path, url, limit) do
    if String.ends_with?(path, "/") do
      case ftp_list(ftp_module(), pid, String.to_charlist(path), limit) do
        {:ok, listing} ->
          body = IO.iodata_to_binary(listing)

          if byte_size(body) > limit,
            do: {:error, {:download_size_exceeded, limit}},
            else: {:ok, body}

        {:error, :epath} ->
          {:error, {:not_found_on_archive, url}}

        {:error, {:download_size_exceeded, _limit}} = error ->
          error

        {:error, reason} ->
          {:error, {:network, {:ftp, reason}}}
      end
    else
      case ftp_module().recv_chunk_start(pid, String.to_charlist(path)) do
        :ok -> ftp_recv_chunks(pid, limit, [], 0)
        {:error, :epath} -> {:error, {:not_found_on_archive, url}}
        {:error, reason} -> {:error, {:network, {:ftp, reason}}}
      end
    end
  end

  # OTP's client takes no limit for a listing; its result is measured afterwards.
  defp ftp_list(module, pid, path, limit) do
    if Code.ensure_loaded?(module) and function_exported?(module, :ls, 3),
      do: module.ls(pid, path, limit),
      else: module.ls(pid, path)
  end

  defp ftp_recv_chunks(pid, limit, acc, size) do
    case ftp_module().recv_chunk(pid) do
      :ok ->
        {:ok, acc |> Enum.reverse() |> IO.iodata_to_binary()}

      {:ok, chunk} ->
        size = size + byte_size(chunk)

        if size > limit,
          do: {:error, {:download_size_exceeded, limit}},
          else: ftp_recv_chunks(pid, limit, [chunk | acc], size)

      {:error, reason} ->
        ftp_error(reason)
    end
  end

  defp do_download_once(url, opts, redirect_count) do
    case Keyword.get(opts, :http_client) do
      fun when is_function(fun, 2) ->
        url
        |> fun.(DownloadPolicy.public(opts))
        |> normalize_http_response(url)
        |> handle_http_response(url, opts, redirect_count)

      nil ->
        url
        |> req_download(opts)
        |> handle_http_response(url, opts, redirect_count)
    end
  rescue
    e -> {:error, {:network, Exception.message(e)}}
  catch
    kind, reason -> {:error, {:network, {kind, reason}}}
  end

  defp req_download(url, opts) do
    timeout_ms = DownloadPolicy.timeout_ms(opts)

    get = fn ->
      Req.get(
        url: url,
        redirect: false,
        retry: false,
        receive_timeout: timeout_ms,
        finch: [name: :"Elixir.Sidereon.GNSS.Data.Finch"],
        decode_body: false,
        into: ArchiveIngress.req_into(max_compressed_bytes(opts))
      )
    end

    case DownloadPolicy.transfer(opts, get) do
      {:ok, {:ok, %Req.Response{status: status, headers: headers} = response}} ->
        with {:ok, body, overflow?} <- ArchiveIngress.finish_response(response, max_compressed_bytes(opts)),
             :ok <- enforce_streamed_size(status, overflow?, max_compressed_bytes(opts)) do
          {:ok, status, headers, body}
        end

      {:ok, {:error, reason}} ->
        {:error, {:network, reason}}

      :expired ->
        {:error, {:network, :total_timeout}}
    end
  end

  defp enforce_streamed_size(status, true, limit) when status in 200..299,
    do: {:error, {:download_size_exceeded, limit}}

  defp enforce_streamed_size(_status, _overflow?, _limit), do: :ok

  defp normalize_http_response({:ok, %{status: status, body: body} = response}, _url),
    do: {:ok, status, Map.get(response, :headers, []), IO.iodata_to_binary(body)}

  defp normalize_http_response({:ok, status, headers, body}, _url) when is_integer(status),
    do: {:ok, status, headers, IO.iodata_to_binary(body)}

  defp normalize_http_response({:ok, status, body}, _url) when is_integer(status),
    do: {:ok, status, [], IO.iodata_to_binary(body)}

  defp normalize_http_response({:error, reason}, _url), do: {:error, {:network, reason}}
  defp normalize_http_response(other, _url), do: {:error, {:network, {:bad_http_response, other}}}

  defp handle_http_response({:ok, status, headers, body}, url, opts, redirect_count) do
    cond do
      status in 200..299 ->
        {:ok, body}

      status == 404 ->
        {:error, {:not_found_on_archive, url}}

      status in 300..399 ->
        with {:ok, target_url} <- redirect_url(url, status, headers, redirect_count),
             {:ok, target_url} <- in_time({:ok, target_url}, opts),
             do: do_download_once(target_url, opts, redirect_count + 1)

      true ->
        {:error, {:http_status, status, url}}
    end
  end

  defp handle_http_response({:error, _} = error, _url, _opts, _redirect_count), do: error

  defp redirect_url(source_url, status, headers, redirect_count) do
    location = header_value(headers, "location") || ""

    case NIF.data_resolve_product_redirect("direct", source_url, location, redirect_count) do
      {:ok, {url, _host, _credentials, _upgraded_from_http}} -> {:ok, url}
      {:error, _refusal} -> {:error, {:redirect_not_allowed, status, source_url}}
    end
  end

  defp header_value(headers, name) when is_map(headers) do
    headers
    |> Enum.find_value(fn {key, value} ->
      if String.downcase(to_string(key)) == name, do: first_header_value(value)
    end)
  end

  defp header_value(headers, name) when is_list(headers) do
    Enum.find_value(headers, fn
      {key, value} ->
        if String.downcase(to_string(key)) == name, do: first_header_value(value)

      _ ->
        nil
    end)
  end

  defp header_value(_headers, _name), do: nil

  defp first_header_value([value | _]), do: IO.iodata_to_binary(value)
  defp first_header_value(value) when is_binary(value), do: value
  defp first_header_value(_value), do: nil

  defp check_host(url, protocol) do
    uri = URI.parse(url)

    cond do
      uri.host not in allowed_hosts() ->
        {:error, {:network, {:host_not_allowed, uri.host}}}

      uri.scheme != protocol ->
        {:error, {:network, {:scheme_mismatch, uri.scheme, protocol, url}}}

      true ->
        :ok
    end
  end

  defp decompress_if_needed(data, "gzip", max_bytes) do
    case ArchiveCompression.decompress(data, :gzip, max_bytes) do
      {:ok, decompressed} -> {:ok, decompressed}
      {:error, :size_limit} -> {:error, {:decompress, {:decompressed_size_exceeded, max_bytes}}}
      {:error, :invalid_gzip} -> {:error, {:decompress, :data_error}}
      {:error, detail} -> {:error, {:decompress, detail}}
    end
  end

  defp decompress_if_needed(data, "none", max_bytes) do
    if byte_size(data) > max_bytes,
      do: {:error, {:decompress, {:decompressed_size_exceeded, max_bytes}}},
      else: {:ok, data}
  end

  defp decompress_if_needed(data, "unix_compress", max_bytes) do
    case ArchiveCompression.decompress(data, :unix_compress, max_bytes) do
      {:ok, decompressed} -> {:ok, decompressed}
      {:error, {:unix_compress, reason}} -> {:error, {:decompress, reason}}
      {:error, reason} -> {:error, {:decompress, reason}}
    end
  end

  defp decompress_if_needed(_data, compression, _max_bytes),
    do: {:error, {:decompress, {:unknown_compression, compression}}}

  defp verify_sha256(_data, nil), do: :ok

  defp verify_sha256(data, expected) when is_binary(expected) do
    got = sha256(data)
    if got == String.downcase(expected), do: :ok, else: {:error, {:checksum_mismatch, String.downcase(expected), got}}
  end

  defp verify_sha256(_data, expected), do: {:error, {:checksum_mismatch, inspect(expected), ""}}

  defp commit_file(path, data, provenance) do
    directory = Path.dirname(path)
    sidecar = provenance_path(path)
    json = Jason.encode!(provenance, pretty: true)

    with :ok <- ensure_dir(directory),
         {:ok, data_tmp} <- write_temp(directory, data),
         {:ok, provenance_tmp} <- write_temp(directory, json),
         :ok <- rename_file(provenance_tmp, sidecar) do
      rename_file(data_tmp, path)
    end
  end

  defp ensure_dir(directory) do
    case File.mkdir_p(directory) do
      :ok -> :ok
      {:error, reason} -> {:error, {:cache_not_writable, {:mkdir, directory, reason}}}
    end
  end

  defp write_temp(directory, data) do
    path = Path.join(directory, ".tmp-#{System.unique_integer([:positive, :monotonic])}-#{System.os_time(:nanosecond)}")

    case :file.open(String.to_charlist(path), [:write, :binary, :exclusive]) do
      {:ok, io} ->
        with :ok <- :file.write(io, data),
             :ok <- :file.sync(io),
             :ok <- :file.close(io) do
          {:ok, path}
        else
          {:error, reason} ->
            :file.close(io)
            remove_file(path)
            {:error, {:cache_not_writable, {:write, path, reason}}}
        end

      {:error, reason} ->
        {:error, {:cache_not_writable, {:open, path, reason}}}
    end
  end

  defp rename_file(from, to) do
    case File.rename(from, to) do
      :ok -> :ok
      {:error, reason} -> {:error, {:cache_not_writable, {:rename, from, to, reason}}}
    end
  end

  defp remove_file(path) do
    case File.rm(path) do
      :ok -> :ok
      {:error, :enoent} -> :ok
      {:error, _reason} -> :ok
    end
  end

  defp safe_cache_path(root, [filename]) do
    with :ok <- validate_cache_component(filename) do
      {:ok, Path.join(root, filename)}
    end
  end

  defp safe_terrain_path(root, relpath) do
    case Path.split(relpath) do
      [block, filename] ->
        with :ok <- validate_cache_component(block),
             :ok <- validate_cache_component(filename) do
          {:ok, Path.join([root, block, filename])}
        end

      _ ->
        {:error, {:cache_not_writable, {:unsafe_cache_path, relpath}}}
    end
  end

  defp validate_cache_component(component) when is_binary(component) and component not in ["", ".", ".."] do
    if String.contains?(component, ["/", "\\", "\0", ".."]) or Path.type(component) == :absolute do
      {:error, {:cache_not_writable, {:unsafe_cache_name, component}}}
    else
      :ok
    end
  end

  defp validate_cache_component(component), do: {:error, {:cache_not_writable, {:unsafe_cache_name, component}}}

  defp gnss_provenance(product, url, protocol, compression, downloaded, data) do
    digest = sha256(data)

    %{
      source_url: url,
      protocol: protocol,
      compression: compression,
      sha256_data: digest,
      size_data: byte_size(data),
      sha256_downloaded: sha256(downloaded),
      sha256_compressed: sha256(downloaded),
      sha256_decompressed: digest,
      size_downloaded: byte_size(downloaded),
      size_compressed: byte_size(downloaded),
      size_decompressed: byte_size(data),
      center: product.center,
      product_type: product.product_type,
      fetched_at: DateTime.utc_now() |> DateTime.to_iso8601(),
      fetcher: "Sidereon.GNSS.Data"
    }
  end

  defp terrain_provenance(url, protocol, compression, tile_id, lat_index, lon_index, hgt_gz, hgt, dt2) do
    digest = sha256(dt2)

    %{
      source_url: url,
      protocol: protocol,
      compression: compression,
      sha256_data: digest,
      size_data: byte_size(dt2),
      sha256_hgt_gz: sha256(hgt_gz),
      sha256_hgt: sha256(hgt),
      sha256_dt2: digest,
      size_downloaded: byte_size(hgt_gz),
      size_compressed: byte_size(hgt_gz),
      size_decompressed: byte_size(hgt),
      size_dt2: byte_size(dt2),
      converter: "sidereon-core hgt_to_dted v1",
      tile_id: tile_id,
      lat_index: lat_index,
      lon_index: lon_index,
      fetched_at: DateTime.utc_now() |> DateTime.to_iso8601(),
      fetcher: "Sidereon.GNSS.Data"
    }
  end

  defp space_weather_provenance(product, url, protocol, compression, downloaded, data) do
    digest = sha256(data)

    %{
      source_url: url,
      protocol: protocol,
      compression: compression,
      sha256_data: digest,
      size_data: byte_size(data),
      sha256_downloaded: sha256(downloaded),
      size_downloaded: byte_size(downloaded),
      product: product,
      fetched_at: DateTime.utc_now() |> DateTime.to_iso8601(),
      fetcher: "Sidereon.GNSS.Data"
    }
  end

  defp provenance_path(path), do: path <> ".provenance.json"
  defp sha256(data), do: :crypto.hash(:sha256, data) |> Base.encode16(case: :lower)

  defp max_compressed_bytes(opts), do: Keyword.get(opts, :max_compressed_bytes, @default_max_compressed_bytes)
  defp max_decompressed_bytes(opts), do: Keyword.get(opts, :max_decompressed_bytes, @default_max_decompressed_bytes)

  defp resolve_cache_dir(opts, kind) do
    case Keyword.get(opts, :cache_dir) do
      nil -> default_cache_dir(kind)
      path when is_binary(path) -> path
      path -> to_string(path)
    end
  end

  defp product_sample(center, product_type, date, issue, opts) do
    case Keyword.fetch(opts, :sample) do
      {:ok, sample} when not is_nil(sample) ->
        {:ok, to_string(sample)}

      _ when not is_nil(issue) ->
        core(
          NIF.data_default_sample_for_issue(
            center,
            product_type,
            date.year,
            date.month,
            date.day,
            issue
          )
        )

      _ ->
        default_sample_for_date(center, product_type, date)
    end
  end

  defp product_protocol(center) do
    with {:ok, entry} <- center_entry(center), do: {:ok, entry.protocol}
  end

  defp center_entry(center) do
    case core(NIF.data_center_entry(center)) do
      {:ok, {protocol, host, root_url, products, issues}} ->
        {:ok, %{protocol: protocol, host: host, root_url: root_url, products: products, issues: issues}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp validate_centers(centers) do
    normalized = Enum.map(centers, &normalize_code/1)

    if length(normalized) == MapSet.size(MapSet.new(normalized)) do
      Enum.reduce_while(normalized, :ok, fn center, :ok ->
        case center_entry(center) do
          {:ok, _} -> {:cont, :ok}
          {:error, reason} -> {:halt, {:error, reason}}
        end
      end)
    else
      {:error, {:unsupported_product, {:duplicate_centers, normalized}}}
    end
  end

  defp decode_nominal_issue({identity_fields, due_at, {observed, predicted}}) do
    with {:ok, identity} <- decode_core_product_identity(identity_fields),
         {:ok, due_at} <- decode_product_datetime(due_at),
         {:ok, observed} <- decode_nominal_coverage_interval(observed),
         {:ok, predicted} <- decode_nominal_coverage_interval(predicted) do
      {:ok,
       %NominalIssue{
         identity: identity,
         due_at: due_at,
         covers: %{observed: observed, predicted: predicted}
       }}
    end
  end

  defp decode_nominal_issue(_issue), do: {:error, :invalid_nominal_issue}

  defp decode_nominal_coverage_interval(nil), do: {:ok, nil}

  defp decode_nominal_coverage_interval({from, until}) do
    with {:ok, from} <- decode_product_datetime(from),
         {:ok, until} <- decode_product_datetime(until) do
      {:ok, %{from: from, until: until}}
    end
  end

  defp decode_nominal_coverage_interval(_interval), do: {:error, :invalid_nominal_coverage}

  defp decode_product_datetime({{year, month, day}, {hour, minute, second}}) do
    with {:ok, date} <- Date.new(year, month, day),
         {:ok, time} <- Time.new(hour, minute, second),
         {:ok, datetime} <- DateTime.new(date, time, "Etc/UTC") do
      {:ok, datetime}
    else
      _ -> {:error, :invalid_nominal_datetime}
    end
  end

  defp decode_product_datetime(_datetime), do: {:error, :invalid_nominal_datetime}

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

  defp normalize_date(%Date{} = date), do: {:ok, date}
  defp normalize_date(%NaiveDateTime{} = datetime), do: {:ok, NaiveDateTime.to_date(datetime)}
  defp normalize_date({year, month, day}), do: Date.new(year, month, day)
  defp normalize_date({{year, month, day}, _time}), do: Date.new(year, month, day)
  defp normalize_date(other), do: {:error, {:unsupported_product, {:date, other}}}

  defp normalize_code(value) when is_atom(value), do: value |> Atom.to_string() |> String.replace("-", "_")
  defp normalize_code(value) when is_binary(value), do: value
  defp normalize_code(value), do: to_string(value)

  defp normalize_space_weather_product(:all), do: "sw_all"
  defp normalize_space_weather_product(:last5), do: "sw_last5"
  defp normalize_space_weather_product(:last_5_years), do: "sw_last5"
  defp normalize_space_weather_product(value), do: normalize_code(value)

  defp core({:ok, value}), do: {:ok, value}

  # Keep the established high-level Data API stable while the Native boundary
  # exposes the complete typed catalog detail for callers which need it.
  defp core({:error, {:unsupported_product, {:catalog_error, %{message: message}}}}) when is_binary(message),
    do: {:error, {:unsupported_product, message}}

  defp core({:error, reason}), do: {:error, reason}
  defp core(value), do: {:ok, value}

  defp decode_sp3_content_start_convention("filename_epoch", 0) do
    {:ok,
     %Sp3ContentStartConvention{
       value: :filename_epoch,
       content_start_offset_s: 0
     }}
  end

  defp decode_sp3_content_start_convention("filename_epoch_minus_one_day", -86_400) do
    {:ok,
     %Sp3ContentStartConvention{
       value: :filename_epoch_minus_one_day,
       content_start_offset_s: -86_400
     }}
  end

  defp decode_sp3_content_start_convention(value, offset_s) do
    {:error,
     {:unsupported_product,
      "core returned inconsistent SP3 content-start convention #{inspect(value)}/#{inspect(offset_s)}"}}
  end

  defp product_archive_compression(%Product{compression: compression}) when is_binary(compression),
    do: {:ok, compression}

  defp product_archive_compression(%Product{} = product) do
    # Resolve the same dated identity and distributor as archive_url/1. The
    # date-free convention cannot describe historical .Z products.
    with {:ok, identity} <- Distribution.identity(product),
         {:ok, location} <- Distribution.location(identity, :direct) do
      {:ok, Atom.to_string(location.compression)}
    end
  end

  # The candidate a center failed at, or that it does not have, and why.
  defp absent_center(center, %{product: product, source: source, reason: reason} = attempt, walk) do
    failure = Distribution.describe_failure(reason)
    failed? = {failure.type, true} in NIF.data_center_absence_reasons()

    filename =
      case canonical_filename(product) do
        {:ok, filename} -> filename
        {:error, _reason} -> nil
      end

    %AbsentCenter{
      center: center,
      filename: filename,
      pattern: filename && (product.pattern || "canonical"),
      reason: failure.type,
      url: failure.url || source_url(product, source),
      http_status: failure.http_status,
      detail: failure.detail,
      source: if(failed?, do: source),
      attempts: Distribution.walk_failures(walk, attempt)
    }
  end

  # The catalog's address of a product at the source that was asked, for a failure
  # without one. `nil` if the source does not carry the product.
  defp source_url(product, source) do
    address =
      if source == :nasa_cddis,
        do: with({:ok, identity} <- Distribution.identity(product), do: Distribution.cddis_url(identity)),
        else: archive_url(product)

    case address do
      {:ok, url} -> url
      {:error, _reason} -> nil
    end
  end

  defp truthy?(value), do: value in [true, "true", "1", 1]

  defp user_cache_root do
    cond do
      function_exported?(:filename, :basedir, 2) ->
        case :filename.basedir(:user_cache, "sidereon") do
          path when is_binary(path) -> path
          path when is_list(path) -> List.to_string(path)
        end

      is_binary(System.get_env("XDG_CACHE_HOME")) ->
        Path.join(System.fetch_env!("XDG_CACHE_HOME"), "sidereon")

      true ->
        Path.join([System.user_home!(), ".cache", "sidereon"])
    end
  end
end

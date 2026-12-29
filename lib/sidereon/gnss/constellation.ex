defmodule Sidereon.GNSS.Constellation do
  @moduledoc """
  GNSS constellation identity catalogs and validation helpers.

  This module is a data/catalog layer: it builds normalized satellite identity
  records from public sources and compares those records with GNSS products. It
  does not alter positioning solves or infer application-specific health rules.

  The identity, parsing, validation, and diff logic lives in the `sidereon_core`
  `constellation` module (the shared Rust core), reached through the NIF. The
  core covers all five GNSS constellations: **GPS, Galileo, GLONASS, BeiDou, and
  QZSS**, so this module is multi-system: `from_celestrak_omm/2` dispatches on
  the constellation atom (`:gps`, `:galileo`, `:glonass`, `:beidou`, `:qzss`) to
  the per-system identity adapter in the core.

  OMM/JSON source records are parsed from `OBJECT_NAME` and rendered as the
  SP3/RINEX id (`"G13"`, `"E07"`, `"R13"`, `"C19"`, `"J02"`). GPS constellation
  status HTML can be parsed and merged as an optional SVN/usability overlay.

  ## Examples

      iex> omms = [
      ...>   %{"OBJECT_NAME" => "GPS BIIF-8  (PRN 03)", "NORAD_CAT_ID" => 40294}
      ...> ]
      iex> {:ok, [record]} = Sidereon.GNSS.Constellation.from_celestrak_omm(:gps, omms)
      iex> {record.system, record.prn, record.norad_id, record.sp3_id}
      {:gps, 3, 40294, "G03"}

      iex> record = %Sidereon.GNSS.Constellation.Record{
      ...>   system: :gps,
      ...>   prn: 3,
      ...>   svn: nil,
      ...>   norad_id: 40294,
      ...>   sp3_id: "G03",
      ...>   active?: true,
      ...>   usable?: true,
      ...>   source: %{}
      ...> }
      iex> Sidereon.GNSS.Constellation.to_csv([record])
      "prn,norad_cat_id,active,sp3_id\\n3,40294,true,G03\\n"

  Use `from_celestrak_omm/2`, `from_celestrak_omm_lenient/2`,
  `parse_navcen_html/1`, and `merge_navcen/2` with caller-provided text or
  decoded maps.
  """

  use Sidereon.Validation.OptionKeys

  alias Sidereon.CCSDS.Error
  alias Sidereon.GNSS.Constellation
  alias Sidereon.GNSS.SatMetadata
  alias Sidereon.GNSS.SatMetadata.MetadataEpoch
  alias Sidereon.GNSS.SatMetadata.Svn
  alias Sidereon.GNSS.SP3
  alias Sidereon.NIF

  # Sort order matching the core's `GnssSystem` enum (used to keep multi-system
  # results deterministic), not Elixir's atom ordering.
  @system_order %{gps: 0, glonass: 1, galileo: 2, beidou: 3, qzss: 4, navic: 5, sbas: 6}

  @type system :: :gps | :glonass | :galileo | :beidou | :qzss | :navic | :sbas

  defmodule Record do
    @moduledoc """
    A normalized GNSS satellite identity record.

    `active?` means the satellite is present in the base source used to build the
    catalog. `usable?` is an advisory health/status flag; for GPS it is `true`
    unless a merged NAVCEN row has an active NANU that marks the PRN unusable or
    decommissioned. The `source` map preserves source-specific provenance under
    `:celestrak`, `:navcen`, and `:navcen_conflict`.

    `fdma_channel` is the GLONASS FDMA L1/L2 frequency-channel number `k`
    (`-7..=6`); it is `nil` for the CDMA constellations (GPS, Galileo, BeiDou,
    QZSS). It is the one identity datum not present in any OMM feed; the core
    resolves it from the orbital slot via the published IGS/MCC slot-channel
    table (`glonass_fdma_channel/1`).
    """

    @enforce_keys [:system, :prn, :norad_id, :sp3_id, :active?, :usable?, :source]
    defstruct [
      :system,
      :prn,
      :svn,
      :norad_id,
      :sp3_id,
      :fdma_channel,
      :active?,
      :usable?,
      :source
    ]

    @type t :: %__MODULE__{
            system: Constellation.system(),
            prn: pos_integer(),
            svn: pos_integer() | nil,
            norad_id: pos_integer(),
            sp3_id: String.t(),
            fdma_channel: integer() | nil,
            active?: boolean(),
            usable?: boolean(),
            source: map()
          }
  end

  defmodule SkippedOmm do
    @moduledoc """
    An OMM entry that `Sidereon.GNSS.Constellation.from_celestrak_omm_lenient/2`
    could not resolve to a `Record` for the requested system.

    Carries the entry's identity so the caller can triage why it was skipped: a
    record from another constellation in a combined feed, a satellite of the
    requested system whose `OBJECT_NAME` does not yet resolve, or an entry that
    states no `NORAD_CAT_ID` (`norad_id: nil`).
    """

    @enforce_keys [:object_name, :norad_id]
    defstruct [:object_name, :norad_id]

    @type t :: %__MODULE__{
            object_name: String.t() | nil,
            norad_id: pos_integer() | nil
          }
  end

  defmodule Catalog do
    @moduledoc """
    The result of a lenient catalog build: the records that resolved, plus the
    OMM entries that did not.

    Resolvable entries become `records` (sorted by `{system, prn}`); every entry
    whose `OBJECT_NAME` did not resolve, or that states no `NORAD_CAT_ID`, is
    collected into `skipped` with its identity, in input order. `unread` lists,
    for a catalog built from JSON text, each array element the OMM reader could
    not read as `{index, reason}`, with its zero-based position in the array.
    """

    alias Sidereon.GNSS.Constellation.SkippedOmm

    @enforce_keys [:records, :skipped]
    defstruct [:records, :skipped, unread: []]

    @type t :: %__MODULE__{
            records: [Sidereon.GNSS.Constellation.Record.t()],
            skipped: [SkippedOmm.t()],
            unread: [{non_neg_integer(), Error.omm()}]
          }
  end

  defmodule NavcenStatus do
    @moduledoc """
    A parsed row from NAVCEN's GPS constellation status table.
    """

    @enforce_keys [:system, :prn, :svn, :usable?, :active_nanu?]
    defstruct [
      :system,
      :prn,
      :svn,
      :usable?,
      :active_nanu?,
      :nanu_type,
      :nanu_subject,
      :plane,
      :slot,
      :block_type,
      :clock
    ]

    @type t :: %__MODULE__{
            system: Constellation.system(),
            prn: pos_integer(),
            svn: pos_integer() | nil,
            usable?: boolean(),
            active_nanu?: boolean(),
            nanu_type: String.t() | nil,
            nanu_subject: String.t() | nil,
            plane: String.t() | nil,
            slot: String.t() | nil,
            block_type: String.t() | nil,
            clock: String.t() | nil
          }
  end

  defmodule NavcenAssessment do
    @moduledoc """
    A NAVCEN status row evaluated at an explicit UTC instant.

    `timing` is `:parsed` for a complete bounded forecast interval,
    `:unparseable` when a forecast cannot be resolved without guessing, and
    `:not_applicable` for notice types that do not carry a bounded forecast.
    Parsed intervals are half-open: the satellite is affected at
    `effective_start_utc` and unaffected again at `effective_end_utc`.
    Duplicate Outage Start cells are joined with `" | "` and make bounded
    forecast timing `:unparseable`.
    """

    alias Sidereon.GNSS.Constellation.NavcenStatus

    @enforce_keys [:status, :evaluated_at_utc, :timing]
    defstruct [
      :status,
      :evaluated_at_utc,
      :outage_start,
      :timing,
      :effective_start_utc,
      :effective_end_utc
    ]

    @type timing :: :parsed | :unparseable | :not_applicable

    @type t :: %__MODULE__{
            status: NavcenStatus.t(),
            evaluated_at_utc: DateTime.t(),
            outage_start: String.t() | nil,
            timing: timing(),
            effective_start_utc: DateTime.t() | nil,
            effective_end_utc: DateTime.t() | nil
          }
  end

  defmodule SatMetadataSource do
    @moduledoc """
    What an IGS satellite metadata file says of the satellite holding a PRN at
    one epoch.
    """

    @enforce_keys [:svn]
    defstruct [:svn, :norad_id, :cospar_id, :block, :frequency_channel]

    @type t :: %__MODULE__{
            svn: Svn.t(),
            norad_id: non_neg_integer() | nil,
            cospar_id: String.t() | nil,
            block: String.t() | nil,
            frequency_channel: integer() | nil
          }
  end

  defmodule DatedRecord do
    @moduledoc """
    A catalog record paired with what an IGS satellite metadata file states for
    its PRN at one epoch.
    """

    @enforce_keys [:record]
    defstruct [:record, :metadata, :metadata_conflict]

    @type t :: %__MODULE__{
            record: Record.t(),
            metadata: SatMetadataSource.t() | nil,
            metadata_conflict: SatMetadataSource.t() | nil
          }
  end

  defmodule DatedCatalog do
    @moduledoc """
    Records of one constellation at one epoch built directly from an IGS
    satellite metadata file.
    """

    @enforce_keys [:epoch, :records, :without_norad_id]
    defstruct [:epoch, :records, :without_norad_id]

    @type t :: %__MODULE__{
            epoch: MetadataEpoch.t(),
            records: [DatedRecord.t()],
            without_norad_id: [Svn.t()]
          }
  end

  defmodule Validation do
    @moduledoc """
    Validation report for a GNSS constellation catalog.

    `duplicate_prns` and `inactive_unusable_prns` are keyed by `{system, prn}` so
    a legitimate multi-system catalog (GPS PRN 1 and Galileo PRN 1) is not a
    false duplicate.
    """

    @enforce_keys [
      :missing_sp3_ids,
      :duplicate_prns,
      :duplicate_norad_ids,
      :inactive_unusable_prns,
      :extra_sp3_ids
    ]
    defstruct [
      :missing_sp3_ids,
      :duplicate_prns,
      :duplicate_norad_ids,
      :inactive_unusable_prns,
      :extra_sp3_ids
    ]

    @type prn_key :: {Constellation.system(), pos_integer()}

    @type t :: %__MODULE__{
            missing_sp3_ids: [String.t()],
            duplicate_prns: [prn_key()],
            duplicate_norad_ids: [pos_integer()],
            inactive_unusable_prns: [prn_key()],
            extra_sp3_ids: [String.t()]
          }
  end

  defmodule Diff do
    @moduledoc """
    Change report between two GNSS constellation catalog snapshots.
    """

    @enforce_keys [
      :added,
      :removed,
      :norad_reassigned,
      :sp3_id_changed,
      :svn_changed,
      :fdma_channel_changed,
      :activity_changed,
      :usability_changed
    ]
    defstruct [
      :added,
      :removed,
      :norad_reassigned,
      :sp3_id_changed,
      :svn_changed,
      :fdma_channel_changed,
      :activity_changed,
      :usability_changed
    ]

    @type record_change(value) :: %{
            required(:system) => Constellation.system(),
            required(:prn) => pos_integer(),
            required(:from) => value,
            required(:to) => value
          }

    @type t :: %__MODULE__{
            added: [Record.t()],
            removed: [Record.t()],
            norad_reassigned: [record_change(pos_integer())],
            sp3_id_changed: [record_change(String.t())],
            svn_changed: [record_change(pos_integer() | nil)],
            fdma_channel_changed: [record_change(integer() | nil)],
            activity_changed: [record_change(boolean())],
            usability_changed: [record_change(boolean())]
          }
  end

  @type error ::
          {:error, {:unsupported_system, term()}}
          | {:error, {:bad_celestrak_record, term(), map()}}
          | {:error, {:invalid_input, term()}}
          | {:error, {:bad_navcen_html, term()}}
          | {:error, term()}

  @doc """
  Build records for `system` from a JSON OMM feed.

  This is the string-input sibling of `from_celestrak_omm/2`; decoded entries
  are still resolved by the shared Rust core. An array element the OMM reader
  cannot read is refused with
  `{:error, {:bad_celestrak_record, {:unreadable_record, index, reason}, nil}}`
  rather than left out of the records.
  """
  @spec from_celestrak_json(String.t(), system()) :: {:ok, [Record.t()]} | error()
  def from_celestrak_json(json, system \\ :gps)

  def from_celestrak_json(json, system) when is_binary(json) do
    with {:ok, letter} <- system_letter(system) do
      case NIF.constellation_from_celestrak_json(letter, json) do
        {:ok, records} ->
          {:ok, Enum.map(records, &from_nif_record/1)}

        {:error, {:missing_prn, name}} ->
          {:error, {:bad_celestrak_record, {:missing_prn, name}, nil}}

        {:error, {:missing_norad_id, _name}} ->
          {:error, {:bad_celestrak_record, {:missing_field, "NORAD_CAT_ID"}, nil}}

        {:error, {:unreadable_record, index, reason}} ->
          {:error, {:bad_celestrak_record, {:unreadable_record, index, reason}, nil}}

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

  def from_celestrak_json(other, _system), do: {:error, {:invalid_input, {:not_a_binary, other}}}

  @doc """
  Build records for `system` from CelesTrak OMM/JSON maps, failing on the first
  entry whose `OBJECT_NAME` does not resolve to a PRN for `system`.

  CelesTrak does not publish SVN, so records built from this source alone have
  `svn: nil`. Records are returned sorted by `{system, prn}`.
  """
  @spec from_celestrak_omm(system(), [map()]) :: {:ok, [Record.t()]} | error()
  def from_celestrak_omm(system, omms) when is_list(omms) do
    with {:ok, letter} <- system_letter(system),
         {:ok, lites} <- omm_lites(omms) do
      case NIF.constellation_from_celestrak_omm(letter, lites) do
        {:ok, records} ->
          {:ok, Enum.map(records, &from_nif_record/1)}

        {:error, {:missing_prn, name}} ->
          {:error, {:bad_celestrak_record, {:missing_prn, name}, find_omm(omms, name)}}

        {:error, {:missing_norad_id, name}} ->
          {:error, {:bad_celestrak_record, {:missing_field, "NORAD_CAT_ID"}, find_omm(omms, name)}}

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

  def from_celestrak_omm(_system, other), do: {:error, {:invalid_input, {:not_a_list, other}}}

  @doc """
  Build a lenient catalog from a JSON OMM feed.

  This is the string-input sibling of `from_celestrak_omm_lenient/2`.
  """
  @spec from_celestrak_json_lenient(String.t(), system()) :: {:ok, Catalog.t()} | error()
  def from_celestrak_json_lenient(json, system \\ :gps)

  def from_celestrak_json_lenient(json, system) when is_binary(json) do
    with {:ok, letter} <- system_letter(system) do
      case NIF.constellation_from_celestrak_json_lenient(letter, json) do
        {:ok, %{records: records, skipped: skipped, unread: unread}} ->
          {:ok,
           %Catalog{
             records: Enum.map(records, &from_nif_record/1),
             skipped: Enum.map(skipped, &from_nif_skipped/1),
             unread: unread
           }}

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

  def from_celestrak_json_lenient(other, _system), do: {:error, {:invalid_input, {:not_a_binary, other}}}

  @doc """
  Build records for `system` from CelesTrak OMM/JSON maps, skipping (rather than
  aborting on) entries whose `OBJECT_NAME` does not resolve to a PRN for
  `system`.

  The lenient sibling of `from_celestrak_omm/2`: every OMM that resolves becomes
  a `Record`; every entry that does not (an other-constellation satellite in a
  combined `gnss` feed, or a freshly launched vehicle whose name does not yet
  resolve) is collected into `Catalog.skipped` with its identity. Resolvable
  records are returned sorted by `{system, prn}`.

  An entry that states no `NORAD_CAT_ID` is skipped with `norad_id: nil`; one
  whose `NORAD_CAT_ID` is not a positive integer still aborts with
  `{:error, reason}`.

  ## Examples

      iex> omms = [
      ...>   %{"OBJECT_NAME" => "GPS BIIF-8  (PRN 03)", "NORAD_CAT_ID" => 40294},
      ...>   %{"OBJECT_NAME" => "GSAT0210 (GALILEO 13)", "NORAD_CAT_ID" => 41859}
      ...> ]
      iex> {:ok, catalog} = Sidereon.GNSS.Constellation.from_celestrak_omm_lenient(:gps, omms)
      iex> Enum.map(catalog.records, & &1.sp3_id)
      ["G03"]
      iex> Enum.map(catalog.skipped, &{&1.object_name, &1.norad_id})
      [{"GSAT0210 (GALILEO 13)", 41859}]
  """
  @spec from_celestrak_omm_lenient(String.t()) :: {:ok, Catalog.t()} | error()
  def from_celestrak_omm_lenient(json) when is_binary(json) do
    from_celestrak_omm_lenient(json, :gps)
  end

  @spec from_celestrak_omm_lenient(String.t(), system()) :: {:ok, Catalog.t()} | error()
  def from_celestrak_omm_lenient(json, system) when is_binary(json) do
    from_celestrak_json_lenient(json, system)
  end

  @spec from_celestrak_omm_lenient(system(), [map()]) :: {:ok, Catalog.t()} | error()
  def from_celestrak_omm_lenient(system, omms) when is_list(omms) do
    with {:ok, letter} <- system_letter(system),
         {:ok, lites} <- omm_lites(omms) do
      case NIF.constellation_from_celestrak_omm_lenient(letter, lites) do
        {:ok, %{records: records, skipped: skipped, unread: unread}} ->
          {:ok,
           %Catalog{
             records: Enum.map(records, &from_nif_record/1),
             skipped: Enum.map(skipped, &from_nif_skipped/1),
             unread: unread
           }}

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

  def from_celestrak_omm_lenient(_system, other), do: {:error, {:invalid_input, {:not_a_list, other}}}

  @doc """
  Parse NAVCEN's GPS constellation status HTML.

  Returns status rows keyed by PRN/SVN; merge them into CelesTrak records with
  `merge_navcen/2`.

  A satellite with an active notice of the types `UNUSABLE`, `DECOM` or `UNUSUFN` is
  not usable. A forecast (`FCST...`) says when an outage is planned, and this function
  has no time to compare with, so it leaves the satellite usable. Use
  `parse_navcen_html_at/2` to evaluate forecasts at a stated time.
  """
  @spec parse_navcen_html(String.t()) :: {:ok, [NavcenStatus.t()]} | error()
  def parse_navcen_html(html) when is_binary(html) do
    case NIF.constellation_parse_navcen(html) do
      {:ok, statuses} -> {:ok, Enum.map(statuses, &from_nif_status/1)}
      {:error, reason} -> {:error, {:bad_navcen_html, reason}}
    end
  end

  def parse_navcen_html(_), do: {:error, {:bad_navcen_html, :not_binary}}

  @doc """
  Parse NAVCEN's GPS constellation status HTML at an explicit UTC instant.

  This deterministic companion to `parse_navcen_html/1` evaluates active
  bounded forecast notices only during their parsed half-open interval. It
  preserves the raw NANU type, subject, outage-start cell, and either the
  complete interval or an explicit `:unparseable` result. It never reads the
  host clock.

  Active `UNUSABLE`, `DECOM` and `UNUSUFN` notices make the satellite unusable at
  once, as in `parse_navcen_html/1`. An ambiguous forecast is retained and
  conservatively leaves the satellite usable rather than inventing a time window.
  """
  @spec parse_navcen_html_at(String.t(), DateTime.t()) ::
          {:ok, [NavcenAssessment.t()]} | error()
  def parse_navcen_html_at(html, %DateTime{} = evaluated_at_utc) when is_binary(html) do
    evaluated_at_unix_us = DateTime.to_unix(evaluated_at_utc, :microsecond)

    case NIF.constellation_parse_navcen_at(html, evaluated_at_unix_us) do
      {:ok, assessments} -> {:ok, Enum.map(assessments, &from_nif_assessment/1)}
      {:error, reason} -> {:error, {:bad_navcen_html, reason}}
    end
  end

  def parse_navcen_html_at(html, _evaluated_at_utc) when not is_binary(html),
    do: {:error, {:bad_navcen_html, :not_binary}}

  def parse_navcen_html_at(_html, _evaluated_at_utc), do: {:error, {:invalid_evaluated_at_utc, :not_a_datetime}}

  @doc """
  Merge NAVCEN status rows into normalized records by PRN.

  NAVCEN does not publish NORAD ids, so CelesTrak stays the identity base. When a
  PRN is present in both sources and the block types are compatible, this fills
  `svn`, updates `usable?`, and records the NAVCEN provenance under
  `source.navcen`. A NAVCEN row that matches the PRN but carries an incompatible
  block type (a PRN transition) is recorded under `source.navcen_conflict`.

  Raises `ArgumentError` for a record or a status with a field that is not valid, also for a
  record of a system without a status, which returns unchanged otherwise.
  """
  @spec merge_navcen([Record.t()], [NavcenStatus.t()]) :: [Record.t()]
  def merge_navcen(records, statuses) when is_list(records) and is_list(statuses) do
    # The core merges by PRN only, so a NAVCEN row for PRN 3 would otherwise
    # overlay onto any constellation's PRN 3. NAVCEN is a GPS oracle; merge each
    # system's records only against that same system's status rows.
    statuses_by_system = Enum.group_by(statuses, & &1.system)

    records
    |> Enum.group_by(& &1.system)
    |> Enum.flat_map(fn {system, system_records} ->
      case Map.fetch(statuses_by_system, system) do
        {:ok, system_statuses} -> nif_merge_navcen(system_records, system_statuses)
        :error -> valid_records!(system_records)
      end
    end)
    |> Enum.sort_by(&{Map.fetch!(@system_order, &1.system), &1.prn})
  end

  @doc """
  Merge explicitly timed NAVCEN assessments into normalized records.

  The merged usability is the result computed for each assessment's
  `evaluated_at_utc`; the full assessments remain available to the caller for
  audit and interval display.
  """
  @spec merge_navcen_at([Record.t()], [NavcenAssessment.t()]) :: [Record.t()]
  def merge_navcen_at(records, assessments) when is_list(records) and is_list(assessments) do
    merge_navcen(records, Enum.map(assessments, & &1.status))
  end

  defp valid_records!(records) do
    _findings = validate(records)
    records
  end

  defp nif_merge_navcen(records, statuses) do
    NIF.constellation_merge_navcen(
      Enum.map(records, &to_nif_record/1),
      Enum.map(statuses, &to_nif_status/1)
    )
    |> refused_raises()
    |> Enum.map(&from_nif_record/1)
  end

  @doc """
  Build the dated constellation catalog of `system` at `epoch` directly from a
  parsed `Sidereon.GNSS.SatMetadata` file.

  `epoch` may be a `MetadataEpoch`, a UTC `DateTime`, or a `"YYYY:DDD:SSSSS"`
  string.
  """
  @spec from_sat_metadata_at(system(), SatMetadata.t(), SatMetadata.epoch_input()) ::
          {:ok, DatedCatalog.t()} | error()
  def from_sat_metadata_at(system, %SatMetadata{handle: handle}, epoch) do
    with {:ok, letter} <- system_letter(system),
         {:ok, epoch_tuple} <- encode_metadata_epoch(epoch) do
      catalog =
        letter
        |> NIF.constellation_from_sat_metadata_at(handle, epoch_tuple)
        |> from_nif_dated_catalog()

      {:ok, catalog}
    end
  end

  @doc """
  Overlay a parsed `Sidereon.GNSS.SatMetadata` file onto catalog records at
  `epoch`.

  Returns dated records sorted by `{system, prn}`. When the file's catalog
  number agrees with a record (or is absent), `record.svn` is updated and
  `metadata` is populated; when catalog numbers disagree, the record is kept
  unchanged and `metadata_conflict` carries the file's entry.
  """
  @spec merge_sat_metadata_at([Record.t()], SatMetadata.t(), SatMetadata.epoch_input()) ::
          [DatedRecord.t()]
  def merge_sat_metadata_at(records, %SatMetadata{handle: handle}, epoch) when is_list(records) do
    epoch_tuple = SatMetadata.encode_epoch!(epoch)

    records
    |> Enum.map(&to_nif_record/1)
    |> NIF.constellation_merge_sat_metadata_at(handle, epoch_tuple)
    |> refused_raises()
    |> Enum.map(&from_nif_dated_record/1)
  end

  @doc """
  Extract the plain `Record` values from dated records, preserving order.
  """
  @spec dated_records([DatedRecord.t()]) :: [Record.t()]
  def dated_records(dated) when is_list(dated) do
    Enum.map(dated, & &1.record)
  end

  @doc """
  Export records as the compact mapping CSV:

      prn,norad_cat_id,active,sp3_id

  The `active` column is `true` only when `record.active?` and `record.usable?`
  are both true. Records are sorted by `{system, prn}`.

  ## Options

    * `:booleans` - how the `active` column is rendered: `:lower` (default:
      `true`/`false`) or `:title` (`True`/`False`, for a pandas consumer).
  """
  @spec to_csv([Record.t()], keyword()) :: String.t()
  @option_keys {[:booleans], raise: true}
  def to_csv(records, opts \\ []) when is_list(records) do
    booleans = if Keyword.get(opts, :booleans, :lower) == :title, do: "title", else: "lower"
    records |> Enum.map(&to_nif_record/1) |> NIF.constellation_to_csv(booleans) |> refused_raises()
  end

  @doc """
  Compare two constellation catalog snapshots by `{system, prn}` identity.

  The result separates added/removed PRNs from identity/status changes on a PRN
  that exists in both snapshots. Assumes each input has at most one record per
  `{system, prn}`; run `validate/1` first on hand-edited catalogs.

      iex> previous = [
      ...>   %Sidereon.GNSS.Constellation.Record{
      ...>     system: :gps, prn: 3, svn: 69, norad_id: 40294, sp3_id: "G03",
      ...>     active?: true, usable?: true, source: %{}
      ...>   }
      ...> ]
      iex> current = [%{hd(previous) | norad_id: 99999, active?: false}]
      iex> diff = Sidereon.GNSS.Constellation.diff(previous, current)
      iex> [norad] = diff.norad_reassigned
      iex> {norad.system, norad.prn, norad.from, norad.to}
      {:gps, 3, 40294, 99999}
      iex> [activity] = diff.activity_changed
      iex> {activity.system, activity.prn, activity.from, activity.to}
      {:gps, 3, true, false}
      iex> Sidereon.GNSS.Constellation.changed?(diff)
      true
  """
  @spec diff([Record.t()], [Record.t()]) :: Diff.t()
  def diff(previous, current) when is_list(previous) and is_list(current) do
    NIF.constellation_diff(
      Enum.map(previous, &to_nif_record/1),
      Enum.map(current, &to_nif_record/1)
    )
    |> refused_raises()
    |> from_nif_diff()
  end

  def diff(_previous, _current) do
    raise ArgumentError, "Sidereon.GNSS.Constellation.diff/2 expects two record lists"
  end

  @doc """
  Validate catalog identity without an SP3 product.

  Reports duplicate PRNs, duplicate NORAD ids, and PRNs that are inactive or
  unusable according to the normalized records.
  """
  @spec validate([Record.t()]) :: Validation.t()
  def validate(records) when is_list(records) do
    records
    |> Enum.map(&to_nif_record/1)
    |> NIF.constellation_validate()
    |> refused_raises()
    |> from_nif_validation()
  end

  @doc """
  Validate catalog identity against SP3 satellite ids.

  The second argument may be a loaded `%Sidereon.GNSS.SP3{}` or a list of SP3/RINEX
  satellite tokens. `missing_sp3_ids` reports active+usable catalog ids absent
  from the product; `extra_sp3_ids` reports product ids absent from the
  active+usable catalog, restricted to the systems the catalog covers.
  """
  @spec validate_sp3([Record.t()], SP3.t() | [String.t()]) :: Validation.t()
  def validate_sp3(records, %SP3{} = sp3), do: validate_sp3(records, SP3.satellite_ids(sp3))

  def validate_sp3(records, sp3_ids) when is_list(records) and is_list(sp3_ids) do
    records
    |> Enum.map(&to_nif_record/1)
    |> NIF.constellation_validate_against_sp3_ids(sp3_ids)
    |> refused_raises()
    |> from_nif_validation()
  end

  @doc """
  Validate against SP3 satellite ids and raise unless the catalog is clean.

  A build-time gate: returns `:ok` when the catalog has no findings, otherwise
  raises `ArgumentError` describing them. Intended for catalog-build / automation
  steps, not the positioning runtime.
  """
  @spec validate_sp3!([Record.t()], SP3.t() | [String.t()]) :: :ok
  def validate_sp3!(records, %SP3{} = sp3), do: validate_sp3!(records, SP3.satellite_ids(sp3))

  def validate_sp3!(records, sp3_ids) when is_list(records) and is_list(sp3_ids) do
    case NIF.constellation_validate_against_sp3_ids_strict(
           Enum.map(records, &to_nif_record/1),
           sp3_ids
         ) do
      :ok -> :ok
      {:error, message} -> raise ArgumentError, "GNSS catalog failed SP3 validation: " <> message
    end
  end

  @doc """
  Returns `true` when a validation report has no findings.
  """
  @spec valid?(Validation.t()) :: boolean()
  def valid?(%Validation{} = report) do
    report.missing_sp3_ids == [] and report.duplicate_prns == [] and
      report.duplicate_norad_ids == [] and report.inactive_unusable_prns == [] and
      report.extra_sp3_ids == []
  end

  @doc """
  Returns `true` when a constellation diff has any findings.
  """
  @spec changed?(Diff.t()) :: boolean()
  def changed?(%Diff{} = diff) do
    diff.added != [] or diff.removed != [] or diff.norad_reassigned != [] or
      diff.sp3_id_changed != [] or diff.svn_changed != [] or diff.fdma_channel_changed != [] or
      diff.activity_changed != [] or diff.usability_changed != []
  end

  @doc """
  Render the canonical SP3/RINEX satellite token for a supported GNSS PRN.

      iex> Sidereon.GNSS.Constellation.sp3_id(:gps, 7)
      "G07"
      iex> Sidereon.GNSS.Constellation.sp3_id(:galileo, 7)
      "E07"
  """
  @spec sp3_id(system(), pos_integer()) :: String.t()
  def sp3_id(system, prn) when is_integer(prn) and prn > 0 do
    NIF.constellation_sp3_id(system_letter!(system), prn)
  end

  @doc """
  Resolve a GLONASS orbital slot (`1..24`) to its FDMA L1/L2 frequency-channel
  number `k`, or `nil` for a slot outside the operational range.

      iex> Sidereon.GNSS.Constellation.glonass_fdma_channel(1)
      1
      iex> Sidereon.GNSS.Constellation.glonass_fdma_channel(2)
      -4
      iex> Sidereon.GNSS.Constellation.glonass_fdma_channel(0)
      nil
  """
  @spec glonass_fdma_channel(integer()) :: integer() | nil
  def glonass_fdma_channel(slot) when slot in 0..65_535, do: NIF.constellation_glonass_fdma_channel(slot)
  def glonass_fdma_channel(slot) when is_integer(slot), do: nil

  @doc """
  Resolve a Galileo `GSATdddd` build id to its SVID/PRN (E-number), or `nil` when
  no SVID is assigned yet.

      iex> Sidereon.GNSS.Constellation.galileo_prn_for_gsat(210)
      1
  """
  @spec galileo_prn_for_gsat(integer()) :: integer() | nil
  def galileo_prn_for_gsat(gsat) when gsat in 0..65_535, do: NIF.constellation_galileo_prn_for_gsat(gsat)
  def galileo_prn_for_gsat(gsat) when is_integer(gsat), do: nil

  @doc """
  Resolve a GLONASS (Uragan) number to its orbital slot (`1..24`), or `nil` when
  the number is not in the published constellation table.

      iex> Sidereon.GNSS.Constellation.glonass_slot_for_number(730)
      1
  """
  @spec glonass_slot_for_number(integer()) :: integer() | nil
  def glonass_slot_for_number(number) when number in 0..65_535, do: NIF.constellation_glonass_slot_for_number(number)
  def glonass_slot_for_number(number) when is_integer(number), do: nil

  # --- system identity helpers ---------------------------------------------

  defp system_letter(system) when is_map_key(@system_order, system) do
    Sidereon.GNSS.System.letter(system)
  end

  defp system_letter(system), do: {:error, {:unsupported_system, system}}

  defp system_letter!(system) do
    case system_letter(system) do
      {:ok, letter} -> letter
      _ -> raise KeyError, key: system, term: @system_order
    end
  end

  defp letter_to_system(letter) do
    {:ok, _letter, name} = Sidereon.GNSS.System.identity(letter)
    name |> String.downcase() |> String.to_existing_atom()
  end

  # --- OMM extraction (user maps -> NIF OMM-lite maps) ---------------------

  defp omm_lites(omms) do
    omms
    |> Enum.reduce_while({:ok, []}, fn omm, {:ok, acc} ->
      case omm_lite(omm) do
        {:ok, lite} -> {:cont, {:ok, [lite | acc]}}
        {:error, _} = err -> {:halt, err}
      end
    end)
    |> case do
      {:ok, lites} -> {:ok, Enum.reverse(lites)}
      {:error, _} = err -> err
    end
  end

  defp omm_lite(%{} = omm) do
    case fetch_norad(omm) do
      {:ok, norad} ->
        {:ok,
         %{
           object_name: optional_string(omm["OBJECT_NAME"]),
           norad_id: norad,
           object_id: optional_string(omm["OBJECT_ID"]),
           epoch: optional_string(omm["EPOCH"])
         }}

      {:error, reason} ->
        {:error, {:bad_celestrak_record, reason, omm}}
    end
  end

  defp omm_lite(other), do: {:error, {:bad_celestrak_record, :not_a_map, %{value: other}}}

  # An absent `NORAD_CAT_ID` is passed on as `nil`: the strict build refuses it
  # by name and the lenient build skips the entry.
  defp fetch_norad(omm) do
    case Map.fetch(omm, "NORAD_CAT_ID") do
      {:ok, nil} -> {:ok, nil}
      {:ok, value} -> parse_positive_int(value)
      :error -> {:ok, nil}
    end
  end

  defp parse_positive_int(value) when is_integer(value) and value > 0, do: {:ok, value}

  defp parse_positive_int(value) when is_binary(value) do
    case Integer.parse(String.trim(value)) do
      {int, ""} when int > 0 -> {:ok, int}
      _ -> {:error, {:bad_integer, "NORAD_CAT_ID", value}}
    end
  end

  defp parse_positive_int(value), do: {:error, {:bad_integer, "NORAD_CAT_ID", value}}

  defp optional_string(value) when is_binary(value), do: value
  defp optional_string(_), do: nil

  # Recover the offending OMM map by object name for the error payload, so a
  # missing-PRN failure carries the same `{tag, reason, omm}` shape as the other
  # bad-record failures.
  defp find_omm(omms, name) do
    Enum.find(omms, %{}, fn
      %{"OBJECT_NAME" => object_name} -> object_name == name
      _ -> false
    end)
  end

  # --- NIF record/struct marshaling ----------------------------------------

  # The functions over records return no error. A record that the native side refuses, such as
  # one with an SVN that is no u16, raises with the reason.
  defp refused_raises({:error, reason}), do: raise(ArgumentError, "invalid constellation record: #{reason}")
  defp refused_raises(result), do: result

  defp to_nif_record(%Record{} = record) do
    %{
      system: system_letter!(record.system),
      prn: record.prn,
      svn: record.svn,
      norad_id: record.norad_id,
      sp3_id: record.sp3_id,
      fdma_channel: record.fdma_channel,
      active: record.active?,
      usable: record.usable?,
      source: record.source || %{}
    }
  end

  defp from_nif_record(%{} = map) do
    %Record{
      system: letter_to_system(map.system),
      prn: map.prn,
      svn: map.svn,
      norad_id: map.norad_id,
      sp3_id: map.sp3_id,
      fdma_channel: map.fdma_channel,
      active?: map.active,
      usable?: map.usable,
      source: map.source
    }
  end

  defp from_nif_skipped(%{} = map) do
    %SkippedOmm{object_name: map.object_name, norad_id: map.norad_id}
  end

  defp to_nif_status(%NavcenStatus{} = status) do
    %{
      system: system_letter!(status.system),
      prn: status.prn,
      svn: status.svn,
      usable: status.usable?,
      active_nanu: status.active_nanu?,
      nanu_type: status.nanu_type,
      nanu_subject: status.nanu_subject,
      plane: status.plane,
      slot: status.slot,
      block_type: status.block_type,
      clock: status.clock
    }
  end

  defp from_nif_status(%{} = map) do
    %NavcenStatus{
      system: letter_to_system(map.system),
      prn: map.prn,
      svn: map.svn,
      usable?: map.usable,
      active_nanu?: map.active_nanu,
      nanu_type: map.nanu_type,
      nanu_subject: map.nanu_subject,
      plane: map.plane,
      slot: map.slot,
      block_type: map.block_type,
      clock: map.clock
    }
  end

  defp from_nif_assessment(%{} = map) do
    %NavcenAssessment{
      status: from_nif_status(map.status),
      evaluated_at_utc: DateTime.from_unix!(map.evaluated_at_unix_us, :microsecond),
      outage_start: map.outage_start,
      timing: navcen_timing(map.timing),
      effective_start_utc: optional_datetime(map.effective_start_unix_us),
      effective_end_utc: optional_datetime(map.effective_end_unix_us)
    }
  end

  defp navcen_timing("parsed"), do: :parsed
  defp navcen_timing("unparseable"), do: :unparseable
  defp navcen_timing("not_applicable"), do: :not_applicable

  defp optional_datetime(nil), do: nil
  defp optional_datetime(unix_us), do: DateTime.from_unix!(unix_us, :microsecond)

  defp from_nif_validation(%{} = map) do
    %Validation{
      missing_sp3_ids: map.missing_sp3_ids,
      duplicate_prns: Enum.map(map.duplicate_prns, &prn_key/1),
      duplicate_norad_ids: map.duplicate_norad_ids,
      inactive_unusable_prns: Enum.map(map.inactive_unusable_prns, &prn_key/1),
      extra_sp3_ids: map.extra_sp3_ids
    }
  end

  defp prn_key({letter, prn}), do: {letter_to_system(letter), prn}

  defp from_nif_diff(%{} = map) do
    %Diff{
      added: Enum.map(map.added, &from_nif_record/1),
      removed: Enum.map(map.removed, &from_nif_record/1),
      norad_reassigned: Enum.map(map.norad_reassigned, &from_nif_change/1),
      sp3_id_changed: Enum.map(map.sp3_id_changed, &from_nif_change/1),
      svn_changed: Enum.map(map.svn_changed, &from_nif_change/1),
      fdma_channel_changed: Enum.map(map.fdma_channel_changed, &from_nif_change/1),
      activity_changed: Enum.map(map.activity_changed, &from_nif_change/1),
      usability_changed: Enum.map(map.usability_changed, &from_nif_change/1)
    }
  end

  defp from_nif_change(%{system: letter, prn: prn, from: from, to: to}) do
    %{system: letter_to_system(letter), prn: prn, from: from, to: to}
  end

  defp encode_metadata_epoch(%MetadataEpoch{} = epoch), do: {:ok, MetadataEpoch.to_tuple(epoch)}

  defp encode_metadata_epoch(%DateTime{} = dt) do
    case MetadataEpoch.from_utc_instant(dt) do
      {:ok, epoch} -> {:ok, MetadataEpoch.to_tuple(epoch)}
      {:error, _} = err -> err
    end
  end

  defp encode_metadata_epoch(text) when is_binary(text) do
    case MetadataEpoch.parse(text) do
      {:ok, epoch} -> {:ok, MetadataEpoch.to_tuple(epoch)}
      {:error, _} = err -> err
    end
  end

  defp encode_metadata_epoch(other), do: {:error, {:invalid_input, {:invalid_epoch, other}}}

  defp from_nif_sat_metadata_source(nil), do: nil

  defp from_nif_sat_metadata_source(%{} = map) do
    %SatMetadataSource{
      svn: SatMetadata.decode_svn(map.svn),
      norad_id: map.norad_id,
      cospar_id: map.cospar_id,
      block: map.block,
      frequency_channel: map.frequency_channel
    }
  end

  defp from_nif_dated_record(%{} = map) do
    %DatedRecord{
      record: from_nif_record(map.record),
      metadata: from_nif_sat_metadata_source(map.metadata),
      metadata_conflict: from_nif_sat_metadata_source(map.metadata_conflict)
    }
  end

  defp from_nif_dated_catalog(%{} = map) do
    %DatedCatalog{
      epoch: SatMetadata.decode_epoch(map.epoch),
      records: Enum.map(map.records, &from_nif_dated_record/1),
      without_norad_id: Enum.map(map.without_norad_id, &SatMetadata.decode_svn/1)
    }
  end
end

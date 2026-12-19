defmodule Sidereon.GNSS.SatMetadata do
  @moduledoc """
  IGS satellite metadata SINEX (`igs_satellite_metadata.snx`) reader with dated
  satellite identity lookups.

  Reads the SINEX 2.02 file layout defined by Steigenberger & Montenbruck
  (2024), version 1.10 (`doi:10.57677/metadata-sinex`): `SATELLITE/IDENTIFIER`,
  `SATELLITE/PLANE`, `SATELLITE/PRN`, `SATELLITE/FREQUENCY_CHANNEL`,
  `SATELLITE/MASS`, `SATELLITE/COM`, `SATELLITE/ECCENTRICITY`, and
  `SATELLITE/TX_POWER`, preserving unmodelled blocks line for line in
  `other_blocks/1`.

  Validity intervals are half-open (`start <= epoch < end`), with `nil` marking
  an open bound (`0000:000:00000`).
  """

  alias Sidereon.GNSS.SatMetadata
  alias Sidereon.GNSS.System
  alias Sidereon.NIF

  @enforce_keys [:handle]
  defstruct [:handle]

  @type system :: :gps | :glonass | :galileo | :beidou | :qzss | :navic
  @type technique :: :doris | :slr | :gnss

  @type t :: %__MODULE__{handle: reference()}

  defmodule SatMetadataError do
    @moduledoc """
    Typed error returned when parsing an IGS satellite metadata file or
    constructing an invalid SVN or metadata epoch.
    """

    defexception [:kind, :detail, :message]

    @type t :: %__MODULE__{
            kind: atom(),
            detail: map(),
            message: String.t()
          }
  end

  defmodule Svn do
    @moduledoc """
    Space Vehicle Number: constellation and three-digit spacecraft number
    (`G074`, `R802`, `E101`, `C101`, `J001`, `I001`).
    """

    alias Sidereon.GNSS.SatMetadata.SatMetadataError
    alias Sidereon.NIF

    @enforce_keys [:system, :number]
    defstruct [:system, :number]

    @type t :: %__MODULE__{
            system: SatMetadata.system(),
            number: non_neg_integer()
          }

    @doc "Build an SVN from a constellation atom or letter and a number in `0..999`."
    @spec new(atom() | String.t(), integer()) :: {:ok, t()} | {:error, SatMetadataError.t()}
    def new(system, number) when is_integer(number) do
      letter =
        case System.letter(system) do
          {:ok, l} -> l
          {:error, _} -> ""
        end

      case NIF.sat_metadata_svn_new(letter, number) do
        {:ok, map} -> {:ok, struct!(__MODULE__, map)}
        {:error, detail} -> {:error, struct!(SatMetadataError, detail)}
      end
    end

    @doc "Like `new/2`, raising `SatMetadataError` on failure."
    @spec new!(atom() | String.t(), integer()) :: t()
    def new!(system, number) do
      case new(system, number) do
        {:ok, svn} -> svn
        {:error, error} -> raise error
      end
    end

    @doc "Parse the four-character SVN form (`\"G074\"`)."
    @spec parse(String.t()) :: {:ok, t()} | {:error, SatMetadataError.t()}
    def parse(text) when is_binary(text) do
      case NIF.sat_metadata_svn_parse(text) do
        {:ok, map} -> {:ok, struct!(__MODULE__, map)}
        {:error, detail} -> {:error, struct!(SatMetadataError, detail)}
      end
    end

    @doc "Like `parse/1`, raising `SatMetadataError` on failure."
    @spec parse!(String.t()) :: t()
    def parse!(text) do
      case parse(text) do
        {:ok, svn} -> svn
        {:error, error} -> raise error
      end
    end

    @doc "Render the four-character form such as `\"G074\"`."
    @spec to_string(t()) :: String.t()
    def to_string(%__MODULE__{system: system, number: number}) do
      {:ok, letter} = System.letter(system)
      NIF.sat_metadata_svn_to_string(letter, number)
    end
  end

  defimpl String.Chars, for: Sidereon.GNSS.SatMetadata.Svn do
    def to_string(svn), do: Sidereon.GNSS.SatMetadata.Svn.to_string(svn)
  end

  defmodule MetadataEpoch do
    @moduledoc """
    UTC date and time of day to the second in SINEX form (`YYYY:DDD:SSSSS`).

    Second `86_400` of a day normalizes to `0` of the following day.
    """

    alias Sidereon.GNSS.SatMetadata.SatMetadataError
    alias Sidereon.NIF

    @enforce_keys [:year, :day_of_year, :second_of_day]
    defstruct [:year, :day_of_year, :second_of_day]

    @type t :: %__MODULE__{
            year: pos_integer(),
            day_of_year: pos_integer(),
            second_of_day: non_neg_integer()
          }

    @doc "Build an epoch from `year` (`1..9999`), one-based `day_of_year`, and `second_of_day` (`0..86_400`)."
    @spec new(integer(), integer(), integer()) :: {:ok, t()} | {:error, SatMetadataError.t()}
    def new(year, day_of_year, second_of_day)
        when is_integer(year) and is_integer(day_of_year) and is_integer(second_of_day) do
      case NIF.sat_metadata_epoch_new(year, day_of_year, second_of_day) do
        {:ok, map} -> {:ok, struct!(__MODULE__, map)}
        {:error, detail} -> {:error, struct!(SatMetadataError, detail)}
      end
    end

    @doc "Like `new/3`, raising `SatMetadataError` on failure."
    @spec new!(integer(), integer(), integer()) :: t()
    def new!(year, day_of_year, second_of_day) do
      case new(year, day_of_year, second_of_day) do
        {:ok, epoch} -> epoch
        {:error, error} -> raise error
      end
    end

    @doc "Build an epoch from a calendar date and `second_of_day` (`0..86_400`)."
    @spec from_calendar(integer(), integer(), integer(), integer()) ::
            {:ok, t()} | {:error, SatMetadataError.t()}
    def from_calendar(year, month, day, second_of_day)
        when is_integer(year) and is_integer(month) and is_integer(day) and is_integer(second_of_day) do
      case NIF.sat_metadata_epoch_from_calendar(year, month, day, second_of_day) do
        {:ok, map} -> {:ok, struct!(__MODULE__, map)}
        {:error, detail} -> {:error, struct!(SatMetadataError, detail)}
      end
    end

    @doc "Like `from_calendar/4`, raising `SatMetadataError` on failure."
    @spec from_calendar!(integer(), integer(), integer(), integer()) :: t()
    def from_calendar!(year, month, day, second_of_day) do
      case from_calendar(year, month, day, second_of_day) do
        {:ok, epoch} -> epoch
        {:error, error} -> raise error
      end
    end

    @doc "Return the epoch holding a UTC `DateTime`, dropping sub-second fractions."
    @spec from_utc_instant(DateTime.t()) :: {:ok, t()} | {:error, SatMetadataError.t()}
    def from_utc_instant(%DateTime{} = dt) do
      unix_us = DateTime.to_unix(dt, :microsecond)

      case NIF.sat_metadata_epoch_from_unix_us(unix_us) do
        {:ok, map} -> {:ok, struct!(__MODULE__, map)}
        {:error, detail} -> {:error, struct!(SatMetadataError, detail)}
      end
    end

    @doc "Like `from_utc_instant/1`, raising `SatMetadataError` on failure."
    @spec from_utc_instant!(DateTime.t()) :: t()
    def from_utc_instant!(%DateTime{} = dt) do
      case from_utc_instant(dt) do
        {:ok, epoch} -> epoch
        {:error, error} -> raise error
      end
    end

    @doc "Parse the `YYYY:DDD:SSSSS` form (all-zero open bounds are rejected)."
    @spec parse(String.t()) :: {:ok, t()} | {:error, SatMetadataError.t()}
    def parse(text) when is_binary(text) do
      case NIF.sat_metadata_epoch_parse(text) do
        {:ok, map} -> {:ok, struct!(__MODULE__, map)}
        {:error, detail} -> {:error, struct!(SatMetadataError, detail)}
      end
    end

    @doc "Like `parse/1`, raising `SatMetadataError` on failure."
    @spec parse!(String.t()) :: t()
    def parse!(text) do
      case parse(text) do
        {:ok, epoch} -> epoch
        {:error, error} -> raise error
      end
    end

    @doc "Convert this epoch to a UTC `DateTime`."
    @spec to_utc_instant(t()) :: DateTime.t()
    def to_utc_instant(%__MODULE__{} = epoch) do
      epoch
      |> to_tuple()
      |> NIF.sat_metadata_epoch_to_unix_us()
      |> Integer.floor_div(1_000_000)
      |> DateTime.from_unix!(:second)
    end

    @doc "Return the calendar date as `{year, month, day}`."
    @spec calendar_date(t()) :: {pos_integer(), pos_integer(), pos_integer()}
    def calendar_date(%__MODULE__{} = epoch) do
      epoch |> to_tuple() |> NIF.sat_metadata_epoch_calendar_date()
    end

    @doc "Render the `YYYY:DDD:SSSSS` form."
    @spec to_string(t()) :: String.t()
    def to_string(%__MODULE__{} = epoch) do
      epoch |> to_tuple() |> NIF.sat_metadata_epoch_to_string()
    end

    @doc false
    def to_tuple(%__MODULE__{year: y, day_of_year: d, second_of_day: s}), do: {y, d, s}
  end

  defimpl String.Chars, for: Sidereon.GNSS.SatMetadata.MetadataEpoch do
    def to_string(epoch), do: Sidereon.GNSS.SatMetadata.MetadataEpoch.to_string(epoch)
  end

  defmodule Validity do
    @moduledoc """
    Half-open validity interval (`start <= epoch < end`). A `nil` bound marks
    an open end (`0000:000:00000`).
    """

    alias Sidereon.GNSS.SatMetadata.MetadataEpoch
    alias Sidereon.NIF

    defstruct [:start, :end]

    @type t :: %__MODULE__{
            start: MetadataEpoch.t() | nil,
            end: MetadataEpoch.t() | nil
          }

    @doc "Returns `true` when `epoch` falls inside this half-open validity interval."
    @spec contains?(t(), MetadataEpoch.t() | DateTime.t() | String.t()) :: boolean()
    def contains?(%__MODULE__{start: start_ep, end: end_ep}, epoch) do
      epoch_tuple = SatMetadata.encode_epoch!(epoch)
      start_tuple = if start_ep, do: MetadataEpoch.to_tuple(start_ep)
      end_tuple = if end_ep, do: MetadataEpoch.to_tuple(end_ep)
      NIF.sat_metadata_validity_contains(start_tuple, end_tuple, epoch_tuple)
    end
  end

  defmodule SinexHeader do
    @moduledoc "Fields of the `%=SNX` header line."
    @enforce_keys [:version, :file_agency, :data_agency, :line]
    defstruct [:version, :file_agency, :created, :data_agency, :data_start, :data_end, :line]

    @type t :: %__MODULE__{
            version: String.t(),
            file_agency: String.t(),
            created: MetadataEpoch.t() | nil,
            data_agency: String.t(),
            data_start: MetadataEpoch.t() | nil,
            data_end: MetadataEpoch.t() | nil,
            line: String.t()
          }
  end

  defmodule SatelliteIdentifier do
    @moduledoc "One `SATELLITE/IDENTIFIER` row."
    @enforce_keys [:svn, :comment, :line]
    defstruct [:svn, :cospar_id, :norad_id, :block, :comment, :line]

    @type t :: %__MODULE__{
            svn: Svn.t(),
            cospar_id: String.t() | nil,
            norad_id: non_neg_integer() | nil,
            block: String.t() | nil,
            comment: String.t(),
            line: pos_integer()
          }
  end

  defmodule PrnAssignment do
    @moduledoc "One `SATELLITE/PRN` row."
    @enforce_keys [:svn, :validity, :prn, :comment, :line]
    defstruct [:svn, :validity, :prn, :comment, :line]

    @type t :: %__MODULE__{
            svn: Svn.t(),
            validity: Validity.t(),
            prn: String.t(),
            comment: String.t(),
            line: pos_integer()
          }
  end

  defmodule OrbitalSlot do
    @moduledoc "One `SATELLITE/PLANE` row."
    @enforce_keys [:svn, :validity, :plane, :slot, :comment, :line]
    defstruct [:svn, :validity, :plane, :slot, :comment, :line]

    @type t :: %__MODULE__{
            svn: Svn.t(),
            validity: Validity.t(),
            plane: String.t(),
            slot: String.t(),
            comment: String.t(),
            line: pos_integer()
          }
  end

  defmodule FrequencyChannel do
    @moduledoc "One `SATELLITE/FREQUENCY_CHANNEL` row."
    @enforce_keys [:svn, :validity, :channel, :comment, :line]
    defstruct [:svn, :validity, :channel, :comment, :line]

    @type t :: %__MODULE__{
            svn: Svn.t(),
            validity: Validity.t(),
            channel: integer(),
            comment: String.t(),
            line: pos_integer()
          }
  end

  defmodule SatelliteMass do
    @moduledoc "One `SATELLITE/MASS` row."
    @enforce_keys [:svn, :validity, :mass_kg, :comment, :line]
    defstruct [:svn, :validity, :mass_kg, :comment, :line]

    @type t :: %__MODULE__{
            svn: Svn.t(),
            validity: Validity.t(),
            mass_kg: float(),
            comment: String.t(),
            line: pos_integer()
          }
  end

  defmodule CenterOfMass do
    @moduledoc "One `SATELLITE/COM` row."
    @enforce_keys [:svn, :validity, :position_m, :comment, :line]
    defstruct [:svn, :validity, :position_m, :comment, :line]

    @type t :: %__MODULE__{
            svn: Svn.t(),
            validity: Validity.t(),
            position_m: {float(), float(), float()},
            comment: String.t(),
            line: pos_integer()
          }
  end

  defmodule Eccentricity do
    @moduledoc "One `SATELLITE/ECCENTRICITY` row."
    @enforce_keys [:svn, :equipment, :technique, :position_m, :comment, :line]
    defstruct [:svn, :equipment, :technique, :position_m, :comment, :line]

    @type t :: %__MODULE__{
            svn: Svn.t(),
            equipment: String.t(),
            technique: SatMetadata.technique(),
            position_m: {float(), float(), float()},
            comment: String.t(),
            line: pos_integer()
          }
  end

  defmodule TransmitPower do
    @moduledoc "One `SATELLITE/TX_POWER` row."
    @enforce_keys [:svn, :validity, :power_w, :comment, :line]
    defstruct [:svn, :validity, :power_w, :comment, :line]

    @type t :: %__MODULE__{
            svn: Svn.t(),
            validity: Validity.t(),
            power_w: non_neg_integer(),
            comment: String.t(),
            line: pos_integer()
          }
  end

  defmodule RawBlock do
    @moduledoc "An unmodelled SINEX block kept line for line."
    @enforce_keys [:name, :title, :line, :lines]
    defstruct [:name, :title, :line, :lines]

    @type t :: %__MODULE__{
            name: String.t(),
            title: String.t(),
            line: pos_integer(),
            lines: [String.t()]
          }
  end

  defmodule PrnReassignment do
    @moduledoc "A change of the satellite holding a PRN."
    @enforce_keys [:prn, :epoch, :from_svn, :from_end, :to_svn]
    defstruct [:prn, :epoch, :from_svn, :from_end, :to_svn]

    @type t :: %__MODULE__{
            prn: String.t(),
            epoch: MetadataEpoch.t(),
            from_svn: Svn.t(),
            from_end: MetadataEpoch.t(),
            to_svn: Svn.t()
          }
  end

  defmodule SatelliteIdentity do
    @moduledoc "Combined metadata of one satellite at one epoch."
    @enforce_keys [:svn]
    defstruct [
      :svn,
      :prn,
      :cospar_id,
      :norad_id,
      :block,
      :launch_date,
      :decommission_epoch,
      :mass_kg,
      :tx_power_w,
      :frequency_channel
    ]

    @type t :: %__MODULE__{
            svn: Svn.t(),
            prn: String.t() | nil,
            cospar_id: String.t() | nil,
            norad_id: non_neg_integer() | nil,
            block: String.t() | nil,
            launch_date: MetadataEpoch.t() | nil,
            decommission_epoch: MetadataEpoch.t() | nil,
            mass_kg: float() | nil,
            tx_power_w: non_neg_integer() | nil,
            frequency_channel: integer() | nil
          }
  end

  @type svn_input :: Svn.t() | String.t()
  @type epoch_input :: MetadataEpoch.t() | DateTime.t() | String.t()
  @type prn_input :: String.t() | {atom(), pos_integer()}

  # ── Parsing and loading ─────────────────────────────────────────────────────

  @doc "Parse the full text of an IGS satellite metadata SINEX file."
  @spec parse(String.t()) :: {:ok, t()} | {:error, SatMetadataError.t()}
  def parse(text) when is_binary(text) do
    case NIF.sat_metadata_parse(text) do
      {:ok, handle} -> {:ok, %__MODULE__{handle: handle}}
      {:error, detail} -> {:error, struct!(SatMetadataError, detail)}
    end
  end

  @doc "Like `parse/1`, raising `SatMetadataError` on failure."
  @spec parse!(String.t()) :: t()
  def parse!(text) do
    case parse(text) do
      {:ok, metadata} -> metadata
      {:error, error} -> raise error
    end
  end

  @doc "Read an IGS satellite metadata SINEX file from disk and parse it."
  @spec load(Path.t()) :: {:ok, t()} | {:error, SatMetadataError.t() | File.posix()}
  def load(path) when is_binary(path) do
    case File.read(path) do
      {:ok, text} -> parse(text)
      {:error, _} = err -> err
    end
  end

  @doc "Like `load/1`, raising on read or parse failure."
  @spec load!(Path.t()) :: t()
  def load!(path) when is_binary(path) do
    path |> File.read!() |> parse!()
  end

  # ── Block accessors ─────────────────────────────────────────────────────────

  @doc "Return the parsed `%=SNX` header."
  @spec header(t()) :: SinexHeader.t()
  def header(%__MODULE__{handle: handle}) do
    handle |> NIF.sat_metadata_header() |> decode_header()
  end

  @doc "Return all `SATELLITE/IDENTIFIER` rows in file order."
  @spec identifiers(t()) :: [SatelliteIdentifier.t()]
  def identifiers(%__MODULE__{handle: handle}) do
    handle |> NIF.sat_metadata_identifiers() |> Enum.map(&decode_identifier/1)
  end

  @doc "Return all `SATELLITE/PLANE` rows in file order."
  @spec orbital_slots(t()) :: [OrbitalSlot.t()]
  def orbital_slots(%__MODULE__{handle: handle}) do
    handle |> NIF.sat_metadata_orbital_slots() |> Enum.map(&decode_orbital_slot/1)
  end

  @doc "Return all `SATELLITE/PRN` rows in file order."
  @spec prn_assignments(t()) :: [PrnAssignment.t()]
  def prn_assignments(%__MODULE__{handle: handle}) do
    handle |> NIF.sat_metadata_prn_assignments() |> Enum.map(&decode_prn_assignment/1)
  end

  @doc "Return all `SATELLITE/FREQUENCY_CHANNEL` rows in file order."
  @spec frequency_channels(t()) :: [FrequencyChannel.t()]
  def frequency_channels(%__MODULE__{handle: handle}) do
    handle |> NIF.sat_metadata_frequency_channels() |> Enum.map(&decode_frequency_channel/1)
  end

  @doc "Return all `SATELLITE/MASS` rows in file order."
  @spec masses(t()) :: [SatelliteMass.t()]
  def masses(%__MODULE__{handle: handle}) do
    handle |> NIF.sat_metadata_masses() |> Enum.map(&decode_mass/1)
  end

  @doc "Return all `SATELLITE/COM` rows in file order."
  @spec centers_of_mass(t()) :: [CenterOfMass.t()]
  def centers_of_mass(%__MODULE__{handle: handle}) do
    handle |> NIF.sat_metadata_centers_of_mass() |> Enum.map(&decode_center_of_mass/1)
  end

  @doc "Return all `SATELLITE/ECCENTRICITY` rows in file order."
  @spec eccentricities(t()) :: [Eccentricity.t()]
  def eccentricities(%__MODULE__{handle: handle}) do
    handle |> NIF.sat_metadata_eccentricities() |> Enum.map(&decode_eccentricity/1)
  end

  @doc "Return all `SATELLITE/TX_POWER` rows in file order."
  @spec transmit_powers(t()) :: [TransmitPower.t()]
  def transmit_powers(%__MODULE__{handle: handle}) do
    handle |> NIF.sat_metadata_transmit_powers() |> Enum.map(&decode_transmit_power/1)
  end

  @doc "Return every unmodelled SINEX block in file order, as written."
  @spec other_blocks(t()) :: [RawBlock.t()]
  def other_blocks(%__MODULE__{handle: handle}) do
    handle |> NIF.sat_metadata_other_blocks() |> Enum.map(&struct!(RawBlock, &1))
  end

  # ── Identifier and dated lookups ────────────────────────────────────────────

  @doc "Return the `SATELLITE/IDENTIFIER` row for `svn`, or `nil`."
  @spec identifier(t(), svn_input()) :: SatelliteIdentifier.t() | nil
  def identifier(%__MODULE__{handle: handle}, svn) do
    {letter, number} = encode_svn!(svn)

    case NIF.sat_metadata_identifier(handle, letter, number) do
      nil -> nil
      row -> decode_identifier(row)
    end
  end

  @doc "Return a satellite's COSPAR ID, or `nil`."
  @spec cospar_id(t(), svn_input()) :: String.t() | nil
  def cospar_id(%__MODULE__{handle: handle}, svn) do
    {letter, number} = encode_svn!(svn)
    NIF.sat_metadata_cospar_id(handle, letter, number)
  end

  @doc "Return a satellite's NORAD catalog number, or `nil`."
  @spec norad_id(t(), svn_input()) :: non_neg_integer() | nil
  def norad_id(%__MODULE__{handle: handle}, svn) do
    {letter, number} = encode_svn!(svn)
    NIF.sat_metadata_norad_id(handle, letter, number)
  end

  @doc ~s{Return a satellite's block type (`"GPS-IIIA"`, `"GLO-K1B"`, etc.), or `nil`.}
  @spec block(t(), svn_input()) :: String.t() | nil
  def block(%__MODULE__{handle: handle}, svn) do
    {letter, number} = encode_svn!(svn)
    NIF.sat_metadata_block(handle, letter, number)
  end

  @doc "Look up the SVN carrying a NORAD catalog number, or `nil`."
  @spec svn_for_norad_id(t(), integer()) :: Svn.t() | nil
  def svn_for_norad_id(%__MODULE__{handle: handle}, norad_id) when is_integer(norad_id) do
    case NIF.sat_metadata_svn_for_norad_id(handle, norad_id) do
      nil -> nil
      map -> decode_svn(map)
    end
  end

  @doc "Look up the SVN carrying a COSPAR ID, or `nil`."
  @spec svn_for_cospar_id(t(), String.t()) :: Svn.t() | nil
  def svn_for_cospar_id(%__MODULE__{handle: handle}, cospar_id) when is_binary(cospar_id) do
    case NIF.sat_metadata_svn_for_cospar_id(handle, cospar_id) do
      nil -> nil
      map -> decode_svn(map)
    end
  end

  @doc "Return a satellite's launch date (parsed from its identifier comment), or `nil`."
  @spec launch_date(t(), svn_input()) :: MetadataEpoch.t() | nil
  def launch_date(%__MODULE__{handle: handle}, svn) do
    {letter, number} = encode_svn!(svn)

    case NIF.sat_metadata_launch_date(handle, letter, number) do
      nil -> nil
      map -> decode_epoch(map)
    end
  end

  @doc "Return when a satellite's latest PRN assignment ended, or `nil` if still open or absent."
  @spec decommission_epoch(t(), svn_input()) :: MetadataEpoch.t() | nil
  def decommission_epoch(%__MODULE__{handle: handle}, svn) do
    {letter, number} = encode_svn!(svn)

    case NIF.sat_metadata_decommission_epoch(handle, letter, number) do
      nil -> nil
      map -> decode_epoch(map)
    end
  end

  @doc "Return the PRN held by `svn` at `epoch`, or `nil`."
  @spec prn_at(t(), svn_input(), epoch_input()) :: String.t() | nil
  def prn_at(%__MODULE__{handle: handle}, svn, epoch) do
    {letter, number} = encode_svn!(svn)
    NIF.sat_metadata_prn_at(handle, letter, number, encode_epoch!(epoch))
  end

  @doc "Return the SVN holding `prn` at `epoch`, or `nil`."
  @spec svn_at(t(), prn_input(), epoch_input()) :: Svn.t() | nil
  def svn_at(%__MODULE__{handle: handle}, prn, epoch) do
    case NIF.sat_metadata_svn_at(handle, encode_prn!(prn), encode_epoch!(epoch)) do
      nil -> nil
      map -> decode_svn(map)
    end
  end

  @doc "Return every assignment of `prn`, earliest first."
  @spec prn_history(t(), prn_input()) :: [PrnAssignment.t()]
  def prn_history(%__MODULE__{handle: handle}, prn) do
    handle
    |> NIF.sat_metadata_prn_history(encode_prn!(prn))
    |> Enum.map(&decode_prn_assignment/1)
  end

  @doc "Return every PRN reassignment whose epoch lies in `[start_epoch, end_epoch)`."
  @spec prn_reassignments(t(), epoch_input(), epoch_input()) :: [PrnReassignment.t()]
  def prn_reassignments(%__MODULE__{handle: handle}, start_epoch, end_epoch) do
    handle
    |> NIF.sat_metadata_prn_reassignments(encode_epoch!(start_epoch), encode_epoch!(end_epoch))
    |> Enum.map(&decode_prn_reassignment/1)
  end

  @doc "Return a satellite's orbital plane and slot at `epoch`, or `nil`."
  @spec orbital_slot_at(t(), svn_input(), epoch_input()) :: OrbitalSlot.t() | nil
  def orbital_slot_at(%__MODULE__{handle: handle}, svn, epoch) do
    {letter, number} = encode_svn!(svn)

    case NIF.sat_metadata_orbital_slot_at(handle, letter, number, encode_epoch!(epoch)) do
      nil -> nil
      row -> decode_orbital_slot(row)
    end
  end

  @doc "Return a GLONASS satellite's frequency channel number at `epoch`, or `nil`."
  @spec frequency_channel_at(t(), svn_input(), epoch_input()) :: integer() | nil
  def frequency_channel_at(%__MODULE__{handle: handle}, svn, epoch) do
    {letter, number} = encode_svn!(svn)
    NIF.sat_metadata_frequency_channel_at(handle, letter, number, encode_epoch!(epoch))
  end

  @doc "Return a satellite's mass in kg at `epoch`, or `nil`."
  @spec mass_kg_at(t(), svn_input(), epoch_input()) :: float() | nil
  def mass_kg_at(%__MODULE__{handle: handle}, svn, epoch) do
    {letter, number} = encode_svn!(svn)
    NIF.sat_metadata_mass_kg_at(handle, letter, number, encode_epoch!(epoch))
  end

  @doc "Return a satellite's spacecraft-frame center of mass `{x, y, z}` in metres at `epoch`, or `nil`."
  @spec center_of_mass_at(t(), svn_input(), epoch_input()) :: {float(), float(), float()} | nil
  def center_of_mass_at(%__MODULE__{handle: handle}, svn, epoch) do
    {letter, number} = encode_svn!(svn)
    NIF.sat_metadata_center_of_mass_at(handle, letter, number, encode_epoch!(epoch))
  end

  @doc "Return a satellite's total transmit power in watts at `epoch`, or `nil`."
  @spec tx_power_w_at(t(), svn_input(), epoch_input()) :: non_neg_integer() | nil
  def tx_power_w_at(%__MODULE__{handle: handle}, svn, epoch) do
    {letter, number} = encode_svn!(svn)
    NIF.sat_metadata_tx_power_w_at(handle, letter, number, encode_epoch!(epoch))
  end

  @doc "Return a satellite's `SATELLITE/ECCENTRICITY` rows in file order."
  @spec eccentricities_of(t(), svn_input()) :: [Eccentricity.t()]
  def eccentricities_of(%__MODULE__{handle: handle}, svn) do
    {letter, number} = encode_svn!(svn)

    handle
    |> NIF.sat_metadata_eccentricities_of(letter, number)
    |> Enum.map(&decode_eccentricity/1)
  end

  @doc "Return the combined metadata of `svn` at `epoch`, or `nil` if unknown."
  @spec identity_at(t(), svn_input(), epoch_input()) :: SatelliteIdentity.t() | nil
  def identity_at(%__MODULE__{handle: handle}, svn, epoch) do
    {letter, number} = encode_svn!(svn)

    case NIF.sat_metadata_identity_at(handle, letter, number, encode_epoch!(epoch)) do
      nil -> nil
      row -> decode_satellite_identity(row)
    end
  end

  @doc "Return the combined metadata of the satellite holding `prn` at `epoch`, or `nil`."
  @spec identity_for_prn_at(t(), prn_input(), epoch_input()) :: SatelliteIdentity.t() | nil
  def identity_for_prn_at(%__MODULE__{handle: handle}, prn, epoch) do
    case NIF.sat_metadata_identity_for_prn_at(handle, encode_prn!(prn), encode_epoch!(epoch)) do
      nil -> nil
      row -> decode_satellite_identity(row)
    end
  end

  @doc "Return every satellite holding a PRN at `epoch`, ordered by PRN."
  @spec satellites_at(t(), epoch_input()) :: [SatelliteIdentity.t()]
  def satellites_at(%__MODULE__{handle: handle}, epoch) do
    handle
    |> NIF.sat_metadata_satellites_at(encode_epoch!(epoch))
    |> Enum.map(&decode_satellite_identity/1)
  end

  # ── Internal encoding / decoding helpers ────────────────────────────────────

  @doc false
  def encode_epoch!(%MetadataEpoch{} = epoch), do: MetadataEpoch.to_tuple(epoch)

  def encode_epoch!(%DateTime{} = dt) do
    dt |> MetadataEpoch.from_utc_instant!() |> MetadataEpoch.to_tuple()
  end

  def encode_epoch!(text) when is_binary(text) do
    text |> MetadataEpoch.parse!() |> MetadataEpoch.to_tuple()
  end

  @doc false
  def decode_epoch(nil), do: nil
  def decode_epoch(%{} = map), do: struct!(MetadataEpoch, map)

  @doc false
  def decode_svn(%{} = map), do: struct!(Svn, map)

  defp encode_svn!(%Svn{system: system, number: number}) do
    {:ok, letter} = System.letter(system)
    {letter, number}
  end

  defp encode_svn!(text) when is_binary(text) do
    text |> Svn.parse!() |> encode_svn!()
  end

  defp encode_prn!(prn) when is_binary(prn), do: prn

  defp encode_prn!({system, prn}) when is_integer(prn) and prn > 0 do
    {:ok, letter} = System.letter(system)
    letter <> String.pad_leading(Integer.to_string(prn), 2, "0")
  end

  defp decode_validity(%{start: s, end: e}) do
    %Validity{start: decode_epoch(s), end: decode_epoch(e)}
  end

  defp decode_header(%{} = map) do
    %SinexHeader{
      version: map.version,
      file_agency: map.file_agency,
      created: decode_epoch(map.created),
      data_agency: map.data_agency,
      data_start: decode_epoch(map.data_start),
      data_end: decode_epoch(map.data_end),
      line: map.line
    }
  end

  defp decode_identifier(%{} = map) do
    %SatelliteIdentifier{
      svn: decode_svn(map.svn),
      cospar_id: map.cospar_id,
      norad_id: map.norad_id,
      block: map.block,
      comment: map.comment,
      line: map.line
    }
  end

  defp decode_prn_assignment(%{} = map) do
    %PrnAssignment{
      svn: decode_svn(map.svn),
      validity: decode_validity(map.validity),
      prn: map.prn,
      comment: map.comment,
      line: map.line
    }
  end

  defp decode_orbital_slot(%{} = map) do
    %OrbitalSlot{
      svn: decode_svn(map.svn),
      validity: decode_validity(map.validity),
      plane: map.plane,
      slot: map.slot,
      comment: map.comment,
      line: map.line
    }
  end

  defp decode_frequency_channel(%{} = map) do
    %FrequencyChannel{
      svn: decode_svn(map.svn),
      validity: decode_validity(map.validity),
      channel: map.channel,
      comment: map.comment,
      line: map.line
    }
  end

  defp decode_mass(%{} = map) do
    %SatelliteMass{
      svn: decode_svn(map.svn),
      validity: decode_validity(map.validity),
      mass_kg: map.mass_kg,
      comment: map.comment,
      line: map.line
    }
  end

  defp decode_center_of_mass(%{} = map) do
    %CenterOfMass{
      svn: decode_svn(map.svn),
      validity: decode_validity(map.validity),
      position_m: map.position_m,
      comment: map.comment,
      line: map.line
    }
  end

  defp decode_eccentricity(%{} = map) do
    %Eccentricity{
      svn: decode_svn(map.svn),
      equipment: map.equipment,
      technique: map.technique,
      position_m: map.position_m,
      comment: map.comment,
      line: map.line
    }
  end

  defp decode_transmit_power(%{} = map) do
    %TransmitPower{
      svn: decode_svn(map.svn),
      validity: decode_validity(map.validity),
      power_w: map.power_w,
      comment: map.comment,
      line: map.line
    }
  end

  defp decode_prn_reassignment(%{} = map) do
    %PrnReassignment{
      prn: map.prn,
      epoch: decode_epoch(map.epoch),
      from_svn: decode_svn(map.from_svn),
      from_end: decode_epoch(map.from_end),
      to_svn: decode_svn(map.to_svn)
    }
  end

  defp decode_satellite_identity(%{} = map) do
    %SatelliteIdentity{
      svn: decode_svn(map.svn),
      prn: map.prn,
      cospar_id: map.cospar_id,
      norad_id: map.norad_id,
      block: map.block,
      launch_date: decode_epoch(map.launch_date),
      decommission_epoch: decode_epoch(map.decommission_epoch),
      mass_kg: map.mass_kg,
      tx_power_w: map.tx_power_w,
      frequency_channel: map.frequency_channel
    }
  end
end

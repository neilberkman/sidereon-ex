defmodule Sidereon.EOP do
  @moduledoc """
  Sans-I/O Earth orientation and leap-second file parsers, table conversions,
  and caller-loaded time tables (`sidereon::eop`).

  Parses:
    * IERS `finals2000A.all` / `finals2000A.daily` / `finals2000A.data` (`parse_finals2000a/1`),
    * IERS `finals.all` / `finals.daily` / `finals.data` (`parse_finals_iau1980/1`),
    * IERS EOP 20 C04 (`parse_eop_20_c04/1`) and EOP 14 C04 (`parse_eop_14_c04/1`),
    * NIST / IETF / IANA / IERS `leap-seconds.list` with FIPS 180-4 SHA-1 verification (`parse_leap_seconds_list/1`),
    * IERS Bulletin C `Leap_Second.dat` (`parse_iers_leap_second_dat/1`),
    * USNO `tai-utc.dat` (`parse_tai_utc_dat/1`).

  Parsed tables project into `Ut1Entry`, `LeapSecondEntry`, `TimeTables`,
  `Sidereon.Iers2010EarthOrientationProvider`, and
  `Sidereon.PolarMotionSeriesEarthOrientationProvider`.
  """

  alias Sidereon.Iers2010EarthOrientationProvider
  alias Sidereon.Iers2010EarthOrientationProvider.FrameTransformError
  alias Sidereon.Iers2010EarthOrientationProvider.{FrameTransformError, Iers2010EopSample}
  alias Sidereon.NIF
  alias Sidereon.PolarMotionSeriesEarthOrientationProvider
  alias Sidereon.UtcDateTime

  @type flag :: :final | :predicted
  @type finals_value_source :: :bulletin_b | :bulletin_a_final | :bulletin_a_predicted
  @type celestial_pole_convention :: :iau2000a | :iau1980
  @type c04_series :: :eop_20_c04 | :eop_14_c04
  @type missing_field_policy :: :skip_row | :zero
  @type leap_second_format :: :leap_seconds_list | :iers_leap_second_dat | :usno_tai_utc_dat
  @type expiration_status ::
          {:valid, %{expires_mjd: integer()}}
          | {:expired, %{expires_mjd: integer(), days_expired: integer()}}
          | :unspecified
  @type validity :: :strict | :permissive

  defmodule EopFileError do
    @moduledoc "Typed error returned when parsing or converting an EOP or leap-second file."

    defexception [:kind, :detail, :message]

    @type kind ::
            :not_utf8
            | :empty
            | :malformed_line
            | :non_finite
            | :missing_checksum
            | :checksum_mismatch
            | :non_monotonic_epoch
            | :conversion
            | :index_out_of_range
            | :invalid_input
            | :other

    @type t :: %__MODULE__{kind: kind(), detail: map(), message: String.t()}
  end

  defmodule Ut1Entry do
    @moduledoc "One daily UT1−UTC sample keyed by UTC Modified Julian Date."

    @enforce_keys [:mjd, :ut1_utc]
    defstruct [:mjd, :ut1_utc]

    @type t :: %__MODULE__{mjd: integer(), ut1_utc: float()}
  end

  defmodule LeapSecondEntry do
    @moduledoc "One post-1972 TAI−UTC step keyed by UTC Modified Julian Date."

    @enforce_keys [:mjd, :tai_utc]
    defstruct [:mjd, :tai_utc]

    @type t :: %__MODULE__{mjd: integer(), tai_utc: float()}
  end

  defmodule PolarMotionSample do
    @moduledoc "One polar-motion sample keyed by TDB seconds past J2000."

    @enforce_keys [:epoch_tdb_seconds, :xp_rad, :yp_rad]
    defstruct [:epoch_tdb_seconds, :xp_rad, :yp_rad]

    @type t :: %__MODULE__{epoch_tdb_seconds: float(), xp_rad: float(), yp_rad: float()}
  end

  defmodule FinalsRow do
    @moduledoc "One daily record from an IERS `finals2000A.*` or `finals.*` file."

    @enforce_keys [:year, :month, :day, :mjd, :mjd_utc]
    defstruct [
      :year,
      :month,
      :day,
      :mjd,
      :mjd_utc,
      :pm_flag_a,
      :pm_x_a_arcsec,
      :pm_x_a_sigma_arcsec,
      :pm_y_a_arcsec,
      :pm_y_a_sigma_arcsec,
      :ut1_flag_a,
      :ut1_utc_a_s,
      :ut1_utc_a_sigma_s,
      :lod_a_ms,
      :lod_a_sigma_ms,
      :celestial_flag_a,
      :dx_a_mas,
      :dx_a_sigma_mas,
      :dy_a_mas,
      :dy_a_sigma_mas,
      :dpsi_a_mas,
      :dpsi_a_sigma_mas,
      :deps_a_mas,
      :deps_a_sigma_mas,
      :pm_x_b_arcsec,
      :pm_y_b_arcsec,
      :ut1_utc_b_s,
      :dx_b_mas,
      :dy_b_mas,
      :dpsi_b_mas,
      :deps_b_mas
    ]

    @type t :: %__MODULE__{}
  end

  defmodule C04Row do
    @moduledoc "One daily final combined record from an IERS EOP 20 C04 or 14 C04 file."

    @enforce_keys [:year, :month, :day, :hour, :mjd, :mjd_utc]
    defstruct [
      :year,
      :month,
      :day,
      :hour,
      :mjd,
      :mjd_utc,
      :pm_x_arcsec,
      :pm_x_sigma_arcsec,
      :pm_y_arcsec,
      :pm_y_sigma_arcsec,
      :ut1_utc_s,
      :ut1_utc_sigma_s,
      :lod_s,
      :lod_sigma_s,
      :dx_arcsec,
      :dx_sigma_arcsec,
      :dy_arcsec,
      :dy_sigma_arcsec,
      :dpsi_arcsec,
      :dpsi_sigma_arcsec,
      :deps_arcsec,
      :deps_sigma_arcsec,
      :pm_x_rate_arcsec_per_day,
      :pm_x_rate_sigma_arcsec_per_day,
      :pm_y_rate_arcsec_per_day,
      :pm_y_rate_sigma_arcsec_per_day
    ]

    @type t :: %__MODULE__{}
  end

  defmodule LeapSecondFileEntry do
    @moduledoc "One parsed entry from a leap-second file."

    @enforce_keys [:mjd_utc, :year, :month, :day, :tai_utc_s]
    defstruct [
      :mjd_utc,
      :year,
      :month,
      :day,
      :tai_utc_s,
      :ntp_seconds,
      :drift_ref_mjd,
      :drift_rate_s_per_day
    ]

    @type t :: %__MODULE__{
            mjd_utc: integer(),
            year: integer(),
            month: 1..12,
            day: 1..31,
            tai_utc_s: float(),
            ntp_seconds: non_neg_integer() | nil,
            drift_ref_mjd: float() | nil,
            drift_rate_s_per_day: float() | nil
          }
  end

  defmodule FinalsConversionOptions do
    @moduledoc "Options controlling projection of a `FinalsTable` into provider sample types."

    defstruct prefer_bulletin_b: true,
              include_predictions: true,
              missing_lod: :zero,
              missing_celestial_pole: :zero

    @type t :: %__MODULE__{
            prefer_bulletin_b: boolean(),
            include_predictions: boolean(),
            missing_lod: Sidereon.EOP.missing_field_policy(),
            missing_celestial_pole: Sidereon.EOP.missing_field_policy()
          }
  end

  defmodule C04ConversionOptions do
    @moduledoc "Options controlling projection of a `C04Table` into `Iers2010EopSample` values."

    defstruct use_pole_rates: true,
              missing_lod: :zero,
              missing_celestial_pole: :zero

    @type t :: %__MODULE__{
            use_pole_rates: boolean(),
            missing_lod: Sidereon.EOP.missing_field_policy(),
            missing_celestial_pole: Sidereon.EOP.missing_field_policy()
          }
  end

  defmodule FinalsTable do
    @moduledoc "Parsed IERS `finals2000A.*` or `finals.*` table."

    alias Sidereon.EOP

    @derive {Inspect, except: [:handle]}
    @enforce_keys [:handle, :convention, :row_count]
    defstruct [:handle, :convention, :row_count, :first_predicted_mjd, :last_bulletin_b_mjd]

    @type t :: %__MODULE__{
            handle: reference(),
            convention: EOP.celestial_pole_convention(),
            row_count: non_neg_integer(),
            first_predicted_mjd: integer() | nil,
            last_bulletin_b_mjd: integer() | nil
          }

    def rows(%__MODULE__{} = table), do: EOP.finals_rows(table)
    def row_at(%__MODULE__{} = table, index), do: EOP.finals_row_at(table, index)

    def resolved_row(%__MODULE__{} = table, index, prefer_bulletin_b \\ true),
      do: EOP.finals_row_resolved(table, index, prefer_bulletin_b)

    def first_predicted_mjd(%__MODULE__{first_predicted_mjd: mjd}), do: mjd
    def last_bulletin_b_mjd(%__MODULE__{last_bulletin_b_mjd: mjd}), do: mjd

    def to_ut1_entries(%__MODULE__{} = table, opts \\ %EOP.FinalsConversionOptions{}),
      do: EOP.finals_to_ut1_entries(table, opts)

    def to_iers2010_samples(%__MODULE__{} = table, opts \\ %EOP.FinalsConversionOptions{}),
      do: EOP.finals_to_iers2010_samples(table, opts)

    def to_iers2010_provider(%__MODULE__{} = table, opts \\ %EOP.FinalsConversionOptions{}),
      do: EOP.finals_to_iers2010_provider(table, opts)

    def to_iers2010_provider_with_leap_seconds(
          %__MODULE__{} = table,
          leap_seconds,
          opts \\ %EOP.FinalsConversionOptions{}
        ), do: EOP.finals_to_iers2010_provider_with_leap_seconds(table, leap_seconds, opts)

    def to_polar_motion_samples(%__MODULE__{} = table, leap_seconds, opts \\ %EOP.FinalsConversionOptions{}),
      do: EOP.finals_to_polar_motion_samples(table, leap_seconds, opts)

    def to_polar_motion_provider(%__MODULE__{} = table, leap_seconds, opts \\ %EOP.FinalsConversionOptions{}),
      do: EOP.finals_to_polar_motion_provider(table, leap_seconds, opts)

    def bracket_iers2010_samples(%__MODULE__{} = table, mjd_utc, opts \\ %EOP.FinalsConversionOptions{}),
      do: EOP.finals_bracket_iers2010_samples(table, mjd_utc, opts)
  end

  defmodule C04Table do
    @moduledoc "Parsed IERS EOP 20 C04 or 14 C04 table."

    alias Sidereon.EOP

    @derive {Inspect, except: [:handle]}
    @enforce_keys [:handle, :series, :convention, :row_count]
    defstruct [:handle, :series, :convention, :row_count]

    @type t :: %__MODULE__{
            handle: reference(),
            series: EOP.c04_series(),
            convention: EOP.celestial_pole_convention(),
            row_count: non_neg_integer()
          }

    def rows(%__MODULE__{} = table), do: EOP.c04_rows(table)
    def row_at(%__MODULE__{} = table, index), do: EOP.c04_row_at(table, index)
    def to_ut1_entries(%__MODULE__{} = table), do: EOP.c04_to_ut1_entries(table)

    def to_iers2010_samples(%__MODULE__{} = table, opts \\ %EOP.C04ConversionOptions{}),
      do: EOP.c04_to_iers2010_samples(table, opts)

    def to_iers2010_provider(%__MODULE__{} = table, opts \\ %EOP.C04ConversionOptions{}),
      do: EOP.c04_to_iers2010_provider(table, opts)

    def to_iers2010_provider_with_leap_seconds(
          %__MODULE__{} = table,
          leap_seconds,
          opts \\ %EOP.C04ConversionOptions{}
        ), do: EOP.c04_to_iers2010_provider_with_leap_seconds(table, leap_seconds, opts)

    def to_polar_motion_samples(%__MODULE__{} = table, leap_seconds),
      do: EOP.c04_to_polar_motion_samples(table, leap_seconds)

    def to_polar_motion_provider(%__MODULE__{} = table, leap_seconds),
      do: EOP.c04_to_polar_motion_provider(table, leap_seconds)

    def bracket_iers2010_samples(%__MODULE__{} = table, mjd_utc, opts \\ %EOP.C04ConversionOptions{}),
      do: EOP.c04_bracket_iers2010_samples(table, mjd_utc, opts)
  end

  defmodule LeapSecondFile do
    @moduledoc "Parsed leap-second table with expiration metadata and optional SHA-1 digest."

    alias Sidereon.EOP

    @derive {Inspect, except: [:handle]}
    @enforce_keys [:handle, :format, :entries]
    defstruct [
      :handle,
      :format,
      :entries,
      :updated_ntp_s,
      :expires_ntp_s,
      :expires_mjd,
      :expires_date,
      :sha1_digest
    ]

    @type t :: %__MODULE__{
            handle: reference(),
            format: EOP.leap_second_format(),
            entries: [EOP.LeapSecondFileEntry.t()],
            updated_ntp_s: non_neg_integer() | nil,
            expires_ntp_s: non_neg_integer() | nil,
            expires_mjd: integer() | nil,
            expires_date: {integer(), 1..12, 1..31} | nil,
            sha1_digest: [non_neg_integer()] | nil
          }

    def expired_at_mjd?(%__MODULE__{} = file, mjd_utc), do: EOP.leap_second_is_expired_at_mjd(file, mjd_utc)
    def expired_at_jd?(%__MODULE__{} = file, jd_utc), do: EOP.leap_second_is_expired_at_jd(file, jd_utc)

    def expiration_status_at_mjd(%__MODULE__{} = file, mjd_utc),
      do: EOP.leap_second_expiration_status_at_mjd(file, mjd_utc)

    def to_leap_second_entries(%__MODULE__{} = file), do: EOP.leap_second_to_entries(file)
    def leap_second_table(%__MODULE__{} = file), do: EOP.leap_second_table(file)
    def tai_minus_utc_at_mjd(%__MODULE__{} = file, mjd_utc), do: EOP.leap_second_tai_minus_utc_at_mjd(file, mjd_utc)
  end

  defmodule TimeTables do
    @moduledoc """
    Validated caller-supplied leap-second and UT1−UTC tables for time-scale
    conversions and Earth-orientation frame transforms.
    """

    alias Sidereon.EOP

    @derive {Inspect, except: [:handle]}
    @enforce_keys [:handle]
    defstruct [:handle]

    @opaque t :: %__MODULE__{handle: reference()}

    @doc "Build validated `TimeTables` from leap-second entries (or a `LeapSecondFile`) and UT1 entries."
    @spec new([EOP.LeapSecondEntry.t()] | EOP.LeapSecondFile.t(), [EOP.Ut1Entry.t()]) ::
            {:ok, t()}
            | {:error, FrameTransformError.t() | EOP.EopFileError.t()}
    def new(leap_seconds, ut1_entries), do: EOP.time_tables_new(leap_seconds, ut1_entries)
  end

  defmodule TimeScales do
    @moduledoc "Resolved split-Julian-date time scales for one instant."

    @enforce_keys [:jd_whole, :ut1_fraction, :tt_fraction, :tdb_fraction, :jd_ut1, :jd_tt, :jd_tdb]
    defstruct [:jd_whole, :ut1_fraction, :tt_fraction, :tdb_fraction, :jd_ut1, :jd_tt, :jd_tdb, :ut1_degraded]

    @type t :: %__MODULE__{
            jd_whole: float(),
            ut1_fraction: float(),
            tt_fraction: float(),
            tdb_fraction: float(),
            jd_ut1: float(),
            jd_tt: float(),
            jd_tdb: float(),
            ut1_degraded: :before_coverage | :after_coverage | nil
          }
  end

  @allowed_finals_opt_keys [:prefer_bulletin_b, :include_predictions, :missing_lod, :missing_celestial_pole]
  @allowed_c04_opt_keys [:use_pole_rates, :missing_lod, :missing_celestial_pole]

  # --- Parsers ---------------------------------------------------------------

  @doc "Parse IERS `finals2000A.all`, `finals2000A.daily`, or `finals2000A.data` bytes."
  @spec parse_finals2000a(binary()) :: {:ok, FinalsTable.t()} | {:error, EopFileError.t()}
  def parse_finals2000a(bytes) when is_binary(bytes), do: NIF.eop_parse_finals2000a(bytes) |> decode_finals_meta()

  @doc "Parse IERS IAU 1980 `finals.all`, `finals.daily`, or `finals.data` bytes."
  @spec parse_finals_iau1980(binary()) :: {:ok, FinalsTable.t()} | {:error, EopFileError.t()}
  def parse_finals_iau1980(bytes) when is_binary(bytes), do: NIF.eop_parse_finals_iau1980(bytes) |> decode_finals_meta()

  @doc "Parse IERS EOP 20 C04 bytes (0h or 12h UTC, IAU 2000A or IAU 1980)."
  @spec parse_eop_20_c04(binary()) :: {:ok, C04Table.t()} | {:error, EopFileError.t()}
  def parse_eop_20_c04(bytes) when is_binary(bytes), do: NIF.eop_parse_eop_20_c04(bytes) |> decode_c04_meta()

  @doc "Parse IERS EOP 14 C04 (or legacy 16-column C04) bytes."
  @spec parse_eop_14_c04(binary()) :: {:ok, C04Table.t()} | {:error, EopFileError.t()}
  def parse_eop_14_c04(bytes) when is_binary(bytes), do: NIF.eop_parse_eop_14_c04(bytes) |> decode_c04_meta()

  @doc "Parse NIST / IETF / IANA / IERS `leap-seconds.list` bytes with SHA-1 verification."
  @spec parse_leap_seconds_list(binary()) :: {:ok, LeapSecondFile.t()} | {:error, EopFileError.t()}
  def parse_leap_seconds_list(bytes) when is_binary(bytes),
    do: NIF.eop_parse_leap_seconds_list(bytes) |> decode_leap_file()

  @doc "Parse IERS Bulletin C `Leap_Second.dat` bytes."
  @spec parse_iers_leap_second_dat(binary()) :: {:ok, LeapSecondFile.t()} | {:error, EopFileError.t()}
  def parse_iers_leap_second_dat(bytes) when is_binary(bytes),
    do: NIF.eop_parse_iers_leap_second_dat(bytes) |> decode_leap_file()

  @doc "Parse USNO `tai-utc.dat` bytes (pre-1972 linear drift and post-1972 integer steps)."
  @spec parse_tai_utc_dat(binary()) :: {:ok, LeapSecondFile.t()} | {:error, EopFileError.t()}
  def parse_tai_utc_dat(bytes) when is_binary(bytes), do: NIF.eop_parse_tai_utc_dat(bytes) |> decode_leap_file()

  # --- FinalsTable operations ------------------------------------------------

  @doc "Return all rows of a parsed `FinalsTable`."
  @spec finals_rows(FinalsTable.t()) :: {:ok, [FinalsRow.t()]} | {:error, EopFileError.t()}
  def finals_rows(%FinalsTable{handle: handle}) do
    case NIF.eop_finals_rows(handle) do
      {:ok, rows} -> {:ok, Enum.map(rows, &struct!(FinalsRow, &1))}
      {:error, details} -> {:error, struct!(EopFileError, details)}
    end
  end

  @max_usize 18_446_744_073_709_551_615

  @doc "Return one row of a parsed `FinalsTable` by 0-based index."
  @spec finals_row_at(FinalsTable.t(), integer()) :: {:ok, FinalsRow.t()} | {:error, EopFileError.t()}
  def finals_row_at(%FinalsTable{handle: handle}, index)
      when is_integer(index) and index >= 0 and index <= @max_usize do
    case NIF.eop_finals_row_at(handle, index) do
      {:ok, row} -> {:ok, struct!(FinalsRow, row)}
      {:error, details} -> {:error, struct!(EopFileError, details)}
    end
  end

  def finals_row_at(%FinalsTable{row_count: len}, index) do
    {:error, index_out_of_range_error(index, len)}
  end

  @doc """
  Resolve UT1−UTC, polar motion, and celestial-pole offsets on row `index` of a
  `FinalsTable` using `prefer_bulletin_b`.
  """
  @spec finals_row_resolved(FinalsTable.t(), integer(), boolean()) ::
          {:ok,
           %{
             ut1_utc_s: {float(), finals_value_source()} | nil,
             polar_motion_arcsec: {{float(), float()}, finals_value_source()} | nil,
             celestial_pole_iau2000a_mas: {{float(), float()}, finals_value_source()} | nil,
             celestial_pole_iau1980_mas: {{float(), float()}, finals_value_source()} | nil
           }}
          | {:error, EopFileError.t()}
  def finals_row_resolved(table, index, prefer_bulletin_b \\ true)

  def finals_row_resolved(%FinalsTable{handle: handle}, index, prefer_bulletin_b)
      when is_integer(index) and index >= 0 and index <= @max_usize and is_boolean(prefer_bulletin_b) do
    case NIF.eop_finals_row_resolved(handle, index, prefer_bulletin_b) do
      {:ok, {ut1, pm, cel2000, cel1980}} ->
        {:ok,
         %{
           ut1_utc_s: ut1,
           polar_motion_arcsec: pm,
           celestial_pole_iau2000a_mas: cel2000,
           celestial_pole_iau1980_mas: cel1980
         }}

      {:error, details} ->
        {:error, struct!(EopFileError, details)}
    end
  end

  def finals_row_resolved(%FinalsTable{row_count: len}, index, prefer_bulletin_b) when is_boolean(prefer_bulletin_b) do
    {:error, index_out_of_range_error(index, len)}
  end

  def finals_row_resolved(%FinalsTable{}, _index, _prefer_bulletin_b) do
    {:error,
     %EopFileError{
       kind: :invalid_input,
       detail: %{field: "prefer_bulletin_b", reason: "must be a boolean"},
       message: "prefer_bulletin_b must be a boolean"
     }}
  end

  @doc "Extract `Ut1Entry` rows from a `FinalsTable`."
  @spec finals_to_ut1_entries(FinalsTable.t(), FinalsConversionOptions.t() | keyword()) ::
          {:ok, [Ut1Entry.t()]} | {:error, EopFileError.t()}
  def finals_to_ut1_entries(%FinalsTable{handle: handle}, opts \\ %FinalsConversionOptions{}) do
    with {:ok, opts_term} <- encode_finals_options(opts) do
      case NIF.eop_finals_to_ut1_entries(handle, opts_term) do
        {:ok, entries} -> {:ok, Enum.map(entries, &struct!(Ut1Entry, &1))}
        {:error, details} -> {:error, struct!(EopFileError, details)}
      end
    end
  end

  @doc "Project an IAU 2000A `FinalsTable` into `Iers2010EopSample` values."
  @spec finals_to_iers2010_samples(FinalsTable.t(), FinalsConversionOptions.t() | keyword()) ::
          {:ok, [Iers2010EopSample.t()]} | {:error, EopFileError.t()}
  def finals_to_iers2010_samples(%FinalsTable{handle: handle}, opts \\ %FinalsConversionOptions{}) do
    with {:ok, opts_term} <- encode_finals_options(opts) do
      case NIF.eop_finals_to_iers2010_samples(handle, opts_term) do
        {:ok, samples} -> {:ok, Enum.map(samples, &struct!(Iers2010EopSample, &1))}
        {:error, details} -> {:error, struct!(EopFileError, details)}
      end
    end
  end

  @doc "Build an `Iers2010EarthOrientationProvider` from a `FinalsTable` and the built-in leap-second table."
  @spec finals_to_iers2010_provider(FinalsTable.t(), FinalsConversionOptions.t() | keyword()) ::
          {:ok, Iers2010EarthOrientationProvider.t()} | {:error, EopFileError.t()}
  def finals_to_iers2010_provider(%FinalsTable{handle: handle}, opts \\ %FinalsConversionOptions{}) do
    with {:ok, opts_term} <- encode_finals_options(opts) do
      case NIF.eop_finals_to_iers2010_provider(handle, opts_term) do
        {:ok, provider_handle} -> {:ok, %Iers2010EarthOrientationProvider{handle: provider_handle}}
        {:error, details} -> {:error, struct!(EopFileError, details)}
      end
    end
  end

  @doc "Build an `Iers2010EarthOrientationProvider` from a `FinalsTable` and caller-supplied leap seconds."
  @spec finals_to_iers2010_provider_with_leap_seconds(
          FinalsTable.t(),
          [LeapSecondEntry.t()] | LeapSecondFile.t(),
          FinalsConversionOptions.t() | keyword()
        ) :: {:ok, Iers2010EarthOrientationProvider.t()} | {:error, EopFileError.t()}
  def finals_to_iers2010_provider_with_leap_seconds(
        %FinalsTable{handle: handle},
        leap_seconds,
        opts \\ %FinalsConversionOptions{}
      ) do
    with {:ok, leap_terms} <- encode_leap_entries(leap_seconds),
         {:ok, opts_term} <- encode_finals_options(opts) do
      case NIF.eop_finals_to_iers2010_provider_with_leap_seconds(handle, leap_terms, opts_term) do
        {:ok, provider_handle} -> {:ok, %Iers2010EarthOrientationProvider{handle: provider_handle}}
        {:error, details} -> {:error, struct!(EopFileError, details)}
      end
    end
  end

  @doc "Extract `PolarMotionSample` values from a `FinalsTable`."
  @spec finals_to_polar_motion_samples(
          FinalsTable.t(),
          [LeapSecondEntry.t()] | LeapSecondFile.t(),
          FinalsConversionOptions.t() | keyword()
        ) :: {:ok, [PolarMotionSample.t()]} | {:error, EopFileError.t()}
  def finals_to_polar_motion_samples(%FinalsTable{handle: handle}, leap_seconds, opts \\ %FinalsConversionOptions{}) do
    with {:ok, leap_terms} <- encode_leap_entries(leap_seconds),
         {:ok, opts_term} <- encode_finals_options(opts) do
      case NIF.eop_finals_to_polar_motion_samples(handle, leap_terms, opts_term) do
        {:ok, samples} -> {:ok, Enum.map(samples, &struct!(PolarMotionSample, &1))}
        {:error, details} -> {:error, struct!(EopFileError, details)}
      end
    end
  end

  @doc "Build a `PolarMotionSeriesEarthOrientationProvider` from a `FinalsTable` and leap seconds."
  @spec finals_to_polar_motion_provider(
          FinalsTable.t(),
          [LeapSecondEntry.t()] | LeapSecondFile.t(),
          FinalsConversionOptions.t() | keyword()
        ) :: {:ok, PolarMotionSeriesEarthOrientationProvider.t()} | {:error, EopFileError.t()}
  def finals_to_polar_motion_provider(%FinalsTable{handle: handle}, leap_seconds, opts \\ %FinalsConversionOptions{}) do
    with {:ok, leap_terms} <- encode_leap_entries(leap_seconds),
         {:ok, opts_term} <- encode_finals_options(opts) do
      case NIF.eop_finals_to_polar_motion_provider(handle, leap_terms, opts_term) do
        {:ok, provider_handle} -> {:ok, %PolarMotionSeriesEarthOrientationProvider{handle: provider_handle}}
        {:error, details} -> {:error, struct!(EopFileError, details)}
      end
    end
  end

  @doc "Find consecutive `Iers2010EopSample` rows bracketing `mjd_utc` in a `FinalsTable`."
  @spec finals_bracket_iers2010_samples(FinalsTable.t(), integer(), FinalsConversionOptions.t() | keyword()) ::
          {:ok, {Iers2010EopSample.t(), Iers2010EopSample.t()}} | {:error, EopFileError.t()}
  def finals_bracket_iers2010_samples(%FinalsTable{handle: handle}, mjd_utc, opts \\ %FinalsConversionOptions{})
      when is_integer(mjd_utc) do
    with {:ok, opts_term} <- encode_finals_options(opts) do
      case NIF.eop_finals_bracket_iers2010_samples(handle, mjd_utc, opts_term) do
        {:ok, {before, after_sample}} ->
          {:ok, {struct!(Iers2010EopSample, before), struct!(Iers2010EopSample, after_sample)}}

        {:error, details} ->
          {:error, struct!(EopFileError, details)}
      end
    end
  end

  # --- C04Table operations ---------------------------------------------------

  @doc "Return all rows of a parsed `C04Table`."
  @spec c04_rows(C04Table.t()) :: {:ok, [C04Row.t()]} | {:error, EopFileError.t()}
  def c04_rows(%C04Table{handle: handle}) do
    case NIF.eop_c04_rows(handle) do
      {:ok, rows} -> {:ok, Enum.map(rows, &struct!(C04Row, &1))}
      {:error, details} -> {:error, struct!(EopFileError, details)}
    end
  end

  @doc "Return one row of a parsed `C04Table` by 0-based index."
  @spec c04_row_at(C04Table.t(), integer()) :: {:ok, C04Row.t()} | {:error, EopFileError.t()}
  def c04_row_at(%C04Table{handle: handle}, index) when is_integer(index) and index >= 0 and index <= @max_usize do
    case NIF.eop_c04_row_at(handle, index) do
      {:ok, row} -> {:ok, struct!(C04Row, row)}
      {:error, details} -> {:error, struct!(EopFileError, details)}
    end
  end

  def c04_row_at(%C04Table{row_count: len}, index) do
    {:error, index_out_of_range_error(index, len)}
  end

  @doc "Extract midnight-UTC `Ut1Entry` rows from a `C04Table`."
  @spec c04_to_ut1_entries(C04Table.t()) :: {:ok, [Ut1Entry.t()]} | {:error, EopFileError.t()}
  def c04_to_ut1_entries(%C04Table{handle: handle}) do
    case NIF.eop_c04_to_ut1_entries(handle) do
      {:ok, entries} -> {:ok, Enum.map(entries, &struct!(Ut1Entry, &1))}
      {:error, details} -> {:error, struct!(EopFileError, details)}
    end
  end

  @doc "Project a midnight-UTC IAU 2000A `C04Table` into `Iers2010EopSample` values."
  @spec c04_to_iers2010_samples(C04Table.t(), C04ConversionOptions.t() | keyword()) ::
          {:ok, [Iers2010EopSample.t()]} | {:error, EopFileError.t()}
  def c04_to_iers2010_samples(%C04Table{handle: handle}, opts \\ %C04ConversionOptions{}) do
    with {:ok, opts_term} <- encode_c04_options(opts) do
      case NIF.eop_c04_to_iers2010_samples(handle, opts_term) do
        {:ok, samples} -> {:ok, Enum.map(samples, &struct!(Iers2010EopSample, &1))}
        {:error, details} -> {:error, struct!(EopFileError, details)}
      end
    end
  end

  @doc "Build an `Iers2010EarthOrientationProvider` from a `C04Table` and built-in leap seconds."
  @spec c04_to_iers2010_provider(C04Table.t(), C04ConversionOptions.t() | keyword()) ::
          {:ok, Iers2010EarthOrientationProvider.t()} | {:error, EopFileError.t()}
  def c04_to_iers2010_provider(%C04Table{handle: handle}, opts \\ %C04ConversionOptions{}) do
    with {:ok, opts_term} <- encode_c04_options(opts) do
      case NIF.eop_c04_to_iers2010_provider(handle, opts_term) do
        {:ok, provider_handle} -> {:ok, %Iers2010EarthOrientationProvider{handle: provider_handle}}
        {:error, details} -> {:error, struct!(EopFileError, details)}
      end
    end
  end

  @doc "Build an `Iers2010EarthOrientationProvider` from a `C04Table` and caller-supplied leap seconds."
  @spec c04_to_iers2010_provider_with_leap_seconds(
          C04Table.t(),
          [LeapSecondEntry.t()] | LeapSecondFile.t(),
          C04ConversionOptions.t() | keyword()
        ) :: {:ok, Iers2010EarthOrientationProvider.t()} | {:error, EopFileError.t()}
  def c04_to_iers2010_provider_with_leap_seconds(
        %C04Table{handle: handle},
        leap_seconds,
        opts \\ %C04ConversionOptions{}
      ) do
    with {:ok, leap_terms} <- encode_leap_entries(leap_seconds),
         {:ok, opts_term} <- encode_c04_options(opts) do
      case NIF.eop_c04_to_iers2010_provider_with_leap_seconds(handle, leap_terms, opts_term) do
        {:ok, provider_handle} -> {:ok, %Iers2010EarthOrientationProvider{handle: provider_handle}}
        {:error, details} -> {:error, struct!(EopFileError, details)}
      end
    end
  end

  @doc "Extract `PolarMotionSample` values from a 0h or 12h UTC `C04Table`."
  @spec c04_to_polar_motion_samples(C04Table.t(), [LeapSecondEntry.t()] | LeapSecondFile.t()) ::
          {:ok, [PolarMotionSample.t()]} | {:error, EopFileError.t()}
  def c04_to_polar_motion_samples(%C04Table{handle: handle}, leap_seconds) do
    with {:ok, leap_terms} <- encode_leap_entries(leap_seconds) do
      case NIF.eop_c04_to_polar_motion_samples(handle, leap_terms) do
        {:ok, samples} -> {:ok, Enum.map(samples, &struct!(PolarMotionSample, &1))}
        {:error, details} -> {:error, struct!(EopFileError, details)}
      end
    end
  end

  @doc "Build a `PolarMotionSeriesEarthOrientationProvider` from a 0h UTC `C04Table` and leap seconds."
  @spec c04_to_polar_motion_provider(C04Table.t(), [LeapSecondEntry.t()] | LeapSecondFile.t()) ::
          {:ok, PolarMotionSeriesEarthOrientationProvider.t()} | {:error, EopFileError.t()}
  def c04_to_polar_motion_provider(%C04Table{handle: handle}, leap_seconds) do
    with {:ok, leap_terms} <- encode_leap_entries(leap_seconds) do
      case NIF.eop_c04_to_polar_motion_provider(handle, leap_terms) do
        {:ok, provider_handle} -> {:ok, %PolarMotionSeriesEarthOrientationProvider{handle: provider_handle}}
        {:error, details} -> {:error, struct!(EopFileError, details)}
      end
    end
  end

  @doc "Find consecutive `Iers2010EopSample` rows bracketing `mjd_utc` in a `C04Table`."
  @spec c04_bracket_iers2010_samples(C04Table.t(), integer(), C04ConversionOptions.t() | keyword()) ::
          {:ok, {Iers2010EopSample.t(), Iers2010EopSample.t()}} | {:error, EopFileError.t()}
  def c04_bracket_iers2010_samples(%C04Table{handle: handle}, mjd_utc, opts \\ %C04ConversionOptions{})
      when is_integer(mjd_utc) do
    with {:ok, opts_term} <- encode_c04_options(opts) do
      case NIF.eop_c04_bracket_iers2010_samples(handle, mjd_utc, opts_term) do
        {:ok, {before, after_sample}} ->
          {:ok, {struct!(Iers2010EopSample, before), struct!(Iers2010EopSample, after_sample)}}

        {:error, details} ->
          {:error, struct!(EopFileError, details)}
      end
    end
  end

  # --- LeapSecondFile operations ---------------------------------------------

  @doc "Return whether the file's declared expiration date precedes `mjd_utc`, or `nil` if undeclared."
  @spec leap_second_is_expired_at_mjd(LeapSecondFile.t(), integer()) ::
          {:ok, boolean() | nil} | {:error, EopFileError.t()}
  def leap_second_is_expired_at_mjd(%LeapSecondFile{handle: handle}, mjd_utc) when is_integer(mjd_utc) do
    case NIF.eop_leap_second_is_expired_at_mjd(handle, mjd_utc) do
      {:ok, result} -> {:ok, result}
      {:error, details} -> {:error, struct!(EopFileError, details)}
    end
  end

  @doc "Return whether the file's declared expiration date precedes the UTC day of `jd_utc`, or `nil`."
  @spec leap_second_is_expired_at_jd(LeapSecondFile.t(), number() | :infinity | :neg_infinity | :nan) ::
          {:ok, boolean() | nil} | {:error, EopFileError.t()}
  def leap_second_is_expired_at_jd(%LeapSecondFile{handle: handle}, jd_utc) do
    case NIF.eop_leap_second_is_expired_at_jd(handle, jd_utc) do
      {:ok, result} -> {:ok, result}
      {:error, details} -> {:error, struct!(EopFileError, details)}
    end
  end

  @doc "Classify the file's expiration state relative to `mjd_utc`."
  @spec leap_second_expiration_status_at_mjd(LeapSecondFile.t(), integer()) ::
          {:ok, expiration_status()} | {:error, EopFileError.t()}
  def leap_second_expiration_status_at_mjd(%LeapSecondFile{handle: handle}, mjd_utc) when is_integer(mjd_utc) do
    case NIF.eop_leap_second_expiration_status_at_mjd(handle, mjd_utc) do
      {:ok, status} -> {:ok, status}
      {:error, details} -> {:error, struct!(EopFileError, details)}
    end
  end

  @doc "Project post-1972 constant-offset entries into `LeapSecondEntry` structs."
  @spec leap_second_to_entries(LeapSecondFile.t()) :: {:ok, [LeapSecondEntry.t()]} | {:error, EopFileError.t()}
  def leap_second_to_entries(%LeapSecondFile{handle: handle}) do
    case NIF.eop_leap_second_to_entries(handle) do
      {:ok, entries} -> {:ok, Enum.map(entries, &struct!(LeapSecondEntry, &1))}
      {:error, details} -> {:error, struct!(EopFileError, details)}
    end
  end

  @doc "Build a `LeapSecondTable` coverage summary for the constant-step entries of `file`."
  @spec leap_second_table(LeapSecondFile.t()) ::
          {:ok, %{source: String.t(), first_mjd: integer(), last_mjd: integer(), entries: non_neg_integer()}}
          | {:error, EopFileError.t()}
  def leap_second_table(%LeapSecondFile{handle: handle}) do
    case NIF.eop_leap_second_table(handle) do
      {:ok, {source, first_mjd, last_mjd, entries}} ->
        {:ok, %{source: source, first_mjd: first_mjd, last_mjd: last_mjd, entries: entries}}

      {:error, details} ->
        {:error, struct!(EopFileError, details)}
    end
  end

  @doc "Evaluate `TAI - UTC` in seconds at a fractional UTC MJD, including pre-1972 linear drift."
  @spec leap_second_tai_minus_utc_at_mjd(LeapSecondFile.t(), number() | :infinity | :neg_infinity | :nan) ::
          {:ok, float() | nil} | {:error, EopFileError.t()}
  def leap_second_tai_minus_utc_at_mjd(%LeapSecondFile{handle: handle}, mjd_utc) do
    case NIF.eop_leap_second_tai_minus_utc_at_mjd(handle, mjd_utc) do
      {:ok, value} -> {:ok, value}
      {:error, details} -> {:error, struct!(EopFileError, details)}
    end
  end

  # --- TimeTables and table-backed time/frame functions ----------------------

  @doc "Build validated `TimeTables` from leap-second entries (or a `LeapSecondFile`) and `Ut1Entry` rows."
  @spec time_tables_new([LeapSecondEntry.t()] | LeapSecondFile.t(), [Ut1Entry.t()]) ::
          {:ok, TimeTables.t()} | {:error, FrameTransformError.t() | EopFileError.t()}
  def time_tables_new(leap_seconds, ut1_entries) do
    with {:ok, leap_terms} <- encode_leap_entries(leap_seconds),
         {:ok, ut1_terms} <- encode_ut1_entries(ut1_entries) do
      case NIF.eop_time_tables_new(leap_terms, ut1_terms) do
        {:ok, handle} -> {:ok, %TimeTables{handle: handle}}
        {:error, details} -> {:error, struct!(FrameTransformError, details)}
      end
    end
  end

  @doc """
  Evaluate `TimeScales` for a UTC calendar instant using caller-loaded `TimeTables`.
  """
  @spec time_scales_from_utc_with_tables(
          TimeTables.t(),
          integer(),
          integer(),
          integer(),
          integer(),
          integer(),
          number(),
          validity()
        ) ::
          {:ok, %{time_scales: TimeScales.t(), degraded: :before_coverage | :after_coverage | nil}}
          | {:error, FrameTransformError.t()}
  def time_scales_from_utc_with_tables(tables, year, month, day, hour, minute, second, validity \\ :strict)

  def time_scales_from_utc_with_tables(%TimeTables{handle: handle}, year, month, day, hour, minute, second, validity)
      when is_integer(year) and is_integer(month) and is_integer(day) and is_integer(hour) and is_integer(minute) and
             is_number(second) and validity in [:strict, :permissive] do
    case NIF.eop_time_scales_from_utc_with_tables(handle, year, month, day, hour, minute, second / 1.0, validity) do
      {:ok, {ts, degraded}} -> {:ok, %{time_scales: struct!(TimeScales, ts), degraded: degraded}}
      {:error, details} -> {:error, struct!(FrameTransformError, details)}
    end
  end

  def time_scales_from_utc_with_tables(%TimeTables{}, _year, _month, _day, _hour, _minute, _second, _validity) do
    {:error,
     %FrameTransformError{
       kind: :invalid_input,
       detail: %{reason: "invalid civil date/time or validity mode"},
       message: "invalid civil date/time or validity mode"
     }}
  end

  @doc """
  Evaluate `TimeScales` for a calendar instant labelled in `scale` using
  caller-loaded `TimeTables` and an explicit UT1 validity mode.
  """
  @spec time_scales_from_scale_validated_with_tables(
          TimeTables.t(),
          atom() | String.t(),
          integer(),
          integer(),
          integer(),
          integer(),
          integer(),
          number(),
          validity()
        ) ::
          {:ok, %{time_scales: TimeScales.t(), degraded: :before_coverage | :after_coverage | nil}}
          | {:error, FrameTransformError.t()}
  def time_scales_from_scale_validated_with_tables(
        tables,
        scale,
        year,
        month,
        day,
        hour,
        minute,
        second,
        validity \\ :strict
      )

  def time_scales_from_scale_validated_with_tables(
        %TimeTables{handle: handle},
        scale,
        year,
        month,
        day,
        hour,
        minute,
        second,
        validity
      )
      when (is_atom(scale) or is_binary(scale)) and is_integer(year) and is_integer(month) and is_integer(day) and
             is_integer(hour) and is_integer(minute) and is_number(second) and validity in [:strict, :permissive] do
    scale_str = if is_atom(scale), do: scale |> Atom.to_string() |> String.upcase(), else: scale

    case NIF.eop_time_scales_from_scale_validated_with_tables(
           handle,
           scale_str,
           year,
           month,
           day,
           hour,
           minute,
           second / 1.0,
           validity
         ) do
      {:ok, {ts, degraded}} -> {:ok, %{time_scales: struct!(TimeScales, ts), degraded: degraded}}
      {:error, details} -> {:error, struct!(FrameTransformError, details)}
    end
  end

  def time_scales_from_scale_validated_with_tables(
        %TimeTables{},
        _scale,
        _year,
        _month,
        _day,
        _hour,
        _minute,
        _second,
        _validity
      ) do
    {:error,
     %FrameTransformError{
       kind: :invalid_input,
       detail: %{reason: "invalid scale, civil date/time, or validity mode"},
       message: "invalid scale, civil date/time, or validity mode"
     }}
  end

  @doc "Compute Greenwich Mean Sidereal Time (radians) at a UTC datetime using caller-loaded `TimeTables`."
  @spec greenwich_mean_sidereal_time_radians(TimeTables.t(), Sidereon.Coordinates.datetime(), validity()) ::
          {:ok, float()} | {:error, FrameTransformError.t()}
  def greenwich_mean_sidereal_time_radians(%TimeTables{handle: handle}, datetime, validity \\ :strict)
      when validity in [:strict, :permissive] do
    case NIF.eop_gmst_radians_with_tables(handle, UtcDateTime.to_nif_tuple(datetime), validity) do
      {:ok, gmst} -> {:ok, gmst}
      {:error, details} -> {:error, struct!(FrameTransformError, details)}
    end
  end

  @doc "Compute the 3x3 GCRS-to-ITRS rotation matrix at a UTC datetime using caller-loaded `TimeTables`."
  @spec gcrs_to_itrs_matrix(TimeTables.t(), Sidereon.Coordinates.datetime(), validity()) ::
          {:ok, [{float(), float(), float()}]} | {:error, FrameTransformError.t()}
  def gcrs_to_itrs_matrix(%TimeTables{handle: handle}, datetime, validity \\ :strict)
      when validity in [:strict, :permissive] do
    case NIF.eop_gcrs_to_itrs_matrix_with_tables(handle, UtcDateTime.to_nif_tuple(datetime), validity) do
      {:ok, matrix} -> {:ok, matrix}
      {:error, details} -> {:error, struct!(FrameTransformError, details)}
    end
  end

  @doc false
  @spec encode_leap_entries([LeapSecondEntry.t()] | LeapSecondFile.t()) ::
          {:ok, [map()]} | {:error, EopFileError.t()}
  def encode_leap_entries(%LeapSecondFile{} = file) do
    with {:ok, entries} <- leap_second_to_entries(file) do
      encode_leap_entries(entries)
    end
  end

  def encode_leap_entries(entries) when is_list(entries) do
    entries
    |> Enum.reduce_while({:ok, []}, fn
      %LeapSecondEntry{mjd: mjd, tai_utc: tai_utc}, {:ok, acc}
      when is_integer(mjd) and is_number(tai_utc) ->
        {:cont, {:ok, [%{mjd: mjd, tai_utc: tai_utc / 1.0} | acc]}}

      %{mjd: mjd, tai_utc: tai_utc}, {:ok, acc}
      when is_integer(mjd) and is_number(tai_utc) ->
        {:cont, {:ok, [%{mjd: mjd, tai_utc: tai_utc / 1.0} | acc]}}

      other, _ ->
        {:halt,
         {:error,
          %EopFileError{
            kind: :invalid_input,
            detail: %{field: "leap_seconds", reason: "invalid entry #{inspect(other)}"},
            message: "invalid leap_seconds entry"
          }}}
    end)
    |> case do
      {:ok, list} -> {:ok, Enum.reverse(list)}
      err -> err
    end
  end

  def encode_leap_entries(_other) do
    {:error,
     %EopFileError{
       kind: :invalid_input,
       detail: %{field: "leap_seconds", reason: "expected LeapSecondFile or list of LeapSecondEntry"},
       message: "expected LeapSecondFile or list of LeapSecondEntry"
     }}
  end

  @doc false
  @spec encode_ut1_entries([Ut1Entry.t()]) :: {:ok, [map()]} | {:error, EopFileError.t()}
  def encode_ut1_entries(entries) when is_list(entries) do
    entries
    |> Enum.reduce_while({:ok, []}, fn
      %Ut1Entry{mjd: mjd, ut1_utc: ut1_utc}, {:ok, acc}
      when is_integer(mjd) and is_number(ut1_utc) ->
        {:cont, {:ok, [%{mjd: mjd, ut1_utc: ut1_utc / 1.0} | acc]}}

      %{mjd: mjd, ut1_utc: ut1_utc}, {:ok, acc}
      when is_integer(mjd) and is_number(ut1_utc) ->
        {:cont, {:ok, [%{mjd: mjd, ut1_utc: ut1_utc / 1.0} | acc]}}

      other, _ ->
        {:halt,
         {:error,
          %EopFileError{
            kind: :invalid_input,
            detail: %{field: "ut1_utc", reason: "invalid entry #{inspect(other)}"},
            message: "invalid ut1_utc entry"
          }}}
    end)
    |> case do
      {:ok, list} -> {:ok, Enum.reverse(list)}
      err -> err
    end
  end

  def encode_ut1_entries(_other) do
    {:error,
     %EopFileError{
       kind: :invalid_input,
       detail: %{field: "ut1_utc", reason: "expected list of Ut1Entry"},
       message: "expected list of Ut1Entry"
     }}
  end

  # --- Private helpers -------------------------------------------------------

  defp index_out_of_range_error(index, len) do
    %EopFileError{
      kind: :index_out_of_range,
      detail: %{index: index, len: len},
      message: "row index #{inspect(index)} out of range for table of length #{len}"
    }
  end

  defp decode_finals_meta({:ok, {handle, conv, row_count, first_pred, last_b}}) do
    {:ok,
     %FinalsTable{
       handle: handle,
       convention: conv,
       row_count: row_count,
       first_predicted_mjd: first_pred,
       last_bulletin_b_mjd: last_b
     }}
  end

  defp decode_finals_meta({:error, details}), do: {:error, struct!(EopFileError, details)}

  defp decode_c04_meta({:ok, {handle, series, conv, row_count}}) do
    {:ok,
     %C04Table{
       handle: handle,
       series: series,
       convention: conv,
       row_count: row_count
     }}
  end

  defp decode_c04_meta({:error, details}), do: {:error, struct!(EopFileError, details)}

  defp decode_leap_file({:ok, {{handle, format, entries}, {upd, exp_ntp, exp_mjd, exp_date, sha1}}}) do
    {:ok,
     %LeapSecondFile{
       handle: handle,
       format: format,
       entries: Enum.map(entries, &struct!(LeapSecondFileEntry, &1)),
       updated_ntp_s: upd,
       expires_ntp_s: exp_ntp,
       expires_mjd: exp_mjd,
       expires_date: exp_date,
       sha1_digest: sha1
     }}
  end

  defp decode_leap_file({:error, details}), do: {:error, struct!(EopFileError, details)}

  defp encode_finals_options(%FinalsConversionOptions{} = opts) do
    if is_boolean(opts.prefer_bulletin_b) and is_boolean(opts.include_predictions) and
         opts.missing_lod in [:skip_row, :zero] and
         opts.missing_celestial_pole in [:skip_row, :zero] do
      {:ok,
       %{
         prefer_bulletin_b: opts.prefer_bulletin_b,
         include_predictions: opts.include_predictions,
         missing_lod: opts.missing_lod,
         missing_celestial_pole: opts.missing_celestial_pole
       }}
    else
      {:error,
       %EopFileError{
         kind: :conversion,
         detail: %{reason: "invalid FinalsConversionOptions value"},
         message: "invalid FinalsConversionOptions value"
       }}
    end
  end

  defp encode_finals_options(opts) when is_list(opts) do
    if Keyword.keyword?(opts) do
      case Enum.find(Keyword.keys(opts), &(&1 not in @allowed_finals_opt_keys)) do
        nil ->
          encode_finals_options(struct(FinalsConversionOptions, opts))

        unknown ->
          {:error,
           %EopFileError{
             kind: :conversion,
             detail: %{reason: "unknown FinalsConversionOptions key #{inspect(unknown)}"},
             message: "unknown FinalsConversionOptions key #{inspect(unknown)}"
           }}
      end
    else
      {:error,
       %EopFileError{
         kind: :conversion,
         detail: %{reason: "expected FinalsConversionOptions or keyword list"},
         message: "expected FinalsConversionOptions or keyword list"
       }}
    end
  end

  defp encode_finals_options(_other) do
    {:error,
     %EopFileError{
       kind: :conversion,
       detail: %{reason: "expected FinalsConversionOptions or keyword list"},
       message: "expected FinalsConversionOptions or keyword list"
     }}
  end

  defp encode_c04_options(%C04ConversionOptions{} = opts) do
    if is_boolean(opts.use_pole_rates) and opts.missing_lod in [:skip_row, :zero] and
         opts.missing_celestial_pole in [:skip_row, :zero] do
      {:ok,
       %{
         use_pole_rates: opts.use_pole_rates,
         missing_lod: opts.missing_lod,
         missing_celestial_pole: opts.missing_celestial_pole
       }}
    else
      {:error,
       %EopFileError{
         kind: :conversion,
         detail: %{reason: "invalid C04ConversionOptions value"},
         message: "invalid C04ConversionOptions value"
       }}
    end
  end

  defp encode_c04_options(opts) when is_list(opts) do
    if Keyword.keyword?(opts) do
      case Enum.find(Keyword.keys(opts), &(&1 not in @allowed_c04_opt_keys)) do
        nil ->
          encode_c04_options(struct(C04ConversionOptions, opts))

        unknown ->
          {:error,
           %EopFileError{
             kind: :conversion,
             detail: %{reason: "unknown C04ConversionOptions key #{inspect(unknown)}"},
             message: "unknown C04ConversionOptions key #{inspect(unknown)}"
           }}
      end
    else
      {:error,
       %EopFileError{
         kind: :conversion,
         detail: %{reason: "expected C04ConversionOptions or keyword list"},
         message: "expected C04ConversionOptions or keyword list"
       }}
    end
  end

  defp encode_c04_options(_other) do
    {:error,
     %EopFileError{
       kind: :conversion,
       detail: %{reason: "expected C04ConversionOptions or keyword list"},
       message: "expected C04ConversionOptions or keyword list"
     }}
  end
end

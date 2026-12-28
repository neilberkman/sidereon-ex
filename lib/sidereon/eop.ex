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

  alias Sidereon.CoreDefaults
  alias Sidereon.GNSS.Time.ConversionError
  alias Sidereon.Iers2010EarthOrientationProvider
  alias Sidereon.Iers2010EarthOrientationProvider.{FrameTransformError, Iers2010EopSample}
  alias Sidereon.NIF
  alias Sidereon.PolarMotionSeriesEarthOrientationProvider
  alias Sidereon.Validation.{Numbers, Options, Terms}

  @type flag :: :final | :predicted
  @type finals_value_source :: :bulletin_b | :bulletin_a_final | :bulletin_a_predicted
  @type celestial_pole_convention :: :iau2000a | :iau1980
  @type c04_series :: :eop_20_c04 | :eop_14_c04
  @typedoc """
  What a conversion does with a blank length of day or a blank `dX`/`dY`. IERS files
  leave the length of day blank in every predicted row and `dX`/`dY` in the later ones.

    * `:keep` - keep the row with `nil` in that field.
      `Sidereon.Iers2010EarthOrientationProvider` takes a missing length of day from
      the daily UT1−UTC values, and refuses epochs next to a row without `dX`/`dY`
    * `:zero` - put `0.0` in the field, as Orekit does. That leaves an error of up to
      a few milliseconds per day in the rotation rate, or a few tenths of a
      milliarcsecond in the direction of the pole
    * `:skip_row` - leave the row out
  """
  @type missing_field_policy :: :keep | :zero | :skip_row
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
    @moduledoc """
    Options controlling projection of a `FinalsTable` into provider sample types.

    A field left at `nil` takes the default of `sidereon-core`:
    `prefer_bulletin_b` and `include_predictions` `true`, `missing_lod` and
    `missing_celestial_pole` `:keep`.
    """

    defstruct [:prefer_bulletin_b, :include_predictions, :missing_lod, :missing_celestial_pole]

    @type t :: %__MODULE__{
            prefer_bulletin_b: boolean() | nil,
            include_predictions: boolean() | nil,
            missing_lod: Sidereon.EOP.missing_field_policy() | nil,
            missing_celestial_pole: Sidereon.EOP.missing_field_policy() | nil
          }
  end

  defmodule C04ConversionOptions do
    @moduledoc """
    Options controlling projection of a `C04Table` into `Iers2010EopSample` values.

    A field left at `nil` takes the default of `sidereon-core`: `use_pole_rates`
    `true`, `missing_lod` and `missing_celestial_pole` `:keep`.
    """

    defstruct [:use_pole_rates, :missing_lod, :missing_celestial_pole]

    @type t :: %__MODULE__{
            use_pole_rates: boolean() | nil,
            missing_lod: Sidereon.EOP.missing_field_policy() | nil,
            missing_celestial_pole: Sidereon.EOP.missing_field_policy() | nil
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

    def rows(table), do: EOP.finals_rows(table)
    def row_at(table, index), do: EOP.finals_row_at(table, index)

    def resolved_row(table, index, prefer_bulletin_b \\ true),
      do: EOP.finals_row_resolved(table, index, prefer_bulletin_b)

    def first_predicted_mjd(%__MODULE__{first_predicted_mjd: mjd}), do: mjd
    def last_bulletin_b_mjd(%__MODULE__{last_bulletin_b_mjd: mjd}), do: mjd

    def to_ut1_entries(table, opts \\ %EOP.FinalsConversionOptions{}), do: EOP.finals_to_ut1_entries(table, opts)

    def to_iers2010_samples(table, opts \\ %EOP.FinalsConversionOptions{}),
      do: EOP.finals_to_iers2010_samples(table, opts)

    def to_iers2010_provider(table, opts \\ %EOP.FinalsConversionOptions{}),
      do: EOP.finals_to_iers2010_provider(table, opts)

    def to_iers2010_provider_with_leap_seconds(table, leap_seconds, opts \\ %EOP.FinalsConversionOptions{}),
      do: EOP.finals_to_iers2010_provider_with_leap_seconds(table, leap_seconds, opts)

    def to_polar_motion_samples(table, leap_seconds, opts \\ %EOP.FinalsConversionOptions{}),
      do: EOP.finals_to_polar_motion_samples(table, leap_seconds, opts)

    def to_polar_motion_provider(table, leap_seconds, opts \\ %EOP.FinalsConversionOptions{}),
      do: EOP.finals_to_polar_motion_provider(table, leap_seconds, opts)

    def bracket_iers2010_samples(table, mjd_utc, opts \\ %EOP.FinalsConversionOptions{}),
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

    def rows(table), do: EOP.c04_rows(table)
    def row_at(table, index), do: EOP.c04_row_at(table, index)
    def to_ut1_entries(table), do: EOP.c04_to_ut1_entries(table)

    def to_iers2010_samples(table, opts \\ %EOP.C04ConversionOptions{}), do: EOP.c04_to_iers2010_samples(table, opts)

    def to_iers2010_provider(table, opts \\ %EOP.C04ConversionOptions{}), do: EOP.c04_to_iers2010_provider(table, opts)

    def to_iers2010_provider_with_leap_seconds(table, leap_seconds, opts \\ %EOP.C04ConversionOptions{}),
      do: EOP.c04_to_iers2010_provider_with_leap_seconds(table, leap_seconds, opts)

    def to_polar_motion_samples(table, leap_seconds), do: EOP.c04_to_polar_motion_samples(table, leap_seconds)

    def to_polar_motion_provider(table, leap_seconds), do: EOP.c04_to_polar_motion_provider(table, leap_seconds)

    def bracket_iers2010_samples(table, mjd_utc, opts \\ %EOP.C04ConversionOptions{}),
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

    def expired_at_mjd?(file, mjd_utc), do: EOP.leap_second_is_expired_at_mjd(file, mjd_utc)
    def expired_at_jd?(file, jd_utc), do: EOP.leap_second_is_expired_at_jd(file, jd_utc)

    def expiration_status_at_mjd(file, mjd_utc), do: EOP.leap_second_expiration_status_at_mjd(file, mjd_utc)

    def to_leap_second_entries(file), do: EOP.leap_second_to_entries(file)
    def leap_second_table(file), do: EOP.leap_second_table(file)
    def tai_minus_utc_at_mjd(file, mjd_utc), do: EOP.leap_second_tai_minus_utc_at_mjd(file, mjd_utc)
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

    alias Sidereon.NIF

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

    @doc """
    The Julian date of the instant in `:ut1`, `:tt`, `:tdb`, `:tcg` or `:tcb`, as
    `{jd_whole, fraction}`.
    """
    @spec julian_date(t(), :ut1 | :tt | :tdb | :tcg | :tcb) :: {:ok, {float(), float()}} | {:error, ConversionError.t()}
    def julian_date(%__MODULE__{} = scales, scale) when scale in [:ut1, :tt, :tdb, :tcg, :tcb] do
      with {:error, fields} <- NIF.time_scales_julian_date(scales, scale |> Atom.to_string() |> String.upcase()),
           do: {:error, struct!(ConversionError, fields)}
    end
  end

  @missing_field_policies [:keep, :zero, :skip_row]
  @allowed_finals_opt_keys [:prefer_bulletin_b, :include_predictions, :missing_lod, :missing_celestial_pole]
  @unsupported_finals_opt_keys [:use_pole_rates]
  @allowed_c04_opt_keys [:use_pole_rates, :missing_lod, :missing_celestial_pole]
  @unsupported_c04_opt_keys [:prefer_bulletin_b, :include_predictions]

  # --- Parsers ---------------------------------------------------------------

  @doc "Parse IERS `finals2000A.all`, `finals2000A.daily`, or `finals2000A.data` bytes."
  @spec parse_finals2000a(binary()) :: {:ok, FinalsTable.t()} | {:error, EopFileError.t()}
  def parse_finals2000a(bytes) do
    with {:ok, bytes} <- require_binary(bytes) do
      NIF.eop_parse_finals2000a(bytes) |> decode_finals_meta()
    end
  end

  @doc "Parse IERS IAU 1980 `finals.all`, `finals.daily`, or `finals.data` bytes."
  @spec parse_finals_iau1980(binary()) :: {:ok, FinalsTable.t()} | {:error, EopFileError.t()}
  def parse_finals_iau1980(bytes) do
    with {:ok, bytes} <- require_binary(bytes) do
      NIF.eop_parse_finals_iau1980(bytes) |> decode_finals_meta()
    end
  end

  @doc "Parse IERS EOP 20 C04 bytes (0h or 12h UTC, IAU 2000A or IAU 1980)."
  @spec parse_eop_20_c04(binary()) :: {:ok, C04Table.t()} | {:error, EopFileError.t()}
  def parse_eop_20_c04(bytes) do
    with {:ok, bytes} <- require_binary(bytes) do
      NIF.eop_parse_eop_20_c04(bytes) |> decode_c04_meta()
    end
  end

  @doc "Parse IERS EOP 14 C04 (or legacy 16-column C04) bytes."
  @spec parse_eop_14_c04(binary()) :: {:ok, C04Table.t()} | {:error, EopFileError.t()}
  def parse_eop_14_c04(bytes) do
    with {:ok, bytes} <- require_binary(bytes) do
      NIF.eop_parse_eop_14_c04(bytes) |> decode_c04_meta()
    end
  end

  @doc "Parse NIST / IETF / IANA / IERS `leap-seconds.list` bytes with SHA-1 verification."
  @spec parse_leap_seconds_list(binary()) :: {:ok, LeapSecondFile.t()} | {:error, EopFileError.t()}
  def parse_leap_seconds_list(bytes) do
    with {:ok, bytes} <- require_binary(bytes) do
      NIF.eop_parse_leap_seconds_list(bytes) |> decode_leap_file()
    end
  end

  @doc "Parse IERS Bulletin C `Leap_Second.dat` bytes."
  @spec parse_iers_leap_second_dat(binary()) :: {:ok, LeapSecondFile.t()} | {:error, EopFileError.t()}
  def parse_iers_leap_second_dat(bytes) do
    with {:ok, bytes} <- require_binary(bytes) do
      NIF.eop_parse_iers_leap_second_dat(bytes) |> decode_leap_file()
    end
  end

  @doc "Parse USNO `tai-utc.dat` bytes (pre-1972 linear drift and post-1972 integer steps)."
  @spec parse_tai_utc_dat(binary()) :: {:ok, LeapSecondFile.t()} | {:error, EopFileError.t()}
  def parse_tai_utc_dat(bytes) do
    with {:ok, bytes} <- require_binary(bytes) do
      NIF.eop_parse_tai_utc_dat(bytes) |> decode_leap_file()
    end
  end

  # --- FinalsTable operations ------------------------------------------------

  @doc "Return all rows of a parsed `FinalsTable`."
  @spec finals_rows(FinalsTable.t()) :: {:ok, [FinalsRow.t()]} | {:error, EopFileError.t()}
  def finals_rows(table) do
    with {:ok, %FinalsTable{handle: handle}} <- require_struct(table, FinalsTable, "table") do
      case NIF.eop_finals_rows(handle) do
        {:ok, rows} -> {:ok, Enum.map(rows, &struct!(FinalsRow, &1))}
        {:error, details} -> {:error, struct!(EopFileError, details)}
      end
    end
  end

  @doc "Return one row of a parsed `FinalsTable` by 0-based index."
  @spec finals_row_at(FinalsTable.t(), integer()) :: {:ok, FinalsRow.t()} | {:error, EopFileError.t()}
  def finals_row_at(table, index) do
    with {:ok, %FinalsTable{handle: handle, row_count: len}} <- require_struct(table, FinalsTable, "table"),
         {:ok, idx} <- validate_row_index(index, len) do
      case NIF.eop_finals_row_at(handle, idx) do
        {:ok, row} -> {:ok, struct!(FinalsRow, row)}
        {:error, details} -> {:error, struct!(EopFileError, details)}
      end
    end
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
  def finals_row_resolved(table, index, prefer_bulletin_b \\ true) do
    with {:ok, %FinalsTable{handle: handle, row_count: len}} <- require_struct(table, FinalsTable, "table"),
         {:ok, idx} <- validate_row_index(index, len),
         {:ok, pref} <-
           Terms.boolean(prefer_bulletin_b, fn _ -> eop_invalid("prefer_bulletin_b", "must be a boolean") end) do
      case NIF.eop_finals_row_resolved(handle, idx, pref) do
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
  end

  @doc "Extract `Ut1Entry` rows from a `FinalsTable`."
  @spec finals_to_ut1_entries(FinalsTable.t(), FinalsConversionOptions.t() | keyword()) ::
          {:ok, [Ut1Entry.t()]} | {:error, EopFileError.t()}
  def finals_to_ut1_entries(table, opts \\ %FinalsConversionOptions{}) do
    with {:ok, %FinalsTable{handle: handle}} <- require_struct(table, FinalsTable, "table"),
         {:ok, opts_term} <- encode_finals_options(opts) do
      case NIF.eop_finals_to_ut1_entries(handle, opts_term) do
        {:ok, entries} -> {:ok, Enum.map(entries, &struct!(Ut1Entry, &1))}
        {:error, details} -> {:error, struct!(EopFileError, details)}
      end
    end
  end

  @doc "Project an IAU 2000A `FinalsTable` into `Iers2010EopSample` values."
  @spec finals_to_iers2010_samples(FinalsTable.t(), FinalsConversionOptions.t() | keyword()) ::
          {:ok, [Iers2010EopSample.t()]} | {:error, EopFileError.t()}
  def finals_to_iers2010_samples(table, opts \\ %FinalsConversionOptions{}) do
    with {:ok, %FinalsTable{handle: handle}} <- require_struct(table, FinalsTable, "table"),
         {:ok, opts_term} <- encode_finals_options(opts) do
      case NIF.eop_finals_to_iers2010_samples(handle, opts_term) do
        {:ok, samples} -> {:ok, Enum.map(samples, &struct!(Iers2010EopSample, &1))}
        {:error, details} -> {:error, struct!(EopFileError, details)}
      end
    end
  end

  @doc "Build an `Iers2010EarthOrientationProvider` from a `FinalsTable` and the built-in leap-second table."
  @spec finals_to_iers2010_provider(FinalsTable.t(), FinalsConversionOptions.t() | keyword()) ::
          {:ok, Iers2010EarthOrientationProvider.t()} | {:error, EopFileError.t()}
  def finals_to_iers2010_provider(table, opts \\ %FinalsConversionOptions{}) do
    with {:ok, %FinalsTable{handle: handle}} <- require_struct(table, FinalsTable, "table"),
         {:ok, opts_term} <- encode_finals_options(opts) do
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
  def finals_to_iers2010_provider_with_leap_seconds(table, leap_seconds, opts \\ %FinalsConversionOptions{}) do
    with {:ok, %FinalsTable{handle: handle}} <- require_struct(table, FinalsTable, "table"),
         {:ok, leap_terms} <- encode_leap_entries(leap_seconds),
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
  def finals_to_polar_motion_samples(table, leap_seconds, opts \\ %FinalsConversionOptions{}) do
    with {:ok, %FinalsTable{handle: handle}} <- require_struct(table, FinalsTable, "table"),
         {:ok, leap_terms} <- encode_leap_entries(leap_seconds),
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
  def finals_to_polar_motion_provider(table, leap_seconds, opts \\ %FinalsConversionOptions{}) do
    with {:ok, %FinalsTable{handle: handle}} <- require_struct(table, FinalsTable, "table"),
         {:ok, leap_terms} <- encode_leap_entries(leap_seconds),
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
  def finals_bracket_iers2010_samples(table, mjd_utc, opts \\ %FinalsConversionOptions{}) do
    with {:ok, %FinalsTable{handle: handle}} <- require_struct(table, FinalsTable, "table"),
         {:ok, mjd} <- validate_mjd_i32(mjd_utc),
         {:ok, opts_term} <- encode_finals_options(opts) do
      case NIF.eop_finals_bracket_iers2010_samples(handle, mjd, opts_term) do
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
  def c04_rows(table) do
    with {:ok, %C04Table{handle: handle}} <- require_struct(table, C04Table, "table") do
      case NIF.eop_c04_rows(handle) do
        {:ok, rows} -> {:ok, Enum.map(rows, &struct!(C04Row, &1))}
        {:error, details} -> {:error, struct!(EopFileError, details)}
      end
    end
  end

  @doc "Return one row of a parsed `C04Table` by 0-based index."
  @spec c04_row_at(C04Table.t(), integer()) :: {:ok, C04Row.t()} | {:error, EopFileError.t()}
  def c04_row_at(table, index) do
    with {:ok, %C04Table{handle: handle, row_count: len}} <- require_struct(table, C04Table, "table"),
         {:ok, idx} <- validate_row_index(index, len) do
      case NIF.eop_c04_row_at(handle, idx) do
        {:ok, row} -> {:ok, struct!(C04Row, row)}
        {:error, details} -> {:error, struct!(EopFileError, details)}
      end
    end
  end

  @doc "Extract midnight-UTC `Ut1Entry` rows from a `C04Table`."
  @spec c04_to_ut1_entries(C04Table.t()) :: {:ok, [Ut1Entry.t()]} | {:error, EopFileError.t()}
  def c04_to_ut1_entries(table) do
    with {:ok, %C04Table{handle: handle}} <- require_struct(table, C04Table, "table") do
      case NIF.eop_c04_to_ut1_entries(handle) do
        {:ok, entries} -> {:ok, Enum.map(entries, &struct!(Ut1Entry, &1))}
        {:error, details} -> {:error, struct!(EopFileError, details)}
      end
    end
  end

  @doc "Project a midnight-UTC IAU 2000A `C04Table` into `Iers2010EopSample` values."
  @spec c04_to_iers2010_samples(C04Table.t(), C04ConversionOptions.t() | keyword()) ::
          {:ok, [Iers2010EopSample.t()]} | {:error, EopFileError.t()}
  def c04_to_iers2010_samples(table, opts \\ %C04ConversionOptions{}) do
    with {:ok, %C04Table{handle: handle}} <- require_struct(table, C04Table, "table"),
         {:ok, opts_term} <- encode_c04_options(opts) do
      case NIF.eop_c04_to_iers2010_samples(handle, opts_term) do
        {:ok, samples} -> {:ok, Enum.map(samples, &struct!(Iers2010EopSample, &1))}
        {:error, details} -> {:error, struct!(EopFileError, details)}
      end
    end
  end

  @doc "Build an `Iers2010EarthOrientationProvider` from a `C04Table` and built-in leap seconds."
  @spec c04_to_iers2010_provider(C04Table.t(), C04ConversionOptions.t() | keyword()) ::
          {:ok, Iers2010EarthOrientationProvider.t()} | {:error, EopFileError.t()}
  def c04_to_iers2010_provider(table, opts \\ %C04ConversionOptions{}) do
    with {:ok, %C04Table{handle: handle}} <- require_struct(table, C04Table, "table"),
         {:ok, opts_term} <- encode_c04_options(opts) do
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
  def c04_to_iers2010_provider_with_leap_seconds(table, leap_seconds, opts \\ %C04ConversionOptions{}) do
    with {:ok, %C04Table{handle: handle}} <- require_struct(table, C04Table, "table"),
         {:ok, leap_terms} <- encode_leap_entries(leap_seconds),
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
  def c04_to_polar_motion_samples(table, leap_seconds) do
    with {:ok, %C04Table{handle: handle}} <- require_struct(table, C04Table, "table"),
         {:ok, leap_terms} <- encode_leap_entries(leap_seconds) do
      case NIF.eop_c04_to_polar_motion_samples(handle, leap_terms) do
        {:ok, samples} -> {:ok, Enum.map(samples, &struct!(PolarMotionSample, &1))}
        {:error, details} -> {:error, struct!(EopFileError, details)}
      end
    end
  end

  @doc "Build a `PolarMotionSeriesEarthOrientationProvider` from a 0h UTC `C04Table` and leap seconds."
  @spec c04_to_polar_motion_provider(C04Table.t(), [LeapSecondEntry.t()] | LeapSecondFile.t()) ::
          {:ok, PolarMotionSeriesEarthOrientationProvider.t()} | {:error, EopFileError.t()}
  def c04_to_polar_motion_provider(table, leap_seconds) do
    with {:ok, %C04Table{handle: handle}} <- require_struct(table, C04Table, "table"),
         {:ok, leap_terms} <- encode_leap_entries(leap_seconds) do
      case NIF.eop_c04_to_polar_motion_provider(handle, leap_terms) do
        {:ok, provider_handle} -> {:ok, %PolarMotionSeriesEarthOrientationProvider{handle: provider_handle}}
        {:error, details} -> {:error, struct!(EopFileError, details)}
      end
    end
  end

  @doc "Find consecutive `Iers2010EopSample` rows bracketing `mjd_utc` in a `C04Table`."
  @spec c04_bracket_iers2010_samples(C04Table.t(), integer(), C04ConversionOptions.t() | keyword()) ::
          {:ok, {Iers2010EopSample.t(), Iers2010EopSample.t()}} | {:error, EopFileError.t()}
  def c04_bracket_iers2010_samples(table, mjd_utc, opts \\ %C04ConversionOptions{}) do
    with {:ok, %C04Table{handle: handle}} <- require_struct(table, C04Table, "table"),
         {:ok, mjd} <- validate_mjd_i32(mjd_utc),
         {:ok, opts_term} <- encode_c04_options(opts) do
      case NIF.eop_c04_bracket_iers2010_samples(handle, mjd, opts_term) do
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
  def leap_second_is_expired_at_mjd(file, mjd_utc) do
    with {:ok, %LeapSecondFile{handle: handle}} <- require_struct(file, LeapSecondFile, "file"),
         {:ok, mjd} <- validate_mjd_i32(mjd_utc) do
      case NIF.eop_leap_second_is_expired_at_mjd(handle, mjd) do
        {:ok, result} -> {:ok, result}
        {:error, details} -> {:error, struct!(EopFileError, details)}
      end
    end
  end

  @doc "Return whether the file's declared expiration date precedes the UTC day of `jd_utc`, or `nil`."
  @spec leap_second_is_expired_at_jd(LeapSecondFile.t(), number() | :infinity | :neg_infinity | :nan) ::
          {:ok, boolean() | nil} | {:error, EopFileError.t()}
  def leap_second_is_expired_at_jd(file, jd_utc) do
    with {:ok, %LeapSecondFile{handle: handle}} <- require_struct(file, LeapSecondFile, "file"),
         {:ok, jd} <-
           Numbers.finite_float(jd_utc,
             on_error: fn _ -> eop_invalid("jd_utc", "must be a finite number") end
           ) do
      case NIF.eop_leap_second_is_expired_at_jd(handle, jd) do
        {:ok, result} -> {:ok, result}
        {:error, details} -> {:error, struct!(EopFileError, details)}
      end
    end
  end

  @doc "Classify the file's expiration state relative to `mjd_utc`."
  @spec leap_second_expiration_status_at_mjd(LeapSecondFile.t(), integer()) ::
          {:ok, expiration_status()} | {:error, EopFileError.t()}
  def leap_second_expiration_status_at_mjd(file, mjd_utc) do
    with {:ok, %LeapSecondFile{handle: handle}} <- require_struct(file, LeapSecondFile, "file"),
         {:ok, mjd} <- validate_mjd_i32(mjd_utc) do
      case NIF.eop_leap_second_expiration_status_at_mjd(handle, mjd) do
        {:ok, status} -> {:ok, status}
        {:error, details} -> {:error, struct!(EopFileError, details)}
      end
    end
  end

  @doc "Project post-1972 constant-offset entries into `LeapSecondEntry` structs."
  @spec leap_second_to_entries(LeapSecondFile.t()) :: {:ok, [LeapSecondEntry.t()]} | {:error, EopFileError.t()}
  def leap_second_to_entries(file) do
    with {:ok, %LeapSecondFile{handle: handle}} <- require_struct(file, LeapSecondFile, "file") do
      case NIF.eop_leap_second_to_entries(handle) do
        {:ok, entries} -> {:ok, Enum.map(entries, &struct!(LeapSecondEntry, &1))}
        {:error, details} -> {:error, struct!(EopFileError, details)}
      end
    end
  end

  @doc "Build a `LeapSecondTable` coverage summary for the constant-step entries of `file`."
  @spec leap_second_table(LeapSecondFile.t()) ::
          {:ok, %{source: String.t(), first_mjd: integer(), last_mjd: integer(), entries: non_neg_integer()}}
          | {:error, EopFileError.t()}
  def leap_second_table(file) do
    with {:ok, %LeapSecondFile{handle: handle}} <- require_struct(file, LeapSecondFile, "file") do
      case NIF.eop_leap_second_table(handle) do
        {:ok, {source, first_mjd, last_mjd, entries}} ->
          {:ok, %{source: source, first_mjd: first_mjd, last_mjd: last_mjd, entries: entries}}

        {:error, details} ->
          {:error, struct!(EopFileError, details)}
      end
    end
  end

  @doc "Evaluate `TAI - UTC` in seconds at a fractional UTC MJD, including pre-1972 linear drift."
  @spec leap_second_tai_minus_utc_at_mjd(LeapSecondFile.t(), number() | :infinity | :neg_infinity | :nan) ::
          {:ok, float() | nil} | {:error, EopFileError.t()}
  def leap_second_tai_minus_utc_at_mjd(file, mjd_utc) do
    with {:ok, %LeapSecondFile{handle: handle}} <- require_struct(file, LeapSecondFile, "file"),
         {:ok, mjd} <-
           Numbers.finite_float(mjd_utc,
             on_error: fn _ -> eop_invalid("mjd_utc", "must be a finite number") end
           ) do
      case NIF.eop_leap_second_tai_minus_utc_at_mjd(handle, mjd) do
        {:ok, value} -> {:ok, value}
        {:error, details} -> {:error, struct!(EopFileError, details)}
      end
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
  def time_scales_from_utc_with_tables(
        tables,
        year,
        month,
        day,
        hour,
        minute,
        second,
        validity \\ CoreDefaults.get(:time_tables, :validity)
      ) do
    with {:ok, %TimeTables{handle: handle}} <- require_time_tables(tables),
         {:ok, y} <- validate_civil_i32(year, "year"),
         {:ok, mo} <- validate_civil_i32(month, "month"),
         {:ok, d} <- validate_civil_i32(day, "day"),
         {:ok, h} <- validate_civil_i32(hour, "hour"),
         {:ok, min} <- validate_civil_i32(minute, "minute"),
         {:ok, sec} <-
           Numbers.finite_float(second,
             on_error: fn _ -> frame_invalid("second", "must be a finite number") end
           ),
         {:ok, validity} <- validate_validity(validity) do
      case NIF.eop_time_scales_from_utc_with_tables(handle, y, mo, d, h, min, sec, validity) do
        {:ok, {ts, degraded}} -> {:ok, %{time_scales: struct!(TimeScales, ts), degraded: degraded}}
        {:error, details} -> {:error, struct!(FrameTransformError, details)}
      end
    end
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
        validity \\ CoreDefaults.get(:time_tables, :validity)
      ) do
    with {:ok, %TimeTables{handle: handle}} <- require_time_tables(tables),
         {:ok, scale_str} <- Terms.scale_label(scale, fn _ -> frame_invalid("scale", "invalid time scale") end),
         {:ok, y} <- validate_civil_i32(year, "year"),
         {:ok, mo} <- validate_civil_i32(month, "month"),
         {:ok, d} <- validate_civil_i32(day, "day"),
         {:ok, h} <- validate_civil_i32(hour, "hour"),
         {:ok, min} <- validate_civil_i32(minute, "minute"),
         {:ok, sec} <-
           Numbers.finite_float(second,
             on_error: fn _ -> frame_invalid("second", "must be a finite number") end
           ),
         {:ok, validity} <- validate_validity(validity) do
      case NIF.eop_time_scales_from_scale_validated_with_tables(
             handle,
             scale_str,
             y,
             mo,
             d,
             h,
             min,
             sec,
             validity
           ) do
        {:ok, {ts, degraded}} -> {:ok, %{time_scales: struct!(TimeScales, ts), degraded: degraded}}
        {:error, details} -> {:error, struct!(FrameTransformError, details)}
      end
    end
  end

  @doc """
  Build `Sidereon.EOP.TimeScales` from a split TT Julian date (`jd_whole +
  tt_fraction`) using the embedded delta-T table (and long-term splice outside
  coverage, recorded in `ut1_degraded`).

  Use `time_scales_from_tt_split_validated/3` to enforce a UT1 validity policy.
  """
  @spec time_scales_from_tt_split(number(), number()) ::
          {:ok, TimeScales.t()} | {:error, FrameTransformError.t()}
  def time_scales_from_tt_split(jd_whole, tt_fraction) do
    with {:ok, w} <-
           Numbers.finite_float(jd_whole, on_error: fn _ -> frame_invalid("jd_whole", "must be a finite number") end),
         {:ok, f} <-
           Numbers.finite_float(tt_fraction,
             on_error: fn _ -> frame_invalid("tt_fraction", "must be a finite number") end
           ) do
      case NIF.eop_time_scales_from_tt_split(w, f) do
        {:ok, ts} -> {:ok, struct!(TimeScales, ts)}
        {:error, details} -> {:error, struct!(FrameTransformError, details)}
      end
    end
  end

  @doc """
  Coverage-policy-enforced variant of `time_scales_from_tt_split/2`.

  `validity` is `:strict` (default) or `:permissive`.
  """
  @spec time_scales_from_tt_split_validated(number(), number(), validity()) ::
          {:ok, %{time_scales: TimeScales.t(), degraded: :before_coverage | :after_coverage | nil}}
          | {:error, FrameTransformError.t()}
  def time_scales_from_tt_split_validated(jd_whole, tt_fraction, validity \\ CoreDefaults.get(:time_tables, :validity)) do
    with {:ok, w} <-
           Numbers.finite_float(jd_whole, on_error: fn _ -> frame_invalid("jd_whole", "must be a finite number") end),
         {:ok, f} <-
           Numbers.finite_float(tt_fraction,
             on_error: fn _ -> frame_invalid("tt_fraction", "must be a finite number") end
           ),
         {:ok, validity} <- validate_validity(validity) do
      case NIF.eop_time_scales_from_tt_split_validated(w, f, validity) do
        {:ok, {ts, degraded}} -> {:ok, %{time_scales: struct!(TimeScales, ts), degraded: degraded}}
        {:error, details} -> {:error, struct!(FrameTransformError, details)}
      end
    end
  end

  @doc "Compute Greenwich Mean Sidereal Time (radians) at a UTC datetime using caller-loaded `TimeTables`."
  @spec greenwich_mean_sidereal_time_radians(TimeTables.t(), Sidereon.Coordinates.datetime(), validity()) ::
          {:ok, float()} | {:error, FrameTransformError.t()}
  def greenwich_mean_sidereal_time_radians(tables, datetime, validity \\ CoreDefaults.get(:time_tables, :validity)) do
    with {:ok, %TimeTables{handle: handle}} <- require_time_tables(tables),
         {:ok, dt_tuple} <-
           Terms.utc_datetime_nif_tuple(datetime, fn _ -> frame_invalid("datetime", "invalid UTC datetime") end),
         {:ok, validity} <- validate_validity(validity) do
      case NIF.eop_gmst_radians_with_tables(handle, dt_tuple, validity) do
        {:ok, gmst} -> {:ok, gmst}
        {:error, details} -> {:error, struct!(FrameTransformError, details)}
      end
    end
  end

  @doc "Compute the 3x3 GCRS-to-ITRS rotation matrix at a UTC datetime using caller-loaded `TimeTables`."
  @spec gcrs_to_itrs_matrix(TimeTables.t(), Sidereon.Coordinates.datetime(), validity()) ::
          {:ok, [{float(), float(), float()}]} | {:error, FrameTransformError.t()}
  def gcrs_to_itrs_matrix(tables, datetime, validity \\ CoreDefaults.get(:time_tables, :validity)) do
    with {:ok, %TimeTables{handle: handle}} <- require_time_tables(tables),
         {:ok, dt_tuple} <-
           Terms.utc_datetime_nif_tuple(datetime, fn _ -> frame_invalid("datetime", "invalid UTC datetime") end),
         {:ok, validity} <- validate_validity(validity) do
      case NIF.eop_gcrs_to_itrs_matrix_with_tables(handle, dt_tuple, validity) do
        {:ok, matrix} -> {:ok, matrix}
        {:error, details} -> {:error, struct!(FrameTransformError, details)}
      end
    end
  end

  # The rule for a UT1 outside the table, from the options of a call.
  @doc false
  @spec validity_option(keyword()) :: {:ok, validity()} | {:error, {:invalid_option, :validity}}
  def validity_option(opts) do
    Terms.member(
      Keyword.get(opts, :validity, CoreDefaults.get(:time_tables, :validity)),
      [:strict, :permissive],
      fn _ -> {:invalid_option, :validity} end
    )
  end

  @doc false
  @spec validate_validity(term()) :: {:ok, validity()} | {:error, FrameTransformError.t()}
  def validate_validity(validity) do
    Terms.member(validity, [:strict, :permissive], fn _ ->
      frame_invalid("validity", "must be :strict or :permissive")
    end)
  end

  @doc false
  @spec validate_iers2010_sample(term()) :: {:ok, Iers2010EopSample.t()} | {:error, FrameTransformError.t()}
  def validate_iers2010_sample(%Iers2010EopSample{} = sample) do
    with {:ok, mjd} <- validate_civil_i32(sample.mjd_utc, "mjd_utc"),
         {:ok, xp} <-
           Numbers.finite_float(sample.xp_arcsec, on_error: fn _ -> frame_invalid("xp_arcsec", "must be finite") end),
         {:ok, yp} <-
           Numbers.finite_float(sample.yp_arcsec, on_error: fn _ -> frame_invalid("yp_arcsec", "must be finite") end),
         {:ok, ut1} <-
           Numbers.finite_float(sample.ut1_minus_utc_s,
             on_error: fn _ -> frame_invalid("ut1_minus_utc_s", "must be finite") end
           ),
         {:ok, lod} <- validate_optional_eop(sample.lod_s, "lod_s"),
         {:ok, dx} <- validate_optional_eop(sample.dx_arcsec, "dx_arcsec"),
         {:ok, dy} <- validate_optional_eop(sample.dy_arcsec, "dy_arcsec"),
         {:ok, rates} <- validate_optional_pole_rates(sample.pole_rates_rad_s) do
      {:ok,
       %Iers2010EopSample{
         mjd_utc: mjd,
         xp_arcsec: xp,
         yp_arcsec: yp,
         ut1_minus_utc_s: ut1,
         lod_s: lod,
         dx_arcsec: dx,
         dy_arcsec: dy,
         pole_rates_rad_s: rates
       }}
    end
  end

  def validate_iers2010_sample(_other), do: {:error, frame_invalid("sample", "expected Iers2010EopSample")}

  # `nil` is a value the file leaves blank.
  defp validate_optional_eop(nil, _field), do: {:ok, nil}

  defp validate_optional_eop(value, field),
    do: Numbers.finite_float(value, on_error: fn _ -> frame_invalid(field, "must be finite") end)

  defp validate_optional_pole_rates(nil), do: {:ok, nil}

  defp validate_optional_pole_rates(pair) do
    Numbers.finite_pair(pair, on_error: fn _ -> frame_invalid("pole_rates_rad_s", "must be finite pair") end)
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
    |> Enum.reduce_while({:ok, []}, fn entry, {:ok, acc} ->
      case encode_leap_entry(entry) do
        {:ok, encoded} -> {:cont, {:ok, [encoded | acc]}}
        {:error, _} = err -> {:halt, err}
      end
    end)
    |> case do
      {:ok, list} -> {:ok, Enum.reverse(list)}
      err -> err
    end
  end

  def encode_leap_entries(_other) do
    {:error, eop_invalid("leap_seconds", "expected LeapSecondFile or list of LeapSecondEntry")}
  end

  defp encode_leap_entry(%LeapSecondEntry{mjd: mjd, tai_utc: tai_utc}), do: encode_leap_fields(mjd, tai_utc)
  defp encode_leap_entry(%{mjd: mjd, tai_utc: tai_utc} = m) when not is_struct(m), do: encode_leap_fields(mjd, tai_utc)
  defp encode_leap_entry(other), do: {:error, eop_invalid("leap_seconds", "invalid entry #{inspect(other)}")}

  defp encode_leap_fields(mjd, tai_utc) do
    with {:ok, mjd_i} <- Numbers.integer(mjd, :i32, on_error: fn _ -> eop_invalid("mjd", "must fit in i32") end),
         {:ok, val_f} <-
           Numbers.finite_float(tai_utc, on_error: fn _ -> eop_invalid("tai_utc", "must be a finite number") end) do
      {:ok, %{mjd: mjd_i, tai_utc: val_f}}
    end
  end

  @doc false
  @spec encode_ut1_entries([Ut1Entry.t()]) :: {:ok, [map()]} | {:error, EopFileError.t()}
  def encode_ut1_entries(entries) when is_list(entries) do
    entries
    |> Enum.reduce_while({:ok, []}, fn entry, {:ok, acc} ->
      case encode_ut1_entry(entry) do
        {:ok, encoded} -> {:cont, {:ok, [encoded | acc]}}
        {:error, _} = err -> {:halt, err}
      end
    end)
    |> case do
      {:ok, list} -> {:ok, Enum.reverse(list)}
      err -> err
    end
  end

  def encode_ut1_entries(_other) do
    {:error, eop_invalid("ut1_utc", "expected list of Ut1Entry")}
  end

  defp encode_ut1_entry(%Ut1Entry{mjd: mjd, ut1_utc: ut1_utc}), do: encode_ut1_fields(mjd, ut1_utc)
  defp encode_ut1_entry(%{mjd: mjd, ut1_utc: ut1_utc} = m) when not is_struct(m), do: encode_ut1_fields(mjd, ut1_utc)
  defp encode_ut1_entry(other), do: {:error, eop_invalid("ut1_utc", "invalid entry #{inspect(other)}")}

  defp encode_ut1_fields(mjd, ut1_utc) do
    with {:ok, mjd_i} <- Numbers.integer(mjd, :i32, on_error: fn _ -> eop_invalid("mjd", "must fit in i32") end),
         {:ok, val_f} <-
           Numbers.finite_float(ut1_utc, on_error: fn _ -> eop_invalid("ut1_utc", "must be a finite number") end) do
      {:ok, %{mjd: mjd_i, ut1_utc: val_f}}
    end
  end

  # --- Private helpers -------------------------------------------------------

  defp require_binary(bytes) do
    Terms.binary(bytes, fn _ -> eop_invalid("bytes", "expected binary") end)
  end

  defp require_struct(value, mod, field) do
    Terms.struct_of(value, mod, fn _ -> eop_invalid(field, "expected #{inspect(mod)}") end)
  end

  defp require_time_tables(tables) do
    Terms.struct_of(tables, TimeTables, fn _ -> frame_invalid("tables", "expected Sidereon.EOP.TimeTables") end)
  end

  defp validate_row_index(index, len) do
    case Numbers.integer(index, :usize) do
      {:ok, idx} -> {:ok, idx}
      {:error, :out_of_range} -> {:error, index_out_of_range_error(index, len)}
      {:error, _} -> {:error, eop_invalid("index", "must be an integer row index")}
    end
  end

  defp validate_mjd_i32(mjd_utc) do
    Numbers.integer(mjd_utc, :i32, on_error: fn _ -> eop_invalid("mjd_utc", "must be an integer fitting in i32") end)
  end

  defp validate_civil_i32(value, field) do
    Numbers.integer(value, :i32, on_error: fn _ -> frame_invalid(field, "must be an integer fitting in i32") end)
  end

  defp eop_invalid(field, reason) do
    %EopFileError{
      kind: :invalid_input,
      detail: %{field: field, reason: reason},
      message: "invalid EOP input #{field}: #{reason}"
    }
  end

  defp frame_invalid(field, reason) do
    %FrameTransformError{
      kind: :invalid_input,
      detail: %{field: field, reason: reason},
      message: "invalid frame transform input #{field}: #{reason}"
    }
  end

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

  defp encode_finals_options(opts) do
    with {:ok, validated} <-
           Options.validate(opts,
             struct: FinalsConversionOptions,
             allowed: @allowed_finals_opt_keys,
             unsupported: @unsupported_finals_opt_keys,
             on_error: &conversion_option_error(&1, "FinalsConversionOptions")
           ) do
      s =
        case validated do
          %FinalsConversionOptions{} = struct_val -> struct_val
          kw -> struct(FinalsConversionOptions, kw)
        end
        |> CoreDefaults.fill(:finals_conversion)

      if is_boolean(s.prefer_bulletin_b) and is_boolean(s.include_predictions) and
           s.missing_lod in @missing_field_policies and
           s.missing_celestial_pole in @missing_field_policies do
        {:ok,
         %{
           prefer_bulletin_b: s.prefer_bulletin_b,
           include_predictions: s.include_predictions,
           missing_lod: Atom.to_string(s.missing_lod),
           missing_celestial_pole: Atom.to_string(s.missing_celestial_pole)
         }}
      else
        {:error, conversion_error("invalid FinalsConversionOptions value")}
      end
    end
  end

  defp encode_c04_options(opts) do
    with {:ok, validated} <-
           Options.validate(opts,
             struct: C04ConversionOptions,
             allowed: @allowed_c04_opt_keys,
             unsupported: @unsupported_c04_opt_keys,
             on_error: &conversion_option_error(&1, "C04ConversionOptions")
           ) do
      s =
        case validated do
          %C04ConversionOptions{} = struct_val -> struct_val
          kw -> struct(C04ConversionOptions, kw)
        end
        |> CoreDefaults.fill(:c04_conversion)

      if is_boolean(s.use_pole_rates) and s.missing_lod in @missing_field_policies and
           s.missing_celestial_pole in @missing_field_policies do
        {:ok,
         %{
           use_pole_rates: s.use_pole_rates,
           missing_lod: Atom.to_string(s.missing_lod),
           missing_celestial_pole: Atom.to_string(s.missing_celestial_pole)
         }}
      else
        {:error, conversion_error("invalid C04ConversionOptions value")}
      end
    end
  end

  defp conversion_option_error({:unsupported, key}, name),
    do: conversion_error("unsupported #{name} key #{inspect(key)}")

  defp conversion_option_error({:unknown, key}, name), do: conversion_error("unknown #{name} key #{inspect(key)}")

  defp conversion_option_error({:wrong_struct, mod}, name),
    do: conversion_error("expected #{name} or keyword list, got #{inspect(mod)}")

  defp conversion_option_error(_other, name), do: conversion_error("expected #{name} or keyword list")

  defp conversion_error(msg) do
    %EopFileError{kind: :conversion, detail: %{reason: msg}, message: msg}
  end
end

defmodule Sidereon.GNSS.Broadcast do
  @moduledoc """
  A parsed RINEX broadcast-navigation product (GPS LNAV, Galileo I/NAV+F/NAV,
  BeiDou D1/D2, GLONASS).

  Holds the broadcast Keplerian elements and clock terms as a resource handle,
  the broadcast-ephemeris counterpart to `Sidereon.GNSS.SP3`. Pass a handle to
  `Sidereon.GNSS.Positioning.solve/4` to position from broadcast ephemeris instead
  of a precise SP3 product. The navigation file is parsed exactly once; the
  parsed product is held as a reference, not re-parsed per call.

  Parsing covers RINEX 2.xx, 3.xx and 4.xx files: GPS, QZSS, Galileo, BeiDou
  (including BeiDou geostationary satellites) and NavIC Keplerian records,
  GPS/QZSS CNAV-family records, and GLONASS (a PZ-90.11 state-vector model
  propagated by Runge-Kutta integration rather than Keplerian elements). A
  block that cannot be read is left out and reported by `skipped/1`, and a
  departure from the format read through by `departures/1`; one bad record
  does not cost the file's other records.

  The orbit and clock models follow IS-GPS-200 (GPS LNAV), the Galileo OS-SIS-ICD
  (I/NAV + F/NAV), and the BeiDou BDS-SIS-ICD (D1/D2), parsed from RINEX 3.x/4.xx
  navigation records.

  The handle API applies the core store's selection: among a satellite's
  records a query selects as RTKLIB `seleph` and `selgeph` do, and a selected
  record RTKLIB `satexclude` excludes (unhealthy, or with an accuracy worse
  than RTKLIB's limit) yields no state. The direct
  `parse_rinex_nav_records/1`, `parse_rinex_nav_lenient/1`,
  `parse_rinex_glonass_records/1`, `parse_rinex_glonass_lenient/1`, and
  `encode_rinex_nav/1` routes expose the caller-owned raw record-list contracts
  without that selection.

  ## Epochs

  `position/3` interprets the query epoch in GPS time (GPST). A `NaiveDateTime` or
  `{{year, month, day}, {hour, minute, second}}` is converted to a continuous
  second-of-J2000 via `Sidereon.GNSS.Time`; the crate maps that onto each system's
  own time scale (BDT for BeiDou, UTC-referenced for GLONASS) before selecting the
  governing record. No leap-second shifting is applied to the supplied epoch.
  """

  use Sidereon.Validation.OptionKeys

  alias Sidereon.CoreDefaults
  alias Sidereon.GNSS.Broadcast
  alias Sidereon.GNSS.Core.Types
  alias Sidereon.GNSS.EphemerisSource
  alias Sidereon.GNSS.Time
  alias Sidereon.GNSS.Time.ExactEpochQuery
  alias Sidereon.GNSS.Time.RtklibEpoch
  alias Sidereon.NIF
  alias Sidereon.NifCall
  alias Sidereon.Validation.Fields
  alias Sidereon.Validation.{NativeResult, Numbers, Options, Terms}
  alias Sidereon.Validation.Numbers
  alias Sidereon.Validation.Terms

  @enforce_keys [:handle]
  defstruct [:handle]

  @type t :: %__MODULE__{handle: reference()}
  @type nav_message ::
          :gps_lnav
          | :gps_cnav
          | :gps_cnav2
          | :qzss_lnav
          | :qzss_cnav
          | :qzss_cnav2
          | :galileo_inav
          | :galileo_fnav
          | :galileo_unclassified
          | :beidou_d1
          | :beidou_d2
          | :navic_lnav
  @type message_preference :: :legacy | :modern
  @type selection_policy :: :rtklib_nearest_reference | :latest_usable
  @type beidou_spp_signal ::
          :b1i
          | :b2i
          | :b3i
          | :b1c
          | :b1c_data
          | :b1c_pilot
          | :b2a_data
          | :b2a_pilot
          | :b2b_i
  @type modern_nav_message :: :beidou_cnav1 | :beidou_cnav2 | :beidou_cnav3 | :navic_l1
  @type beidou_satellite_type :: :geo | :igso | :meo

  defmodule State do
    @moduledoc """
    A broadcast-evaluated satellite state at one epoch.

    Position is ITRF/IGS-realization ECEF, in meters (frame and unit fixed in the
    field names). `clock_s` is the satellite clock offset in seconds: the
    broadcast clock polynomial and the relativistic term, without the broadcast
    group delay (GPS and QZSS TGD, Galileo BGD, BeiDou TGD1, CNAV TGD less ISC),
    as RTKLIB `satposs` returns it. That delay is a single-frequency term, which
    the single-frequency positioning models apply to the pseudorange. The sign convention matches `Sidereon.GNSS.SP3`:
    a positive `clock_s` means the satellite clock is **ahead** of system time, so
    the geometric range correction is `range + c * clock_s`.
    """
    @enforce_keys [:x_m, :y_m, :z_m, :clock_s]
    defstruct [:x_m, :y_m, :z_m, :clock_s]

    @type t :: %__MODULE__{
            x_m: float(),
            y_m: float(),
            z_m: float(),
            clock_s: float()
          }
  end

  defmodule KeplerianElements do
    @moduledoc """
    Broadcast Keplerian orbital elements.

    Units are SI: angles in radians, correction terms in radians or meters as
    named, and `toe_sow` in seconds of the constellation week.
    """

    @enforce_keys [
      :sqrt_a,
      :e,
      :m0,
      :delta_n,
      :omega0,
      :i0,
      :omega,
      :omega_dot,
      :idot,
      :cuc,
      :cus,
      :crc,
      :crs,
      :cic,
      :cis,
      :toe_sow
    ]
    defstruct [
      :sqrt_a,
      :e,
      :m0,
      :delta_n,
      :omega0,
      :i0,
      :omega,
      :omega_dot,
      :idot,
      :cuc,
      :cus,
      :crc,
      :crs,
      :cic,
      :cis,
      :toe_sow
    ]

    @type t :: %__MODULE__{
            sqrt_a: float(),
            e: float(),
            m0: float(),
            delta_n: float(),
            omega0: float(),
            i0: float(),
            omega: float(),
            omega_dot: float(),
            idot: float(),
            cuc: float(),
            cus: float(),
            crc: float(),
            crs: float(),
            cic: float(),
            cis: float(),
            toe_sow: float()
          }
  end

  defmodule ClockPolynomial do
    @moduledoc """
    Broadcast satellite-clock polynomial.

    `af0`, `af1`, and `af2` are seconds, seconds per second, and seconds per
    second squared. `toc_sow` is seconds of the constellation week.
    """

    @enforce_keys [:af0, :af1, :af2, :toc_sow]
    defstruct [:af0, :af1, :af2, :toc_sow]

    @type t :: %__MODULE__{
            af0: float(),
            af1: float(),
            af2: float(),
            toc_sow: float()
          }
  end

  defmodule Record do
    @moduledoc """
    One Keplerian broadcast ephemeris record from RINEX NAV.

    The Keplerian elements and clock polynomial use SI units. `message` is a
    stable lowercase atom matching the core/Python labels. `sv_accuracy_m` is
    `nil` where the record states no accuracy (a blank or unreadable field, or a
    CNAV URA index that carries no prediction), and `fit_interval_s` is `nil`
    where the record states no fit interval.
    """

    alias Sidereon.GNSS.Broadcast.ClockPolynomial
    alias Sidereon.GNSS.Broadcast.KeplerianElements

    @enforce_keys [
      :satellite_id,
      :message,
      :week,
      :elements,
      :clock,
      :group_delay_s,
      :sv_health,
      :sv_accuracy_m,
      :fit_interval_s
    ]
    defstruct [
      :satellite_id,
      :message,
      :week,
      :elements,
      :clock,
      :group_delay_s,
      :sv_health,
      :sv_accuracy_m,
      :fit_interval_s
    ]

    @type t :: %__MODULE__{
            satellite_id: String.t(),
            message: Broadcast.nav_message(),
            week: non_neg_integer(),
            elements: KeplerianElements.t(),
            clock: ClockPolynomial.t(),
            group_delay_s: float(),
            sv_health: float(),
            sv_accuracy_m: float() | nil,
            fit_interval_s: float() | nil
          }
  end

  defmodule WeekTow do
    @moduledoc """
    GNSS week and time-of-week tagged with its native time scale.
    """
    @enforce_keys [:system, :week, :tow_s]
    defstruct [:system, :week, :tow_s]

    @type t :: %__MODULE__{system: String.t(), week: non_neg_integer(), tow_s: float()}
  end

  defmodule Issue do
    @moduledoc """
    Broadcast issue value plus the navigation-message family that carried it.
    """
    @enforce_keys [:issue, :message]
    defstruct [:issue, :message]

    @type t :: %__MODULE__{issue: non_neg_integer(), message: Broadcast.nav_message()}
  end

  defmodule GroupDelays do
    @moduledoc """
    Broadcast group-delay fields preserved from a NAV record.
    """
    alias Sidereon.NIF
    alias Sidereon.NifCall
    alias Sidereon.Validation.{NativeResult, Numbers}

    defstruct [
      :gps_tgd_s,
      :galileo_bgd_e5a_e1_s,
      :galileo_bgd_e5b_e1_s,
      :beidou_tgd1_s,
      :beidou_tgd2_s,
      :cnav_isc_l1ca_s,
      :cnav_isc_l2c_s,
      :cnav_isc_l5i5_s,
      :cnav_isc_l5q5_s,
      :cnav_isc_l1cd_s,
      :cnav_isc_l1cp_s
    ]

    @type t :: %__MODULE__{
            gps_tgd_s: float() | nil,
            galileo_bgd_e5a_e1_s: float() | nil,
            galileo_bgd_e5b_e1_s: float() | nil,
            beidou_tgd1_s: float() | nil,
            beidou_tgd2_s: float() | nil,
            cnav_isc_l1ca_s: float() | nil,
            cnav_isc_l2c_s: float() | nil,
            cnav_isc_l5i5_s: float() | nil,
            cnav_isc_l5q5_s: float() | nil,
            cnav_isc_l1cd_s: float() | nil,
            cnav_isc_l1cp_s: float() | nil
          }

    @doc """
    BeiDou single-frequency broadcast group delay in metres for `signal`
    (`:b1i`, `:b2i`, `:b3i`, `:b1c`, or modern codes).

    Returns `{:ok, delay_m}` or `{:error, reason}` when an active delay is
    non-finite, overflows in metres, belongs only to a modern CNAV message, or
    the signal/struct is invalid.
    """
    @spec beidou_code_delay_m(t(), Broadcast.beidou_spp_signal()) ::
            {:ok, float()} | {:error, term()}
    def beidou_code_delay_m(%__MODULE__{} = delays, signal) do
      with {:ok, sig_str} <- Broadcast.encode_beidou_spp_signal(signal, :beidou_spp_signal),
           {:ok, nif_delays} <- encode_delays(delays) do
        NIF.broadcast_group_delays_beidou_code_delay_m(nif_delays, sig_str)
        |> NativeResult.wrap_value()
      end
    rescue
      e in ErlangError -> NifCall.error(e, __STACKTRACE__, :broadcast_group_delays_beidou_code_delay_m)
    end

    def beidou_code_delay_m(_delays, _signal), do: {:error, :invalid_input}

    @doc """
    Checked legacy BeiDou code correction in metres for `signal`.

    Returns `{:ok, delay_m}`, `{:error, {:missing_broadcast_group_delay, msg}}`
    when `signal` belongs to a modern CNAV message or the legacy TGD for `:b1i`
    or `:b2i` is absent, or `{:error, :non_finite_input | :non_finite_result}`
    when the delay is non-finite or overflows in metres.
    """
    @spec try_beidou_code_delay_m(t(), Broadcast.beidou_spp_signal()) ::
            {:ok, float()} | {:error, term()}
    def try_beidou_code_delay_m(%__MODULE__{} = delays, signal) do
      with {:ok, sig_str} <- Broadcast.encode_beidou_spp_signal(signal, :beidou_spp_signal),
           {:ok, nif_delays} <- encode_delays(delays) do
        NIF.broadcast_group_delays_try_beidou_code_delay_m(nif_delays, sig_str)
      end
    rescue
      e in ErlangError -> NifCall.error(e, __STACKTRACE__, :broadcast_group_delays_try_beidou_code_delay_m)
    end

    def try_beidou_code_delay_m(_delays, _signal), do: {:error, :invalid_input}

    @doc """
    BeiDou ionosphere-free broadcast group-delay bias in metres for the signal
    pair `(first, second)`, returning `{:ok, nil}` if the two frequencies
    coincide, or `{:error, reason}` on non-finite or overflowing delays.
    """
    @spec beidou_ionosphere_free_delay_m(
            t(),
            Broadcast.beidou_spp_signal(),
            Broadcast.beidou_spp_signal()
          ) :: {:ok, float() | nil} | {:error, term()}
    def beidou_ionosphere_free_delay_m(%__MODULE__{} = delays, first, second) do
      with {:ok, first_str} <- Broadcast.encode_beidou_spp_signal(first, :beidou_spp_signal),
           {:ok, second_str} <- Broadcast.encode_beidou_spp_signal(second, :beidou_spp_signal),
           {:ok, nif_delays} <- encode_delays(delays) do
        NIF.broadcast_group_delays_beidou_if_delay_m(nif_delays, first_str, second_str)
        |> NativeResult.wrap_value()
      end
    rescue
      e in ErlangError -> NifCall.error(e, __STACKTRACE__, :broadcast_group_delays_beidou_if_delay_m)
    end

    def beidou_ionosphere_free_delay_m(_delays, _first, _second), do: {:error, :invalid_input}

    @doc """
    BeiDou ionosphere-free pseudorange combination in metres corrected for the
    `TGD1`/`TGD2` group delays of `(first, second)`, returning `{:ok, nil}` if
    the two frequencies coincide, or `{:error, reason}` on non-finite or
    overflowing inputs or results.
    """
    @spec beidou_ionosphere_free_code_m(
            t(),
            Broadcast.beidou_spp_signal(),
            Broadcast.beidou_spp_signal(),
            number(),
            number()
          ) :: {:ok, float() | nil} | {:error, term()}
    def beidou_ionosphere_free_code_m(%__MODULE__{} = delays, first, second, p1_m, p2_m) do
      with {:ok, first_str} <- Broadcast.encode_beidou_spp_signal(first, :beidou_spp_signal),
           {:ok, second_str} <- Broadcast.encode_beidou_spp_signal(second, :beidou_spp_signal),
           {:ok, nif_delays} <- encode_delays(delays),
           {:ok, p1_f} <- Numbers.finite_float(p1_m, on_error: &delay_num_error/1),
           {:ok, p2_f} <- Numbers.finite_float(p2_m, on_error: &delay_num_error/1) do
        NIF.broadcast_group_delays_beidou_if_code_m(nif_delays, first_str, second_str, p1_f, p2_f)
        |> NativeResult.wrap_value()
      end
    rescue
      e in ErlangError -> NifCall.error(e, __STACKTRACE__, :broadcast_group_delays_beidou_if_code_m)
    end

    def beidou_ionosphere_free_code_m(_delays, _first, _second, _p1_m, _p2_m), do: {:error, :invalid_input}

    defp encode_delays(%__MODULE__{} = delays) do
      delays
      |> Map.from_struct()
      |> Enum.reduce_while({:ok, %{}}, fn {k, v}, {:ok, acc} ->
        case Numbers.optional_finite_float(v, on_error: &delay_num_error/1) do
          {:ok, f} -> {:cont, {:ok, Map.put(acc, k, f)}}
          {:error, _} = err -> {:halt, err}
        end
      end)
    end

    defp delay_num_error(:non_finite), do: :non_finite_input
    defp delay_num_error(:overflow), do: :non_finite_input
    defp delay_num_error(_), do: :invalid_input
  end

  defmodule StatedNavFields do
    @moduledoc """
    Fields of a legacy broadcast record that the orbit and clock models do not
    read, as the record states them, so that a record written back restates
    them.

    Each field is `nil` for a blank field or one the source does not carry:

      * `orbit5_field2` - BROADCAST ORBIT-5 field 2: GPS/QZSS codes on L2, the
        Galileo data-source word, spare for BeiDou and NavIC.
      * `orbit5_field4` - BROADCAST ORBIT-5 field 4: GPS/QZSS L2 P data flag,
        spare elsewhere.
      * `orbit6_field4` - BROADCAST ORBIT-6 field 4: GPS/QZSS IODC, NavIC spare.
      * `transmission_time_sow` - BROADCAST ORBIT-7 field 1: transmission time
        of message, seconds of week, as stated.
      * `orbit7_field2` - BROADCAST ORBIT-7 field 2: the GPS fit interval, the
        QZSS fit flag, the BeiDou AODC, spare for Galileo and NavIC.
      * `orbit7_field3`, `orbit7_field4` - BROADCAST ORBIT-7 spare fields.
    """
    defstruct orbit5_field2: nil,
              orbit5_field4: nil,
              orbit6_field4: nil,
              transmission_time_sow: nil,
              orbit7_field2: nil,
              orbit7_field3: nil,
              orbit7_field4: nil

    @type t :: %__MODULE__{
            orbit5_field2: float() | nil,
            orbit5_field4: float() | nil,
            orbit6_field4: float() | nil,
            transmission_time_sow: float() | nil,
            orbit7_field2: float() | nil,
            orbit7_field3: float() | nil,
            orbit7_field4: float() | nil
          }
  end

  defmodule CnavParameters do
    @moduledoc """
    CNAV/CNAV-2 fields that have no LNAV counterpart.
    """
    @enforce_keys [
      :adot_m_s,
      :delta_n0_dot_rad_s2,
      :top,
      :ura_ed_index,
      :ura_ned0_index,
      :ura_ned1_index,
      :ura_ned2_index,
      :transmission_time_sow
    ]
    defstruct [
      :adot_m_s,
      :delta_n0_dot_rad_s2,
      :top,
      :ura_ed_index,
      :ura_ed_nominal_m,
      :ura_ned0_index,
      :ura_ned0_nominal_m,
      :ura_ned1_index,
      :ura_ned2_index,
      :transmission_time_sow,
      :flags
    ]

    @type t :: %__MODULE__{
            adot_m_s: float(),
            delta_n0_dot_rad_s2: float(),
            top: WeekTow.t(),
            ura_ed_index: integer(),
            ura_ed_nominal_m: float() | nil,
            ura_ned0_index: integer(),
            ura_ned0_nominal_m: float() | nil,
            ura_ned1_index: non_neg_integer(),
            ura_ned2_index: non_neg_integer(),
            transmission_time_sow: float(),
            flags: non_neg_integer() | nil
          }
  end

  defmodule CnavCorrections do
    @moduledoc """
    Core-evaluated CNAV single-frequency clock corrections in seconds.
    """
    defstruct [:l1ca_s, :l2c_s, :l5i5_s, :l5q5_s, :l1cp_s, :l1cd_s]

    @type t :: %__MODULE__{
            l1ca_s: float() | nil,
            l2c_s: float() | nil,
            l5i5_s: float() | nil,
            l5q5_s: float() | nil,
            l1cp_s: float() | nil,
            l1cd_s: float() | nil
          }
  end

  defmodule DetailedRecord do
    @moduledoc """
    One broadcast record with issue, time tags, group delays, CNAV fields and
    the stated fields the models do not read.

    `issue_of_data` is `nil` for a GPS/QZSS CNAV-family record, whose RINEX 4
    record carries no issue of data. `sv_accuracy_m` is `nil` where the record
    states no accuracy. `stated` holds the fields the orbit and clock models do
    not read (see `Sidereon.GNSS.Broadcast.StatedNavFields`).
    """
    alias Broadcast.{
      ClockPolynomial,
      CnavCorrections,
      CnavParameters,
      GroupDelays,
      Issue,
      KeplerianElements,
      StatedNavFields
    }

    @enforce_keys [
      :satellite_id,
      :message,
      :issue_of_data,
      :week,
      :toe,
      :toc,
      :elements,
      :clock,
      :group_delays,
      :cnav_corrections,
      :group_delay_s,
      :sv_health
    ]
    defstruct [
      :satellite_id,
      :message,
      :issue_of_data,
      :week,
      :toe,
      :toc,
      :elements,
      :clock,
      :group_delays,
      :cnav,
      :cnav_corrections,
      :group_delay_s,
      :sv_health,
      :sv_accuracy_m,
      :fit_interval_s,
      stated: %StatedNavFields{},
      known_transmission_time_sow: nil
    ]

    @type t :: %__MODULE__{
            satellite_id: String.t(),
            message: Broadcast.nav_message(),
            issue_of_data: Issue.t() | nil,
            week: non_neg_integer(),
            toe: WeekTow.t(),
            toc: WeekTow.t(),
            elements: KeplerianElements.t(),
            clock: ClockPolynomial.t(),
            group_delays: GroupDelays.t(),
            cnav: CnavParameters.t() | nil,
            cnav_corrections: CnavCorrections.t(),
            group_delay_s: float(),
            sv_health: float(),
            sv_accuracy_m: float() | nil,
            fit_interval_s: float() | nil,
            stated: StatedNavFields.t(),
            known_transmission_time_sow: float() | nil
          }
  end

  defmodule SkippedNavBlock do
    @moduledoc """
    A RINEX NAV block that could not be read, with the 1-based line of its first
    line (the frame marker in RINEX 4) and the reason.

    Header failures remain errors; this struct reports body blocks, and body
    lines that belong to no record, that the reader left out.
    """

    @enforce_keys [:satellite, :message, :line]
    defstruct [:satellite, :message, :line]

    @type t :: %__MODULE__{satellite: String.t(), message: String.t(), line: pos_integer()}
  end

  defmodule NavDiagnostic do
    @moduledoc """
    A departure from the RINEX NAV format that a lenient reader read through.

    The record or header value it concerns is kept; the strict reader refuses it
    with `message`. `line` is the 1-based line of the record or header line, and
    `satellite` the record's satellite token, empty for a header line.
    """

    @enforce_keys [:line, :satellite, :message]
    defstruct [:line, :satellite, :message]

    @type t :: %__MODULE__{line: pos_integer(), satellite: String.t(), message: String.t()}
  end

  defmodule OtherNavBlock do
    @moduledoc """
    A RINEX NAV block that lenient Keplerian parsing read but does not return
    as a record: a GLONASS or SBAS record, a RINEX 4 system time offset, Earth
    orientation or ionosphere frame, or a message that is recognized and not
    decoded (BeiDou CNAV-1/2/3, NavIC L1).
    """

    @enforce_keys [:line, :satellite, :message_token, :kind]
    defstruct [:line, :satellite, :message_token, :kind]

    @type kind ::
            :glonass
            | :sbas
            | :system_time_offset
            | :earth_orientation
            | :ionosphere
            | :not_decoded
    @type t :: %__MODULE__{
            line: pos_integer(),
            satellite: String.t(),
            message_token: String.t() | nil,
            kind: kind()
          }
  end

  defmodule RinexNavParse do
    @moduledoc """
    Result of lenient RINEX NAV parsing.

    `records` preserves the Keplerian records in file order. `skipped` reports
    the blocks the reader could not read, `departures` the departures from the
    format it read through in the records it kept and in the header, and `other`
    every other block of the file.
    """

    alias Broadcast.{DetailedRecord, NavDiagnostic, OtherNavBlock, SkippedNavBlock}

    @enforce_keys [:records, :skipped, :departures, :other]
    defstruct [:records, :skipped, :departures, :other]

    @type t :: %__MODULE__{
            records: [DetailedRecord.t()],
            skipped: [SkippedNavBlock.t()],
            departures: [NavDiagnostic.t()],
            other: [OtherNavBlock.t()]
          }
  end

  defmodule GlonassRecord do
    @moduledoc """
    One GLONASS broadcast state-vector record.

    `toe_utc_j2000_s` is UTC seconds past J2000. Position is PZ-90.11 ECEF
    meters, velocity is meters per second, and acceleration is meters per second
    squared.

    The flags, the frequency channel and the group delay difference are held as the record
    states them. The functions of this module read them: `healthy?/1`,
    `health_flags_word/1`, `status_flags_word/1`, `l1_l2_group_delay_s/1`,
    `single_frequency_group_delay_s/1`, `toe_gpst_j2000_s/1` and `clock_bias_s/2`. Each gives
    `{:ok, value}`, or `{:error, {:invalid_field, name}}` for a record with a field of
    another type.
    """

    alias Sidereon.NIF
    alias Sidereon.NifCall

    @enforce_keys [
      :satellite_id,
      :toe_utc_j2000_s,
      :position_m,
      :velocity_m_s,
      :acceleration_m_s2,
      :clock_bias_s,
      :gamma_n,
      :sv_health,
      :freq_channel
    ]
    defstruct [
      :satellite_id,
      :toe_utc_j2000_s,
      :position_m,
      :velocity_m_s,
      :acceleration_m_s2,
      :clock_bias_s,
      :gamma_n,
      :sv_health,
      :freq_channel,
      :epoch_utc_j2000_s,
      :stated_freq_channel,
      :message_frame_time_s,
      :known_message_frame_time_s,
      :age_days,
      :status_flags,
      :l1_l2_group_delay_field_s,
      :urai,
      :health_flags
    ]

    @type vec3 :: {float(), float(), float()}
    @type t :: %__MODULE__{
            satellite_id: String.t(),
            toe_utc_j2000_s: float(),
            position_m: vec3(),
            velocity_m_s: vec3(),
            acceleration_m_s2: vec3(),
            clock_bias_s: float(),
            gamma_n: float(),
            sv_health: float(),
            freq_channel: integer(),
            epoch_utc_j2000_s: float() | nil,
            stated_freq_channel: integer() | nil,
            message_frame_time_s: float() | nil,
            known_message_frame_time_s: float() | nil,
            age_days: float() | nil,
            status_flags: float() | nil,
            l1_l2_group_delay_field_s: float() | nil,
            urai: float() | nil,
            health_flags: float() | nil
          }

    @doc """
    Whether the record reports the satellite healthy: its health field is 0 and, where the
    health flags are stated, neither the almanac health nor the health bit of string 3 reports
    it unhealthy (RINEX 3.05 Table A10, 4.01 Table A15).
    """
    @spec healthy?(t()) :: {:ok, boolean()} | {:error, term()}
    def healthy?(%__MODULE__{} = record), do: view(record, :healthy)

    @doc """
    The health flags as an integer, `nil` where they are blank or stated as not known.
    """
    @spec health_flags_word(t()) :: {:ok, non_neg_integer() | nil} | {:error, term()}
    def health_flags_word(%__MODULE__{} = record), do: view(record, :health_flags_word)

    @doc """
    The status flags as an integer, `nil` where they are blank or stated as not known.
    """
    @spec status_flags_word(t()) :: {:ok, non_neg_integer() | nil} | {:error, term()}
    def status_flags_word(%__MODULE__{} = record), do: view(record, :status_flags_word)

    @doc """
    The group delay difference of L2 and L1 in seconds, `nil` where the record states none or
    states it as not known.
    """
    @spec l1_l2_group_delay_s(t()) :: {:ok, float() | nil} | {:error, term()}
    def l1_l2_group_delay_s(%__MODULE__{} = record), do: view(record, :l1_l2_group_delay_s)

    @doc """
    The group delay of a single-frequency G1 user in seconds, to be subtracted from the
    satellite clock; `nil` where `l1_l2_group_delay_s/1` is.
    """
    @spec single_frequency_group_delay_s(t()) :: {:ok, float() | nil} | {:error, term()}
    def single_frequency_group_delay_s(%__MODULE__{} = record), do: view(record, :single_frequency_group_delay_s)

    @doc "The reference epoch in GPS time, seconds since J2000."
    @spec toe_gpst_j2000_s(t()) :: {:ok, float()} | {:error, term()}
    def toe_gpst_j2000_s(%__MODULE__{} = record), do: view(record, :toe_gpst_j2000_s)

    @doc """
    The satellite clock bias in seconds at the satellite clock time `t_sv_gpst_j2000_s`, in GPS
    time and seconds since J2000. The time less the bias is system time.
    """
    @spec clock_bias_s(t(), number()) :: {:ok, float()} | {:error, term()}
    def clock_bias_s(%__MODULE__{} = record, t_sv_gpst_j2000_s) do
      with {:ok, term} <- Broadcast.read_glonass_record(record),
           {:ok, t} <-
             Numbers.finite_float(t_sv_gpst_j2000_s, on_error: fn _ -> {:invalid_field, :t_sv_gpst_j2000_s} end),
           bias when is_float(bias) <- NIF.broadcast_glonass_record_clock_bias(term, t) do
        {:ok, bias}
      end
    rescue
      e in ErlangError -> NifCall.error(e, __STACKTRACE__, :broadcast_glonass_record_clock_bias)
    end

    defp view(record, name) do
      with {:ok, term} <- Broadcast.read_glonass_record(record),
           %{^name => value} <- NIF.broadcast_glonass_record_view(term) do
        {:ok, value}
      end
    rescue
      e in ErlangError -> NifCall.error(e, __STACKTRACE__, :broadcast_glonass_record_view)
    end
  end

  defmodule SkippedGlonass do
    @moduledoc """
    Identity of a GLONASS RINEX record skipped because its satellite slot cannot
    be represented by the core's GLONASS record type, with the 1-based line of
    the record's first line.
    """

    @enforce_keys [:token, :line]
    defstruct [:token, :line]

    @typedoc "A skipped GLONASS satellite token as it appeared in the RINEX file."
    @type t :: %__MODULE__{token: String.t(), line: pos_integer()}
  end

  defmodule GlonassParse do
    @moduledoc """
    Result of lenient raw GLONASS RINEX navigation parsing.

    `records` preserves readable records in source order. `skipped` reports
    the source tokens for records whose slot the core could not represent.
    `invalid` reports records of representable slots that could not be read,
    and `departures` the departures from the format read through in the
    records kept.
    """

    alias Broadcast.{GlonassRecord, NavDiagnostic, SkippedGlonass, SkippedNavBlock}

    @enforce_keys [:records, :skipped, :invalid, :departures]
    defstruct [:records, :skipped, :invalid, :departures]

    @typedoc "Readable GLONASS records plus skipped, unreadable and departing records."
    @type t :: %__MODULE__{
            records: [GlonassRecord.t()],
            skipped: [SkippedGlonass.t()],
            invalid: [SkippedNavBlock.t()],
            departures: [NavDiagnostic.t()]
          }
  end

  defmodule KlobucharAlphaBeta do
    @moduledoc """
    Klobuchar alpha and beta ionosphere coefficients.

    `alpha` and `beta` are the four coefficient values broadcast by the RINEX
    NAV header for a constellation.
    """

    @enforce_keys [:alpha, :beta]
    defstruct [:alpha, :beta]

    @type coeffs :: {float(), float(), float(), float()}
    @type t :: %__MODULE__{alpha: coeffs(), beta: coeffs()}
  end

  defmodule IonoCorrections do
    @moduledoc """
    Broadcast ionosphere coefficients from a RINEX NAV header and its RINEX 4
    ionosphere frames.

    GPS, BeiDou, QZSS and NavIC Klobuchar coefficient sets, the Galileo NeQuick
    G coefficients `{ai0, ai1, ai2}` with the disturbance flags as stated, and
    the BeiDou BDGIM coefficients `alpha1..alpha9` from a RINEX 4 `CNVX` frame
    are exposed independently. A set that neither the header nor a frame states
    is `nil`. A Klobuchar set of eight zeros counts as not transmitted.
    """

    alias Sidereon.GNSS.Broadcast.KlobucharAlphaBeta

    @enforce_keys [:gps, :beidou]
    defstruct [
      :gps,
      :beidou,
      qzss: nil,
      navic: nil,
      galileo: nil,
      galileo_disturbance_flags: nil,
      beidou_bdgim: nil
    ]

    @type t :: %__MODULE__{
            gps: KlobucharAlphaBeta.t() | nil,
            beidou: KlobucharAlphaBeta.t() | nil,
            qzss: KlobucharAlphaBeta.t() | nil,
            navic: KlobucharAlphaBeta.t() | nil,
            galileo: {float(), float(), float()} | nil,
            galileo_disturbance_flags: float() | nil,
            beidou_bdgim: [float()] | nil
          }
  end

  defmodule NavEpoch do
    @moduledoc """
    Calendar clock epoch as written in the first body line of a RINEX NAV record.
    """

    @enforce_keys [:year, :month, :day, :hour, :minute, :second]
    defstruct [:year, :month, :day, :hour, :minute, :second]

    @type t :: %__MODULE__{
            year: integer(),
            month: non_neg_integer(),
            day: non_neg_integer(),
            hour: non_neg_integer(),
            minute: non_neg_integer(),
            second: float()
          }
  end

  defmodule SbasRecord do
    @moduledoc """
    One SBAS (geostationary) broadcast record: a position in ECEF at `epoch`, moved with a
    constant acceleration, and a first-order clock.

    `epoch` is GPS time. `message_frame_time_s` is the transmission time as stated, in seconds
    of the GPS week; `known_message_frame_time_s/1` leaves out the value for an unknown time.
    `health` is 0 for a healthy satellite, `ura_m` the accuracy code and `iodn` the issue of
    data, as stated. A blank field is `nil`.
    """

    alias Sidereon.GNSS.Broadcast.NavEpoch
    alias Sidereon.GNSS.Broadcast.State
    alias Sidereon.NIF
    alias Sidereon.NifCall

    @enforce_keys [
      :satellite_id,
      :epoch,
      :af0_s,
      :af1_s_s,
      :position_m,
      :velocity_m_s,
      :acceleration_m_s2,
      :health
    ]
    defstruct [
      :satellite_id,
      :epoch,
      :af0_s,
      :af1_s_s,
      :position_m,
      :velocity_m_s,
      :acceleration_m_s2,
      :health,
      message_frame_time_s: nil,
      ura_m: nil,
      iodn: nil
    ]

    @type vec3 :: {float(), float(), float()}
    @type t :: %__MODULE__{
            satellite_id: String.t(),
            epoch: NavEpoch.t(),
            af0_s: float(),
            af1_s_s: float(),
            message_frame_time_s: float() | nil,
            position_m: vec3(),
            velocity_m_s: vec3(),
            acceleration_m_s2: vec3(),
            health: float(),
            ura_m: float() | nil,
            iodn: float() | nil
          }

    @doc "The reference epoch in GPS time, seconds since J2000."
    @spec t0_j2000_s(t()) :: {:ok, float()} | {:error, term()}
    def t0_j2000_s(%__MODULE__{} = record) do
      with {:ok, {t0_j2000_s, _known}} <- times(record), do: {:ok, t0_j2000_s}
    end

    @doc """
    The transmission time in seconds of the GPS week, `nil` where it is blank or stated as not
    known.
    """
    @spec known_message_frame_time_s(t()) :: {:ok, float() | nil} | {:error, term()}
    def known_message_frame_time_s(%__MODULE__{} = record) do
      with {:ok, {_t0_j2000_s, known}} <- times(record), do: {:ok, known}
    end

    @doc """
    Position and clock of this record at `epoch`, which is a `NaiveDateTime` or a calendar
    tuple in GPS time, or GPS time in seconds since J2000.

    The record is evaluated at any epoch: neither its age nor its health is looked at.
    """
    @spec position_clock_at(t(), number() | NaiveDateTime.t() | tuple()) :: {:ok, State.t()} | {:error, term()}
    def position_clock_at(%__MODULE__{} = record, epoch) do
      with {:ok, term} <- Broadcast.read_sbas_record(record),
           {:ok, t_j2000_s} <- Broadcast.query_epoch(epoch),
           {x_m, y_m, z_m, clock_s} <- NIF.broadcast_sbas_record_position_clock(term, t_j2000_s) do
        {:ok, %State{x_m: x_m, y_m: y_m, z_m: z_m, clock_s: clock_s}}
      end
    rescue
      e in ErlangError -> NifCall.error(e, __STACKTRACE__, :broadcast_sbas_record_position_clock)
    end

    defp times(record) do
      with {:ok, term} <- Broadcast.read_sbas_record(record),
           {t0_j2000_s, known} when is_float(t0_j2000_s) <- NIF.broadcast_sbas_record_times(term) do
        {:ok, {t0_j2000_s, known}}
      end
    rescue
      e in ErlangError -> NifCall.error(e, __STACKTRACE__, :broadcast_sbas_record_times)
    end
  end

  defmodule OrbitState do
    @moduledoc """
    The orbit of broadcast parameters at one time, with every value on the way to it.

    `x_m`, `y_m` and `z_m` are the ECEF position in meters. The others are named as in the
    algorithm of the interface documents: `a` the semi-major axis (m); `n0` and `n` the
    computed and the corrected mean motion (rad/s); `tk` the time from the reference epoch (s),
    within half a week; `mk` the mean anomaly; `eccentric_anomaly`, found in
    `kepler_iterations` steps, with `sin_e` and `cos_e`; `nu` the true anomaly; `phi` the
    argument of latitude, with `s2` and `c2` the sine and cosine of its double; `du`, `dr` and
    `di` the corrections (rad, m, rad); `u`, `r` and `i` the corrected values; `xp` and `yp` the
    position in the plane of the orbit (m); `omega_k` the longitude of the ascending node.
    Angles are radians.
    """

    @enforce_keys [
      :a,
      :n0,
      :n,
      :tk,
      :mk,
      :eccentric_anomaly,
      :kepler_iterations,
      :sin_e,
      :cos_e,
      :nu,
      :phi,
      :s2,
      :c2,
      :du,
      :dr,
      :di,
      :u,
      :r,
      :i,
      :xp,
      :yp,
      :omega_k,
      :x_m,
      :y_m,
      :z_m
    ]
    defstruct @enforce_keys

    @type t :: %__MODULE__{
            a: float(),
            n0: float(),
            n: float(),
            tk: float(),
            mk: float(),
            eccentric_anomaly: float(),
            kepler_iterations: non_neg_integer(),
            sin_e: float(),
            cos_e: float(),
            nu: float(),
            phi: float(),
            s2: float(),
            c2: float(),
            du: float(),
            dr: float(),
            di: float(),
            u: float(),
            r: float(),
            i: float(),
            xp: float(),
            yp: float(),
            omega_k: float(),
            x_m: float(),
            y_m: float(),
            z_m: float()
          }
  end

  defmodule ClockOffset do
    @moduledoc """
    The satellite clock offset of broadcast parameters at one time, in seconds.

    `total_s` is `polynomial_s + relativistic_s - group_delay_s`.
    """

    @enforce_keys [:polynomial_s, :relativistic_s, :group_delay_s, :total_s]
    defstruct [:polynomial_s, :relativistic_s, :group_delay_s, :total_s]

    @type t :: %__MODULE__{
            polynomial_s: float(),
            relativistic_s: float(),
            group_delay_s: float(),
            total_s: float()
          }
  end

  defmodule ModernNavMessage do
    @moduledoc """
    Modern RINEX 4 navigation messages with dedicated ephemeris layouts:
    BeiDou B-CNAV1 (`CNV1`), B-CNAV2 (`CNV2`), B-CNAV3 (`CNV3`), and NavIC L1 (`L1NV`).
    """

    alias Sidereon.NIF
    alias Sidereon.NifCall

    @doc """
    Recognize a RINEX 4 EPH marker by GNSS constellation letter (e.g. `"C"`, `"I"`)
    or atom (`:beidou`, `:navic`) and message token (`"CNV1"`, `"CNV2"`, `"CNV3"`, `"L1NV"`).
    """
    @spec from_rinex(String.t() | atom(), String.t()) ::
            {:ok, Broadcast.modern_nav_message() | nil} | {:error, term()}
    def from_rinex(system, token) do
      with {:ok, letter} <- encode_system_letter(system),
           {:ok, token_bin} <- Terms.text(token, fn _ -> :invalid_input end) do
        case NIF.broadcast_modern_nav_message_from_rinex(letter, token_bin) do
          nil -> {:ok, nil}
          label when is_binary(label) -> {:ok, Broadcast.decode_modern_message(label)}
          {:error, _} = err -> err
        end
      end
    rescue
      e in ErlangError -> NifCall.error(e, __STACKTRACE__, :broadcast_modern_nav_message_from_rinex)
    end

    @doc """
    Return the RINEX 4 EPH message token (`"CNV1"`, `"CNV2"`, `"CNV3"`, or `"L1NV"`).
    """
    @spec rinex_token(Broadcast.modern_nav_message()) :: {:ok, String.t()} | {:error, term()}
    def rinex_token(message) do
      with {:ok, msg_str} <- Broadcast.encode_modern_message(message) do
        {:ok, NIF.broadcast_modern_nav_message_rinex_token(msg_str)}
      end
    rescue
      e in ErlangError -> NifCall.error(e, __STACKTRACE__, :broadcast_modern_nav_message_rinex_token)
    end

    defp encode_system_letter(:gps), do: {:ok, "G"}
    defp encode_system_letter(:glonass), do: {:ok, "R"}
    defp encode_system_letter(:galileo), do: {:ok, "E"}
    defp encode_system_letter(:beidou), do: {:ok, "C"}
    defp encode_system_letter(:qzss), do: {:ok, "J"}
    defp encode_system_letter(:sbas), do: {:ok, "S"}
    defp encode_system_letter(:navic), do: {:ok, "I"}

    defp encode_system_letter(letter) when is_binary(letter) and byte_size(letter) == 1 do
      Terms.text(letter, fn _ -> :invalid_input end)
    end

    defp encode_system_letter(_), do: {:error, :invalid_input}
  end

  defmodule BeidouSatelliteType do
    @moduledoc """
    Satellite orbit class carried in BeiDou civilian ephemeris messages
    (`:geo`, `:igso`, `:meo`, RINEX 4.02 Tables A24-A26).
    """

    alias Sidereon.NIF
    alias Sidereon.NifCall

    @doc """
    Decode the broadcast SatType code (`1 -> :geo`, `2 -> :igso`, `3 -> :meo`,
    otherwise `nil`).
    """
    @spec from_code(integer()) :: {:ok, Broadcast.beidou_satellite_type() | nil} | {:error, term()}
    def from_code(code) do
      with {:ok, c} <- Numbers.integer(code, :u8, on_error: fn _ -> :invalid_input end) do
        case NIF.broadcast_beidou_satellite_type_from_code(c) do
          nil -> {:ok, nil}
          label when is_binary(label) -> {:ok, Broadcast.decode_beidou_sat_type(label)}
        end
      end
    rescue
      e in ErlangError -> NifCall.error(e, __STACKTRACE__, :broadcast_beidou_satellite_type_from_code)
    end

    @doc """
    ICD reference semi-major axis in metres (`42_162_200.0` for `:geo`/`:igso`,
    `27_906_100.0` for `:meo`).
    """
    @spec reference_axis_m(Broadcast.beidou_satellite_type()) :: {:ok, float()} | {:error, term()}
    def reference_axis_m(sat_type) do
      with {:ok, label} <- Broadcast.encode_beidou_sat_type(sat_type) do
        {:ok, NIF.broadcast_beidou_satellite_type_reference_axis_m(label)}
      end
    rescue
      e in ErlangError -> NifCall.error(e, __STACKTRACE__, :broadcast_beidou_satellite_type_reference_axis_m)
    end
  end

  defmodule BeidouCnavFields do
    @moduledoc """
    Fields specific to BeiDou civilian ephemeris messages (`CNV1`, `CNV2`, `CNV3`).
    """

    defstruct satellite_type: nil,
              top_sow: nil,
              sisai: {nil, nil, nil, nil},
              sismai: nil,
              integrity: nil,
              isc_b1cd_s: nil,
              isc_b2ad_s: nil,
              tgd_b1cp_s: nil,
              tgd_b2ap_s: nil,
              tgd_b2bi_s: nil,
              iode: nil,
              iodc: nil

    @type t :: %__MODULE__{
            satellite_type: Broadcast.beidou_satellite_type() | nil,
            top_sow: float() | nil,
            sisai: {integer() | nil, integer() | nil, integer() | nil, integer() | nil},
            sismai: integer() | nil,
            integrity: non_neg_integer() | nil,
            isc_b1cd_s: float() | nil,
            isc_b2ad_s: float() | nil,
            tgd_b1cp_s: float() | nil,
            tgd_b2ap_s: float() | nil,
            tgd_b2bi_s: float() | nil,
            iode: non_neg_integer() | nil,
            iodc: non_neg_integer() | nil
          }

    @doc "Create an empty set of BeiDou civilian message fields."
    @spec new() :: t()
    def new, do: %__MODULE__{}
  end

  defmodule NavicL1Fields do
    @moduledoc """
    Fields specific to the NavIC L1 ephemeris format (`L1NV`, RINEX 4.02 Table A31).
    """

    defstruct iodec: nil,
              urai: nil,
              rsf: nil,
              tgd_l1p_l5_s: nil,
              tgd_s_l5_s: nil,
              isc_s_l1p_s: nil,
              isc_l1d_l1p_s: nil,
              isc_l1p_s_s: nil,
              isc_l1d_s_s: nil

    @type t :: %__MODULE__{
            iodec: non_neg_integer() | nil,
            urai: integer() | nil,
            rsf: non_neg_integer() | nil,
            tgd_l1p_l5_s: float() | nil,
            tgd_s_l5_s: float() | nil,
            isc_s_l1p_s: float() | nil,
            isc_l1d_l1p_s: float() | nil,
            isc_l1p_s_s: float() | nil,
            isc_l1d_s_s: float() | nil
          }

    @doc "Create an empty set of NavIC L1 message fields."
    @spec new() :: t()
    def new, do: %__MODULE__{}
  end

  defmodule ModernBroadcastRecord do
    @moduledoc """
    A BeiDou B-CNAV1/2/3 (`CNV1`, `CNV2`, `CNV3`) or NavIC L1 (`L1NV`)
    ephemeris and clock record.
    """

    alias Broadcast.{
      BeidouCnavFields,
      ClockPolynomial,
      KeplerianElements,
      NavEpoch,
      NavicL1Fields,
      WeekTow
    }

    alias Sidereon.NIF
    alias Sidereon.NifCall
    alias Sidereon.Validation.{Numbers, Options, Terms}

    @enforce_keys [
      :satellite_id,
      :message,
      :clock_epoch,
      :toc,
      :toe,
      :elements,
      :clock,
      :parameters
    ]
    defstruct [
      :satellite_id,
      :message,
      :clock_epoch,
      :toc,
      :toe,
      :elements,
      :clock,
      :parameters,
      adot_m_s: nil,
      delta_n_dot_rad_s2: nil,
      health: nil,
      stated_transmission_time_sow: nil
    ]

    @type t :: %__MODULE__{
            satellite_id: String.t(),
            message: Broadcast.modern_nav_message(),
            clock_epoch: NavEpoch.t(),
            toc: WeekTow.t(),
            toe: WeekTow.t(),
            elements: KeplerianElements.t(),
            clock: ClockPolynomial.t(),
            adot_m_s: float() | nil,
            delta_n_dot_rad_s2: float() | nil,
            health: non_neg_integer() | nil,
            stated_transmission_time_sow: float() | nil,
            parameters: BeidouCnavFields.t() | NavicL1Fields.t()
          }

    @allowed_new_options [:adot_m_s, :delta_n_dot_rad_s2, :health, :stated_transmission_time_sow]

    @doc """
    Build and validate a `ModernBroadcastRecord` from its required fields and
    optional keyword fields (`:adot_m_s`, `:delta_n_dot_rad_s2`, `:health`,
    `:stated_transmission_time_sow`).

    Refuses records whose satellite system, parameter struct, time scale,
    orbit elements, clock polynomial, or message-specific fields do not belong
    to `message` or are out of range.
    """
    @spec new(
            String.t(),
            Broadcast.modern_nav_message(),
            NavEpoch.t(),
            WeekTow.t(),
            WeekTow.t(),
            KeplerianElements.t(),
            ClockPolynomial.t(),
            BeidouCnavFields.t() | NavicL1Fields.t(),
            keyword()
          ) :: {:ok, t()} | {:error, term()}
    def new(satellite_id, message, clock_epoch, toc, toe, elements, clock, parameters, opts \\ []) do
      with {:ok, opts} <-
             Options.validate(opts,
               allowed: @allowed_new_options,
               on_error: fn
                 {:unknown, key} -> {:invalid_option, key}
                 _ -> {:invalid_option, :opts}
               end
             ),
           raw = %__MODULE__{
             satellite_id: satellite_id,
             message: message,
             clock_epoch: clock_epoch,
             toc: toc,
             toe: toe,
             elements: elements,
             clock: clock,
             parameters: parameters,
             adot_m_s: Keyword.get(opts, :adot_m_s),
             delta_n_dot_rad_s2: Keyword.get(opts, :delta_n_dot_rad_s2),
             health: Keyword.get(opts, :health),
             stated_transmission_time_sow: Keyword.get(opts, :stated_transmission_time_sow)
           },
           {:ok, nif_term} <- Broadcast.encode_modern_record(raw) do
        case NIF.broadcast_modern_record_new(nif_term) do
          {:ok, map} -> {:ok, Broadcast.decode_modern_record(map)}
          {:error, _} = err -> err
        end
      end
    rescue
      e in ErlangError -> NifCall.error(e, __STACKTRACE__, :broadcast_modern_record_new)
    end

    @doc "Parse a single RINEX 4 ephemeris frame starting with its `> EPH` marker."
    @spec from_rinex(String.t()) :: {:ok, t()} | {:error, term()}
    def from_rinex(frame) do
      with {:ok, text} <- Terms.text(frame, fn _ -> :invalid_input end) do
        case NIF.broadcast_modern_record_from_rinex(text) do
          {:ok, map} -> {:ok, Broadcast.decode_modern_record(map)}
          {:error, _} = err -> err
        end
      end
    rescue
      e in ErlangError -> NifCall.error(e, __STACKTRACE__, :broadcast_modern_record_from_rinex)
    end

    @doc "Serialize this record as a single RINEX 4 ephemeris frame."
    @spec to_rinex(t()) :: {:ok, String.t()} | {:error, term()}
    def to_rinex(%__MODULE__{} = record) do
      with {:ok, nif_term} <- Broadcast.encode_modern_record(record) do
        NIF.broadcast_modern_record_to_rinex(nif_term)
      end
    rescue
      e in ErlangError -> NifCall.error(e, __STACKTRACE__, :broadcast_modern_record_to_rinex)
    end

    def to_rinex(_), do: {:error, :invalid_input}

    @doc """
    BeiDou code delay in seconds to subtract from this record's satellite clock
    for `signal` (for example `:b1c_data`, `:b1c_pilot`, `:b2a_data`, `:b2a_pilot`,
    `:b2b_i`, or `:b3i`).
    """
    @spec beidou_code_delay_s(t(), Broadcast.beidou_spp_signal()) :: {:ok, float()} | {:error, term()}
    def beidou_code_delay_s(%__MODULE__{} = record, signal) do
      with {:ok, sig_str} <- Broadcast.encode_beidou_spp_signal(signal, :beidou_spp_signal),
           {:ok, nif_term} <- Broadcast.encode_modern_record(record) do
        NIF.broadcast_modern_record_beidou_code_delay_s(nif_term, sig_str)
      end
    rescue
      e in ErlangError -> NifCall.error(e, __STACKTRACE__, :broadcast_modern_record_beidou_code_delay_s)
    end

    def beidou_code_delay_s(_, _), do: {:error, :invalid_input}

    @doc """
    BeiDou ionosphere-free code delay in seconds referenced to this record's
    clock using both code corrections carried by this record.
    """
    @spec beidou_ionosphere_free_delay_s(t(), Broadcast.beidou_spp_signal(), Broadcast.beidou_spp_signal()) ::
            {:ok, float()} | {:error, term()}
    def beidou_ionosphere_free_delay_s(%__MODULE__{} = record, first, second) do
      with {:ok, first_str} <- Broadcast.encode_beidou_spp_signal(first, :beidou_spp_signal),
           {:ok, second_str} <- Broadcast.encode_beidou_spp_signal(second, :beidou_spp_signal),
           {:ok, nif_term} <- Broadcast.encode_modern_record(record) do
        NIF.broadcast_modern_record_beidou_if_delay_s(nif_term, first_str, second_str)
      end
    rescue
      e in ErlangError -> NifCall.error(e, __STACKTRACE__, :broadcast_modern_record_beidou_if_delay_s)
    end

    def beidou_ionosphere_free_delay_s(_, _, _), do: {:error, :invalid_input}

    @doc """
    NavIC L1 pilot (`data = false`) or data (`data = true`) code delay in
    seconds to subtract from the record's clock, using RSF.
    """
    @spec navic_l1_code_delay_s(t(), boolean()) :: {:ok, float()} | {:error, term()}
    def navic_l1_code_delay_s(%__MODULE__{} = record, data) when is_boolean(data) do
      with {:ok, nif_term} <- Broadcast.encode_modern_record(record) do
        NIF.broadcast_modern_record_navic_l1_code_delay_s(nif_term, data)
      end
    rescue
      e in ErlangError -> NifCall.error(e, __STACKTRACE__, :broadcast_modern_record_navic_l1_code_delay_s)
    end

    def navic_l1_code_delay_s(_, _), do: {:error, :invalid_input}

    @doc "NavIC L5 code delay in seconds derived from the record's RSF and TGD."
    @spec navic_l5_code_delay_s(t()) :: {:ok, float()} | {:error, term()}
    def navic_l5_code_delay_s(%__MODULE__{} = record) do
      with {:ok, nif_term} <- Broadcast.encode_modern_record(record) do
        NIF.broadcast_modern_record_navic_l5_code_delay_s(nif_term)
      end
    rescue
      e in ErlangError -> NifCall.error(e, __STACKTRACE__, :broadcast_modern_record_navic_l5_code_delay_s)
    end

    def navic_l5_code_delay_s(_), do: {:error, :invalid_input}

    @doc "The record's ephemeris issue (IODE for BeiDou or IODEC for NavIC), when present."
    @spec issue(t()) :: {:ok, non_neg_integer() | nil} | {:error, term()}
    def issue(%__MODULE__{} = record) do
      with {:ok, nif_term} <- Broadcast.encode_modern_record(record) do
        NIF.broadcast_modern_record_issue(nif_term)
      end
    rescue
      e in ErlangError -> NifCall.error(e, __STACKTRACE__, :broadcast_modern_record_issue)
    end

    def issue(_), do: {:error, :invalid_input}

    @doc "Age limit in seconds measured from the ephemeris reference time."
    @spec validity_limit_s(t()) :: {:ok, float() | nil} | {:error, term()}
    def validity_limit_s(%__MODULE__{} = record) do
      with {:ok, nif_term} <- Broadcast.encode_modern_record(record) do
        NIF.broadcast_modern_record_validity_limit_s(nif_term)
      end
    rescue
      e in ErlangError -> NifCall.error(e, __STACKTRACE__, :broadcast_modern_record_validity_limit_s)
    end

    def validity_limit_s(_), do: {:error, :invalid_input}

    @doc "Whether the record satisfies health, integrity, issue, and accuracy usability checks."
    @spec usable?(t()) :: {:ok, boolean()} | {:error, term()}
    def usable?(%__MODULE__{} = record) do
      with {:ok, nif_term} <- Broadcast.encode_modern_record(record) do
        NIF.broadcast_modern_record_is_usable(nif_term)
      end
    rescue
      e in ErlangError -> NifCall.error(e, __STACKTRACE__, :broadcast_modern_record_is_usable)
    end

    def usable?(_), do: {:error, :invalid_input}

    @doc "Semi-major axis difference from the ICD reference semi-major axis, in metres."
    @spec delta_a_m(t()) :: {:ok, float() | nil} | {:error, term()}
    def delta_a_m(%__MODULE__{} = record) do
      with {:ok, nif_term} <- Broadcast.encode_modern_record(record) do
        NIF.broadcast_modern_record_delta_a_m(nif_term)
      end
    rescue
      e in ErlangError -> NifCall.error(e, __STACKTRACE__, :broadcast_modern_record_delta_a_m)
    end

    def delta_a_m(_), do: {:error, :invalid_input}

    @doc "Transmission time in seconds of week, omitting the unknown sentinel."
    @spec transmission_time_sow(t()) :: {:ok, float() | nil} | {:error, term()}
    def transmission_time_sow(%__MODULE__{} = record) do
      with {:ok, nif_term} <- Broadcast.encode_modern_record(record) do
        NIF.broadcast_modern_record_transmission_time_sow(nif_term)
      end
    rescue
      e in ErlangError -> NifCall.error(e, __STACKTRACE__, :broadcast_modern_record_transmission_time_sow)
    end

    def transmission_time_sow(_), do: {:error, :invalid_input}

    @doc """
    Evaluate the Earth-fixed position (m), velocity (m/s), and code-independent
    clock terms (s) at offsets `toe_offset_s` and `toc_offset_s` from `toe` and `toc`.
    """
    @spec evaluate(t(), number(), number()) :: {:ok, map()} | {:error, term()}
    def evaluate(%__MODULE__{} = record, toe_offset_s, toc_offset_s) do
      with {:ok, nif_term} <- Broadcast.encode_modern_record(record),
           {:ok, toe_f} <- Numbers.finite_float(toe_offset_s, on_error: &eval_num_err/1),
           {:ok, toc_f} <- Numbers.finite_float(toc_offset_s, on_error: &eval_num_err/1) do
        NIF.broadcast_modern_record_evaluate(nif_term, toe_f, toc_f)
      end
    rescue
      e in ErlangError -> NifCall.error(e, __STACKTRACE__, :broadcast_modern_record_evaluate)
    end

    def evaluate(_, _, _), do: {:error, :invalid_input}

    defp eval_num_err(:non_finite), do: :non_finite_input
    defp eval_num_err(:overflow), do: :non_finite_input
    defp eval_num_err(_), do: :invalid_input
  end

  @doc """
  Parse a RINEX 3.x or 4.xx navigation file from disk.

  Returns `{:ok, %Sidereon.GNSS.Broadcast{}}` or `{:error, reason}`. The file
  is read and parsed once; the parsed product is held as a resource handle.
  """
  @spec load(String.t(), keyword()) :: {:ok, t()} | {:error, term()}
  def load(path, opts \\ []) do
    with {:ok, path} <- Terms.binary(path, fn _ -> :invalid_input end),
         {:ok, opts} <- validate_parse_options(opts),
         {:ok, text} <- File.read(path) do
      parse(text, opts)
    end
  end

  @doc """
  Like `load/2` but raises on failure.
  """
  @spec load!(String.t(), keyword()) :: t()
  def load!(path, opts \\ []) do
    case load(path, opts) do
      {:ok, eph} ->
        eph

      {:error, reason} ->
        raise ArgumentError, "could not load RINEX NAV #{inspect(path)}: #{inspect(reason)}"
    end
  end

  @allowed_parse_options [:message_preference, :selection_policy, :beidou_spp_signals]
  @unsupported_parse_options [:max_pdop, :max_gdop, :earth_rotation, :sbas_iono_grid, :variance_model]

  @doc """
  Create an empty broadcast store configured with the same options as `parse/2`
  (`:message_preference`, `:selection_policy`, `:beidou_spp_signals`).

  Use `extend_modern_records/2` to add programmatic or parsed modern BeiDou CNAV
  and NavIC L1 records to the store.
  """
  @spec new(keyword()) :: {:ok, t()} | {:error, term()}
  def new(opts \\ []) do
    with {:ok, opts} <- validate_parse_options(opts),
         {:ok, pref_str} <- encode_preference(Keyword.get(opts, :message_preference, :legacy)),
         {:ok, policy_str} <-
           encode_selection_policy(
             Keyword.get(opts, :selection_policy, CoreDefaults.get(:broadcast, :selection_policy))
           ),
         {:ok, {first_str, second_str}} <-
           encode_beidou_spp_signal_pair(Keyword.get(opts, :beidou_spp_signals, {:b1i, :b3i})) do
      case NIF.broadcast_new_empty(pref_str, policy_str, first_str, second_str) do
        handle when is_reference(handle) -> {:ok, %__MODULE__{handle: handle}}
        {:error, _} = err -> err
      end
    end
  rescue
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, :broadcast_new_empty)
  end

  @doc """
  Parse an in-memory RINEX 3.x or 4.xx navigation text buffer into a handle.

  ## Options

    * `:message_preference` - `:legacy` (default) or `:modern`.
    * `:selection_policy` - `:latest_usable` (default), the latest usable record
      transmitted at or before the query epoch, or `:rtklib_nearest_reference`, the
      record with the nearest reference time, as RTKLIB selects it.
    * `:beidou_spp_signals` - `{first, second}` pair of BeiDou SPP signals
      (`:b1i`, `:b2i`, `:b3i`, `:b1c`, `:b1c_data`, `:b1c_pilot`, `:b2a_data`,
      `:b2a_pilot`, or `:b2b_i`), defaulting to `{:b1i, :b3i}`.
  """
  @spec parse(String.t(), keyword()) :: {:ok, t()} | {:error, term()}
  def parse(text, opts \\ []) do
    with {:ok, text} <- Terms.text(text, fn _ -> :invalid_input end),
         {:ok, opts} <- validate_parse_options(opts),
         {:ok, pref_str} <- encode_preference(Keyword.get(opts, :message_preference, :legacy)),
         {:ok, policy_str} <-
           encode_selection_policy(
             Keyword.get(opts, :selection_policy, CoreDefaults.get(:broadcast, :selection_policy))
           ),
         {:ok, {first_str, second_str}} <-
           encode_beidou_spp_signal_pair(Keyword.get(opts, :beidou_spp_signals, {:b1i, :b3i})) do
      case NIF.broadcast_parse_with_options(text, pref_str, policy_str, first_str, second_str) do
        handle when is_reference(handle) -> {:ok, %__MODULE__{handle: handle}}
        {:error, _} = err -> err
      end
    end
  rescue
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, :broadcast_parse)
  end

  defp validate_parse_options(opts) do
    Options.validate(opts,
      allowed: @allowed_parse_options,
      unsupported: @unsupported_parse_options,
      on_error: fn
        {:unsupported, key} -> {:unsupported_option, key}
        {:unknown, key} -> {:invalid_option, key}
        _ -> {:invalid_option, :opts}
      end
    )
  end

  @doc """
  Parse all supported RINEX NAV records in file order without the broadcast
  store's health, message-family, or CNAV usability filters.

  The returned `DetailedRecord` values retain the full core record needed by
  `encode_rinex_nav/1`, including issue/time tags, group delays, and CNAV
  parameters.
  """
  @spec parse_rinex_nav_records(String.t()) ::
          {:ok, [DetailedRecord.t()]} | {:error, term()}
  def parse_rinex_nav_records(text) when is_binary(text) do
    case NIF.rinex_nav_parse_records(text) do
      {:ok, records} -> {:ok, Enum.map(records, &decode_detailed_record/1)}
      {:error, _} = err -> err
      other -> {:error, other}
    end
  rescue
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, :rinex_nav_parse_records)
  end

  @doc """
  Parse supported RINEX NAV records leniently.

  Header errors remain `{:error, reason}`. Blocks that cannot be read are
  omitted from `records` and reported in `skipped` with their line; departures
  from the format read through are reported in `departures`, and every block
  of another kind (GLONASS, SBAS, RINEX 4 non-ephemeris frames, messages not
  decoded) in `other`. Records remain in file order.
  """
  @spec parse_rinex_nav_lenient(String.t()) ::
          {:ok, RinexNavParse.t()} | {:error, term()}
  def parse_rinex_nav_lenient(text) when is_binary(text) do
    case NIF.rinex_nav_parse_lenient(text) do
      {:ok, %{records: records, skipped: skipped, departures: departures, other: other}} ->
        {:ok,
         %RinexNavParse{
           records: Enum.map(records, &decode_detailed_record/1),
           skipped: Enum.map(skipped, &struct(SkippedNavBlock, &1)),
           departures: Enum.map(departures, &struct(NavDiagnostic, &1)),
           other: Enum.map(other, &decode_other_block/1)
         }}

      {:error, _} = err ->
        err

      other ->
        {:error, other}
    end
  rescue
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, :rinex_nav_parse_lenient)
  end

  @doc """
  Encode a caller-supplied list of full broadcast records to canonical RINEX
  NAV text.

  This is independent of a parsed `Broadcast` handle and does not apply the
  store's default filtering policy. Pass `DetailedRecord` values such as those
  returned by `parse_rinex_nav_records/1`; the list may be reordered or
  reduced by the caller. The text is RINEX 3.04, or RINEX 4.02 frames when a
  CNAV-family record is present, with a `PGM / RUN BY / DATE` header record.

  Returns `{:error, {:not_representable, line, reason}}` for a record set the
  writer refuses: one holding both a CNAV-family record, which only RINEX 4
  holds, and an unclassified Galileo record, which only RINEX 3 holds. `line`
  is 0 for a record built in code.
  """
  @spec encode_rinex_nav([DetailedRecord.t()]) :: {:ok, String.t()} | {:error, term()}
  def encode_rinex_nav(records) when is_list(records) do
    case NIF.rinex_nav_encode(Enum.map(records, &encode_detailed_record/1)) do
      {:ok, text} when is_binary(text) -> {:ok, text}
      {:error, _} = err -> err
      other -> {:error, other}
    end
  rescue
    e in [ErlangError, FunctionClauseError, KeyError] -> {:error, Exception.message(e)}
  end

  def encode_rinex_nav(records), do: {:error, {:invalid_records, records}}

  @doc """
  Parse every representable GLONASS state-vector record from RINEX NAV text.

  This direct parser returns every readable record in file order, whatever its
  health.
  """
  @spec parse_rinex_glonass_records(String.t()) ::
          {:ok, [GlonassRecord.t()]} | {:error, term()}
  def parse_rinex_glonass_records(text) when is_binary(text) do
    case NIF.rinex_nav_parse_glonass_records(text) do
      {:ok, records} -> {:ok, Enum.map(records, &decode_glonass_record/1)}
      {:error, _} = err -> err
      other -> {:error, other}
    end
  rescue
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, :rinex_nav_parse_glonass_records)
  end

  @doc """
  Parse raw GLONASS RINEX NAV records while retaining skipped slot identities.

  The core parser keeps every readable record and reports the source token of
  every unrepresentable GLONASS slot, each record of a representable slot that
  could not be read, and each departure from the format read through. Every
  list preserves source order.
  """
  @spec parse_rinex_glonass_lenient(String.t()) ::
          {:ok, GlonassParse.t()} | {:error, term()}
  def parse_rinex_glonass_lenient(text) when is_binary(text) do
    case NIF.rinex_nav_parse_glonass_lenient(text) do
      {:ok, %{records: records, skipped: skipped, invalid: invalid, departures: departures}} ->
        {:ok,
         %GlonassParse{
           records: Enum.map(records, &decode_glonass_record/1),
           skipped: Enum.map(skipped, &struct(SkippedGlonass, &1)),
           invalid: Enum.map(invalid, &struct(SkippedNavBlock, &1)),
           departures: Enum.map(departures, &struct(NavDiagnostic, &1))
         }}

      {:error, _} = err ->
        err

      other ->
        {:error, other}
    end
  rescue
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, :rinex_nav_parse_glonass_lenient)
  end

  @doc """
  Parse the SBAS records of RINEX navigation text, in file order and whatever their health.

  A record that cannot be read or departs from the format is an error;
  `Sidereon.GNSS.RINEX.NavFile.parse/1` reads through both.
  """
  @spec parse_rinex_sbas_records(String.t()) :: {:ok, [SbasRecord.t()]} | {:error, term()}
  def parse_rinex_sbas_records(text) do
    with {:ok, text} <- Terms.text(text, fn _ -> :invalid_input end),
         {:ok, records} <- NIF.rinex_nav_parse_sbas_records(text) do
      {:ok, Enum.map(records, &decode_sbas_record/1)}
    end
  rescue
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, :rinex_nav_parse_sbas_records)
  end

  @doc """
  Number of Keplerian records held by the parsed product.
  """
  @spec record_count(t()) :: non_neg_integer()
  def record_count(%__MODULE__{handle: handle}) do
    NIF.broadcast_record_count(handle)
  rescue
    e in ErlangError ->
      reraise ArgumentError, [message: "could not read broadcast record count: #{NifCall.describe(e)}"], __STACKTRACE__
  end

  @doc """
  Keplerian broadcast records held by the parsed product.

  The store keeps the records of the messages used for single-frequency
  positioning: GPS LNAV, GPS/QZSS CNAV-family, QZSS LNAV, Galileo I/NAV and
  Galileo records whose data sources name no single message, BeiDou D1/D2 and
  NavIC LNAV. Health does not filter them: a query selects among a satellite's
  records as RTKLIB `seleph` does, and a selected record RTKLIB `satexclude`
  excludes yields no state.
  """
  @spec records(t()) :: [Record.t()]
  def records(%__MODULE__{handle: handle}) do
    handle
    |> NIF.broadcast_records()
    |> Enum.map(&decode_record/1)
  rescue
    e in ErlangError ->
      reraise ArgumentError, [message: "could not read broadcast records: #{NifCall.describe(e)}"], __STACKTRACE__
  end

  @doc """
  Detailed GPS, Galileo, BeiDou, and CNAV-family records in file order.
  """
  @spec records_detailed(t()) :: [DetailedRecord.t()]
  def records_detailed(%__MODULE__{handle: handle}) do
    handle
    |> NIF.broadcast_records_detailed()
    |> Enum.map(&decode_detailed_record/1)
  rescue
    e in ErlangError ->
      reraise ArgumentError,
              [message: "could not read detailed broadcast records: #{NifCall.describe(e)}"],
              __STACKTRACE__
  end

  @doc """
  Parse all BeiDou B-CNAV1/2/3 (`CNV1`, `CNV2`, `CNV3`) and NavIC L1 (`L1NV`)
  modern ephemeris records from RINEX 4 navigation text.
  """
  @spec parse_rinex_modern_records(String.t()) ::
          {:ok, [ModernBroadcastRecord.t()]} | {:error, term()}
  def parse_rinex_modern_records(text) do
    with {:ok, text} <- Terms.text(text, fn _ -> :invalid_input end) do
      case NIF.rinex_nav_parse_modern_records(text) do
        {:ok, records} -> {:ok, Enum.map(records, &decode_modern_record/1)}
        {:error, _} = err -> err
      end
    end
  rescue
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, :rinex_nav_parse_modern_records)
  end

  @doc """
  Serialize a list of `ModernBroadcastRecord` values into a RINEX navigation
  file.

  ## Options

    * `:version` - `{major, minor}` RINEX version tuple, defaulting to `{4, 2}`.
      Versions with `major < 4` are refused with `{:error, {:not_representable, line, reason}}`.
  """
  @spec encode_rinex_modern_nav([ModernBroadcastRecord.t()], keyword()) ::
          {:ok, String.t()} | {:error, term()}
  def encode_rinex_modern_nav(records, opts \\ []) do
    with {:ok, records} <- Terms.list(records, fn _ -> :invalid_input end),
         {:ok, opts} <-
           Options.validate(opts,
             allowed: [:version],
             on_error: fn
               {:unknown, key} -> {:invalid_option, key}
               _ -> {:invalid_option, :opts}
             end
           ),
         {:ok, {major, minor}} <- validate_rinex_version(Keyword.get(opts, :version, {4, 2})),
         {:ok, encoded_records} <- encode_modern_record_list(records) do
      NIF.rinex_nav_encode_modern(encoded_records, major, minor)
    end
  rescue
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, :rinex_nav_encode_modern)
  end

  @doc """
  Return a broadcast store configured with `preference` (`:legacy` or `:modern`).
  """
  @spec with_message_preference(t(), message_preference()) :: {:ok, t()} | {:error, term()}
  def with_message_preference(%__MODULE__{handle: handle}, preference) do
    with {:ok, pref_str} <- encode_preference(preference) do
      case NIF.broadcast_with_message_preference(handle, pref_str) do
        new_handle when is_reference(new_handle) -> {:ok, %__MODULE__{handle: new_handle}}
        {:error, _} = err -> err
      end
    end
  rescue
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, :broadcast_with_message_preference)
  end

  def with_message_preference(_broadcast, _preference), do: {:error, :invalid_input}

  @doc """
  Modern BeiDou B-CNAV1/2/3 and NavIC L1 records held by this store.
  """
  @spec modern_records(t()) :: [ModernBroadcastRecord.t()]
  def modern_records(%__MODULE__{handle: handle}) do
    handle
    |> NIF.broadcast_modern_records()
    |> Enum.map(&decode_modern_record/1)
  rescue
    e in ErlangError ->
      reraise ArgumentError,
              [message: "could not read modern broadcast records: #{NifCall.describe(e)}"],
              __STACKTRACE__
  end

  def modern_records(other) do
    raise ArgumentError,
          "could not read modern broadcast records: expected %Sidereon.GNSS.Broadcast{}, got: #{inspect(other)}"
  end

  @doc """
  Return a new broadcast store with `records` validated and appended to its
  modern BeiDou CNAV / NavIC L1 collection.
  """
  @spec extend_modern_records(t(), [ModernBroadcastRecord.t()]) :: {:ok, t()} | {:error, term()}
  def extend_modern_records(%__MODULE__{handle: handle}, records) do
    with {:ok, records} <- Terms.list(records, fn _ -> :invalid_input end),
         {:ok, encoded_records} <- encode_modern_record_list(records) do
      case NIF.broadcast_extend_modern_records(handle, encoded_records) do
        {:ok, new_handle} when is_reference(new_handle) -> {:ok, %__MODULE__{handle: new_handle}}
        {:error, _} = err -> err
      end
    end
  rescue
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, :broadcast_extend_modern_records)
  end

  def extend_modern_records(_broadcast, _records), do: {:error, :invalid_input}

  @doc """
  Select the active BeiDou CNAV or NavIC L1 ephemeris for `sat_id` at GPST
  `epoch` (float/integer seconds past J2000, `NaiveDateTime`, or calendar tuple)
  for this store's message preference and first BeiDou SPP signal.

  Returns `{:ok, %ModernBroadcastRecord{} | nil}` or `{:error, reason}`.
  """
  @spec select_modern_record_at(t(), String.t(), number() | NaiveDateTime.t() | tuple()) ::
          {:ok, ModernBroadcastRecord.t() | nil} | {:error, term()}
  def select_modern_record_at(%__MODULE__{handle: handle}, sat_id, epoch) when is_binary(sat_id) do
    with {:ok, letter, prn} <- Types.parse_sat_id(sat_id),
         {:ok, t_j2000_s} <- encode_modern_query_epoch(epoch) do
      case NIF.broadcast_select_modern_record_at(handle, letter, prn, t_j2000_s) do
        nil -> {:ok, nil}
        %{} = map -> {:ok, decode_modern_record(map)}
        {:error, _} = err -> err
      end
    end
  rescue
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, :broadcast_select_modern_record_at)
  end

  def select_modern_record_at(_broadcast, _sat_id, _epoch), do: {:error, :invalid_input}

  @doc """
  Select the usable modern ephemeris for `sat_id`, `message` (`:beidou_cnav1`,
  `:beidou_cnav2`, `:beidou_cnav3`, or `:navic_l1`), and `issue` (`0..255`)
  nearest to GPST `epoch` within the message's validity limit.
  """
  @spec select_modern_by_issue_at(
          t(),
          String.t(),
          modern_nav_message(),
          non_neg_integer(),
          number() | NaiveDateTime.t() | tuple()
        ) :: {:ok, ModernBroadcastRecord.t() | nil} | {:error, term()}
  def select_modern_by_issue_at(%__MODULE__{handle: handle}, sat_id, message, issue, epoch) when is_binary(sat_id) do
    with {:ok, letter, prn} <- Types.parse_sat_id(sat_id),
         {:ok, msg_str} <- encode_modern_message(message),
         {:ok, issue_u8} <- Numbers.integer(issue, :u8, on_error: fn _ -> :invalid_input end),
         {:ok, t_j2000_s} <- encode_modern_query_epoch(epoch) do
      case NIF.broadcast_select_modern_by_issue_at(handle, letter, prn, msg_str, issue_u8, t_j2000_s) do
        nil -> {:ok, nil}
        %{} = map -> {:ok, decode_modern_record(map)}
        {:error, _} = err -> err
      end
    end
  rescue
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, :broadcast_select_modern_by_issue_at)
  end

  def select_modern_by_issue_at(_broadcast, _sat_id, _message, _issue, _epoch), do: {:error, :invalid_input}

  @doc """
  Select the Keplerian record that places `sat_id` at `epoch`, with the message preference
  and the selection policy of the store.

  `epoch` is a `NaiveDateTime` or a calendar tuple in GPS time, or GPS time in seconds since
  J2000. `{:ok, nil}` where no record covers the epoch, and for GLONASS and SBAS, which have no
  such record.
  """
  @spec select_record_at(t(), String.t(), number() | NaiveDateTime.t() | tuple()) ::
          {:ok, DetailedRecord.t() | nil} | {:error, term()}
  def select_record_at(%__MODULE__{handle: handle}, sat_id, epoch) when is_binary(sat_id) do
    with {:ok, sat_id} <- satellite(sat_id),
         {:ok, t_j2000_s} <- query_epoch(epoch) do
      selected(NIF.broadcast_select_record_at(handle, sat_id, t_j2000_s))
    end
  end

  def select_record_at(_broadcast, _sat_id, _epoch), do: {:error, :invalid_input}

  @doc """
  Select the record of `sat_id` with this `message` (`:gps_lnav`, `:galileo_inav`, ...) and
  issue of data that is valid at `epoch`, which is stated as in `select_record_at/3`.

  `{:ok, nil}` where the store has none. GPS and QZSS CNAV records state no issue.
  """
  @spec select_by_issue_at(
          t(),
          String.t(),
          nav_message(),
          non_neg_integer(),
          number() | NaiveDateTime.t() | tuple()
        ) :: {:ok, DetailedRecord.t() | nil} | {:error, term()}
  def select_by_issue_at(%__MODULE__{handle: handle}, sat_id, message, issue, epoch) when is_binary(sat_id) do
    with {:ok, sat_id} <- satellite(sat_id),
         {:ok, message} <- message_label(message),
         {:ok, issue} <- Numbers.integer(issue, :u32, on_error: fn _ -> {:invalid_field, :issue} end),
         {:ok, t_j2000_s} <- query_epoch(epoch) do
      selected(NIF.broadcast_select_by_issue_at(handle, sat_id, message, issue, t_j2000_s))
    end
  end

  def select_by_issue_at(_broadcast, _sat_id, _message, _issue, _epoch), do: {:error, :invalid_input}

  defp selected(nil), do: {:ok, nil}
  defp selected({:error, _reason} = refused), do: refused
  defp selected(record), do: {:ok, decode_detailed_record(record)}

  @doc """
  GPS/QZSS record-family preference used by mixed LNAV/CNAV selection.
  """
  @spec message_preference(t()) :: message_preference()
  def message_preference(%__MODULE__{handle: handle}) do
    case NIF.broadcast_message_preference(handle) do
      "legacy" -> :legacy
      "modern" -> :modern
    end
  end

  @doc """
  Record selection policy used by this broadcast store
  (`:rtklib_nearest_reference` or `:latest_usable`).
  """
  @spec selection_policy(t()) :: selection_policy()
  def selection_policy(%__MODULE__{handle: handle}) do
    case NIF.broadcast_selection_policy(handle) do
      "rtklib_nearest_reference" -> :rtklib_nearest_reference
      "latest_usable" -> :latest_usable
    end
  end

  @doc """
  Return a broadcast store configured with `policy`
  (`:rtklib_nearest_reference` or `:latest_usable`).
  """
  @spec with_selection_policy(t(), selection_policy()) :: {:ok, t()} | {:error, term()}
  def with_selection_policy(%__MODULE__{handle: handle}, policy) do
    with {:ok, policy_str} <- encode_selection_policy(policy) do
      case NIF.broadcast_with_selection_policy(handle, policy_str) do
        new_handle when is_reference(new_handle) -> {:ok, %__MODULE__{handle: new_handle}}
        {:error, _} = err -> err
      end
    end
  rescue
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, :broadcast_with_selection_policy)
  end

  def with_selection_policy(_broadcast, _policy), do: {:error, :invalid_input}

  @doc """
  Configured BeiDou SPP signal pair `{first, second}` used for single-frequency
  and ionosphere-free broadcast group-delay corrections.
  """
  @spec beidou_spp_signals(t()) :: {beidou_spp_signal(), beidou_spp_signal()}
  def beidou_spp_signals(%__MODULE__{handle: handle}) do
    {first, second} = NIF.broadcast_beidou_spp_signals(handle)
    {decode_beidou_spp_signal(first), decode_beidou_spp_signal(second)}
  end

  @doc """
  Return a broadcast store configured to use the BeiDou SPP signal pair
  `{first, second}` (`:b1i`, `:b2i`, `:b3i`, or `:b1c`).
  """
  @spec with_beidou_spp_signals(t(), beidou_spp_signal(), beidou_spp_signal()) ::
          {:ok, t()} | {:error, term()}
  def with_beidou_spp_signals(%__MODULE__{handle: handle}, first, second) do
    with {:ok, {first_str, second_str}} <- encode_beidou_spp_signal_pair({first, second}) do
      case NIF.broadcast_with_beidou_spp_signals(handle, first_str, second_str) do
        new_handle when is_reference(new_handle) -> {:ok, %__MODULE__{handle: new_handle}}
        {:error, _} = err -> err
      end
    end
  rescue
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, :broadcast_with_beidou_spp_signals)
  end

  def with_beidou_spp_signals(_broadcast, _first, _second), do: {:error, :invalid_input}

  @doc """
  Nominal carrier frequency in Hz for a BeiDou SPP signal
  (`:b1i`, `:b2i`, `:b3i`, or `:b1c`).
  """
  @spec beidou_spp_signal_frequency_hz(beidou_spp_signal()) :: float()
  def beidou_spp_signal_frequency_hz(signal) do
    NIF.broadcast_beidou_spp_signal_frequency_hz(encode_beidou_spp_signal!(signal))
  end

  @doc """
  Form the BeiDou ionosphere-free pseudorange combination in metres corrected
  for the broadcast `TGD1`/`TGD2` group delays of this store's configured
  `beidou_spp_signals/1` at `receive_epoch`.

  Returns `{:ok, corrected_pr_m | nil}` or `{:error, reason}`.
  """
  @spec beidou_ionosphere_free_code_at(t(), String.t(), RtklibEpoch.t(), number(), number()) ::
          {:ok, float() | nil} | {:error, term()}
  def beidou_ionosphere_free_code_at(
        %__MODULE__{handle: handle},
        sat_id,
        %RtklibEpoch{handle: epoch_handle},
        first_m,
        second_m
      )
      when is_binary(sat_id) do
    with {:ok, letter, prn} <- Types.parse_sat_id(sat_id),
         {:ok, first_f} <- Numbers.finite_float(first_m, on_error: &if_code_num_error/1),
         {:ok, second_f} <- Numbers.finite_float(second_m, on_error: &if_code_num_error/1) do
      NIF.broadcast_beidou_if_code_at(handle, letter, prn, epoch_handle, first_f, second_f)
      |> NativeResult.wrap_value()
    end
  rescue
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, :broadcast_beidou_if_code_at)
  end

  def beidou_ionosphere_free_code_at(_broadcast, _sat_id, _epoch, _first_m, _second_m), do: {:error, :invalid_input}

  defp if_code_num_error(:non_finite), do: :non_finite_input
  defp if_code_num_error(:overflow), do: :non_finite_input
  defp if_code_num_error(_), do: :invalid_input

  @doc """
  Serialize the Keplerian broadcast records to RINEX navigation text.

  Returns `{:ok, text}`: RINEX 3.04, or RINEX 4.02 frames when a CNAV-family
  record is present. Re-parsing the output reconstructs the same records. The
  text covers the records `records/1` returns; GLONASS state-vector records are
  not serialized. Returns `{:error, {:not_representable, line, reason}}` for a
  record set the writer refuses (a CNAV-family record together with an
  unclassified Galileo record).
  """
  @spec encode_nav(t()) ::
          {:ok, String.t()} | {:error, {:not_representable, non_neg_integer(), String.t()}}
  def encode_nav(%__MODULE__{handle: handle}) do
    NIF.broadcast_encode_nav(handle)
  rescue
    e in ErlangError ->
      reraise ArgumentError, [message: "could not serialize broadcast records: #{NifCall.describe(e)}"], __STACKTRACE__
  end

  @doc """
  Blocks of the navigation file the parsed product could not read, each with
  its line and reason. One unreadable record does not cost the file's other
  records.
  """
  @spec skipped(t()) :: [SkippedNavBlock.t()]
  def skipped(%__MODULE__{handle: handle}) do
    handle
    |> NIF.broadcast_skipped()
    |> Enum.map(&struct(SkippedNavBlock, &1))
  rescue
    e in ErlangError ->
      reraise ArgumentError,
              [message: "could not read skipped broadcast blocks: #{NifCall.describe(e)}"],
              __STACKTRACE__
  end

  @doc """
  Departures from the RINEX NAV format the parsed product read through,
  including header records whose values cannot be read.
  """
  @spec departures(t()) :: [NavDiagnostic.t()]
  def departures(%__MODULE__{handle: handle}) do
    handle
    |> NIF.broadcast_departures()
    |> Enum.map(&struct(NavDiagnostic, &1))
  rescue
    e in ErlangError ->
      reraise ArgumentError, [message: "could not read broadcast departures: #{NifCall.describe(e)}"], __STACKTRACE__
  end

  @doc """
  Number of GLONASS state-vector records held by the parsed product.
  """
  @spec glonass_record_count(t()) :: non_neg_integer()
  def glonass_record_count(%__MODULE__{handle: handle}) do
    NIF.broadcast_glonass_record_count(handle)
  rescue
    e in ErlangError ->
      reraise ArgumentError, [message: "could not read GLONASS record count: #{NifCall.describe(e)}"], __STACKTRACE__
  end

  @doc """
  GLONASS broadcast state-vector records held by the parsed product. Health
  does not filter them; a query selects as RTKLIB `selgeph` does and a
  selected record that is not healthy yields no state.
  """
  @spec glonass_records(t()) :: [GlonassRecord.t()]
  def glonass_records(%__MODULE__{handle: handle}) do
    handle
    |> NIF.broadcast_glonass_records()
    |> Enum.map(&decode_glonass_record/1)
  rescue
    e in ErlangError ->
      reraise ArgumentError, [message: "could not read GLONASS records: #{NifCall.describe(e)}"], __STACKTRACE__
  end

  @doc """
  The GLONASS frequency channels of the held records, by satellite: `%{"R01" => 1, ...}`.

  A channel is given as the records state it, also one outside `-7..6`. Each satellite sends
  one; where records disagree the last one counts.
  """
  @spec glonass_frequency_channels(t()) :: %{String.t() => integer()}
  def glonass_frequency_channels(%__MODULE__{handle: handle}) do
    Map.new(NIF.broadcast_glonass_frequency_channels(handle), fn {slot, channel} ->
      {"R" <> String.pad_leading(Integer.to_string(slot), 2, "0"), channel}
    end)
  end

  @doc """
  SBAS records held by the parsed product. Health does not filter them.
  """
  @spec sbas_records(t()) :: [SbasRecord.t()]
  def sbas_records(%__MODULE__{handle: handle}) do
    handle |> NIF.broadcast_sbas_records() |> Enum.map(&decode_sbas_record/1)
  end

  @doc """
  A store with only the Keplerian records for which `keep` returns `true`.

  `keep` is called with each record as a `Sidereon.GNSS.Broadcast.DetailedRecord`, in the
  process that calls `retain/2`, and has to return a boolean. It is also asked about the
  Galileo records of messages that `records/1` does not list, which the store holds to place a
  satellite and to select its group delay. An exception in `keep` goes on to the caller.

  The other records, and `broadcast` itself, stay as they are. The selection policy still
  applies to what is kept.

      {:ok, healthy} = Sidereon.GNSS.Broadcast.retain(broadcast, &(&1.sv_health == 0.0))
  """
  @spec retain(t(), (DetailedRecord.t() -> boolean())) :: {:ok, t()} | {:error, term()}
  def retain(%__MODULE__{handle: handle}, keep) when is_function(keep, 1) do
    records = NIF.broadcast_retain_candidates(handle)

    with {:ok, answers} <- answers(records, keep, []),
         new_handle when is_reference(new_handle) <- NIF.broadcast_retain(handle, answers) do
      {:ok, %__MODULE__{handle: new_handle}}
    end
  end

  def retain(_broadcast, _keep), do: {:error, :invalid_input}

  defp answers([], _keep, answers), do: {:ok, Enum.reverse(answers)}

  defp answers([record | rest], keep, answers) do
    case keep.(decode_detailed_record(record)) do
      answer when is_boolean(answer) -> answers(rest, keep, [answer | answers])
      other -> {:error, {:invalid_return, other}}
    end
  end

  @doc """
  Whether `sat_id` is a geostationary BeiDou satellite (`C01` to `C05`, `C59` to `C63`), whose
  D2 orbit is evaluated in a frame of its own. `false` for another system.
  """
  @spec beidou_geo?(String.t()) :: {:ok, boolean()} | {:error, term()}
  def beidou_geo?(sat_id) do
    with {:ok, sat_id} <- Terms.text(sat_id, fn _ -> :invalid_input end),
         geostationary when is_boolean(geostationary) <- NIF.broadcast_is_beidou_geo(sat_id) do
      {:ok, geostationary}
    end
  end

  @doc """
  Broadcast ionosphere coefficients over the whole file.

  Each set is the one of its system and model transmitted latest, from the
  header or a RINEX 4 ionosphere frame; a set neither states is `nil`. A
  Klobuchar set of eight zeros counts as not transmitted: the latest other one
  gives the set.
  """
  @spec iono_corrections(t()) :: IonoCorrections.t()
  def iono_corrections(%__MODULE__{handle: handle}) do
    handle
    |> NIF.broadcast_iono_corrections()
    |> decode_iono()
  rescue
    e in ErlangError ->
      reraise ArgumentError,
              [message: "could not read broadcast ionosphere coefficients: #{NifCall.describe(e)}"],
              __STACKTRACE__
  end

  @doc """
  Broadcast ionosphere coefficients in effect at `epoch` (GPS time): each set
  is the one of its system and model transmitted latest at or before it, where
  a Klobuchar set of eight zeros counts as not transmitted.
  """
  @spec iono_corrections_at(t(), NaiveDateTime.t() | tuple()) ::
          {:ok, IonoCorrections.t()} | {:error, term()}
  def iono_corrections_at(%__MODULE__{handle: handle}, epoch) do
    with {:ok, t_j2000_s} <- Time.epoch_to_j2000_seconds_fractional(epoch) do
      {:ok, handle |> NIF.broadcast_iono_corrections_at(t_j2000_s) |> decode_iono()}
    end
  rescue
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, :broadcast_iono_corrections_at)
  end

  @doc """
  GPS minus UTC leap seconds from the NAV header, if present.
  """
  @spec leap_seconds(t()) :: float() | nil
  def leap_seconds(%__MODULE__{handle: handle}) do
    NIF.broadcast_leap_seconds(handle)
  rescue
    e in ErlangError ->
      reraise ArgumentError, [message: "could not read broadcast leap seconds: #{NifCall.describe(e)}"], __STACKTRACE__
  end

  @doc """
  Nominal CNAV URA in metres for a URA ED/NED0 index.
  """
  @spec cnav_ura_nominal(integer()) :: float() | nil
  def cnav_ura_nominal(index) when is_integer(index), do: NIF.broadcast_cnav_ura_nominal(index)

  @doc """
  Time-dependent CNAV URA_NED bound in metres.

  Raises `ArgumentError` when the bound is outside the range of a double.
  """
  @spec cnav_ura_ned(CnavParameters.t(), WeekTow.t()) :: float() | nil
  def cnav_ura_ned(%CnavParameters{} = cnav, %WeekTow{} = time) do
    NIF.broadcast_cnav_ura_ned(encode_cnav(cnav), time.system, time.week, time.tow_s)
  end

  @doc """
  Evaluate the broadcast state of satellite `sat_id` at `epoch`.

  `sat_id` is the canonical RINEX token, e.g. `"G01"` (GPS PRN 1), `"E12"`,
  `"C30"`, `"R07"`. `epoch` is a `NaiveDateTime` or a
  `{{year, month, day}, {hour, minute, second}}` tuple, interpreted in GPS time.

  Returns `{:ok, %Sidereon.GNSS.Broadcast.State{}}` with the ECEF position (meters)
  and satellite clock offset (seconds), `{:error, :no_ephemeris}` when no
  broadcast record covers that satellite at that epoch (the validity window has no
  match; this is **not** extrapolated), or `{:error, reason}` for a malformed
  satellite token or a non-integer-second tuple epoch.

  Evaluating the same satellite across a window reuses the parsed handle; the
  navigation file is never re-read.
  """
  @spec position(t(), String.t(), NaiveDateTime.t() | tuple()) ::
          {:ok, State.t()} | {:error, term()}
  def position(%__MODULE__{handle: handle}, sat_id, epoch) when is_binary(sat_id) do
    with {:ok, system_letter, prn} <- Types.parse_sat_id(sat_id),
         {:ok, t_j2000_s} <- Time.epoch_to_j2000_seconds_fractional(epoch) do
      case NIF.broadcast_position(handle, system_letter, prn, t_j2000_s) do
        {x_m, y_m, z_m, clock_s} ->
          {:ok, %State{x_m: x_m, y_m: y_m, z_m: z_m, clock_s: clock_s}}

        nil ->
          {:error, :no_ephemeris}

        {:error, _} = err ->
          err

        other ->
          {:error, other}
      end
    end
  rescue
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, :broadcast_position)
  end

  @doc """
  The state of a GPS satellite from the LNAV record with the issue of data `iode` (`0..255`),
  as a differential correction names it.

  `epoch` is stated as in `select_record_at/3`. `{:error, :no_ephemeris}` where the store has no
  such record that is valid at the epoch. Another system is refused.
  """
  @spec state_by_issue_at(t(), String.t(), 0..255, number() | NaiveDateTime.t() | tuple()) ::
          {:ok, State.t()} | {:error, term()}
  def state_by_issue_at(%__MODULE__{handle: handle}, "G" <> _prn = sat_id, iode, epoch) do
    with {:ok, sat_id} <- satellite(sat_id),
         {:ok, iode} <- Numbers.integer(iode, :u8, on_error: fn _ -> {:invalid_field, :iode} end),
         {:ok, t_j2000_s} <- query_epoch(epoch) do
      case NIF.broadcast_state_by_iode_at(handle, sat_id, iode, t_j2000_s) do
        {x_m, y_m, z_m, clock_s} -> {:ok, %State{x_m: x_m, y_m: y_m, z_m: z_m, clock_s: clock_s}}
        nil -> {:error, :no_ephemeris}
        {:error, _reason} = refused -> refused
      end
    end
  end

  def state_by_issue_at(_broadcast, _sat_id, _iode, _epoch), do: {:error, :invalid_input}

  @doc """
  The satellite clock offset in seconds that places the transmission time of a pseudorange:
  the clock of the record selected at `selection_epoch`, the epoch of the observation, at the
  satellite clock time `epoch`.

  It has neither the relativistic term nor a group delay. Both epochs are stated as in
  `select_record_at/3`. `{:error, :no_ephemeris}` where no record is selected.
  """
  @spec transmit_epoch_clock_at(
          t(),
          String.t(),
          number() | NaiveDateTime.t() | tuple(),
          number() | NaiveDateTime.t() | tuple()
        ) :: {:ok, float()} | {:error, term()}
  def transmit_epoch_clock_at(%__MODULE__{handle: handle}, sat_id, epoch, selection_epoch) when is_binary(sat_id) do
    with {:ok, sat_id} <- satellite(sat_id),
         {:ok, t_j2000_s} <- query_epoch(epoch),
         {:ok, selection_j2000_s} <- query_epoch(selection_epoch) do
      case NIF.broadcast_transmit_epoch_clock(handle, sat_id, t_j2000_s, selection_j2000_s) do
        clock_s when is_float(clock_s) -> {:ok, clock_s}
        nil -> {:error, :no_ephemeris}
        {:error, _reason} = refused -> refused
      end
    end
  end

  def transmit_epoch_clock_at(_broadcast, _sat_id, _epoch, _selection_epoch), do: {:error, :invalid_input}

  @typedoc """
  The constants broadcast parameters are evaluated with. GPS, QZSS and NavIC records take
  `:gps`.
  """
  @type constants :: :gps | :galileo | :beidou

  @doc """
  The orbit of broadcast `elements` at `t_sow_s`, seconds of the week of their system.

  This evaluates parameters that need not come from a record;
  `evaluate_record/2` evaluates a whole record.

  ## Options

    * `:geostationary` - whether the elements are those of a BeiDou geostationary satellite,
      which are given in a frame of its own. Required with `:beidou`; other constants take
      only `false`.
    * `:cnav_rates` - `{adot_m_s, delta_n0_dot_rad_s2}`, the rates of the semi-major axis and of
      the mean motion difference in a CNAV message. Not with `geostationary: true`.
  """
  @spec evaluate_orbit(KeplerianElements.t(), constants(), number(), keyword()) ::
          {:ok, OrbitState.t()} | {:error, term()}
  @option_keys [:geostationary, :cnav_rates]
  def evaluate_orbit(elements, constants, t_sow_s, opts \\ []) do
    with {:ok, elements} <- read_elements(elements),
         {:ok, constants} <- constants_label(constants),
         {:ok, t_sow_s} <- time_of_week(t_sow_s),
         {:ok, geostationary} <- geostationary(constants, opts[:geostationary]),
         {:ok, rates} <- cnav_rates(opts[:cnav_rates], geostationary) do
      case NIF.broadcast_evaluate_orbit(elements, constants, t_sow_s, geostationary, rates) do
        {:error, _reason} = refused -> refused
        state -> {:ok, struct!(OrbitState, state)}
      end
    end
  end

  @doc """
  The satellite clock offset of the polynomial `clock` with the relativistic term of the
  orbit `elements` at `t_sow_s`, seconds of the week of their system.

  ## Options

    * `:group_delay_s` - the group delay to subtract, none unless it is stated;
    * `:cnav_rates` - as in `evaluate_orbit/4`. The relativistic term of a CNAV message comes
      from the position and the velocity.
  """
  @spec evaluate_clock(ClockPolynomial.t(), KeplerianElements.t(), constants(), number(), keyword()) ::
          {:ok, ClockOffset.t()} | {:error, term()}
  @option_keys [:group_delay_s, :cnav_rates]
  def evaluate_clock(clock, elements, constants, t_sow_s, opts \\ []) do
    with {:ok, clock} <- read_clock(clock),
         {:ok, elements} <- read_elements(elements),
         {:ok, constants} <- constants_label(constants),
         {:ok, t_sow_s} <- time_of_week(t_sow_s),
         {:ok, group_delay_s} <-
           Numbers.finite_float(Keyword.get(opts, :group_delay_s, 0.0),
             on_error: fn _ -> {:invalid_option, :group_delay_s} end
           ),
         {:ok, rates} <- cnav_rates(opts[:cnav_rates], false) do
      case NIF.broadcast_evaluate_clock(clock, elements, constants, t_sow_s, group_delay_s, rates) do
        {:error, _reason} = refused -> refused
        offset -> {:ok, struct!(ClockOffset, offset)}
      end
    end
  end

  @doc """
  The orbit and the clock of a Keplerian record at `t_sow_s`, seconds of the week of its
  system, whatever its age and health.

  The group delay subtracted from the clock is that of the message of the record, `0.0` where it
  states none.
  """
  @spec evaluate_record(DetailedRecord.t(), number()) ::
          {:ok, %{orbit: OrbitState.t(), clock: ClockOffset.t()}} | {:error, term()}
  def evaluate_record(%DetailedRecord{} = record, t_sow_s) do
    with {:ok, record} <- read_detailed_record(record),
         {:ok, t_sow_s} <- time_of_week(t_sow_s),
         {%{} = orbit, %{} = clock} <- NIF.broadcast_evaluate_record(record, t_sow_s) do
      {:ok, %{orbit: struct!(OrbitState, orbit), clock: struct!(ClockOffset, clock)}}
    end
  end

  def evaluate_record(_record, _t_sow_s), do: {:error, :invalid_input}

  @doc """
  The value in seconds of a clock polynomial at the satellite clock time `t_sv_sow_s`, seconds
  of week, without a relativistic term. The time less the value is system time.
  """
  @spec clock_bias_s(ClockPolynomial.t(), number()) :: {:ok, float()} | {:error, term()}
  def clock_bias_s(clock, t_sv_sow_s) do
    with {:ok, clock} <- read_clock(clock),
         {:ok, t_sv_sow_s} <- time_of_week(t_sv_sow_s),
         bias when is_float(bias) <- NIF.broadcast_clock_bias(clock, t_sv_sow_s) do
      {:ok, bias}
    end
  end

  @doc """
  Solve Kepler's equation: the eccentric anomaly in radians of a mean anomaly and an
  eccentricity, with the number of steps taken.
  """
  @spec eccentric_anomaly(number(), number()) ::
          {:ok, %{value_rad: float(), iterations: non_neg_integer()}} | {:error, term()}
  def eccentric_anomaly(mean_anomaly_rad, eccentricity) do
    with {:ok, mean_anomaly_rad} <- number(mean_anomaly_rad, :mean_anomaly_rad),
         {:ok, eccentricity} <- number(eccentricity, :eccentricity),
         {value_rad, iterations} when is_float(value_rad) <-
           NIF.broadcast_eccentric_anomaly(mean_anomaly_rad, eccentricity) do
      {:ok, %{value_rad: value_rad, iterations: iterations}}
    end
  end

  @doc """
  The relativistic clock correction in seconds of an eccentric orbit,
  `F * e * sqrt_a * sin(E)`, with the `F` of `constants`.
  """
  @spec relativistic_clock_correction_s(constants(), number(), number(), number()) ::
          {:ok, float()} | {:error, term()}
  def relativistic_clock_correction_s(constants, eccentricity, sqrt_a, sin_e) do
    with {:ok, constants} <- constants_label(constants),
         {:ok, eccentricity} <- number(eccentricity, :eccentricity),
         {:ok, sqrt_a} <- number(sqrt_a, :sqrt_a),
         {:ok, sin_e} <- number(sin_e, :sin_e),
         correction when is_float(correction) <-
           NIF.broadcast_relativistic_clock_correction(constants, eccentricity, sqrt_a, sin_e) do
      {:ok, correction}
    end
  end

  defp time_of_week(t_sow_s), do: number(t_sow_s, :t_sow_s)
  defp number(value, name), do: Numbers.finite_float(value, on_error: fn _ -> {:invalid_field, name} end)

  defp constants_label(constants) when constants in [:gps, :galileo, :beidou], do: {:ok, Atom.to_string(constants)}
  defp constants_label(_constants), do: {:error, {:invalid_field, :constants}}

  defp geostationary("beidou", nil), do: {:error, {:missing_field, :geostationary}}
  defp geostationary("beidou", stated) when is_boolean(stated), do: {:ok, stated}
  defp geostationary(_constants, stated) when stated in [nil, false], do: {:ok, false}
  defp geostationary(_constants, _stated), do: {:error, {:invalid_option, :geostationary}}

  defp cnav_rates(nil, _geostationary), do: {:ok, nil}
  defp cnav_rates(_rates, true), do: {:error, {:incompatible_options, [:cnav_rates, :geostationary]}}

  defp cnav_rates(rates, false) do
    with :error <- pair(rates), do: {:error, {:invalid_option, :cnav_rates}}
  end

  defp pair({_adot, _delta_n0_dot} = rates) do
    with {:error, _reason} <- Fields.value(rates, {:tuple, :float, 2}), do: :error
  end

  defp pair(_rates), do: :error

  @doc """
  Return the time scale in which this broadcast ephemeris source is queried (`"GPST"`).
  """
  @spec query_time_scale(t()) :: String.t() | nil
  def query_time_scale(%__MODULE__{handle: handle}) do
    NIF.broadcast_query_time_scale(handle)
  rescue
    e in ErlangError ->
      reraise ArgumentError,
              [message: "could not read broadcast query time scale: #{NifCall.describe(e)}"],
              __STACKTRACE__
  end

  @doc """
  Evaluate broadcast ECEF velocity in metres per second at an exact transmission
  epoch query for the record selected at `selection_j2000_s`.
  """
  @spec velocity_selected_at_epoch_query(t(), String.t(), ExactEpochQuery.t(), number()) ::
          {:ok, {float(), float(), float()}} | {:error, term()}
  def velocity_selected_at_epoch_query(
        %__MODULE__{handle: handle},
        sat_id,
        %ExactEpochQuery{handle: epoch_query},
        selection_j2000_s
      )
      when is_binary(sat_id) and is_number(selection_j2000_s) do
    with {:ok, letter, prn} <- Types.parse_sat_id(sat_id) do
      NIF.broadcast_velocity_selected_at_epoch_query(handle, letter, prn, epoch_query, selection_j2000_s / 1.0)
    end
  rescue
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, :broadcast_velocity_selected_at_epoch_query)
  end

  def velocity_selected_at_epoch_query(_broadcast, _sat_id, _epoch_query, _selection_j2000_s),
    do: {:error, :invalid_exact_epoch_query}

  @doc """
  Evaluate broadcast ECEF position in metres and optional clock offset in
  seconds at `t_j2000_s` for the record selected at `selection_j2000_s`.
  """
  @spec try_position_optional_clock_selected_at_j2000_s(t(), String.t(), number(), number()) ::
          {:ok, EphemerisSource.optional_clock_state() | nil} | {:error, term()}
  def try_position_optional_clock_selected_at_j2000_s(%__MODULE__{} = broadcast, sat_id, t_j2000_s, selection_j2000_s) do
    EphemerisSource.try_position_optional_clock_selected_at_j2000_s(
      broadcast,
      sat_id,
      t_j2000_s,
      selection_j2000_s
    )
  end

  @doc """
  Evaluate broadcast ECEF velocity in metres per second at an exact transmission
  epoch query for the record selected at `selection_query` and, when supplied via
  `iode: 0..255`, by GPS IODE.
  """
  @spec record_velocity_at_epoch_query(t(), String.t(), ExactEpochQuery.t(), ExactEpochQuery.t(), keyword()) ::
          {:ok, {float(), float(), float()}} | {:error, term()}
  @option_keys [:iode]
  def record_velocity_at_epoch_query(broadcast, sat_id, epoch_query, selection_query, opts \\ [])

  def record_velocity_at_epoch_query(
        %__MODULE__{handle: handle},
        sat_id,
        %ExactEpochQuery{handle: epoch_query},
        %ExactEpochQuery{handle: selection_query},
        opts
      )
      when is_binary(sat_id) and is_list(opts) do
    with {:ok, letter, prn} <- Types.parse_sat_id(sat_id),
         {:ok, iode} <- validate_iode(Keyword.get(opts, :iode)) do
      NIF.broadcast_record_velocity_at_epoch_query(handle, letter, prn, iode, epoch_query, selection_query)
    end
  rescue
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, :broadcast_record_velocity_at_epoch_query)
  end

  def record_velocity_at_epoch_query(_broadcast, _sat_id, _epoch_query, _selection_query, _opts),
    do: {:error, :invalid_exact_epoch_query}

  defp validate_iode(nil), do: {:ok, nil}
  defp validate_iode(value) when is_integer(value) and value >= 0 and value <= 255, do: {:ok, value}
  defp validate_iode(_value), do: {:error, {:invalid_option, :iode}}

  # --- helpers -------------------------------------------------------------

  defp satellite(sat_id) do
    with {:ok, _letter, _prn} <- Types.parse_sat_id(sat_id), do: {:ok, sat_id}
  end

  @doc false
  # An epoch of a query in GPS time as seconds since J2000.
  def query_epoch(epoch), do: encode_modern_query_epoch(epoch)

  @messages [
    :gps_lnav,
    :gps_cnav,
    :gps_cnav2,
    :qzss_lnav,
    :qzss_cnav,
    :qzss_cnav2,
    :galileo_inav,
    :galileo_fnav,
    :galileo_unclassified,
    :beidou_d1,
    :beidou_d2,
    :navic_lnav
  ]

  defp message_label(message) when message in @messages, do: {:ok, encode_message(message)}
  defp message_label(_message), do: {:error, {:invalid_field, :message}}

  @optional_float {:optional, :float}

  @doc false
  # The fields of a record as the native calls take them, or `{:error, {:invalid_field, name}}`
  # for the first one of another type.
  def read_detailed_record(%DetailedRecord{} = record) do
    week_tow = {:struct, WeekTow, system: :text, week: :u32, tow_s: :float}
    group_delays = for name <- fields(GroupDelays), do: {name, @optional_float}
    corrections = for name <- fields(CnavCorrections), do: {name, @optional_float}
    stated = for name <- fields(StatedNavFields), do: {name, @optional_float}

    Fields.read(record,
      satellite_id: :text,
      message: &message_label/1,
      issue_of_data: {:optional, {:struct, Issue, issue: :u32, message: &message_label/1}},
      week: :u32,
      toe: week_tow,
      toc: week_tow,
      elements: &read_elements/1,
      clock: &read_clock/1,
      group_delays: {:struct, GroupDelays, group_delays},
      cnav:
        {:optional,
         {:struct, CnavParameters,
          adot_m_s: :float,
          delta_n0_dot_rad_s2: :float,
          top: week_tow,
          ura_ed_index: :i8,
          ura_ed_nominal_m: @optional_float,
          ura_ned0_index: :i8,
          ura_ned0_nominal_m: @optional_float,
          ura_ned1_index: :u8,
          ura_ned2_index: :u8,
          transmission_time_sow: :float,
          flags: {:optional, :u32}}},
      cnav_corrections: {:struct, CnavCorrections, corrections},
      group_delay_s: :float,
      sv_health: :float,
      sv_accuracy_m: @optional_float,
      fit_interval_s: @optional_float,
      stated: {:struct, StatedNavFields, stated},
      known_transmission_time_sow: @optional_float
    )
  end

  defp fields(module), do: module |> struct() |> Map.from_struct() |> Map.keys()

  defp read_elements(%KeplerianElements{} = elements) do
    spec = for name <- Map.keys(Map.from_struct(elements)), do: {name, :float}

    with {:ok, read} <- Fields.read(elements, spec) do
      {:ok, encode_elements(struct!(KeplerianElements, read))}
    end
  end

  defp read_elements(_elements), do: {:error, {:invalid_field, :elements}}

  defp read_clock(%ClockPolynomial{} = clock) do
    with {:ok, read} <- Fields.read(clock, af0: :float, af1: :float, af2: :float, toc_sow: :float) do
      {:ok, {read.af0, read.af1, read.af2, read.toc_sow}}
    end
  end

  defp read_clock(_clock), do: {:error, {:invalid_field, :clock}}

  @doc false
  def read_nav_epoch(%NavEpoch{} = epoch) do
    Fields.read(epoch, year: :i32, month: :u8, day: :u8, hour: :u8, minute: :u8, second: :float)
  end

  def read_nav_epoch(_epoch), do: :error

  @doc false
  def read_glonass_record(%GlonassRecord{} = record) do
    vec3 = {:tuple, :float, 3}

    with {:ok, read} <-
           Fields.read(record,
             satellite_id: :text,
             toe_utc_j2000_s: :float,
             position_m: vec3,
             velocity_m_s: vec3,
             acceleration_m_s2: vec3,
             clock_bias_s: :float,
             gamma_n: :float,
             sv_health: :float,
             freq_channel: :i32
           ),
         {:ok, details} <-
           Fields.read(record,
             epoch_utc_j2000_s: :float,
             stated_freq_channel: :i32,
             message_frame_time_s: @optional_float,
             known_message_frame_time_s: @optional_float,
             age_days: @optional_float,
             status_flags: @optional_float,
             l1_l2_group_delay_field_s: @optional_float,
             urai: @optional_float,
             health_flags: @optional_float
           ) do
      {:ok,
       {read.satellite_id, read.toe_utc_j2000_s, read.position_m, read.velocity_m_s, read.acceleration_m_s2,
        {read.clock_bias_s, read.gamma_n, read.sv_health, read.freq_channel}, details}}
    end
  end

  @doc false
  def read_sbas_record(%SbasRecord{} = record) do
    vec3 = {:tuple, :float, 3}

    Fields.read(record,
      satellite_id: :text,
      epoch: &read_nav_epoch/1,
      af0_s: :float,
      af1_s_s: :float,
      message_frame_time_s: @optional_float,
      position_m: vec3,
      velocity_m_s: vec3,
      acceleration_m_s2: vec3,
      health: :float,
      ura_m: @optional_float,
      iodn: @optional_float
    )
  end

  @doc false
  def decode_sbas_record(record), do: struct!(SbasRecord, Map.update!(record, :epoch, &struct!(NavEpoch, &1)))

  defp decode_record({satellite_id, message, week, elements, clock, meta}) do
    {group_delay_s, sv_health, sv_accuracy_m, fit_interval_s} = meta

    %Record{
      satellite_id: satellite_id,
      message: decode_message(message),
      week: week,
      elements: decode_elements(elements),
      clock: decode_clock(clock),
      group_delay_s: group_delay_s,
      sv_health: sv_health,
      sv_accuracy_m: sv_accuracy_m,
      fit_interval_s: fit_interval_s
    }
  end

  @doc false
  def decode_detailed_record(raw) do
    %DetailedRecord{
      satellite_id: raw.satellite_id,
      message: decode_message(raw.message),
      issue_of_data: decode_issue(raw.issue_of_data),
      week: raw.week,
      toe: decode_week_tow(raw.toe),
      toc: decode_week_tow(raw.toc),
      elements: decode_elements(raw.elements),
      clock: decode_clock(raw.clock),
      group_delays: struct(GroupDelays, raw.group_delays),
      cnav: decode_cnav(raw.cnav),
      cnav_corrections: struct(CnavCorrections, raw.cnav_corrections),
      group_delay_s: raw.group_delay_s,
      sv_health: raw.sv_health,
      sv_accuracy_m: raw.sv_accuracy_m,
      fit_interval_s: raw.fit_interval_s,
      stated: struct(StatedNavFields, raw.stated),
      known_transmission_time_sow: Map.get(raw, :known_transmission_time_sow)
    }
  end

  defp decode_week_tow(raw), do: %WeekTow{system: raw.system, week: raw.week, tow_s: raw.tow_s}

  defp decode_issue(nil), do: nil
  defp decode_issue(raw), do: %Issue{issue: raw.issue, message: decode_message(raw.message)}

  defp decode_cnav(nil), do: nil

  defp decode_cnav(raw) do
    %CnavParameters{
      adot_m_s: raw.adot_m_s,
      delta_n0_dot_rad_s2: raw.delta_n0_dot_rad_s2,
      top: decode_week_tow(raw.top),
      ura_ed_index: raw.ura_ed_index,
      ura_ed_nominal_m: raw.ura_ed_nominal_m,
      ura_ned0_index: raw.ura_ned0_index,
      ura_ned0_nominal_m: raw.ura_ned0_nominal_m,
      ura_ned1_index: raw.ura_ned1_index,
      ura_ned2_index: raw.ura_ned2_index,
      transmission_time_sow: raw.transmission_time_sow,
      flags: raw.flags
    }
  end

  defp decode_elements([
         sqrt_a,
         e,
         m0,
         delta_n,
         omega0,
         i0,
         omega,
         omega_dot,
         idot,
         cuc,
         cus,
         crc,
         crs,
         cic,
         cis,
         toe_sow
       ]) do
    %KeplerianElements{
      sqrt_a: sqrt_a,
      e: e,
      m0: m0,
      delta_n: delta_n,
      omega0: omega0,
      i0: i0,
      omega: omega,
      omega_dot: omega_dot,
      idot: idot,
      cuc: cuc,
      cus: cus,
      crc: crc,
      crs: crs,
      cic: cic,
      cis: cis,
      toe_sow: toe_sow
    }
  end

  defp decode_clock({af0, af1, af2, toc_sow}) do
    %ClockPolynomial{af0: af0, af1: af1, af2: af2, toc_sow: toc_sow}
  end

  @doc false
  def decode_glonass_record({satellite_id, toe_utc_j2000_s, position_m, velocity_m_s, acceleration_m_s2, meta, details}) do
    record = decode_glonass_record({satellite_id, toe_utc_j2000_s, position_m, velocity_m_s, acceleration_m_s2, meta})
    struct!(record, details)
  end

  def decode_glonass_record({satellite_id, toe_utc_j2000_s, position_m, velocity_m_s, acceleration_m_s2, meta}) do
    {clock_bias_s, gamma_n, sv_health, freq_channel} = meta

    %GlonassRecord{
      satellite_id: satellite_id,
      toe_utc_j2000_s: toe_utc_j2000_s,
      position_m: position_m,
      velocity_m_s: velocity_m_s,
      acceleration_m_s2: acceleration_m_s2,
      clock_bias_s: clock_bias_s,
      gamma_n: gamma_n,
      sv_health: sv_health,
      freq_channel: freq_channel
    }
  end

  @doc false
  def decode_iono(raw) do
    %IonoCorrections{
      gps: decode_klobuchar(raw.gps),
      beidou: decode_klobuchar(raw.beidou),
      qzss: decode_klobuchar(raw.qzss),
      navic: decode_klobuchar(raw.navic),
      galileo: raw.galileo,
      galileo_disturbance_flags: raw.galileo_disturbance_flags,
      beidou_bdgim: raw.beidou_bdgim
    }
  end

  defp decode_other_block(raw) do
    %OtherNavBlock{
      line: raw.line,
      satellite: raw.satellite,
      message_token: raw.message_token,
      kind: decode_other_kind(raw.kind)
    }
  end

  defp decode_other_kind("glonass"), do: :glonass
  defp decode_other_kind("sbas"), do: :sbas
  defp decode_other_kind("system_time_offset"), do: :system_time_offset
  defp decode_other_kind("earth_orientation"), do: :earth_orientation
  defp decode_other_kind("ionosphere"), do: :ionosphere
  defp decode_other_kind("not_decoded"), do: :not_decoded

  defp decode_klobuchar(nil), do: nil

  defp decode_klobuchar({alpha, beta}) do
    %KlobucharAlphaBeta{alpha: List.to_tuple(alpha), beta: List.to_tuple(beta)}
  end

  defp decode_message("gps_lnav"), do: :gps_lnav
  defp decode_message("gps_cnav"), do: :gps_cnav
  defp decode_message("gps_cnav2"), do: :gps_cnav2
  defp decode_message("qzss_lnav"), do: :qzss_lnav
  defp decode_message("qzss_cnav"), do: :qzss_cnav
  defp decode_message("qzss_cnav2"), do: :qzss_cnav2
  defp decode_message("galileo_inav"), do: :galileo_inav
  defp decode_message("galileo_fnav"), do: :galileo_fnav
  defp decode_message("galileo_unclassified"), do: :galileo_unclassified
  defp decode_message("beidou_d1"), do: :beidou_d1
  defp decode_message("beidou_d2"), do: :beidou_d2
  defp decode_message("navic_lnav"), do: :navic_lnav

  defp encode_message(:gps_lnav), do: "gps_lnav"
  defp encode_message(:gps_cnav), do: "gps_cnav"
  defp encode_message(:gps_cnav2), do: "gps_cnav2"
  defp encode_message(:qzss_lnav), do: "qzss_lnav"
  defp encode_message(:qzss_cnav), do: "qzss_cnav"
  defp encode_message(:qzss_cnav2), do: "qzss_cnav2"
  defp encode_message(:galileo_inav), do: "galileo_inav"
  defp encode_message(:galileo_fnav), do: "galileo_fnav"
  defp encode_message(:galileo_unclassified), do: "galileo_unclassified"
  defp encode_message(:beidou_d1), do: "beidou_d1"
  defp encode_message(:beidou_d2), do: "beidou_d2"
  defp encode_message(:navic_lnav), do: "navic_lnav"

  @doc false
  def encode_detailed_record(%DetailedRecord{} = record) do
    %{
      satellite_id: record.satellite_id,
      message: encode_message(record.message),
      issue_of_data: encode_issue(record.issue_of_data),
      week: record.week,
      toe: %{system: record.toe.system, week: record.toe.week, tow_s: record.toe.tow_s},
      toc: %{system: record.toc.system, week: record.toc.week, tow_s: record.toc.tow_s},
      elements: encode_elements(record.elements),
      clock: encode_clock(record.clock),
      group_delays: Map.from_struct(record.group_delays),
      cnav: encode_cnav(record.cnav),
      cnav_corrections: Map.from_struct(record.cnav_corrections),
      group_delay_s: record.group_delay_s,
      sv_health: record.sv_health,
      sv_accuracy_m: record.sv_accuracy_m,
      fit_interval_s: record.fit_interval_s,
      stated: encode_stated(record.stated),
      known_transmission_time_sow: record.known_transmission_time_sow
    }
  end

  @doc false
  def encode_beidou_spp_signal!(:b1i), do: "b1i"
  def encode_beidou_spp_signal!(:b2i), do: "b2i"
  def encode_beidou_spp_signal!(:b3i), do: "b3i"
  def encode_beidou_spp_signal!(:b1c), do: "b1c"
  def encode_beidou_spp_signal!(:b1c_data), do: "b1c_data"
  def encode_beidou_spp_signal!(:b1c_pilot), do: "b1c_pilot"
  def encode_beidou_spp_signal!(:b2a_data), do: "b2a_data"
  def encode_beidou_spp_signal!(:b2a_pilot), do: "b2a_pilot"
  def encode_beidou_spp_signal!(:b2b_i), do: "b2b_i"

  def encode_beidou_spp_signal!(other) do
    raise ArgumentError,
          "invalid BeiDou SPP signal #{inspect(other)}; expected :b1i, :b2i, :b3i, :b1c, :b1c_data, :b1c_pilot, :b2a_data, :b2a_pilot, or :b2b_i"
  end

  defp encode_preference(:legacy), do: {:ok, "legacy"}
  defp encode_preference(:modern), do: {:ok, "modern"}
  defp encode_preference(_), do: {:error, {:invalid_option, :message_preference}}

  defp encode_selection_policy(:rtklib_nearest_reference), do: {:ok, "rtklib_nearest_reference"}
  defp encode_selection_policy(:latest_usable), do: {:ok, "latest_usable"}
  defp encode_selection_policy(_), do: {:error, {:invalid_option, :selection_policy}}

  defp encode_beidou_spp_signal_pair({first, second}) do
    with {:ok, f} <- encode_beidou_spp_signal(first),
         {:ok, s} <- encode_beidou_spp_signal(second) do
      {:ok, {f, s}}
    end
  end

  defp encode_beidou_spp_signal_pair(_), do: {:error, {:invalid_option, :beidou_spp_signals}}

  @doc false
  def encode_beidou_spp_signal(signal, option_key \\ :beidou_spp_signals)
  def encode_beidou_spp_signal(:b1i, _key), do: {:ok, "b1i"}
  def encode_beidou_spp_signal(:b2i, _key), do: {:ok, "b2i"}
  def encode_beidou_spp_signal(:b3i, _key), do: {:ok, "b3i"}
  def encode_beidou_spp_signal(:b1c, _key), do: {:ok, "b1c"}
  def encode_beidou_spp_signal(:b1c_data, _key), do: {:ok, "b1c_data"}
  def encode_beidou_spp_signal(:b1c_pilot, _key), do: {:ok, "b1c_pilot"}
  def encode_beidou_spp_signal(:b2a_data, _key), do: {:ok, "b2a_data"}
  def encode_beidou_spp_signal(:b2a_pilot, _key), do: {:ok, "b2a_pilot"}
  def encode_beidou_spp_signal(:b2b_i, _key), do: {:ok, "b2b_i"}
  def encode_beidou_spp_signal(_, key), do: {:error, {:invalid_option, key}}

  defp decode_beidou_spp_signal("b1i"), do: :b1i
  defp decode_beidou_spp_signal("b2i"), do: :b2i
  defp decode_beidou_spp_signal("b3i"), do: :b3i
  defp decode_beidou_spp_signal("b1c"), do: :b1c
  defp decode_beidou_spp_signal("b1c_data"), do: :b1c_data
  defp decode_beidou_spp_signal("b1c_pilot"), do: :b1c_pilot
  defp decode_beidou_spp_signal("b2a_data"), do: :b2a_data
  defp decode_beidou_spp_signal("b2a_pilot"), do: :b2a_pilot
  defp decode_beidou_spp_signal("b2b_i"), do: :b2b_i

  @doc false
  def encode_modern_message(:beidou_cnav1), do: {:ok, "beidou_cnav1"}
  def encode_modern_message(:beidou_cnav2), do: {:ok, "beidou_cnav2"}
  def encode_modern_message(:beidou_cnav3), do: {:ok, "beidou_cnav3"}
  def encode_modern_message(:navic_l1), do: {:ok, "navic_l1"}
  def encode_modern_message(_), do: {:error, :invalid_input}

  @doc false
  def decode_modern_message("beidou_cnav1"), do: :beidou_cnav1
  def decode_modern_message("beidou_cnav2"), do: :beidou_cnav2
  def decode_modern_message("beidou_cnav3"), do: :beidou_cnav3
  def decode_modern_message("navic_l1"), do: :navic_l1

  @doc false
  def encode_beidou_sat_type(:geo), do: {:ok, "geo"}
  def encode_beidou_sat_type(:igso), do: {:ok, "igso"}
  def encode_beidou_sat_type(:meo), do: {:ok, "meo"}
  def encode_beidou_sat_type(_), do: {:error, :invalid_input}

  @doc false
  def decode_beidou_sat_type("geo"), do: :geo
  def decode_beidou_sat_type("igso"), do: :igso
  def decode_beidou_sat_type("meo"), do: :meo

  defp encode_modern_query_epoch(epoch) when is_struct(epoch, NaiveDateTime) or is_tuple(epoch) do
    Time.epoch_to_j2000_seconds_fractional(epoch)
  end

  defp encode_modern_query_epoch(epoch) do
    Numbers.finite_float(epoch,
      on_error: fn
        :non_finite -> :non_finite_input
        :overflow -> :non_finite_input
        _ -> :invalid_input
      end
    )
  end

  defp validate_rinex_version({major, minor}) do
    with {:ok, maj} <- Numbers.integer(major, :u8, on_error: fn _ -> {:invalid_option, :version} end),
         {:ok, min} <- Numbers.integer(minor, :u8, on_error: fn _ -> {:invalid_option, :version} end) do
      {:ok, {maj, min}}
    end
  end

  defp validate_rinex_version(_), do: {:error, {:invalid_option, :version}}

  defp encode_modern_record_list(records) do
    records
    |> Enum.reduce_while({:ok, []}, fn rec, {:ok, acc} ->
      case encode_modern_record(rec) do
        {:ok, encoded} -> {:cont, {:ok, [encoded | acc]}}
        {:error, _} = err -> {:halt, err}
      end
    end)
    |> case do
      {:ok, rev} -> {:ok, Enum.reverse(rev)}
      err -> err
    end
  end

  @doc false
  def decode_modern_record(raw) do
    params =
      case raw.parameters_kind do
        "beidou" ->
          f = raw.beidou

          %BeidouCnavFields{
            satellite_type: if(f.satellite_type, do: decode_beidou_sat_type(f.satellite_type)),
            top_sow: f.top_sow,
            sisai: f.sisai,
            sismai: f.sismai,
            integrity: f.integrity,
            isc_b1cd_s: f.isc_b1cd_s,
            isc_b2ad_s: f.isc_b2ad_s,
            tgd_b1cp_s: f.tgd_b1cp_s,
            tgd_b2ap_s: f.tgd_b2ap_s,
            tgd_b2bi_s: f.tgd_b2bi_s,
            iode: f.iode,
            iodc: f.iodc
          }

        "navic" ->
          struct!(NavicL1Fields, raw.navic)
      end

    %ModernBroadcastRecord{
      satellite_id: raw.satellite_id,
      message: decode_modern_message(raw.message),
      clock_epoch: struct!(NavEpoch, raw.clock_epoch),
      toc: decode_week_tow(raw.toc),
      toe: decode_week_tow(raw.toe),
      elements: decode_elements(raw.elements),
      clock: decode_clock(raw.clock),
      adot_m_s: raw.adot_m_s,
      delta_n_dot_rad_s2: raw.delta_n_dot_rad_s2,
      health: raw.health,
      stated_transmission_time_sow: raw.stated_transmission_time_sow,
      parameters: params
    }
  end

  @doc false
  def encode_modern_record(%ModernBroadcastRecord{} = r) do
    with {:ok, sat} <- Terms.text(r.satellite_id, fn _ -> :invalid_input end),
         {:ok, msg} <- encode_modern_message(r.message),
         {:ok, ep} <- encode_nav_epoch(r.clock_epoch),
         {:ok, toc} <- encode_week_tow_checked(r.toc),
         {:ok, toe} <- encode_week_tow_checked(r.toe),
         {:ok, elems} <- encode_elements_checked(r.elements),
         {:ok, clk} <- encode_clock_checked(r.clock),
         {:ok, adot} <- opt_finite(r.adot_m_s),
         {:ok, dndot} <- opt_finite(r.delta_n_dot_rad_s2),
         {:ok, health} <- opt_int(r.health, :u8),
         {:ok, ttm} <- opt_finite(r.stated_transmission_time_sow),
         {:ok, {pkind, bds, navic}} <- encode_modern_parameters(r.parameters) do
      {:ok,
       %{
         satellite_id: sat,
         message: msg,
         clock_epoch: ep,
         toc: toc,
         toe: toe,
         elements: elems,
         clock: clk,
         adot_m_s: adot,
         delta_n_dot_rad_s2: dndot,
         health: health,
         stated_transmission_time_sow: ttm,
         parameters_kind: pkind,
         beidou: bds,
         navic: navic
       }}
    end
  end

  def encode_modern_record(_), do: {:error, :invalid_input}

  defp encode_nav_epoch(%NavEpoch{year: y, month: mo, day: d, hour: h, minute: mi, second: s}) do
    with {:ok, y} <- Numbers.integer(y, :i32, on_error: fn _ -> :invalid_input end),
         {:ok, mo} <- Numbers.integer(mo, :u8, on_error: fn _ -> :invalid_input end),
         {:ok, d} <- Numbers.integer(d, :u8, on_error: fn _ -> :invalid_input end),
         {:ok, h} <- Numbers.integer(h, :u8, on_error: fn _ -> :invalid_input end),
         {:ok, mi} <- Numbers.integer(mi, :u8, on_error: fn _ -> :invalid_input end),
         {:ok, s} <- req_finite(s) do
      {:ok, %{year: y, month: mo, day: d, hour: h, minute: mi, second: s}}
    end
  end

  defp encode_nav_epoch(_), do: {:error, :invalid_input}

  defp encode_week_tow_checked(%WeekTow{system: sys, week: w, tow_s: tow}) do
    with {:ok, sys} <- Terms.text(sys, fn _ -> :invalid_input end),
         {:ok, w} <- Numbers.integer(w, :u32, on_error: fn _ -> :invalid_input end),
         {:ok, tow} <- req_finite(tow) do
      {:ok, %{system: sys, week: w, tow_s: tow}}
    end
  end

  defp encode_week_tow_checked(_), do: {:error, :invalid_input}

  defp encode_elements_checked(%KeplerianElements{} = e) do
    encode_elements(e)
    |> Enum.reduce_while({:ok, []}, fn val, {:ok, acc} ->
      case req_finite(val) do
        {:ok, f} -> {:cont, {:ok, [f | acc]}}
        err -> {:halt, err}
      end
    end)
    |> case do
      {:ok, rev} -> {:ok, Enum.reverse(rev)}
      err -> err
    end
  end

  defp encode_elements_checked(_), do: {:error, :invalid_input}

  defp encode_clock_checked(%ClockPolynomial{af0: a0, af1: a1, af2: a2, toc_sow: toc}) do
    with {:ok, a0} <- req_finite(a0),
         {:ok, a1} <- req_finite(a1),
         {:ok, a2} <- req_finite(a2),
         {:ok, toc} <- req_finite(toc) do
      {:ok, {a0, a1, a2, toc}}
    end
  end

  defp encode_clock_checked(_), do: {:error, :invalid_input}

  defp encode_modern_parameters(%BeidouCnavFields{} = f) do
    with {:ok, sat_type} <- opt_sat_type(f.satellite_type),
         {:ok, top} <- opt_finite(f.top_sow),
         {:ok, sisai} <- encode_sisai(f.sisai),
         {:ok, sismai} <- opt_int(f.sismai, :i8),
         {:ok, integrity} <- opt_int(f.integrity, :u8),
         {:ok, isc_b1cd} <- opt_finite(f.isc_b1cd_s),
         {:ok, isc_b2ad} <- opt_finite(f.isc_b2ad_s),
         {:ok, tgd_b1cp} <- opt_finite(f.tgd_b1cp_s),
         {:ok, tgd_b2ap} <- opt_finite(f.tgd_b2ap_s),
         {:ok, tgd_b2bi} <- opt_finite(f.tgd_b2bi_s),
         {:ok, iode} <- opt_int(f.iode, :u8),
         {:ok, iodc} <- opt_int(f.iodc, :u16) do
      {:ok,
       {"beidou",
        %{
          satellite_type: sat_type,
          top_sow: top,
          sisai: sisai,
          sismai: sismai,
          integrity: integrity,
          isc_b1cd_s: isc_b1cd,
          isc_b2ad_s: isc_b2ad,
          tgd_b1cp_s: tgd_b1cp,
          tgd_b2ap_s: tgd_b2ap,
          tgd_b2bi_s: tgd_b2bi,
          iode: iode,
          iodc: iodc
        }, nil}}
    end
  end

  defp encode_modern_parameters(%NavicL1Fields{} = f) do
    with {:ok, iodec} <- opt_int(f.iodec, :u8),
         {:ok, urai} <- opt_int(f.urai, :i8),
         {:ok, rsf} <- opt_int(f.rsf, :u8),
         {:ok, tgd_l1p} <- opt_finite(f.tgd_l1p_l5_s),
         {:ok, tgd_s} <- opt_finite(f.tgd_s_l5_s),
         {:ok, isc_s} <- opt_finite(f.isc_s_l1p_s),
         {:ok, isc_l1d_l1p} <- opt_finite(f.isc_l1d_l1p_s),
         {:ok, isc_l1p_s} <- opt_finite(f.isc_l1p_s_s),
         {:ok, isc_l1d_s} <- opt_finite(f.isc_l1d_s_s) do
      {:ok,
       {"navic", nil,
        %{
          iodec: iodec,
          urai: urai,
          rsf: rsf,
          tgd_l1p_l5_s: tgd_l1p,
          tgd_s_l5_s: tgd_s,
          isc_s_l1p_s: isc_s,
          isc_l1d_l1p_s: isc_l1d_l1p,
          isc_l1p_s_s: isc_l1p_s,
          isc_l1d_s_s: isc_l1d_s
        }}}
    end
  end

  defp encode_modern_parameters(_), do: {:error, :invalid_input}

  defp opt_sat_type(nil), do: {:ok, nil}
  defp opt_sat_type(val), do: encode_beidou_sat_type(val)

  defp encode_sisai({a, b, c, d}) do
    with {:ok, a} <- opt_int(a, :i8),
         {:ok, b} <- opt_int(b, :i8),
         {:ok, c} <- opt_int(c, :i8),
         {:ok, d} <- opt_int(d, :i8) do
      {:ok, {a, b, c, d}}
    end
  end

  defp encode_sisai(_), do: {:error, :invalid_input}

  defp req_finite(val) do
    Numbers.finite_float(val,
      on_error: fn
        :non_finite -> :non_finite_input
        :overflow -> :non_finite_input
        _ -> :invalid_input
      end
    )
  end

  defp opt_finite(val) do
    Numbers.optional_finite_float(val,
      on_error: fn
        :non_finite -> :non_finite_input
        :overflow -> :non_finite_input
        _ -> :invalid_input
      end
    )
  end

  defp opt_int(nil, _kind), do: {:ok, nil}
  defp opt_int(val, kind), do: Numbers.integer(val, kind, on_error: fn _ -> :invalid_input end)

  defp encode_issue(nil), do: nil
  defp encode_issue(%Issue{} = issue), do: %{issue: issue.issue, message: encode_message(issue.message)}

  defp encode_stated(nil), do: Map.from_struct(%StatedNavFields{})
  defp encode_stated(%StatedNavFields{} = stated), do: Map.from_struct(stated)

  defp encode_elements(%KeplerianElements{} = elements) do
    [
      elements.sqrt_a,
      elements.e,
      elements.m0,
      elements.delta_n,
      elements.omega0,
      elements.i0,
      elements.omega,
      elements.omega_dot,
      elements.idot,
      elements.cuc,
      elements.cus,
      elements.crc,
      elements.crs,
      elements.cic,
      elements.cis,
      elements.toe_sow
    ]
  end

  defp encode_clock(%ClockPolynomial{} = clock) do
    {clock.af0, clock.af1, clock.af2, clock.toc_sow}
  end

  defp encode_cnav(%CnavParameters{} = cnav) do
    %{
      adot_m_s: cnav.adot_m_s,
      delta_n0_dot_rad_s2: cnav.delta_n0_dot_rad_s2,
      top: %{system: cnav.top.system, week: cnav.top.week, tow_s: cnav.top.tow_s},
      ura_ed_index: cnav.ura_ed_index,
      ura_ed_nominal_m: cnav.ura_ed_nominal_m,
      ura_ned0_index: cnav.ura_ned0_index,
      ura_ned0_nominal_m: cnav.ura_ned0_nominal_m,
      ura_ned1_index: cnav.ura_ned1_index,
      ura_ned2_index: cnav.ura_ned2_index,
      transmission_time_sow: cnav.transmission_time_sow,
      flags: cnav.flags
    }
  end

  defp encode_cnav(nil), do: nil
end

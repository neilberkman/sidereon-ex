defmodule Sidereon.GNSS.SSR do
  @moduledoc """
  State-space GNSS corrections.

  This module is the Elixir wrapper over the core SSR/HAS correction store and
  corrected broadcast ephemeris source. It holds decoded corrections in a native
  resource and evaluates corrected satellite states through the core.
  """

  use Sidereon.Validation.OptionKeys

  alias Sidereon.CoreDefaults
  alias Sidereon.GNSS.Antex
  alias Sidereon.GNSS.Broadcast
  alias Sidereon.GNSS.EphemerisSource
  alias Sidereon.GNSS.HAS
  alias Sidereon.GNSS.RTCM
  alias Sidereon.GNSS.SSR
  alias Sidereon.GNSS.Time
  alias Sidereon.GNSS.Time.ExactEpochQuery
  alias Sidereon.NIF
  alias Sidereon.NifCall
  alias Sidereon.Validation.Numbers

  @corrected_position_keys [
    :correction_size_policy,
    :fallback_to_broadcast,
    :regional_providers,
    :satellite_antex,
    :satellite_attitude,
    :validity
  ]
  @applied_corrections_keys [
    :correction_size_policy,
    :regional_providers,
    :satellite_antex,
    :satellite_attitude,
    :validity
  ]
  @corrected_position_at_epoch_query_keys [
    :correction_size_policy,
    :fallback_to_broadcast,
    :regional_providers,
    :satellite_antex,
    :satellite_attitude,
    :selection_epoch_query,
    :validity
  ]

  @enforce_keys [:handle]
  defstruct [:handle]

  @type t :: %__MODULE__{handle: reference()}
  @type epoch :: NaiveDateTime.t() | tuple() | number()
  @type satellite_attitude :: :unavailable | :nominal_sun_fixed

  defmodule CorrectedEphemeris do
    @moduledoc """
    A broadcast ephemeris paired with an SSR correction store and selection
    options, usable anywhere an ephemeris source is accepted.
    """

    use Sidereon.Validation.OptionKeys

    @enforce_keys [:broadcast, :store]
    defstruct [:broadcast, :store, opts: []]

    @type t :: %__MODULE__{
            broadcast: Broadcast.t(),
            store: SSR.t(),
            opts: keyword()
          }

    @doc """
    Create a configured SSR-corrected broadcast ephemeris source.

    The options are those of `Sidereon.GNSS.SSR.corrected_position/5`.
    """
    @spec new(Broadcast.t(), SSR.t(), keyword()) :: t()
    @option_keys {[
                    :correction_size_policy,
                    :fallback_to_broadcast,
                    :regional_providers,
                    :satellite_antex,
                    :satellite_attitude,
                    :validity
                  ], raise: true}
    def new(%Broadcast{} = broadcast, %SSR{} = store, opts \\ []) when is_list(opts) do
      %__MODULE__{broadcast: broadcast, store: store, opts: opts}
    end

    @doc """
    Evaluate SSR-corrected ECEF position in metres and optional clock offset in
    seconds at `t_j2000_s` for the record selected at `selection_j2000_s`.
    """
    @spec try_position_optional_clock_selected_at_j2000_s(t(), String.t(), number(), number()) ::
            {:ok, EphemerisSource.optional_clock_state() | nil} | {:error, term()}
    def try_position_optional_clock_selected_at_j2000_s(%__MODULE__{} = source, sat_id, t_j2000_s, selection_j2000_s) do
      EphemerisSource.try_position_optional_clock_selected_at_j2000_s(
        source,
        sat_id,
        t_j2000_s,
        selection_j2000_s
      )
    end
  end

  @doc false
  @spec corrected_ephemeris_nif_term(CorrectedEphemeris.t()) :: {:ok, tuple()} | {:error, term()}
  def corrected_ephemeris_nif_term(%CorrectedEphemeris{
        broadcast: %Broadcast{handle: broadcast},
        store: %__MODULE__{handle: store},
        opts: opts
      })
      when is_reference(broadcast) and is_reference(store) and is_list(opts) do
    with {:ok, {antex_handle, model}} <- source_options(opts) do
      {:ok,
       {
         :ssr,
         broadcast,
         store,
         Keyword.get(opts, :fallback_to_broadcast, false),
         Keyword.get(opts, :regional_providers, []),
         correction_size_policy(Keyword.get(opts, :correction_size_policy, :strict)),
         antex_handle,
         model
       }}
    end
  end

  def corrected_ephemeris_nif_term(%CorrectedEphemeris{}), do: {:error, :invalid_source}

  defmodule Solution do
    @moduledoc "SSR solution identity."
    @enforce_keys [:source, :provider_id, :solution_id]
    defstruct [:source, :provider_id, :solution_id]

    @type t :: %__MODULE__{
            source: atom() | String.t(),
            provider_id: integer(),
            solution_id: integer()
          }
  end

  defmodule OrbitCorrection do
    @moduledoc """
    SSR orbit correction.

    `ref_epoch_j2000_s` is the reference time of the rate terms and
    `transmitted_epoch_j2000_s` the epoch the message transmitted, from which
    an RTCM SSR correction's age is gated (for Galileo HAS both are the TOH
    epoch). `has_nav_message` is the Galileo HAS navigation-message index NM as
    transmitted, `nil` for an RTCM SSR correction; a HAS correction whose index
    is reserved (1..7) is kept and not applied.
    """
    @enforce_keys [
      :solution,
      :iode,
      :iod_ssr,
      :radial_m,
      :along_m,
      :cross_m,
      :radial_rate_m_s,
      :along_rate_m_s,
      :cross_rate_m_s,
      :ref_epoch_j2000_s,
      :transmitted_epoch_j2000_s,
      :update_interval_s,
      :crs_regional,
      :reference_point
    ]
    defstruct [
      :solution,
      :iode,
      :iod_ssr,
      :radial_m,
      :along_m,
      :cross_m,
      :radial_rate_m_s,
      :along_rate_m_s,
      :cross_rate_m_s,
      :ref_epoch_j2000_s,
      :transmitted_epoch_j2000_s,
      :update_interval_s,
      :crs_regional,
      :reference_point,
      :has_nav_message
    ]

    @type t :: %__MODULE__{
            solution: Solution.t(),
            iode: integer(),
            iod_ssr: integer(),
            radial_m: float(),
            along_m: float(),
            cross_m: float(),
            radial_rate_m_s: float(),
            along_rate_m_s: float(),
            cross_rate_m_s: float(),
            ref_epoch_j2000_s: float(),
            transmitted_epoch_j2000_s: float(),
            update_interval_s: float(),
            crs_regional: boolean(),
            reference_point: String.t(),
            has_nav_message: non_neg_integer() | nil
          }
  end

  defmodule ClockCorrection do
    @moduledoc """
    SSR clock correction.

    `transmitted_epoch_j2000_s` and `has_nav_message` are as in
    `Sidereon.GNSS.SSR.OrbitCorrection`. The correction adds to the satellite
    clock, as RTCM SSR, IGS SSR and RTKLIB `satpos_ssr` define it.
    """
    @enforce_keys [
      :solution,
      :iod_ssr,
      :c0_m,
      :c1_m_s,
      :c2_m_s2,
      :ref_epoch_j2000_s,
      :transmitted_epoch_j2000_s,
      :update_interval_s,
      :high_rate_c0_m
    ]
    defstruct [
      :solution,
      :iod_ssr,
      :c0_m,
      :c1_m_s,
      :c2_m_s2,
      :ref_epoch_j2000_s,
      :transmitted_epoch_j2000_s,
      :update_interval_s,
      :high_rate_c0_m,
      :has_nav_message
    ]

    @type t :: %__MODULE__{
            solution: Solution.t(),
            iod_ssr: integer(),
            c0_m: float(),
            c1_m_s: float(),
            c2_m_s2: float(),
            ref_epoch_j2000_s: float(),
            transmitted_epoch_j2000_s: float(),
            update_interval_s: float(),
            high_rate_c0_m: float() | nil,
            has_nav_message: non_neg_integer() | nil
          }
  end

  defmodule CorrectionSize do
    @moduledoc "Applied SSR orbit and clock correction magnitudes."
    @enforce_keys [:orbit_m, :clock_m, :orbit_exceeds_limit, :clock_exceeds_limit]
    defstruct [:orbit_m, :clock_m, :orbit_exceeds_limit, :clock_exceeds_limit]

    @type t :: %__MODULE__{
            orbit_m: float(),
            clock_m: float(),
            orbit_exceeds_limit: boolean(),
            clock_exceeds_limit: boolean()
          }
  end

  defmodule OversizedCorrection do
    @moduledoc "An oversized SSR correction applied under the explicit lenient policy."
    @enforce_keys [
      :satellite_id,
      :solution,
      :orbit_ref_epoch_j2000_s,
      :clock_ref_epoch_j2000_s,
      :t_j2000_s,
      :size
    ]
    defstruct [
      :satellite_id,
      :solution,
      :orbit_ref_epoch_j2000_s,
      :clock_ref_epoch_j2000_s,
      :t_j2000_s,
      :size
    ]

    @type t :: %__MODULE__{
            satellite_id: String.t(),
            solution: Solution.t(),
            orbit_ref_epoch_j2000_s: float(),
            clock_ref_epoch_j2000_s: float(),
            t_j2000_s: float(),
            size: CorrectionSize.t()
          }
  end

  @doc """
  Create an empty correction store.

  The reference_point option selects interpretation of incoming orbit
  corrections: :antenna_phase_center (default) or :center_of_mass.
  """
  @spec new(keyword()) :: t()
  @option_keys {[:reference_point], raise: true}
  def new(opts \\ []) do
    point = reference_point_policy(Keyword.get(opts, :reference_point, :antenna_phase_center))
    %__MODULE__{handle: NIF.ssr_store_new(point)}
  end

  @doc """
  Build a correction store from every readable frame of framed RTCM SSR/HAS
  bytes, reporting what was not read or not applied.

  Frames are read under the lenient RTCM policy, so a frame that departs from
  the format is read and the departure recorded. Returns
  `{:ok, store, report}`, `report` holding `:diagnostics` (the stream
  diagnostics `Sidereon.GNSS.RTCM.decode_stream/2` reports: resynchronized
  bytes, CRC-24Q failures, skipped frames with their reasons, and departures),
  `:trailing_partial_frame_len` (the bytes of an unfinished frame at the end)
  and `:ingest_refusals` (each message the store refused, as
  `%{message_number, reason}`). `from_rtcm_strict/4` refuses all of these
  instead.

  `week` and `tow_s` are the receiver time, on the scale named by `:scale`
  (`:gpst` by default); each message's time of week is placed in the week
  nearest it.
  """
  @spec from_rtcm(binary(), non_neg_integer(), number(), keyword()) ::
          {:ok, t(),
           %{
             diagnostics: RTCM.diagnostics(),
             trailing_partial_frame_len: non_neg_integer(),
             ingest_refusals: [%{message_number: integer(), reason: String.t()}]
           }}
          | {:error, term()}
  @option_keys [:reference_point, :scale]
  def from_rtcm(bytes, week, tow_s, opts \\ []) when is_binary(bytes) do
    scale = time_scale(Keyword.get(opts, :scale, :gpst))

    case NIF.ssr_store_from_rtcm(
           bytes,
           scale,
           week,
           tow_s / 1.0,
           reference_point_policy(Keyword.get(opts, :reference_point, :antenna_phase_center))
         ) do
      {handle, report} when is_reference(handle) -> {:ok, %__MODULE__{handle: handle}, report}
      {:error, _} = err -> err
      other -> {:error, other}
    end
  rescue
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, :ssr_store_from_rtcm)
  end

  @doc """
  Build a correction store from framed RTCM bytes, refusing anything it cannot
  read under the strict RTCM policy and apply in full: bytes outside a frame, a
  CRC-24Q failure, a trailing partial frame, a frame that does not decode, and
  a message the store refuses.
  """
  @spec from_rtcm_strict(binary(), non_neg_integer(), number(), keyword()) :: {:ok, t()} | {:error, term()}
  @option_keys [:reference_point, :scale]
  def from_rtcm_strict(bytes, week, tow_s, opts \\ []) when is_binary(bytes) do
    scale = time_scale(Keyword.get(opts, :scale, :gpst))

    case NIF.ssr_store_from_rtcm_strict(
           bytes,
           scale,
           week,
           tow_s / 1.0,
           reference_point_policy(Keyword.get(opts, :reference_point, :antenna_phase_center))
         ) do
      handle when is_reference(handle) -> {:ok, %__MODULE__{handle: handle}}
      {:error, _} = err -> err
      other -> {:error, other}
    end
  rescue
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, :ssr_store_from_rtcm_strict)
  end

  @doc """
  As `from_rtcm_strict/4`, raising `ArgumentError` on failure.
  """
  @spec from_rtcm!(binary(), non_neg_integer(), number(), keyword()) :: t()
  def from_rtcm!(bytes, week, tow_s, opts \\ []) do
    case from_rtcm_strict(bytes, week, tow_s, opts) do
      {:ok, store} -> store
      {:error, reason} -> raise ArgumentError, "could not decode SSR corrections: #{inspect(reason)}"
    end
  end

  @doc """
  Ingest one decoded RTCM message into an existing correction store.

  Non-SSR RTCM messages are ignored by the core store.
  """
  @spec ingest(t(), RTCM.message(), non_neg_integer(), number()) :: :ok | {:error, term()}
  def ingest(%__MODULE__{handle: handle}, message, week, tow_s) when is_integer(week) and is_number(tow_s) do
    NIF.ssr_store_ingest(handle, message, week, tow_s / 1.0)
  rescue
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, :ssr_store_ingest)
  end

  @doc """
  Ingest one decoded Galileo HAS MT1 correction message into an existing
  correction store.

  `week` and `tow_s` give the GST reception time (`:scale` defaults to `:gst`).
  """
  @spec ingest_has_mt1(t(), HAS.Message.t(), non_neg_integer(), number(), keyword()) :: :ok | {:error, term()}
  @option_keys [:scale]
  def ingest_has_mt1(%__MODULE__{handle: handle}, %HAS.Message{} = message, week, tow_s, opts \\ [])
      when is_integer(week) and is_number(tow_s) and is_list(opts) do
    scale = time_scale(Keyword.get(opts, :scale, :gst))

    with :ok <- HAS.check_integers(message),
         do: NIF.ssr_store_ingest_has_mt1(handle, HAS.encode_message(message), scale, week, tow_s / 1.0)
  rescue
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, :ssr_store_ingest_has_mt1)
  end

  @doc """
  Ingest one decoded Galileo HAS MT1 correction message and return a detailed
  code/phase ingestion report.

  Each record in `:code_records` carries `:sat`, `:signal_id`, `:key` (the
  resolved `SsrSignalKey` tuple `{:physical, %{system, code}}` or
  `{:unknown, %{source, system, index}}`), `:source`, `:solution`,
  `:ref_epoch_j2000_s`, `:native_bias_m`, `:reason`, and `:resulting_status`.
  Each record in `:phase_records` carries `:sat`, `:signal_id`, `:key`,
  `:source`, `:solution`, `:ref_epoch_j2000_s`, `:native_cycles`, `:pdi`,
  `:continuity_token` (or `nil`), `:reason`, and `:resulting_status`.
  """
  @spec ingest_has_mt1_with_report(t(), HAS.Message.t(), non_neg_integer(), number(), keyword()) ::
          {:ok,
           %{
             code_records: [map()],
             phase_records: [map()],
             has_refusals: boolean()
           }}
          | {:error, term()}
  @option_keys [:scale]
  def ingest_has_mt1_with_report(%__MODULE__{handle: handle}, %HAS.Message{} = message, week, tow_s, opts \\ [])
      when is_integer(week) and is_number(tow_s) and is_list(opts) do
    scale = time_scale(Keyword.get(opts, :scale, :gst))

    with :ok <- HAS.check_integers(message),
         {:ok, report} <-
           NIF.ssr_store_ingest_has_mt1_with_report(handle, HAS.encode_message(message), scale, week, tow_s / 1.0) do
      {:ok,
       %{
         code_records:
           Enum.map(report.code_records, fn r ->
             %{
               r
               | solution: struct!(Solution, %{r.solution | source: string_atom(r.solution.source)}),
                 reason: String.to_atom(r.reason),
                 resulting_status: String.to_atom(r.resulting_status)
             }
           end),
         phase_records:
           Enum.map(report.phase_records, fn r ->
             %{
               r
               | solution: struct!(Solution, %{r.solution | source: string_atom(r.solution.source)}),
                 reason: String.to_atom(r.reason),
                 resulting_status: String.to_atom(r.resulting_status)
             }
           end),
         has_refusals: report.has_refusals
       }}
    end
  rescue
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, :ssr_store_ingest_has_mt1_with_report)
  end

  @doc "Return the latest orbit correction for a satellite."
  @spec orbit(t(), String.t()) :: {:ok, OrbitCorrection.t()} | {:error, term()}
  def orbit(%__MODULE__{handle: handle}, satellite_id) do
    case NIF.ssr_orbit(handle, satellite_id) do
      {:ok, fields} -> {:ok, orbit_struct(fields)}
      {:error, _} = err -> err
    end
  end

  def orbit!(store, satellite_id), do: bang(orbit(store, satellite_id))

  @doc "Return the latest clock correction for a satellite."
  @spec clock(t(), String.t()) :: {:ok, ClockCorrection.t()} | {:error, term()}
  def clock(%__MODULE__{handle: handle}, satellite_id) do
    case NIF.ssr_clock(handle, satellite_id) do
      {:ok, fields} -> {:ok, clock_struct(fields)}
      {:error, _} = err -> err
    end
  end

  def clock!(store, satellite_id), do: bang(clock(store, satellite_id))

  @doc "Return the latest SSR URA index for a satellite."
  @spec ura_index(t(), String.t()) :: {:ok, integer()} | {:error, term()}
  def ura_index(%__MODULE__{handle: handle}, satellite_id), do: NIF.ssr_ura_index(handle, satellite_id)

  def ura_index!(store, satellite_id), do: bang(ura_index(store, satellite_id))

  @doc """
  Evaluate an SSR-corrected broadcast satellite state at an epoch.

  `:correction_size_policy` accepts `:strict` (the default) or `:lenient`.
  `:satellite_antex` may be a parsed `Sidereon.GNSS.Antex` product, and
  `:satellite_attitude` may be `:unavailable` (the default) or
  `:nominal_sun_fixed`. These configure the same core source used by the
  exact-query and sampling routes. A centre-of-mass correction needs both
  antenna calibration and a usable attitude to convert to the antenna phase
  centre; absent configuration leaves that correction unavailable.
  Strict mode returns `{:error, {:correction_exceeds_limit, details}}` when
  the applied orbit or clock correction exceeds the RTKLIB limits. This
  refusal is not replaced by a broadcast fallback.

  The nominal attitude takes the direction of the Sun from UT1. An epoch outside the UT1
  table is refused with `validity: :strict`, the default. With `:permissive` the long-term
  UT1 is used and `:degraded` says so.

  `:group_delay_s` is the group delay of the broadcast record for a single-frequency
  code. Without a state the result is `{:error, :not_found}`, and `applied_corrections/5`
  gives the reason.
  """
  @spec corrected_position(Broadcast.t(), t(), String.t(), epoch(), keyword()) ::
          {:ok,
           %{
             position_ecef_m: {float(), float(), float()},
             clock_s: float(),
             group_delay_s: float() | nil,
             degraded: :before_coverage | :after_coverage | nil,
             oversized_corrections: [OversizedCorrection.t()]
           }}
          | {:error, term()}
  @option_keys @corrected_position_keys
  def corrected_position(%Broadcast{handle: broadcast}, %__MODULE__{handle: store}, satellite_id, epoch, opts \\ []) do
    with {:ok, t_j2000_s} <- epoch_seconds(epoch),
         {:ok, {satellite_antex, model}} <- source_options(opts) do
      fallback? = Keyword.get(opts, :fallback_to_broadcast, false)
      regional = Keyword.get(opts, :regional_providers, [])
      size_policy = correction_size_policy(Keyword.get(opts, :correction_size_policy, :strict))

      case NIF.ssr_corrected_position(
             broadcast,
             store,
             satellite_id,
             t_j2000_s,
             fallback?,
             regional,
             size_policy,
             satellite_antex,
             model
           ) do
        {:ok, state, oversized, group_delay_s, departure} ->
          {:ok, corrected_state(state, oversized, group_delay_s, departure)}

        {:error, _} = err ->
          err
      end
    end
  rescue
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, :ssr_corrected_position)
  end

  defp corrected_state({position, clock_s}, oversized, group_delay_s, departure) do
    %{
      position_ecef_m: position,
      clock_s: clock_s,
      group_delay_s: group_delay_s,
      degraded: departure,
      oversized_corrections: Enum.map(oversized, &oversized_correction_struct/1)
    }
  end

  @typedoc """
  Why a corrected source does not apply the corrections of a satellite.

  `{:reserved_navigation_message, index}` is a message index that Galileo HAS reserves,
  `{:no_matching_broadcast_record, iode}` the issue that no broadcast record at the epoch
  has.
  """
  @type not_applied ::
          :excluded_by_has
          | :no_orbit_correction
          | :no_clock_correction
          | :orbit_clock_mismatch
          | {:reserved_navigation_message, non_neg_integer()}
          | :orbit_not_fresh
          | :clock_not_fresh
          | :regional_provider_not_allowed
          | {:correction_exceeds_limit, CorrectionSize.t()}
          | :no_broadcast_model
          | {:no_matching_broadcast_record, non_neg_integer()}
          | :invalid_broadcast_state
          | :degenerate_orbit_frame
          | :center_of_mass_unresolved
          | {:ut1_outside_coverage, :before_coverage | :after_coverage}

  @doc """
  The solution whose orbit and clock corrections `corrected_position/5` applies to a
  satellite, or `{:error, {:not_applied, reason}}` with the reason why it applies none.

  Takes the options of `corrected_position/5` but `:fallback_to_broadcast`: a state of the
  fallback is a broadcast state without corrections.
  """
  @spec applied_corrections(Broadcast.t(), t(), String.t(), epoch(), keyword()) ::
          {:ok, Solution.t()} | {:error, {:not_applied, not_applied()} | term()}
  @option_keys @applied_corrections_keys
  def applied_corrections(%Broadcast{handle: broadcast}, %__MODULE__{handle: store}, satellite_id, epoch, opts \\ []) do
    with {:ok, t_j2000_s} <- epoch_seconds(epoch),
         {:ok, {satellite_antex, model}} <- source_options(opts) do
      regional = Keyword.get(opts, :regional_providers, [])
      size_policy = correction_size_policy(Keyword.get(opts, :correction_size_policy, :strict))

      case NIF.ssr_applied_corrections(
             broadcast,
             store,
             satellite_id,
             t_j2000_s,
             regional,
             size_policy,
             satellite_antex,
             model
           ) do
        {:ok, solution} ->
          {:ok, solution_struct(solution)}

        {:error, {:correction_exceeds_limit, size}} ->
          {:error, {:not_applied, {:correction_exceeds_limit, correction_size_struct(size)}}}

        {:error, reason} ->
          {:error, {:not_applied, reason}}
      end
    end
  rescue
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, :ssr_applied_corrections)
  end

  @typedoc """
  The signal of a bias: the physical signal, or the index that a service sent where its
  table has no signal for it.
  """
  @type signal_key ::
          {:physical, %{system: String.t(), code: String.t()}}
          | {:unknown, %{source: :rtcm_ssr | :galileo_has | :igs_ssr, system: String.t(), index: 0..255}}

  @typedoc "Where a phase arc stands. `Sidereon.GNSS.SSR.phase_bias/5` gives it and takes it back."
  @type continuity_token :: %{
          handle: reference(),
          satellite: String.t(),
          signal: signal_key(),
          source: atom(),
          provider_id: non_neg_integer(),
          solution_id: non_neg_integer(),
          continuity_ref_epoch_j2000_s: float(),
          raw_indicator: non_neg_integer(),
          generation: non_neg_integer()
        }

  @doc """
  The signal that a service means by the number `index` in its bias messages.

      iex> Sidereon.GNSS.SSR.signal(:galileo_has, "G", 0)
      {:ok, {:physical, %{system: "G", code: "1C"}}}

  `source` is `:rtcm_ssr`, `:igs_ssr` or `:galileo_has`, `system` the letter of the
  satellites. `:code` is the band and the attribute of RINEX 3. A number without a signal
  gives `{:unknown, ...}`; a bias on it is stored and never applied.
  """
  @spec signal(:rtcm_ssr | :igs_ssr | :galileo_has, String.t(), 0..255) :: {:ok, signal_key()} | {:error, term()}
  def signal(source, system, index) when source in [:rtcm_ssr, :igs_ssr, :galileo_has] do
    with {:ok, index} <- raw_index(index) do
      case NIF.ssr_signal(%{source: source, system: system, index: index}) do
        {:error, _reason} = error -> error
        key -> {:ok, key}
      end
    end
  rescue
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, :ssr_signal)
  end

  def signal(_source, _system, _index), do: {:error, {:invalid_field, :source}}

  @doc """
  The code bias of a satellite and a signal at an epoch, with its age and its origin.

  `signal` is a RINEX 3 code such as `"C1C"` or `"1C"`, or a key of `signal/3`. The result
  is a map in each case. `:status` says whether the bias applies: `:available`, `:missing`,
  `:unavailable`, `:not_yet_valid`, `:expired`, `:excluded` or `:unknown_signal`. `:bias_m`
  is the bias, to be added to the code, `:solution` the solution that it is from and
  `:details` the reason of the status with its epochs.
  """
  @spec code_bias(t(), String.t(), String.t() | signal_key(), epoch()) :: {:ok, map()} | {:error, term()}
  def code_bias(%__MODULE__{handle: store}, satellite_id, signal, epoch) do
    with {:ok, signal} <- signal_key(signal, satellite_id),
         {:ok, t_j2000_s} <- epoch_seconds(epoch) do
      bias_result(NIF.ssr_code_bias(store, satellite_id, signal, t_j2000_s))
    end
  rescue
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, :ssr_code_bias)
  end

  @doc """
  The phase bias of a satellite and a signal at an epoch, as `code_bias/4` gives the code
  bias, with `:bias_cycles` and the state of the phase arc.

  `:continuity_token` names the arc that the bias belongs to. Give the token of the last
  epoch as `:acknowledged_token`: the biases of the two epochs belong together where the
  status is `:available`. A status of `:phase_discontinuity_needs_reset` says that the
  service started a new arc, and `:discontinuity_details` what changed. The ambiguities
  start anew then, with the token of this result. Without `:acknowledged_token` the call
  starts an arc and `:discontinuity_details` reports the last break.

  A token with any field changed is refused with
  `{:error, {:invalid_option, :acknowledged_token}}`.
  """
  @spec phase_bias(t(), String.t(), String.t() | signal_key(), epoch(), keyword()) :: {:ok, map()} | {:error, term()}
  @option_keys [:acknowledged_token]
  def phase_bias(%__MODULE__{handle: store}, satellite_id, signal, epoch, opts \\ []) do
    with {:ok, signal} <- signal_key(signal, satellite_id),
         {:ok, t_j2000_s} <- epoch_seconds(epoch),
         {:ok, token} <- continuity_token(Keyword.get(opts, :acknowledged_token)) do
      bias_result(NIF.ssr_phase_bias(store, satellite_id, signal, t_j2000_s, token))
    end
  rescue
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, :ssr_phase_bias)
  end

  defp signal_key({:physical, %{}} = key, _satellite_id), do: {:ok, key}

  defp signal_key({:unknown, %{index: index}} = key, _satellite_id),
    do: with({:ok, _index} <- raw_index(index), do: {:ok, key})

  defp signal_key(code, <<system::binary-size(1), _::binary>>) when is_binary(code),
    do: {:ok, {:physical, %{system: system, code: code}}}

  defp signal_key(_signal, _satellite_id), do: {:error, {:invalid_field, :signal}}

  defp raw_index(index), do: Numbers.integer(index, :u8, on_error: fn _ -> {:invalid_field, :index} end)

  defp continuity_token(nil), do: {:ok, nil}

  defp continuity_token(token) do
    if continuity_token?(token), do: {:ok, token}, else: {:error, {:invalid_option, :acknowledged_token}}
  end

  # Whether a term is a continuity token as `phase_bias/5` gave it: each field is that of the
  # token behind the handle.
  @doc false
  @spec continuity_token?(term()) :: boolean()
  def continuity_token?(token), do: NIF.ssr_continuity_token_valid(token)

  defp bias_result({:error, _reason} = error), do: error
  defp bias_result(%{solution: nil} = result), do: {:ok, result}
  defp bias_result(%{solution: solution} = result), do: {:ok, %{result | solution: struct!(Solution, solution)}}

  @doc """
  The latest ionosphere model of the store, a message as `Sidereon.GNSS.RTCM.decode/1`
  gives it, or `{:error, :not_found}`.

  `ingest/4` stores the model of RTCM 1264 and of subtype 201 of IGS 4076.
  """
  @spec vtec(t()) :: {:ok, RTCM.message()} | {:error, term()}
  def vtec(%__MODULE__{handle: store}), do: NIF.ssr_vtec(store)

  @doc """
  The ionosphere between a receiver and a satellite from the model of the store.

  `satellite_ecef_m` is the position at the time of transmission, `week` and `tow_s` the
  time of the measurement. The result has `:age_s`, the age of the model, and the values of
  `Sidereon.GNSS.RTCM.evaluate_ssr_vtec/5`.

  Options:

    * `:max_age_s` - the greatest age, by default the update interval of the message. An
      older model returns `{:error, {:stale, age_s, max_age_s}}`
    * `:scale` - the scale of the time, `:gpst` by default

  A time before the model returns `{:error, {:before_model, seconds}}` and a store without
  one `{:error, :not_found}`.
  """
  @spec evaluate_vtec(
          t(),
          {number(), number(), number()},
          {number(), number(), number()},
          {non_neg_integer(), number()},
          number(),
          keyword()
        ) :: {:ok, map()} | {:error, term()}
  @option_keys [:max_age_s, :scale]
  def evaluate_vtec(store, receiver_ecef_m, satellite_ecef_m, week_and_tow, frequency_hz, opts \\ [])

  def evaluate_vtec(%__MODULE__{handle: store}, receiver, satellite, {week, tow_s}, frequency_hz, opts) do
    with {:ok, receiver} <- metres(receiver, :receiver_ecef_m),
         {:ok, satellite} <- metres(satellite, :satellite_ecef_m),
         {:ok, tow_s} <- number(tow_s, :tow_s),
         {:ok, frequency_hz} <- number(frequency_hz, :frequency_hz),
         {:ok, max_age_s} <- max_age(Keyword.get(opts, :max_age_s)) do
      scale = time_scale(Keyword.get(opts, :scale, :gpst))

      case NIF.ssr_evaluate_vtec(store, receiver, satellite, scale, week, tow_s, frequency_hz, max_age_s) do
        {:ok, age_s, evaluation} -> {:ok, Map.put(evaluation, :age_s, age_s)}
        {:error, _reason} = error -> error
      end
    end
  rescue
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, :ssr_evaluate_vtec)
  end

  defp number(value, field), do: Numbers.finite_float(value, on_error: fn _ -> {:invalid_field, field} end)

  defp metres({x, y, z}, field) do
    with {:ok, x} <- number(x, field), {:ok, y} <- number(y, field), {:ok, z} <- number(z, field), do: {:ok, {x, y, z}}
  end

  defp metres(_position, field), do: {:error, {:invalid_field, field}}

  defp max_age(nil), do: {:ok, nil}

  defp max_age(seconds) do
    case number(seconds, :max_age_s) do
      {:ok, seconds} when seconds >= 0.0 -> {:ok, seconds}
      _refused -> {:error, {:invalid_option, :max_age_s}}
    end
  end

  def corrected_position!(broadcast, store, satellite_id, epoch, opts \\ []),
    do: bang(corrected_position(broadcast, store, satellite_id, epoch, opts))

  @doc "Evaluate an SSR-corrected state using exact state and record-selection queries."
  @spec corrected_position_at_epoch_query(Broadcast.t(), t(), String.t(), ExactEpochQuery.t(), keyword()) ::
          {:ok,
           %{
             position_ecef_m: {float(), float(), float()},
             clock_s: float(),
             group_delay_s: float() | nil,
             degraded: :before_coverage | :after_coverage | nil,
             oversized_corrections: [OversizedCorrection.t()]
           }}
          | {:error, term()}
  @option_keys @corrected_position_at_epoch_query_keys
  def corrected_position_at_epoch_query(broadcast, store, satellite_id, epoch, opts \\ [])

  def corrected_position_at_epoch_query(
        %Broadcast{handle: broadcast},
        %__MODULE__{handle: store},
        satellite_id,
        %ExactEpochQuery{handle: epoch},
        opts
      ) do
    selection_epoch =
      case Keyword.get(opts, :selection_epoch_query) do
        %ExactEpochQuery{handle: handle} -> handle
        nil -> epoch
        _ -> nil
      end

    if is_nil(selection_epoch) do
      {:error, :invalid_exact_epoch_query}
    else
      with {:ok, {satellite_antex, model}} <- source_options(opts) do
        fallback? = Keyword.get(opts, :fallback_to_broadcast, false)
        regional = Keyword.get(opts, :regional_providers, [])
        size_policy = correction_size_policy(Keyword.get(opts, :correction_size_policy, :strict))

        case NIF.ssr_corrected_position_at_epoch_query(
               broadcast,
               store,
               satellite_id,
               epoch,
               selection_epoch,
               fallback?,
               regional,
               size_policy,
               satellite_antex,
               model
             ) do
          {:ok, state, oversized, group_delay_s, departure} ->
            {:ok, corrected_state(state, oversized, group_delay_s, departure)}

          {:error, _} = err ->
            err
        end
      end
    end
  rescue
    error in ErlangError -> NifCall.error(error, __STACKTRACE__, :ssr_corrected_position_at_epoch_query)
  end

  def corrected_position_at_epoch_query(_broadcast, _store, _satellite_id, _epoch, _opts),
    do: {:error, :invalid_exact_epoch_query}

  @doc "Read a selected SSR state with independent exact state and selection queries."
  @spec selected_state_at_epoch_queries(
          Broadcast.t(),
          t(),
          String.t(),
          ExactEpochQuery.t(),
          ExactEpochQuery.t(),
          keyword()
        ) :: {:ok, map() | nil} | {:error, term()}
  @option_keys @corrected_position_keys
  def selected_state_at_epoch_queries(broadcast, store, satellite_id, state_query, selection_query, opts \\ []) do
    source_exact_epoch_hook(
      broadcast,
      store,
      satellite_id,
      state_query,
      selection_query,
      "selected_state",
      nil,
      opts
    )
  end

  @doc "Read the SSR transmission-placement clock at exact state and selection queries."
  @spec transmit_clock_at_epoch_queries(
          Broadcast.t(),
          t(),
          String.t(),
          ExactEpochQuery.t(),
          ExactEpochQuery.t(),
          keyword()
        ) :: {:ok, %{clock_s: float(), degraded: atom() | nil} | nil} | {:error, term()}
  @option_keys @corrected_position_keys
  def transmit_clock_at_epoch_queries(broadcast, store, satellite_id, state_query, selection_query, opts \\ []) do
    source_exact_epoch_hook(
      broadcast,
      store,
      satellite_id,
      state_query,
      selection_query,
      "transmit_clock",
      nil,
      opts
    )
  end

  @doc "Evaluate SSR-source clock relativity for a state at its exact query."
  @spec clock_relativity_for_state_at_epoch_query(
          Broadcast.t(),
          t(),
          String.t(),
          ExactEpochQuery.t(),
          {number(), number(), number()},
          keyword()
        ) :: :not_applicable | :unavailable | {:term, float()} | {:error, term()}
  @option_keys @corrected_position_keys
  def clock_relativity_for_state_at_epoch_query(
        broadcast,
        store,
        satellite_id,
        %ExactEpochQuery{} = state_query,
        position_ecef_m,
        opts \\ []
      ) do
    source_exact_epoch_hook(
      broadcast,
      store,
      satellite_id,
      state_query,
      state_query,
      "clock_relativity",
      position_ecef_m,
      opts
    )
  end

  @doc "Read SSR-source position variance at independent exact state and selection queries."
  @spec ephemeris_variance_at_epoch_queries(
          Broadcast.t(),
          t(),
          String.t(),
          ExactEpochQuery.t(),
          ExactEpochQuery.t(),
          keyword()
        ) :: float() | nil | {:error, term()}
  @option_keys @corrected_position_keys
  def ephemeris_variance_at_epoch_queries(broadcast, store, satellite_id, state_query, selection_query, opts \\ []) do
    source_exact_epoch_hook(
      broadcast,
      store,
      satellite_id,
      state_query,
      selection_query,
      "ephemeris_variance",
      nil,
      opts
    )
  end

  @doc "Return the time scale in which this SSR-corrected ephemeris source is queried (`\"GPST\"`)."
  @spec query_time_scale(Broadcast.t(), t(), keyword()) :: String.t() | nil | {:error, term()}
  @option_keys @corrected_position_keys
  def query_time_scale(%Broadcast{handle: broadcast}, %__MODULE__{handle: store}, opts \\ []) when is_list(opts) do
    with {:ok, {satellite_antex, model}} <- source_options(opts) do
      NIF.ssr_query_time_scale(
        broadcast,
        store,
        Keyword.get(opts, :fallback_to_broadcast, false),
        Keyword.get(opts, :regional_providers, []),
        correction_size_policy(Keyword.get(opts, :correction_size_policy, :strict)),
        satellite_antex,
        model
      )
    end
  rescue
    error in ErlangError -> NifCall.error(error, __STACKTRACE__, :ssr_query_time_scale)
  end

  @doc """
  Evaluate SSR-corrected ECEF position in metres and optional clock offset in
  seconds at `t_j2000_s` for the record selected at `selection_j2000_s`.
  """
  @spec try_position_optional_clock_selected_at_j2000_s(
          Broadcast.t(),
          t(),
          String.t(),
          number(),
          number(),
          keyword()
        ) :: {:ok, EphemerisSource.optional_clock_state() | nil} | {:error, term()}
  def try_position_optional_clock_selected_at_j2000_s(
        %Broadcast{} = broadcast,
        %__MODULE__{} = store,
        satellite_id,
        t_j2000_s,
        selection_j2000_s,
        opts \\ []
      )
      when is_binary(satellite_id) and is_number(t_j2000_s) and is_number(selection_j2000_s) and is_list(opts) do
    broadcast
    |> CorrectedEphemeris.new(store, opts)
    |> CorrectedEphemeris.try_position_optional_clock_selected_at_j2000_s(
      satellite_id,
      t_j2000_s,
      selection_j2000_s
    )
  end

  @doc """
  Evaluate SSR-corrected ECEF velocity in metres per second at an exact
  transmission epoch query for the record selected at `selection_j2000_s`.
  """
  @spec velocity_selected_at_epoch_query(
          Broadcast.t(),
          t(),
          String.t(),
          ExactEpochQuery.t(),
          number(),
          keyword()
        ) :: {:ok, {float(), float(), float()}} | {:error, term()}
  @option_keys @corrected_position_keys
  def velocity_selected_at_epoch_query(broadcast, store, satellite_id, epoch_query, selection_j2000_s, opts \\ [])

  def velocity_selected_at_epoch_query(
        %Broadcast{handle: broadcast},
        %__MODULE__{handle: store},
        satellite_id,
        %ExactEpochQuery{handle: epoch},
        selection_j2000_s,
        opts
      )
      when is_binary(satellite_id) and is_number(selection_j2000_s) and is_list(opts) do
    with {:ok, {satellite_antex, model}} <- source_options(opts) do
      NIF.ssr_velocity_selected_at_epoch_query(
        broadcast,
        store,
        satellite_id,
        epoch,
        selection_j2000_s / 1.0,
        Keyword.get(opts, :fallback_to_broadcast, false),
        Keyword.get(opts, :regional_providers, []),
        correction_size_policy(Keyword.get(opts, :correction_size_policy, :strict)),
        satellite_antex,
        model
      )
    end
  rescue
    error in ErlangError -> NifCall.error(error, __STACKTRACE__, :ssr_velocity_selected_at_epoch_query)
  end

  def velocity_selected_at_epoch_query(_broadcast, _store, _satellite_id, _epoch, _selection_j2000_s, _opts),
    do: {:error, :invalid_exact_epoch_query}

  defp source_exact_epoch_hook(
         %Broadcast{handle: broadcast},
         %__MODULE__{handle: store},
         satellite_id,
         %ExactEpochQuery{handle: state_epoch},
         %ExactEpochQuery{handle: selection_epoch},
         hook,
         position_ecef_m,
         opts
       ) do
    with {:ok, {satellite_antex, model}} <- source_options(opts) do
      case NIF.ssr_source_exact_epoch_hook(
             broadcast,
             store,
             satellite_id,
             state_epoch,
             selection_epoch,
             Keyword.get(opts, :fallback_to_broadcast, false),
             Keyword.get(opts, :regional_providers, []),
             correction_size_policy(Keyword.get(opts, :correction_size_policy, :strict)),
             hook,
             position_ecef_m,
             satellite_antex,
             model
           ) do
        {:error, {:correction_exceeds_limit, details}} ->
          {:error, {:correction_exceeds_limit, correction_size_struct(details)}}

        result ->
          decode_source_hook(result)
      end
    end
  rescue
    error in ErlangError -> NifCall.error(error, __STACKTRACE__, :ssr_source_exact_epoch_hook)
  end

  defp source_exact_epoch_hook(_broadcast, _store, _satellite_id, _state, _selection, _hook, _position, _opts),
    do: {:error, :invalid_exact_epoch_query}

  defp decode_source_hook({:ok, nil}), do: {:ok, nil}

  defp decode_source_hook({:ok, {position_x, position_y, position_z, clock_s, group_delay_s, degraded}}) do
    {:ok,
     %{
       position_ecef_m: {position_x, position_y, position_z},
       clock_s: clock_s,
       group_delay_s: group_delay_s,
       degraded: degraded
     }}
  end

  defp decode_source_hook({:ok, {clock_s, degraded}}), do: {:ok, %{clock_s: clock_s, degraded: degraded}}

  defp decode_source_hook({:error, _} = error), do: error
  defp decode_source_hook(value) when is_number(value) or is_nil(value), do: value
  defp decode_source_hook(value), do: value

  @doc "Sample SSR states at explicit exact state and selection queries."
  @spec sample_at_epoch_queries(
          Broadcast.t(),
          t(),
          [String.t()],
          [ExactEpochQuery.t() | {ExactEpochQuery.t(), ExactEpochQuery.t()}],
          keyword()
        ) ::
          {:ok, [map()]} | {:error, term()}
  @option_keys @corrected_position_at_epoch_query_keys
  def sample_at_epoch_queries(broadcast, store, satellites, queries, opts \\ [])

  def sample_at_epoch_queries(%Broadcast{} = broadcast, %__MODULE__{} = store, satellites, queries, opts)
      when is_list(satellites) and is_list(queries) do
    with {:ok, query_pairs} <- exact_query_pairs(queries) do
      Enum.reduce_while(satellites, {:ok, []}, fn satellite_id, {:ok, rows} ->
        Enum.reduce_while(query_pairs, {:ok, rows}, fn {state_query, selection_query}, {:ok, acc} ->
          query_opts = Keyword.put(opts, :selection_epoch_query, selection_query)

          case corrected_position_at_epoch_query(
                 broadcast,
                 store,
                 satellite_id,
                 state_query,
                 query_opts
               ) do
            {:ok, result} ->
              row =
                Map.merge(result, %{
                  satellite_id: satellite_id,
                  state_epoch_query: state_query,
                  selection_epoch_query: selection_query
                })

              {:cont, {:ok, [row | acc]}}

            {:error, _} = error ->
              {:halt, error}
          end
        end)
        |> case do
          {:ok, next_rows} -> {:cont, {:ok, next_rows}}
          {:error, _} = error -> {:halt, error}
        end
      end)
      |> case do
        {:ok, rows} -> {:ok, Enum.reverse(rows)}
        {:error, _} = error -> error
      end
    end
  end

  def sample_at_epoch_queries(_broadcast, _store, _satellites, _queries, _opts),
    do: {:error, :invalid_exact_epoch_query}

  defp exact_query_pairs(queries) do
    Enum.reduce_while(queries, {:ok, []}, fn
      %ExactEpochQuery{} = query, {:ok, acc} ->
        {:cont, {:ok, [{query, query} | acc]}}

      {%ExactEpochQuery{} = state_query, %ExactEpochQuery{} = selection_query}, {:ok, acc} ->
        {:cont, {:ok, [{state_query, selection_query} | acc]}}

      _other, _acc ->
        {:halt, {:error, :invalid_exact_epoch_query}}
    end)
    |> case do
      {:ok, pairs} -> {:ok, Enum.reverse(pairs)}
      {:error, _} = error -> error
    end
  end

  defp orbit_struct(fields), do: struct!(OrbitCorrection, Map.update!(fields, :solution, &solution_struct/1))
  defp clock_struct(fields), do: struct!(ClockCorrection, Map.update!(fields, :solution, &solution_struct/1))
  defp correction_size_struct(fields), do: struct!(CorrectionSize, fields)

  defp oversized_correction_struct(fields) do
    fields
    |> Map.update!(:solution, &solution_struct/1)
    |> Map.update!(:size, &struct!(CorrectionSize, &1))
    |> then(&struct!(OversizedCorrection, &1))
  end

  defp solution_struct(fields), do: struct!(Solution, Map.update!(fields, :source, &string_atom/1))

  defp source_options(opts) do
    attitude =
      case Keyword.get(opts, :satellite_attitude, :unavailable) do
        :unavailable -> "unavailable"
        :nominal_sun_fixed -> "nominal_sun_fixed"
        _ -> nil
      end

    validity = Keyword.get(opts, :validity, CoreDefaults.get(:time_tables, :validity))
    providers = provider_ids(Keyword.get(opts, :regional_providers, []))

    case {Keyword.get(opts, :satellite_antex), attitude} do
      _any when validity not in [:strict, :permissive] ->
        {:error, {:invalid_option, :validity}}

      _any when not is_list(providers) ->
        {:error, {:invalid_option, :regional_providers}}

      {nil, attitude} when is_binary(attitude) ->
        {:ok, {nil, {attitude, Atom.to_string(validity)}}}

      {%Antex{handle: handle}, attitude} when is_reference(handle) and is_binary(attitude) ->
        {:ok, {handle, {attitude, Atom.to_string(validity)}}}

      _ ->
        {:error, :invalid_ssr_satellite_configuration}
    end
  end

  defp provider_ids(ids) do
    if is_list(ids) and Enum.all?(ids, &match?({:ok, _}, Numbers.integer(&1, :u16))), do: ids
  end

  defp reference_point_policy(:antenna_phase_center), do: "antenna_phase_center"
  defp reference_point_policy(:center_of_mass), do: "center_of_mass"
  defp reference_point_policy(_), do: "invalid"

  defp correction_size_policy(:strict), do: "strict"
  defp correction_size_policy(:lenient), do: "lenient"
  defp correction_size_policy(_), do: "invalid"

  defp epoch_seconds(value) when is_number(value), do: {:ok, value / 1.0}
  defp epoch_seconds(value), do: Time.epoch_to_j2000_seconds_fractional(value)

  defp time_scale(:gpst), do: "GPST"
  defp time_scale(:gst), do: "GST"
  defp time_scale(:bdt), do: "BDT"
  defp time_scale(:utc), do: "UTC"
  defp time_scale(scale) when is_binary(scale), do: String.upcase(scale)

  defp string_atom("rtcm_ssr"), do: :rtcm_ssr
  defp string_atom("galileo_has"), do: :galileo_has
  defp string_atom("igs_ssr"), do: :igs_ssr
  defp string_atom("valid"), do: :valid
  defp string_atom("gap"), do: :gap
  defp string_atom(other), do: other

  defp bang({:ok, value}), do: value
  defp bang({:error, reason}), do: raise(ArgumentError, inspect(reason))
end

defmodule Sidereon.GNSS.SatelliteEvents do
  @moduledoc """
  Satellite maneuver, clock-jump, and outage detection across SP3 and broadcast
  products, event-free fit arcs, and post-event broadcast seeding
  (`sidereon::satellite_events`).
  """

  use Sidereon.Validation.OptionKeys

  alias Sidereon.CoreDefaults
  alias Sidereon.GNSS.Broadcast
  alias Sidereon.GNSS.Broadcast.Issue
  alias Sidereon.GNSS.OrbitResidualTolerance
  alias Sidereon.GNSS.SatelliteEvents
  alias Sidereon.GNSS.SP3
  alias Sidereon.NIF
  alias Sidereon.NifCall
  alias Sidereon.OrbitDetermination
  alias Sidereon.OrbitDetermination.OrbitFitOptions
  alias Sidereon.Validation.Numbers
  alias Sidereon.Validation.OptionKeys

  @sp3_clock_events_keys [:satellites, :threshold_sigmas, :min_step_s, :min_differences, :gap_factor]
  @broadcast_events_keys [:satellites, :orbit_step_bound_m, :clock_step_bound_s, :max_extrapolation_s]

  @type maybe_non_finite :: number() | :infinity | :neg_infinity | :nan
  @type satellite_id :: String.t() | {atom() | String.t(), pos_integer()}
  @type system_id :: atom() | String.t()
  @typedoc "The satellites of a search. An empty list is refused; `:all` takes every one."
  @type satellite_selection :: :all | {:system, system_id()} | {:satellites, [satellite_id()]}
  @type event_kind :: :maneuver | :clock_jump | :outage
  @type fit_target :: :orbit | :clock | :orbit_and_clock
  @type untested_reason ::
          :too_few_samples
          | :gap_too_long
          | :fit_failed
          | :clock_gap
          | :broadcast_extrapolation
          | :isolated_data_set
          | :run_end
          | :tolerance_above_maximum
          | :no_orbit_limits
  @type event_size ::
          {:position_m, float()}
          | {:along_track_delta_v_m_s, float()}
          | {:clock_s, float()}
  @type event_evidence ::
          {:sp3_maneuver_flag, %{records: non_neg_integer()}}
          | {:sp3_clock_event_flag, %{records: non_neg_integer()}}
          | {:product_disagreement, %{separation_m: maybe_non_finite(), bound_m: maybe_non_finite()}}
          | {:hold_out_residual, %{residual_m: maybe_non_finite(), tolerance_m: maybe_non_finite()}}
          | {:arc_fit_residual,
             %{rms_3d_m: maybe_non_finite(), bound_m: maybe_non_finite(), samples: non_neg_integer()}}
          | {:broadcast_health, %{health: non_neg_integer(), records: non_neg_integer()}}
          | {:broadcast_upload, %{toe_offset_s: maybe_non_finite()}}
          | {:broadcast_orbit_step,
             %{
               separation_m: maybe_non_finite(),
               bound_m: maybe_non_finite(),
               semi_major_axis_step_m: maybe_non_finite(),
               along_track_delta_v_m_s: maybe_non_finite()
             }}
          | {:broadcast_clock_step, %{step_s: maybe_non_finite(), bound_s: maybe_non_finite()}}
          | {:clock_series_step,
             %{
               step_s: maybe_non_finite(),
               noise_s: maybe_non_finite(),
               threshold_sigmas: maybe_non_finite()
             }}

  defmodule SatelliteEventError do
    @moduledoc """
    Typed error returned by `Sidereon.GNSS.SatelliteEvents` functions.

    With kind `:gap_fit_options`, `detail.source` is the refusal of the orbit fit
    as `%{kind: kind, detail: map, message: message}`. Its kind is
    `:invalid_option`, `:ut1_validity_mismatch`, `:propagation`,
    `:least_squares`, `:did_not_converge` or `:other`.
    """

    defexception [:kind, :detail, :message]

    @type kind ::
            :no_products
            | :empty_series
            | :mixed_time_scales
            | :invalid_option
            | :invalid_sample
            | :continuity
            | :gap_fit_options
            | :event_not_ended
            | :no_post_event_ephemeris
            | :seed_epoch_outside_ephemeris
            | :unsupported_system
            | :seed_state_unavailable
            | :invalid_event
            | :invalid_timeline
            | :numeric_overflow
            | :other
    @type t :: %__MODULE__{kind: kind(), detail: map(), message: String.t()}
  end

  defmodule ClockSample do
    @moduledoc "One sample of a satellite clock series (epoch in J2000 seconds and clock offset in seconds)."

    @enforce_keys [:epoch_j2000_s, :clock_s]
    defstruct [:epoch_j2000_s, :clock_s]

    @type t :: %__MODULE__{
            epoch_j2000_s: SatelliteEvents.maybe_non_finite(),
            clock_s: SatelliteEvents.maybe_non_finite()
          }

    @doc "Construct a clock sample from `epoch_j2000_s` and `clock_s`."
    @spec new(SatelliteEvents.maybe_non_finite(), SatelliteEvents.maybe_non_finite()) :: t()
    def new(epoch_j2000_s, clock_s) do
      %__MODULE__{
        epoch_j2000_s: to_num_or_atom(epoch_j2000_s),
        clock_s: to_num_or_atom(clock_s)
      }
    end

    defp to_num_or_atom(v) when is_number(v), do: v / 1.0
    defp to_num_or_atom(v) when v in [:infinity, :neg_infinity, :nan], do: v
  end

  defmodule GapFitOptions do
    @moduledoc """
    Options controlling the orbit arc-fit test across a data gap.

    `:validity` is the UT1 policy of the gap fit. When the fit needs Earth
    orientation and `:fit` gives no `:propagation_context`, the built-in provider
    takes this policy. A provider given by the caller keeps its own policy, and a
    policy that differs from the request is refused with
    `:ut1_validity_mismatch`: with the default `:permissive`, use
    `PropagationContext.with_body_fixed_frame_provider(context, :tdb, :permissive)`.

    Options in `:fit` that no samples can be fitted with are refused with a
    `SatelliteEventError` of kind `:gap_fit_options`.

    A field left at `nil` takes the default of `sidereon-core`:
    `side_s` `21_600.0`, `min_side_samples` `9`, `max_gap_s` `172_800.0`,
    `bound_m` `500.0`.
    """

    alias Sidereon.NIF

    defstruct side_s: nil,
              min_side_samples: nil,
              max_gap_s: nil,
              bound_m: nil,
              fit: nil,
              validity: :permissive

    @type t :: %__MODULE__{
            side_s: SatelliteEvents.maybe_non_finite() | nil,
            min_side_samples: non_neg_integer() | nil,
            max_gap_s: SatelliteEvents.maybe_non_finite() | nil,
            bound_m: SatelliteEvents.maybe_non_finite() | nil,
            fit: OrbitFitOptions.t() | keyword() | nil,
            validity: :strict | :permissive
          }

    @doc "Return the core default `GapFitOptions`."
    @spec default() :: t()
    def default do
      raw = NIF.satellite_events_gap_fit_options_default()

      %__MODULE__{
        side_s: raw.side_s,
        min_side_samples: raw.min_side_samples,
        max_gap_s: raw.max_gap_s,
        bound_m: raw.bound_m,
        fit: nil,
        validity: raw.validity
      }
    end
  end

  defmodule Sp3OrbitEventOptions do
    @moduledoc """
    Options controlling `Sidereon.GNSS.SatelliteEvents.sp3_orbit_events/2`.

    `nil` in `:product_disagreement_bound_m` or `:gap_fit` leaves that test out, in the
    struct and in a keyword list.

    The hold-out residual is judged by `:orbit_residual_tolerance`, which follows the
    orbit of the satellite: `:default`, or a keyword list or map as in
    `Sidereon.GNSS.SP3.check_continuity/2`. A stated `:hold_out_tolerance_m` is used as a
    flat tolerance in meters instead; both together are refused. `nil` in
    `:orbit_residual_tolerance` without a flat tolerance leaves the check out, and so does
    `hold_out_tolerance_m: nil` alone in a keyword list. A flat tolerance does not know the interpolation error, which grows with the spacing and the
    eccentricity. At 900 s it is up to 20 m for Galileo E14 and E18: a tolerance below
    that reports events they did not have.
    """

    alias Sidereon.GNSS.SatelliteEvents.GapFitOptions
    alias Sidereon.NIF

    defstruct satellites: :all,
              product_disagreement_bound_m: 10.0,
              hold_out_tolerance_m: nil,
              orbit_residual_tolerance: :default,
              gap_fit: %GapFitOptions{}

    @type t :: %__MODULE__{
            satellites: SatelliteEvents.satellite_selection(),
            product_disagreement_bound_m: SatelliteEvents.maybe_non_finite() | nil,
            hold_out_tolerance_m: SatelliteEvents.maybe_non_finite() | nil,
            orbit_residual_tolerance: :default | keyword() | map() | nil,
            gap_fit: GapFitOptions.t() | keyword() | nil
          }

    @doc "Return the core default `Sp3OrbitEventOptions`."
    @spec default() :: t()
    def default do
      raw = NIF.satellite_events_sp3_orbit_options_default()

      gap_fit =
        case raw.gap_fit do
          nil ->
            nil

          gf ->
            %GapFitOptions{
              side_s: gf.side_s,
              min_side_samples: gf.min_side_samples,
              max_gap_s: gf.max_gap_s,
              bound_m: gf.bound_m,
              fit: nil,
              validity: gf.validity
            }
        end

      %__MODULE__{
        satellites: :all,
        product_disagreement_bound_m: raw.product_disagreement_bound_m,
        hold_out_tolerance_m: raw.hold_out_tolerance_m,
        gap_fit: gap_fit
      }
    end
  end

  defmodule ClockJumpOptions do
    @moduledoc """
    Options controlling `clock_series_jumps/3` and `sp3_clock_events/2`.

    A field left at `nil` takes the default of `sidereon-core`:
    `threshold_sigmas` `5.0`, `min_step_s` `1.0e-12`, `min_differences` `10`,
    `gap_factor` `1.5`.
    """

    alias Sidereon.NIF

    defstruct satellites: :all,
              threshold_sigmas: nil,
              min_step_s: nil,
              min_differences: nil,
              gap_factor: nil

    @type t :: %__MODULE__{
            satellites: SatelliteEvents.satellite_selection(),
            threshold_sigmas: SatelliteEvents.maybe_non_finite() | nil,
            min_step_s: SatelliteEvents.maybe_non_finite() | nil,
            min_differences: non_neg_integer() | nil,
            gap_factor: SatelliteEvents.maybe_non_finite() | nil
          }

    @doc "Return the core default `ClockJumpOptions`."
    @spec default() :: t()
    def default do
      raw = NIF.satellite_events_clock_jump_options_default()

      %__MODULE__{
        satellites: :all,
        threshold_sigmas: raw.threshold_sigmas,
        min_step_s: raw.min_step_s,
        min_differences: raw.min_differences,
        gap_factor: raw.gap_factor
      }
    end
  end

  defmodule BroadcastEventOptions do
    @moduledoc """
    Options controlling `broadcast_events/2` and `post_event_broadcast_seed/4`.

    A field left at `nil` takes the default of `sidereon-core`:
    `orbit_step_bound_m` `300.0`, `clock_step_bound_s` `1.0e-6`,
    `max_extrapolation_s` `3600.0`.
    """

    alias Sidereon.NIF

    defstruct satellites: :all,
              orbit_step_bound_m: nil,
              clock_step_bound_s: nil,
              max_extrapolation_s: nil

    @type t :: %__MODULE__{
            satellites: SatelliteEvents.satellite_selection(),
            orbit_step_bound_m: SatelliteEvents.maybe_non_finite() | nil,
            clock_step_bound_s: SatelliteEvents.maybe_non_finite() | nil,
            max_extrapolation_s: SatelliteEvents.maybe_non_finite() | nil
          }

    @doc "Return the core default `BroadcastEventOptions`."
    @spec default() :: t()
    def default do
      raw = NIF.satellite_events_broadcast_options_default()

      %__MODULE__{
        satellites: :all,
        orbit_step_bound_m: raw.orbit_step_bound_m,
        clock_step_bound_s: raw.clock_step_bound_s,
        max_extrapolation_s: raw.max_extrapolation_s
      }
    end
  end

  defmodule SatelliteEvent do
    @moduledoc """
    One detected event for one satellite.

    `start_j2000_s` is the last epoch known to precede the event and
    `end_j2000_s` is the first epoch known to follow it, or `nil` when the data
    ends before the event has ended.
    """

    alias Sidereon.NIF

    @enforce_keys [:satellite, :kind, :start_j2000_s]
    defstruct [:satellite, :kind, :start_j2000_s, :end_j2000_s, evidence: []]

    @type t :: %__MODULE__{
            satellite: String.t(),
            kind: SatelliteEvents.event_kind(),
            start_j2000_s: SatelliteEvents.maybe_non_finite(),
            end_j2000_s: SatelliteEvents.maybe_non_finite() | nil,
            evidence: [SatelliteEvents.event_evidence()]
          }

    @doc """
    Return the size of the event from its strongest evidence, or `nil` when its
    evidence carries no magnitude (a flag or health word alone).
    """
    @spec size(t()) :: SatelliteEvents.event_size() | nil
    def size(%__MODULE__{} = event) do
      NIF.satellite_events_event_size(SatelliteEvents.encode_event(event))
    end
  end

  defmodule UntestedInterval do
    @moduledoc "A span a detector could not examine."

    @enforce_keys [:start_j2000_s, :end_j2000_s, :reason]
    defstruct [:start_j2000_s, :end_j2000_s, :reason]

    @type t :: %__MODULE__{
            start_j2000_s: SatelliteEvents.maybe_non_finite(),
            end_j2000_s: SatelliteEvents.maybe_non_finite(),
            reason: SatelliteEvents.untested_reason()
          }
  end

  defmodule EventFreeArc do
    @moduledoc "A maximal span of one satellite's data with no event inside it."

    @enforce_keys [:satellite, :start_j2000_s, :end_j2000_s]
    defstruct [:satellite, :start_j2000_s, :end_j2000_s]

    @type t :: %__MODULE__{
            satellite: String.t(),
            start_j2000_s: float(),
            end_j2000_s: float()
          }

    @doc "Length of the arc (`end_j2000_s - start_j2000_s`) in seconds."
    @spec duration_s(t()) :: float()
    def duration_s(%__MODULE__{start_j2000_s: s, end_j2000_s: e}), do: e - s
  end

  defmodule SatelliteTimeline do
    @moduledoc "Events and untested spans of one satellite over the data examined for it."

    alias Sidereon.GNSS.SatelliteEvents.EventFreeArc
    alias Sidereon.GNSS.SatelliteEvents.SatelliteEvent
    alias Sidereon.GNSS.SatelliteEvents.UntestedInterval
    alias Sidereon.NIF

    @enforce_keys [:satellite, :first_j2000_s, :last_j2000_s]
    defstruct [:satellite, :first_j2000_s, :last_j2000_s, events: [], untested: []]

    @type t :: %__MODULE__{
            satellite: String.t(),
            first_j2000_s: SatelliteEvents.maybe_non_finite(),
            last_j2000_s: SatelliteEvents.maybe_non_finite(),
            events: [SatelliteEvent.t()],
            untested: [UntestedInterval.t()]
          }

    @doc "Return all events of `kind` on `timeline`, in order."
    @spec events_of(t(), SatelliteEvents.event_kind()) :: [SatelliteEvent.t()]
    def events_of(%__MODULE__{events: events}, kind) when kind in [:maneuver, :clock_jump, :outage] do
      Enum.filter(events, &(&1.kind == kind))
    end

    @doc """
    Length of event-free data after the event at `index` in `timeline.events`,
    in seconds, or `nil` when `index` is out of bounds, the event has no end,
    or timeline/event bounds are invalid.
    """
    @spec clean_history_after_s(t(), non_neg_integer()) :: float() | nil
    def clean_history_after_s(%__MODULE__{} = timeline, index) when is_integer(index) and index >= 0 do
      NIF.satellite_events_timeline_clean_history_after_s(SatelliteEvents.encode_timeline(timeline), index)
    end

    @doc "Return the maximal event-free arcs for `target` (`:orbit`, `:clock`, or `:orbit_and_clock`)."
    @spec event_free_arcs(t(), SatelliteEvents.fit_target()) :: [EventFreeArc.t()]
    def event_free_arcs(%__MODULE__{} = timeline, target) when target in [:orbit, :clock, :orbit_and_clock] do
      timeline
      |> SatelliteEvents.encode_timeline()
      |> NIF.satellite_events_timeline_event_free_arcs(target)
      |> Enum.map(&struct!(EventFreeArc, &1))
    end
  end

  defmodule SatelliteEventReport do
    @moduledoc "Per-satellite timelines over a series of products in one time scale."

    alias Sidereon.GNSS.SatelliteEvents.EventFreeArc
    alias Sidereon.GNSS.SatelliteEvents.SatelliteEvent
    alias Sidereon.GNSS.SatelliteEvents.SatelliteEventError
    alias Sidereon.GNSS.SatelliteEvents.SatelliteTimeline
    alias Sidereon.NIF

    @enforce_keys [:time_scale]
    defstruct [:time_scale, satellites: %{}]

    @type t :: %__MODULE__{
            time_scale: String.t(),
            satellites: %{String.t() => SatelliteTimeline.t()}
          }

    @doc "Return the timeline of `satellite_id`, or `nil` when absent."
    @spec timeline(t(), SatelliteEvents.satellite_id()) :: SatelliteTimeline.t() | nil
    def timeline(%__MODULE__{satellites: satellites}, satellite_id) do
      Map.get(satellites, SatelliteEvents.normalize_satellite_id(satellite_id))
    end

    @doc "Return every event across all satellites, ordered by canonical satellite ID and start epoch."
    @spec events(t()) :: [SatelliteEvent.t()]
    def events(%__MODULE__{satellites: satellites}) do
      satellites
      |> Enum.sort_by(fn {sat_id, _tl} -> SatelliteEvents.satellite_sort_key(sat_id) end)
      |> Enum.flat_map(fn {_sat_id, tl} -> tl.events end)
    end

    @doc "Return the maximal event-free arcs of every satellite for `target`."
    @spec event_free_arcs(t(), SatelliteEvents.fit_target()) :: [EventFreeArc.t()]
    def event_free_arcs(%__MODULE__{} = report, target) when target in [:orbit, :clock, :orbit_and_clock] do
      report
      |> SatelliteEvents.encode_report()
      |> NIF.satellite_events_report_event_free_arcs(target)
      |> Enum.map(&struct!(EventFreeArc, &1))
    end

    @doc "Combine two reports in the same time scale, validating timelines and joining overlapping events."
    @spec combine(t(), t()) :: {:ok, t()} | {:error, SatelliteEventError.t() | term()}
    def combine(%__MODULE__{} = first, %__MODULE__{} = other) do
      case NIF.satellite_events_report_combine(
             SatelliteEvents.encode_report(first),
             SatelliteEvents.encode_report(other)
           ) do
        {:ok, raw} -> {:ok, SatelliteEvents.decode_report(raw)}
        {:error, %{} = raw} -> {:error, struct!(SatelliteEventError, raw)}
        {:error, _} = err -> err
      end
    end
  end

  defmodule PostEventSeed do
    @moduledoc """
    Orbit and clock seed of a satellite after an event, formed from the first
    clean healthy broadcast data set transmitted after the event.
    """

    alias Sidereon.NIF

    @enforce_keys [
      :satellite,
      :epoch_j2000_s,
      :position_ecef_m,
      :velocity_ecef_m_s,
      :clock_s,
      :clock_drift_s_s,
      :toe_j2000_s,
      :transmitted_j2000_s,
      :post_event_j2000_s,
      :broadcast_history_s
    ]
    defstruct [
      :satellite,
      :epoch_j2000_s,
      :position_ecef_m,
      :velocity_ecef_m_s,
      :clock_s,
      :clock_drift_s_s,
      :toe_j2000_s,
      :transmitted_j2000_s,
      :post_event_j2000_s,
      :issue_of_data,
      :sv_accuracy_m,
      :broadcast_history_s
    ]

    @type t :: %__MODULE__{
            satellite: String.t(),
            epoch_j2000_s: float(),
            position_ecef_m: {float(), float(), float()},
            velocity_ecef_m_s: {float(), float(), float()},
            clock_s: float(),
            clock_drift_s_s: float(),
            toe_j2000_s: float(),
            transmitted_j2000_s: float(),
            post_event_j2000_s: float(),
            issue_of_data: Issue.t() | nil,
            sv_accuracy_m: float() | nil,
            broadcast_history_s: float()
          }

    @doc "Post-event history available at `epoch_j2000_s`, in seconds (`max(epoch - post_event_j2000_s, 0.0)`)."
    @spec history_s_at(t(), SatelliteEvents.maybe_non_finite()) :: SatelliteEvents.maybe_non_finite()
    def history_s_at(%__MODULE__{post_event_j2000_s: post}, epoch_j2000_s) do
      NIF.satellite_events_seed_history_s_at(
        SatelliteEvents.encode_maybe_non_finite(post),
        SatelliteEvents.encode_maybe_non_finite(epoch_j2000_s)
      )
    end
  end

  # ── Detectors & recovery ────────────────────────────────────────────────────

  @doc """
  Detect orbit maneuvers and discontinuities across a series of parsed `Sidereon.GNSS.SP3` products.

  Gap-fit options that no samples can be fitted with, such as space weather
  without drag, return a `SatelliteEventError` of kind `:gap_fit_options` whose
  `detail.source` is the refusal of the orbit fit, with or without a gap in the
  series. Fixed space weather that is negative is refused the same way when the
  fit of a gap reads it. A fit that fails on the samples of one gap leaves that
  gap untested with reason `:fit_failed`.
  """
  @spec sp3_orbit_events([SP3.t()], Sp3OrbitEventOptions.t() | keyword()) ::
          {:ok, SatelliteEventReport.t()} | {:error, SatelliteEventError.t() | term()}
  def sp3_orbit_events(products, opts \\ Sp3OrbitEventOptions.default()) when is_list(products) do
    with {:ok, handles} <- sp3_handles(products),
         {:ok, encoded_opts} <- encode_sp3_orbit_options(opts) do
      case NIF.satellite_events_sp3_orbit_events(handles, encoded_opts) do
        {:ok, raw} -> {:ok, decode_report(raw)}
        {:error, %{} = raw} -> {:error, struct!(SatelliteEventError, raw)}
        {:error, _} = err -> err
      end
    end
  rescue
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, :satellite_events_sp3_orbit_events)
  end

  @doc "Detect clock events and jumps across a series of parsed `Sidereon.GNSS.SP3` products."
  @spec sp3_clock_events([SP3.t()], ClockJumpOptions.t() | keyword()) ::
          {:ok, SatelliteEventReport.t()} | {:error, SatelliteEventError.t() | term()}
  @option_keys {@sp3_clock_events_keys, other: true, error: :option_error}
  def sp3_clock_events(products, opts \\ ClockJumpOptions.default()) when is_list(products) do
    with {:ok, handles} <- sp3_handles(products) do
      encoded_opts = encode_clock_jump_options(opts)

      case NIF.satellite_events_sp3_clock_events(handles, encoded_opts) do
        {:ok, raw} -> {:ok, decode_report(raw)}
        {:error, %{} = raw} -> {:error, struct!(SatelliteEventError, raw)}
        {:error, _} = err -> err
      end
    end
  rescue
    e in SatelliteEventError -> {:error, e}
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, :satellite_events_sp3_clock_events)
  end

  @doc "Detect phase jumps in one satellite's clock sample series."
  @spec clock_series_jumps(
          satellite_id(),
          [ClockSample.t() | map() | {maybe_non_finite(), maybe_non_finite()}],
          ClockJumpOptions.t() | keyword()
        ) ::
          {:ok, SatelliteTimeline.t()} | {:error, SatelliteEventError.t() | term()}
  @option_keys {@sp3_clock_events_keys, other: true, error: :option_error}
  def clock_series_jumps(satellite_id, samples, opts \\ ClockJumpOptions.default()) when is_list(samples) do
    sat = normalize_satellite_id(satellite_id)
    encoded_samples = Enum.map(samples, &encode_clock_sample/1)
    encoded_opts = encode_clock_jump_options(opts)

    case NIF.satellite_events_clock_series_jumps(sat, encoded_samples, encoded_opts) do
      {:ok, raw} -> {:ok, decode_timeline(raw)}
      {:error, %{} = raw} -> {:error, struct!(SatelliteEventError, raw)}
      {:error, _} = err -> err
    end
  rescue
    e in SatelliteEventError -> {:error, e}
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, :satellite_events_clock_series_jumps)
  end

  @doc "Detect broadcast outages, maneuvers, uploads, and clock steps in a `Sidereon.GNSS.Broadcast` store."
  @spec broadcast_events(Broadcast.t(), BroadcastEventOptions.t() | keyword()) ::
          {:ok, SatelliteEventReport.t()} | {:error, SatelliteEventError.t() | term()}
  @option_keys {@broadcast_events_keys, other: true, error: :option_error}
  def broadcast_events(%Broadcast{handle: handle}, opts \\ BroadcastEventOptions.default()) do
    encoded_opts = encode_broadcast_options(opts)

    case NIF.satellite_events_broadcast_events(handle, encoded_opts) do
      {:ok, raw} -> {:ok, decode_report(raw)}
      {:error, %{} = raw} -> {:error, struct!(SatelliteEventError, raw)}
      {:error, _} = err -> err
    end
  rescue
    e in SatelliteEventError -> {:error, e}
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, :satellite_events_broadcast_events)
  end

  @doc """
  Seed the orbit and clock of a satellite after `event` from the first clean
  healthy broadcast data set transmitted after it.

  `epoch_j2000_s` defaults to `nil`, which evaluates the state at the selected
  data set's `toe`.
  """
  @spec post_event_broadcast_seed(
          Broadcast.t(),
          SatelliteEvent.t(),
          maybe_non_finite() | nil,
          BroadcastEventOptions.t() | keyword()
        ) :: {:ok, PostEventSeed.t()} | {:error, SatelliteEventError.t() | term()}
  @option_keys {@broadcast_events_keys, other: true, error: :option_error}
  def post_event_broadcast_seed(
        %Broadcast{handle: handle},
        %SatelliteEvent{} = event,
        epoch_j2000_s \\ nil,
        opts \\ BroadcastEventOptions.default()
      ) do
    encoded_event = encode_event(event)
    encoded_epoch = if !is_nil(epoch_j2000_s), do: encode_maybe_non_finite(epoch_j2000_s)
    encoded_opts = encode_broadcast_options(opts)

    case NIF.satellite_events_post_event_broadcast_seed(handle, encoded_event, encoded_epoch, encoded_opts) do
      {:ok, raw} -> {:ok, decode_seed(raw)}
      {:error, %{} = raw} -> {:error, struct!(SatelliteEventError, raw)}
      {:error, _} = err -> err
    end
  rescue
    e in SatelliteEventError -> {:error, e}
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, :satellite_events_post_event_broadcast_seed)
  end

  # ── Top-level delegates ─────────────────────────────────────────────────────

  @doc "Combine two `SatelliteEventReport` values in the same time scale."
  @spec combine(SatelliteEventReport.t(), SatelliteEventReport.t()) ::
          {:ok, SatelliteEventReport.t()} | {:error, SatelliteEventError.t() | term()}
  defdelegate combine(first, other), to: SatelliteEventReport

  @doc "Return maximal event-free arcs for `target` from a report or timeline."
  @spec event_free_arcs(SatelliteEventReport.t() | SatelliteTimeline.t(), fit_target()) :: [EventFreeArc.t()]
  def event_free_arcs(%SatelliteEventReport{} = report, target),
    do: SatelliteEventReport.event_free_arcs(report, target)

  def event_free_arcs(%SatelliteTimeline{} = timeline, target), do: SatelliteTimeline.event_free_arcs(timeline, target)

  @doc "Return event-free history in seconds after the event at `index` in `timeline`."
  @spec clean_history_after_s(SatelliteTimeline.t(), non_neg_integer()) :: float() | nil
  defdelegate clean_history_after_s(timeline, index), to: SatelliteTimeline

  @doc "Return one satellite's timeline from `report`, or `nil`."
  @spec timeline(SatelliteEventReport.t(), satellite_id()) :: SatelliteTimeline.t() | nil
  defdelegate timeline(report, satellite_id), to: SatelliteEventReport

  @doc "Return every event in `report`, ordered by satellite and start epoch."
  @spec events(SatelliteEventReport.t()) :: [SatelliteEvent.t()]
  defdelegate events(report), to: SatelliteEventReport

  @doc "Return events of `kind` from `timeline`."
  @spec events_of(SatelliteTimeline.t(), event_kind()) :: [SatelliteEvent.t()]
  defdelegate events_of(timeline, kind), to: SatelliteTimeline

  @doc "Return the size of `event`, or `nil` when its evidence carries no magnitude."
  @spec event_size(SatelliteEvent.t()) :: event_size() | nil
  defdelegate event_size(event), to: SatelliteEvent, as: :size

  # ── Internal codecs ─────────────────────────────────────────────────────────

  @doc false
  def encode_maybe_non_finite(v) when is_number(v), do: v / 1.0
  def encode_maybe_non_finite(v) when v in [:infinity, :neg_infinity, :nan], do: v

  @doc false
  def normalize_satellite_id(id) when is_binary(id), do: id

  def normalize_satellite_id({system, prn}) when is_integer(prn) and prn > 0 do
    letter = system_letter(system)
    letter <> String.pad_leading(Integer.to_string(prn), 2, "0")
  end

  @doc false
  def satellite_sort_key(<<letter::binary-size(1), prn_text::binary>>) do
    sys_rank =
      case letter do
        "G" -> 0
        "R" -> 1
        "E" -> 2
        "C" -> 3
        "J" -> 4
        "I" -> 5
        "S" -> 6
        _ -> 7
      end

    prn =
      case Integer.parse(prn_text) do
        {n, ""} -> n
        _ -> 0
      end

    {sys_rank, prn, letter <> prn_text}
  end

  def satellite_sort_key(other), do: {8, 0, to_string(other)}

  @doc false
  def encode_event(%SatelliteEvent{} = event) do
    %{
      satellite: normalize_satellite_id(event.satellite),
      kind: event.kind,
      start_j2000_s: encode_maybe_non_finite(event.start_j2000_s),
      end_j2000_s: if(!is_nil(event.end_j2000_s), do: encode_maybe_non_finite(event.end_j2000_s)),
      evidence: Enum.map(event.evidence, &encode_evidence/1)
    }
  end

  @doc false
  def encode_timeline(%SatelliteTimeline{} = timeline) do
    %{
      satellite: normalize_satellite_id(timeline.satellite),
      first_j2000_s: encode_maybe_non_finite(timeline.first_j2000_s),
      last_j2000_s: encode_maybe_non_finite(timeline.last_j2000_s),
      events: Enum.map(timeline.events, &encode_event/1),
      untested: Enum.map(timeline.untested, &encode_untested/1)
    }
  end

  @doc false
  def encode_report(%SatelliteEventReport{} = report) do
    %{
      time_scale: to_string(report.time_scale),
      satellites:
        Enum.map(report.satellites, fn {sat_id, tl} ->
          {normalize_satellite_id(sat_id), encode_timeline(tl)}
        end)
    }
  end

  @doc false
  def decode_report(%{time_scale: scale, satellites: entries}) do
    %SatelliteEventReport{
      time_scale: scale,
      satellites: Map.new(entries, fn {sat_id, raw_tl} -> {sat_id, decode_timeline(raw_tl)} end)
    }
  end

  defp decode_timeline(raw) do
    %SatelliteTimeline{
      satellite: raw.satellite,
      first_j2000_s: raw.first_j2000_s,
      last_j2000_s: raw.last_j2000_s,
      events: Enum.map(raw.events, &decode_event/1),
      untested: Enum.map(raw.untested, &struct!(UntestedInterval, &1))
    }
  end

  defp decode_event(raw) do
    %SatelliteEvent{
      satellite: raw.satellite,
      kind: raw.kind,
      start_j2000_s: raw.start_j2000_s,
      end_j2000_s: raw.end_j2000_s,
      evidence: raw.evidence
    }
  end

  defp decode_seed(raw) do
    %PostEventSeed{
      satellite: raw.satellite,
      epoch_j2000_s: raw.epoch_j2000_s,
      position_ecef_m: raw.position_ecef_m,
      velocity_ecef_m_s: raw.velocity_ecef_m_s,
      clock_s: raw.clock_s,
      clock_drift_s_s: raw.clock_drift_s_s,
      toe_j2000_s: raw.toe_j2000_s,
      transmitted_j2000_s: raw.transmitted_j2000_s,
      post_event_j2000_s: raw.post_event_j2000_s,
      issue_of_data: decode_issue(raw.issue_of_data),
      sv_accuracy_m: raw.sv_accuracy_m,
      broadcast_history_s: raw.broadcast_history_s
    }
  end

  defp decode_issue(nil), do: nil

  defp decode_issue(%{issue: issue, message: message}) do
    %Issue{issue: issue, message: decode_nav_message(message)}
  end

  defp decode_nav_message("gps_lnav"), do: :gps_lnav
  defp decode_nav_message("gps_cnav"), do: :gps_cnav
  defp decode_nav_message("gps_cnav2"), do: :gps_cnav2
  defp decode_nav_message("qzss_lnav"), do: :qzss_lnav
  defp decode_nav_message("qzss_cnav"), do: :qzss_cnav
  defp decode_nav_message("qzss_cnav2"), do: :qzss_cnav2
  defp decode_nav_message("galileo_inav"), do: :galileo_inav
  defp decode_nav_message("galileo_fnav"), do: :galileo_fnav
  defp decode_nav_message("galileo_unclassified"), do: :galileo_unclassified
  defp decode_nav_message("beidou_d1"), do: :beidou_d1
  defp decode_nav_message("beidou_d2"), do: :beidou_d2
  defp decode_nav_message("navic_lnav"), do: :navic_lnav

  defp encode_untested(%UntestedInterval{start_j2000_s: s, end_j2000_s: e, reason: r}) do
    %{
      start_j2000_s: encode_maybe_non_finite(s),
      end_j2000_s: encode_maybe_non_finite(e),
      reason: r
    }
  end

  defp encode_evidence({tag, fields}) when is_atom(tag) and is_map(fields) do
    encoded =
      Map.new(fields, fn
        {k, v} when k in [:records, :samples, :health] -> {k, v}
        {k, v} -> {k, encode_maybe_non_finite(v)}
      end)

    {tag, encoded}
  end

  defp encode_clock_sample(%ClockSample{epoch_j2000_s: t, clock_s: c}) do
    %{epoch_j2000_s: encode_maybe_non_finite(t), clock_s: encode_maybe_non_finite(c)}
  end

  defp encode_clock_sample(%{epoch_j2000_s: t, clock_s: c}) do
    %{epoch_j2000_s: encode_maybe_non_finite(t), clock_s: encode_maybe_non_finite(c)}
  end

  defp encode_clock_sample({t, c}) do
    %{epoch_j2000_s: encode_maybe_non_finite(t), clock_s: encode_maybe_non_finite(c)}
  end

  defp encode_selection(:all), do: :all
  defp encode_selection({:system, system}), do: {:system, system_letter(system)}

  defp encode_selection({:satellites, [_ | _] = sats}) do
    {:satellites, Enum.map(sats, &normalize_satellite_id/1)}
  end

  defp encode_selection(_other) do
    {:error, error} = invalid_option_error("satellites", "invalid satellite selection")
    raise error
  end

  defp system_letter(:gps), do: "G"
  defp system_letter(:glonass), do: "R"
  defp system_letter(:galileo), do: "E"
  defp system_letter(:beidou), do: "C"
  defp system_letter(:bds), do: "C"
  defp system_letter(:qzss), do: "J"
  defp system_letter(:navic), do: "I"
  defp system_letter(:irnss), do: "I"
  defp system_letter(:sbas), do: "S"
  defp system_letter(other) when is_atom(other), do: Atom.to_string(other)
  defp system_letter(other) when is_binary(other), do: other

  defp sp3_handles(products) do
    products
    |> Enum.reduce_while({:ok, []}, fn
      %SP3{handle: handle}, {:ok, acc} when is_reference(handle) -> {:cont, {:ok, [handle | acc]}}
      _other, _acc -> {:halt, {:error, :invalid_product}}
    end)
    |> case do
      {:ok, handles} -> {:ok, Enum.reverse(handles)}
      {:error, _} = err -> err
    end
  end

  defp encode_gap_fit(nil), do: {:ok, nil}

  defp encode_gap_fit(opts) when is_list(opts) do
    if Keyword.keyword?(opts) do
      case OptionKeys.only(opts, [:side_s, :min_side_samples, :max_gap_s, :bound_m, :fit, :validity]) do
        {:unknown, unknown} ->
          invalid_option_error("gap_fit.#{unknown}", "unknown gap fit option")

        {:ok, opts} ->
          GapFitOptions.default() |> struct!(opts) |> encode_gap_fit()
      end
    else
      invalid_option_error("gap_fit", "must be a GapFitOptions struct, keyword list, or nil")
    end
  end

  defp encode_gap_fit(%GapFitOptions{} = opts) do
    opts = CoreDefaults.fill(opts, :gap_fit)

    with {:ok, side_s} <- encode_gap_fit_float(opts.side_s, "gap_fit.side_s"),
         {:ok, min_side_samples} <-
           Numbers.integer(opts.min_side_samples, :usize,
             on_error: fn _ -> {"gap_fit.min_side_samples", "must be a non-negative integer"} end
           ),
         {:ok, max_gap_s} <- encode_gap_fit_float(opts.max_gap_s, "gap_fit.max_gap_s"),
         {:ok, bound_m} <- encode_gap_fit_float(opts.bound_m, "gap_fit.bound_m"),
         {:ok, validity} <- encode_gap_fit_validity(opts.validity),
         {:ok, fit} <- encode_gap_fit_fit(opts.fit) do
      {:ok,
       %{
         side_s: side_s,
         min_side_samples: min_side_samples,
         max_gap_s: max_gap_s,
         bound_m: bound_m,
         fit: fit,
         validity: validity
       }}
    else
      {:error, {field, reason}} ->
        invalid_option_error(field, reason)
    end
  end

  defp encode_gap_fit(_other),
    do: invalid_option_error("gap_fit", "must be a GapFitOptions struct, keyword list, or nil")

  defp encode_gap_fit_float(value, field) do
    Numbers.float_or_non_finite_atom(value, on_error: fn _ -> {field, "not a valid number"} end)
  end

  defp encode_opt_gap_fit_float(nil, _field), do: {:ok, nil}
  defp encode_opt_gap_fit_float(value, field), do: encode_gap_fit_float(value, field)

  defp encode_gap_fit_validity(validity) when validity in [:strict, :permissive], do: {:ok, validity}
  defp encode_gap_fit_validity(_other), do: {:error, {"gap_fit.validity", "must be :strict or :permissive"}}

  defp encode_gap_fit_fit(nil), do: {:ok, nil}
  defp encode_gap_fit_fit(fit_opts), do: OrbitDetermination.encode_fit_options_detailed(fit_opts)

  defp encode_selection_checked(:all), do: {:ok, :all}

  defp encode_selection_checked({:system, system}) when is_atom(system), do: {:ok, {:system, system_letter(system)}}

  defp encode_selection_checked({:system, system}) when is_binary(system) do
    if String.valid?(system) do
      {:ok, {:system, system}}
    else
      {:error, {"satellites", "invalid satellite selection"}}
    end
  end

  defp encode_selection_checked({:satellites, [_ | _] = sats}) do
    normalized = Enum.map(sats, &normalize_satellite_id/1)

    if Enum.all?(normalized, &(is_binary(&1) and String.valid?(&1))) do
      {:ok, {:satellites, normalized}}
    else
      {:error, {"satellites", "invalid satellite selection"}}
    end
  rescue
    _ -> {:error, {"satellites", "invalid satellite selection"}}
  end

  defp encode_selection_checked(_other), do: {:error, {"satellites", "invalid satellite selection"}}

  defp option_error({:invalid_option, key} = reason) do
    {:error, error} = invalid_option_error(to_string(key), OptionKeys.message(reason))
    error
  end

  defp invalid_option_error(field, reason) do
    {:error,
     %SatelliteEventError{
       kind: :invalid_option,
       detail: %{field: field, reason: reason},
       message: "invalid satellite event option #{field}: #{reason}"
     }}
  end

  # `nil` leaves the test out.
  @optional_orbit_tests [:product_disagreement_bound_m, :hold_out_tolerance_m, :orbit_residual_tolerance, :gap_fit]

  defp encode_sp3_orbit_options(opts) when is_list(opts) do
    if Keyword.keyword?(opts) do
      case OptionKeys.only(opts, [:satellites | @optional_orbit_tests], @optional_orbit_tests) do
        {:unknown, unknown} ->
          invalid_option_error(Atom.to_string(unknown), "unknown sp3 orbit event option")

        {:ok, opts} ->
          # A stated flat tolerance replaces the other one, and `nil` leaves the check out.
          opts =
            if Keyword.has_key?(opts, :hold_out_tolerance_m),
              do: Keyword.put_new(opts, :orbit_residual_tolerance, nil),
              else: opts

          Sp3OrbitEventOptions.default() |> struct!(opts) |> encode_sp3_orbit_options()
      end
    else
      invalid_option_error("options", "must be an Sp3OrbitEventOptions struct or keyword list")
    end
  end

  defp encode_sp3_orbit_options(%Sp3OrbitEventOptions{} = opts) do
    with {:ok, satellites} <- encode_selection_checked(opts.satellites),
         {:ok, disagreement} <-
           encode_opt_gap_fit_float(opts.product_disagreement_bound_m, "product_disagreement_bound_m"),
         {:ok, hold_out} <- encode_opt_gap_fit_float(opts.hold_out_tolerance_m, "hold_out_tolerance_m"),
         {:ok, orbit} <- orbit_tolerance(opts.orbit_residual_tolerance, hold_out),
         {:ok, gap_fit} <- encode_gap_fit(opts.gap_fit) do
      {:ok,
       %{
         satellites: satellites,
         product_disagreement_bound_m: disagreement,
         hold_out_tolerance_m: hold_out,
         orbit_residual_tolerance: orbit,
         gap_fit: gap_fit
       }}
    else
      {:error, %SatelliteEventError{}} = err -> err
      {:error, {field, reason}} -> invalid_option_error(field, reason)
    end
  end

  defp encode_sp3_orbit_options(_other),
    do: invalid_option_error("options", "must be an Sp3OrbitEventOptions struct or keyword list")

  defp orbit_tolerance(:default, nil), do: {:ok, OrbitResidualTolerance.default()}
  defp orbit_tolerance(stated, _flat) when stated in [:default, nil], do: {:ok, nil}

  defp orbit_tolerance(stated, nil) do
    with {:error, field} <- OrbitResidualTolerance.normalize(stated),
         do: {:error, {"orbit_residual_tolerance", "#{field} is not valid"}}
  end

  defp orbit_tolerance(_stated, _flat),
    do: {:error, {"orbit_residual_tolerance", "not together with hold_out_tolerance_m"}}

  defp encode_clock_jump_options(opts) when is_list(opts) do
    ClockJumpOptions.default() |> struct!(opts) |> encode_clock_jump_options()
  end

  defp encode_clock_jump_options(%ClockJumpOptions{} = opts) do
    opts = CoreDefaults.fill(opts, :clock_jumps)

    %{
      satellites: encode_selection(opts.satellites),
      threshold_sigmas: encode_maybe_non_finite(opts.threshold_sigmas),
      min_step_s: encode_maybe_non_finite(opts.min_step_s),
      min_differences: opts.min_differences,
      gap_factor: encode_maybe_non_finite(opts.gap_factor)
    }
  end

  defp encode_broadcast_options(opts) when is_list(opts) do
    BroadcastEventOptions.default() |> struct!(opts) |> encode_broadcast_options()
  end

  defp encode_broadcast_options(%BroadcastEventOptions{} = opts) do
    opts = CoreDefaults.fill(opts, :broadcast_events)

    %{
      satellites: encode_selection(opts.satellites),
      orbit_step_bound_m: encode_maybe_non_finite(opts.orbit_step_bound_m),
      clock_step_bound_s: encode_maybe_non_finite(opts.clock_step_bound_s),
      max_extrapolation_s: encode_maybe_non_finite(opts.max_extrapolation_s)
    }
  end
end

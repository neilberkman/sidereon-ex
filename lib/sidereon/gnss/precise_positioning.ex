defmodule Sidereon.GNSS.PrecisePositioning do
  @moduledoc """
  Carrier-phase precise-positioning primitives.

  This is the first precise-positioning layer above the code and carrier-phase
  combinations in `Sidereon.GNSS.IonosphereFree` / `Sidereon.GNSS.CarrierPhase`. It
  solves one SP3-backed epoch from dual-frequency ionosphere-free code and phase
  observations:

      P_IF_i = rho_i(x) + b - c * dt_sat_i + T_i
      L_IF_i = rho_i(x) + b - c * dt_sat_i + T_i + N_i

  where `x` is the receiver ECEF position, `b` is the receiver clock in metres,
  `T_i` is the optional a-priori slant tropospheric delay plus any estimated
  residual zenith delay mapped to the line of sight, and `N_i` is one float
  carrier-phase ambiguity per satellite, also in metres. The single-epoch state
  is linearized and iterated over `[x, y, z, b, N_1, N_2, ...]`.

  `solve_float/4` solves one epoch. `solve_float_epochs/3` solves a static
  multi-epoch arc with one receiver position, one receiver clock per epoch, and
  one ambiguity per satellite held constant across the arc. That multi-epoch
  model is the first step where carrier phase can tighten position instead of
  being absorbed entirely by one ambiguity per epoch. Multi-epoch and fixed
  solves can also estimate one residual zenith troposphere delay over the arc
  (`estimate_ztd: true`) after the a-priori Saastamoinen/Niell correction.

  `solve_fixed_epochs/3` starts from the same multi-epoch float model, runs
  LAMBDA/MLAMBDA integer least-squares on an explicit caller-supplied wavelength
  grid, then re-solves position and per-epoch clocks with those ambiguities held
  fixed.

  ## Observation format

  Observations may be maps or tuples:

      %{satellite_id: "G05", code_m: 24_000_000.0, phase_m: 24_012_345.0}
      {"G05", 24_000_000.0, 24_012_345.0}

  `code_m` and `phase_m` should normally be ionosphere-free combinations. Use
  `Sidereon.GNSS.IonosphereFree.iono_free/4` and
  `Sidereon.GNSS.IonosphereFree.iono_free_phase_cycles/4` to form them from raw
  dual-frequency RINEX observations.
  """

  use Sidereon.Validation.OptionKeys

  alias Sidereon.CoreDefaults
  alias Sidereon.GNSS.Antex
  alias Sidereon.GNSS.Core.AntennaTerms
  alias Sidereon.GNSS.Core.Constants
  alias Sidereon.GNSS.Core.Epoch
  alias Sidereon.GNSS.Core.Observations, as: CoreObservations
  alias Sidereon.GNSS.Core.Types, as: CoreTypes
  alias Sidereon.GNSS.EphemerisSource
  alias Sidereon.GNSS.Ionosphere.Numeric
  alias Sidereon.GNSS.IonosphereFree
  alias Sidereon.GNSS.Positioning
  alias Sidereon.GNSS.Positioning.Inputs
  alias Sidereon.GNSS.PPPCorrections
  alias Sidereon.GNSS.RINEX.Clock
  alias Sidereon.GNSS.SP3
  alias Sidereon.GNSS.Time
  alias Sidereon.NIF
  alias Sidereon.NifCall
  alias Sidereon.NifCallback
  alias Sidereon.Validation.Numbers
  alias Sidereon.Validation.OptionKeys

  require NifCallback

  @velocity_config_keys [:minimum_observations, :robust]

  @solve_ppp_float_keys [
    :ambiguity_tolerance_m,
    :clock_tolerance_m,
    :code_bias,
    :code_sigma_m,
    :code_weight,
    :elevation_cutoff_deg,
    :elevation_weighting,
    :estimate_residual_ionosphere,
    :estimate_tropo_gradients,
    :estimate_ztd,
    :max_iterations,
    :ocean_loading,
    :phase_sigma_m,
    :phase_weight,
    :phase_windup,
    :pole_tide,
    :position_tolerance_m,
    :pressure_hpa,
    :receiver_antenna,
    :relative_humidity,
    :residual_screen,
    :satellite_antenna,
    :satellite_clock,
    :satellite_clock_relativity,
    :solid_earth_tide,
    :temperature_k,
    :tropo_mapping,
    :troposphere,
    :ztd_tolerance_m
  ]
  # The LAMBDA search has no box and no candidate limit, so their two options are refused by name.
  @integer_keys [
    :ambiguity_offset_m,
    :ambiguity_wavelength_m,
    :integer_ratio_threshold,
    :integer_search_radius_cycles,
    :integer_candidate_limit
  ]
  @seed_keys [:initial_guess, :spp_initial_guess, :spp_met, :spp_policy, :spp_troposphere]
  @solve_ppp_fixed_keys (@solve_ppp_float_keys -- [:residual_screen]) ++ @integer_keys
  @auto_init_float_keys @solve_ppp_float_keys ++ @seed_keys
  @auto_init_fixed_keys @auto_init_float_keys ++ @integer_keys

  @doc """
  Apply an RTKLIB PPP measurement update and return the state and full covariance.

  For n states and m innovations, pass flat column-major lists for the n×n
  covariance, n×m design and m×m measurement noise. Each design column holds
  one measurement's partial derivatives. Innovations are observed minus modeled.

  A negative posterior variance returns `{:error, {:negative_posterior_variance,
  state_index}}` with the zero-based index of the affected state.
  """
  @spec ppp_filter_update([number()], [number()], [number()], [number()], [number()]) ::
          {:ok, [float()], [float()]} | {:error, atom() | {:negative_posterior_variance, non_neg_integer()}}
  def ppp_filter_update(state, covariance, design, innovation, noise) do
    with {:ok, state} <- floats(state, []),
         {:ok, covariance} <- floats(covariance, []),
         {:ok, design} <- floats(design, []),
         {:ok, innovation} <- floats(innovation, []),
         {:ok, noise} <- floats(noise, []) do
      NIF.ppp_filter_update(state, covariance, design, innovation, noise)
    end
  end

  defp floats([], acc), do: {:ok, Enum.reverse(acc)}

  defp floats([value | rest], acc) do
    case Numeric.float(value) do
      {:ok, number} -> floats(rest, [number | acc])
      _ -> {:error, :non_finite_input}
    end
  end

  defp floats(_, _), do: {:error, :invalid_dimensions}

  @default_code_sigma_m 1.0
  @default_phase_sigma_m 0.01

  @doc "Maximum number of six-hourly VMF site samples carried for one arc."
  @spec vmf_site_max_samples() :: 8
  def vmf_site_max_samples, do: NIF.precise_positioning_vmf_site_max_samples()

  @doc "Clamp window in days on each side of a single-sample VMF series."
  @spec vmf_site_single_sample_clamp_days() :: float()
  def vmf_site_single_sample_clamp_days, do: NIF.precise_positioning_vmf_site_single_sample_clamp_days()

  @doc "Return the core default PPP auto-init strategy (`:reference`)."
  @spec ppp_auto_init_strategy() :: :reference
  def ppp_auto_init_strategy do
    NIF.precise_positioning_ppp_auto_init_strategy_default()
    |> String.to_existing_atom()
  end

  @typedoc "Precomputed satellite-state input to the leaf range-rate velocity solve."
  @type velocity_observation :: %{
          satellite_id: String.t(),
          satellite_position_m: {float(), float(), float()},
          satellite_velocity_m_s: {float(), float(), float()},
          measured_range_rate_m_s: float(),
          sigma_m_s: float(),
          satellite_clock_drift_m_s: float()
        }

  @typedoc "Huber/MAD options for the leaf range-rate velocity solve."
  @type velocity_robust_config :: %{
          huber_k: float(),
          scale_floor_m_s: float(),
          max_outer: pos_integer(),
          outer_tol_m_s: float()
        }

  @typedoc "Configuration for the leaf range-rate velocity solve."
  @type velocity_config :: %{
          minimum_observations: non_neg_integer(),
          robust: velocity_robust_config() | nil
        }

  @typedoc "Result of the leaf range-rate velocity solve."
  @type velocity_solution :: %{
          velocity_m_s: {float(), float(), float()},
          clock_drift_m_s: float(),
          residual_rms_m_s: float(),
          used_sats: [String.t()],
          downweighted_sats: [String.t()],
          robust_iterations: non_neg_integer(),
          robust_scale_m_s: float() | nil
        }

  defmodule VelocitySolveError do
    @moduledoc """
    A precise-positioning velocity-solve failure.

    Values compare structurally with `==`; `to_string/1` returns the core
    `Display` text without reconstructing it in Elixir.
    """

    @enforce_keys [:kind, :message]
    defstruct [:kind, :required, :actual, :field, :reason, :message]

    @type t :: %__MODULE__{
            kind: :too_few_observations | :invalid_input | :singular_geometry,
            required: non_neg_integer() | nil,
            actual: non_neg_integer() | nil,
            field: String.t() | nil,
            reason: String.t() | nil,
            message: String.t()
          }

    defimpl String.Chars, for: __MODULE__ do
      def to_string(error), do: error.message
    end
  end

  @doc """
  Return the core default velocity configuration.

  The returned map and all velocity input/result maps use Elixir value equality.
  """
  @spec velocity_config() :: velocity_config()
  def velocity_config do
    {minimum_observations, robust} = NIF.precise_positioning_velocity_config_default()
    %{minimum_observations: minimum_observations, robust: decode_velocity_robust_config(robust)}
  end

  @doc "Return the core default robust velocity configuration."
  @spec velocity_robust_config() :: velocity_robust_config()
  def velocity_robust_config do
    NIF.precise_positioning_velocity_robust_config_default()
    |> decode_velocity_robust_config()
  end

  @doc "Construct a stationary receiver velocity state at an ECEF position."
  @spec stationary_velocity_state({number(), number(), number()}) :: map()
  def stationary_velocity_state({x, y, z}) when is_number(x) and is_number(y) and is_number(z) do
    {position_m, velocity_m_s, clock_drift_m_s} =
      NIF.precise_positioning_stationary_velocity_state({x / 1.0, y / 1.0, z / 1.0})

    %{position_m: position_m, velocity_m_s: velocity_m_s, clock_drift_m_s: clock_drift_m_s}
  end

  @doc """
  Predict one observation's range rate through the core geometry model.

  The result is a plain map and therefore compares structurally with `==`.
  """
  @spec predict_range_rate_m_s(velocity_observation(), map()) :: {:ok, map()} | {:error, term()}
  def predict_range_rate_m_s(observation, receiver_state) when is_map(receiver_state) do
    with {:ok, observation} <- velocity_observation_term(observation),
         {:ok, receiver} <- receiver_velocity_state_term(receiver_state) do
      case NIF.precise_positioning_predict_range_rate_m_s(observation, receiver) do
        {:ok, {los_unit, range_rate_m_s}} ->
          {:ok, %{los_unit: los_unit, range_rate_m_s: range_rate_m_s}}

        {:error, {:invalid_input, field}} ->
          {:error, {:invalid_input, String.to_existing_atom(field)}}
      end
    end
  end

  def predict_range_rate_m_s(_observation, _receiver_state), do: {:error, {:invalid_input, :receiver_state}}

  @doc """
  Solve receiver velocity and range-equivalent clock drift from precomputed
  satellite position, velocity, and pseudorange-rate observations.

  This delegates directly to the precise-positioning least-squares kernel. The
  optional configuration is a map returned by `velocity_config/0`; set
  `:robust` to a map returned by `velocity_robust_config/0` to enable Huber/MAD
  reweighting.
  """
  @spec solve_velocity_least_squares([velocity_observation()], {number(), number(), number()}, velocity_config()) ::
          {:ok, velocity_solution()} | {:error, term()}
  @option_keys {@velocity_config_keys, other: true}
  def solve_velocity_least_squares(observations, receiver_position_m, config \\ velocity_config())

  def solve_velocity_least_squares(observations, {x, y, z}, config)
      when is_list(observations) and is_number(x) and is_number(y) and is_number(z) and is_map(config) do
    with {:ok, observation_terms} <- velocity_observation_terms(observations),
         {:ok, config_term} <- velocity_config_term(config) do
      case NIF.precise_positioning_solve_velocity_least_squares(
             observation_terms,
             {x / 1.0, y / 1.0, z / 1.0},
             config_term
           ) do
        {:ok, {velocity, clock_drift, rms, used, downweighted, iterations, scale}} ->
          {:ok,
           %{
             velocity_m_s: velocity,
             clock_drift_m_s: clock_drift,
             residual_rms_m_s: rms,
             used_sats: used,
             downweighted_sats: downweighted,
             robust_iterations: iterations,
             robust_scale_m_s: scale
           }}

        {:error, {:too_few_observations, required, actual, message}} ->
          {:error,
           %VelocitySolveError{
             kind: :too_few_observations,
             required: required,
             actual: actual,
             message: message
           }}

        {:error, {:invalid_input, field, reason, message}} ->
          {:error, %VelocitySolveError{kind: :invalid_input, field: field, reason: reason, message: message}}

        {:error, {:singular_velocity_geometry, message}} ->
          {:error, %VelocitySolveError{kind: :singular_geometry, message: message}}
      end
    end
  rescue
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, :precise_positioning_solve_velocity_least_squares)
  end

  def solve_velocity_least_squares(_observations, _receiver_position_m, _config),
    do: {:error, {:invalid_input, :arguments}}

  defmodule Solution do
    @moduledoc """
    `metadata.posterior_variance_factor_estimated` is false for an exactly
    determined solve, whose unit covariance scale is a priori rather than a
    residual variance estimate.

    Float-ambiguity phase positioning solution for one epoch.
    """

    @enforce_keys [
      :position,
      :rx_clock_s,
      :rx_clock_m,
      :ambiguities_m,
      :residual_ionosphere_m,
      :residuals_m,
      :used_sats,
      :metadata
    ]
    defstruct [
      :position,
      :position_covariance,
      :formal_position_covariance,
      :temporal_position_covariance,
      :rx_clock_s,
      :rx_clock_m,
      :ambiguities_m,
      :residual_ionosphere_m,
      :tropo_gradient_north_m,
      :tropo_gradient_east_m,
      :tropo_gradient_covariance_m2,
      :formal_tropo_gradient_covariance_m2,
      :residuals_m,
      :used_sats,
      :metadata
    ]

    @type position :: %{x_m: float(), y_m: float(), z_m: float()}
    @type residual :: %{code_m: float(), phase_m: float()}

    @type t :: %__MODULE__{
            position: position(),
            rx_clock_s: float(),
            rx_clock_m: float(),
            ambiguities_m: %{String.t() => float()},
            residuals_m: %{String.t() => residual()},
            used_sats: [String.t()],
            metadata: %{
              iterations: pos_integer(),
              converged: boolean(),
              status: :position_tolerance | :max_iterations,
              code_rms_m: float(),
              phase_rms_m: float(),
              weighted_rms_m: float(),
              troposphere_applied: boolean()
            }
          }
  end

  defmodule MultiEpochSolution do
    @moduledoc """
    Static multi-epoch float-ambiguity phase positioning solution.
    """

    @enforce_keys [
      :position,
      :epoch_clocks,
      :ambiguities_m,
      :residual_ionosphere_m,
      :ztd_residual_m,
      :tropo_gradient_north_m,
      :tropo_gradient_east_m,
      :residuals_m,
      :used_sats,
      :epochs,
      :metadata
    ]
    defstruct [
      :position,
      :position_covariance,
      :formal_position_covariance,
      :temporal_position_covariance,
      :epoch_clocks,
      :ambiguities_m,
      :residual_ionosphere_m,
      :ztd_residual_m,
      :tropo_gradient_north_m,
      :tropo_gradient_east_m,
      :tropo_gradient_covariance_m2,
      :formal_tropo_gradient_covariance_m2,
      :residuals_m,
      :used_sats,
      :epochs,
      :metadata,
      :solved_epoch_indices,
      ssr_bias_exclusions: [],
      unplaced_observations: [],
      residual_screen_removals: []
    ]

    @type position :: %{x_m: float(), y_m: float(), z_m: float()}

    @typedoc """
    The receiver clock of one solved epoch. `epoch_index` is the epoch's
    position in the input arc; an epoch left with no observations by the
    elevation cutoff, SSR bias exclusion or the residual screen has no clock.
    """
    @type epoch_clock :: %{
            required(:epoch) => NaiveDateTime.t(),
            required(:rx_clock_s) => float(),
            required(:rx_clock_m) => float(),
            optional(:epoch_index) => non_neg_integer()
          }

    @typedoc """
    One residual row. `epoch_index` is the input epoch index and
    `ambiguity_id` the observation's ambiguity id, which identifies it within
    its epoch.
    """
    @type residual :: %{
            required(:epoch) => NaiveDateTime.t(),
            required(:satellite_id) => String.t(),
            required(:code_m) => float(),
            required(:phase_m) => float(),
            required(:ambiguity_id) => String.t(),
            optional(:epoch_index) => non_neg_integer(),
            optional(:code_weight) => float(),
            optional(:phase_weight) => float()
          }

    @typedoc "An observation of the arc: its input epoch index and ambiguity id."
    @type observation_key :: %{epoch_index: non_neg_integer(), ambiguity_id: String.t()}

    @typedoc """
    An observation left out of the solve because an SSR/HAS bias the
    corrections require was not resolved for it, with every field the core
    records: `transmit_time_failure`, why the recorded biases do not hold at
    the observation's transmission time, and `application`, the row the bias
    lookup reported for the observation, with each signal's query result.
    `solve_ppp_fixed/4` takes the record back as it came out. A phase
    continuity token and a source error, which the core does not let a caller
    build, carry a `handle` holding the core value; the fields beside it have
    to be the value's own. `:unrecognized` stands for a core value this
    binding does not know, and a record holding one is refused on the way
    back.
    """
    @type ssr_bias_exclusion :: %{
            epoch_index: non_neg_integer(),
            satellite_id: String.t(),
            ambiguity_id: String.t(),
            code_bias_missing: boolean(),
            phase_bias_missing: boolean(),
            transmit_time_failure: transmit_time_failure() | nil,
            application: application_report() | nil
          }

    @typedoc "Provider and solution identity of SSR corrections."
    @type ssr_solution :: %{
            source: :rtcm_ssr | :galileo_has,
            provider_id: non_neg_integer(),
            solution_id: non_neg_integer()
          }

    @typedoc "A physical signal: the system letter and band and tracking attribute (`\"1C\"`)."
    @type gnss_signal :: %{system: String.t(), code: String.t()}

    @typedoc "A signal index as its source transmitted it."
    @type raw_signal :: %{source: :rtcm_ssr | :galileo_has, system: String.t(), index: non_neg_integer()}

    @typedoc "The key an SSR bias is stored under."
    @type signal_key :: {:physical, gnss_signal()} | {:unknown, raw_signal()}

    @type bias_status ::
            :available
            | :missing
            | :unavailable
            | :not_yet_valid
            | :expired
            | :excluded
            | :invalid_epoch
            | :phase_discontinuity_needs_reset
            | :unknown_signal
            | :unrecognized

    @type transmit_time_failure ::
            :source_without_ssr_corrections
            | :transmit_time_unavailable
            | {:orbit_clock_solution, %{transmit_time_j2000_s: float(), applied: ssr_solution() | nil}}
            | {:bias_record, %{transmit_time_j2000_s: float(), signal: signal_key(), status: bias_status()}}
            | {:source, %{transmit_time_j2000_s: float(), error: %{message: String.t(), handle: reference()}}}
            | :unrecognized

    @type if_combination_status ::
            :applied
            | :opted_out
            | :signal_unavailable
            | :invalid_frequencies
            | :observation_signals_unknown
            | :carrier_unresolved
            | :observation_frequency_mismatch
            | :incompatible_source_or_solution
            | :incompatible_iod
            | :orbit_clock_solution_unavailable
            | :orbit_clock_solution_mismatch
            | :satellite_excluded
            | :transmit_time_unavailable
            | :phase_discontinuity_needs_reset
            | {:ut1_outside_coverage, :before_coverage | :after_coverage}
            | :unrecognized

    @type lifetime ::
            {:galileo_has_validity_interval, float()} | {:rtcm_update_interval, float()} | :unrecognized

    @type discontinuity_details ::
            :initial_token_established
            | :continuous
            | {:has_pdi_changed, %{previous: non_neg_integer(), current: non_neg_integer()}}
            | {:rtcm_discontinuity_counter_changed, %{previous: non_neg_integer(), current: non_neg_integer()}}
            | {:solution_changed, %{previous: ssr_solution(), current: ssr_solution()}}
            | :stale_token
            | :future_token
            | :mismatched_token
            | :unrecognized

    @type resolution_details ::
            :available
            | :no_record
            | :transmitted_unavailable
            | :conversion_unavailable
            | {:epoch_before_reference, %{ref_epoch_j2000_s: float(), query_epoch_j2000_s: float()}}
            | {:epoch_expired, %{expiry_epoch_j2000_s: float(), query_epoch_j2000_s: float()}}
            | {:excluded_by_do_not_use, %{ref_epoch_j2000_s: float(), validity_interval_s: float()}}
            | :invalid_epoch
            | {:phase_discontinuity, discontinuity_details()}
            | {:unknown_signal, raw_signal()}
            | :unrecognized

    @type code_bias_query :: %{
            sat: String.t(),
            signal: signal_key(),
            source_signal: raw_signal() | nil,
            status: bias_status(),
            bias_m: float() | nil,
            solution: ssr_solution() | nil,
            iod_ssr: non_neg_integer() | nil,
            ref_epoch_j2000_s: float() | nil,
            lifetime: lifetime() | nil,
            details: resolution_details()
          }

    @typedoc """
    A phase continuity token: its fields as the core states them and the
    `handle` holding the token.
    """
    @type continuity_token :: %{
            satellite: String.t(),
            signal: signal_key(),
            source: :rtcm_ssr | :galileo_has,
            provider_id: non_neg_integer(),
            solution_id: non_neg_integer(),
            continuity_ref_epoch_j2000_s: float(),
            raw_indicator: non_neg_integer(),
            generation: non_neg_integer(),
            handle: reference()
          }

    @type phase_bias_query :: %{
            sat: String.t(),
            signal: signal_key(),
            source_signal: raw_signal() | nil,
            status: bias_status(),
            bias_m: float() | nil,
            bias_cycles: float() | nil,
            solution: ssr_solution() | nil,
            iod_ssr: non_neg_integer() | nil,
            ref_epoch_j2000_s: float() | nil,
            lifetime: lifetime() | nil,
            continuity_token: continuity_token() | nil,
            discontinuity_indicator:
              {:galileo_has_pdi, non_neg_integer()} | {:rtcm_discontinuity_counter, non_neg_integer()} | nil,
            discontinuity_details: discontinuity_details() | nil,
            details: resolution_details()
          }

    @type signal_report(query) :: %{
            epoch_index: non_neg_integer(),
            sat: String.t(),
            ambiguity_id: String.t(),
            signal: gnss_signal(),
            query_result: query
          }

    @type application_report :: %{
            epoch_index: non_neg_integer(),
            sat: String.t(),
            satellite_id: String.t(),
            ambiguity_id: String.t(),
            transmit_time_j2000_s: float() | nil,
            applied_orbit_clock_solution: ssr_solution() | nil,
            observation_signals: %{code1: String.t(), code2: String.t(), phase1: String.t(), phase2: String.t()} | nil,
            code_status: if_combination_status(),
            applied_code_if_m: float() | nil,
            code1_report: signal_report(code_bias_query()) | nil,
            code2_report: signal_report(code_bias_query()) | nil,
            phase_status: if_combination_status(),
            applied_phase_if_m: float() | nil,
            phase1_report: signal_report(phase_bias_query()) | nil,
            phase2_report: signal_report(phase_bias_query()) | nil
          }

    @typedoc """
    An observation left out of the solve before it solves because no
    transmission epoch can be placed from it. `:code_not_positive`: its code
    is zero or negative, which RTKLIB `satposs` reads as no pseudorange.
    SSR correction-size refusal retains the orbit and clock magnitudes at the
    rejected transmission epoch.
    """
    @type unplaced_reason ::
            :code_not_positive
            | {:ssr_correction_exceeds_limit, %{orbit_m: float(), clock_m: float()}}

    @type unplaced_observation :: %{
            epoch_index: non_neg_integer(),
            satellite_id: String.t(),
            ambiguity_id: String.t(),
            reason: unplaced_reason()
          }

    @typedoc "The iteration and convergence options a float solve ran with."
    @type solve_options :: %{
            max_iterations: pos_integer(),
            position_tolerance_m: float(),
            clock_tolerance_m: float(),
            ambiguity_tolerance_m: float(),
            ztd_tolerance_m: float()
          }

    @type covariance :: %{ecef_m2: [[float()]], enu_m2: [[float()]]}

    @typedoc """
    A static float solution. `epoch_clocks` holds one clock per solved epoch,
    in the order of `solved_epoch_indices`. `unplaced_observations` lists the
    observations left out because no transmission epoch can be placed from
    them, and `residual_screen_removals` the observations the residual screen
    removed, which `solve_ppp_fixed/4` leaves out too, and
    `ssr_bias_exclusions` the observations left out for a missing SSR/HAS
    bias, which the fixed solve starts from.
    """
    @type t :: %__MODULE__{
            position: position(),
            position_covariance: covariance(),
            formal_position_covariance: covariance(),
            epoch_clocks: [epoch_clock()],
            solved_epoch_indices: [non_neg_integer()] | nil,
            ambiguities_m: %{String.t() => float()},
            ztd_residual_m: float() | nil,
            residuals_m: [residual()],
            used_sats: [String.t()],
            epochs: [NaiveDateTime.t()],
            ssr_bias_exclusions: [ssr_bias_exclusion()],
            unplaced_observations: [unplaced_observation()],
            residual_screen_removals: [observation_key()],
            metadata: %{
              iterations: pos_integer(),
              converged: boolean(),
              status: :state_tolerance | :max_iterations,
              residual_screen: boolean(),
              solve_options: solve_options(),
              n_epochs: pos_integer(),
              n_observations: pos_integer(),
              code_rms_m: float(),
              phase_rms_m: float(),
              weighted_rms_m: float(),
              troposphere_applied: boolean(),
              ztd_estimated: boolean()
            }
          }
  end

  defmodule FixedSolution do
    @moduledoc """
    `metadata.posterior_variance_factor_estimated` indicates whether the
    posterior variance factor was estimated from residual redundancy.

    Static multi-epoch integer-fixed carrier-phase solution.
    """

    @enforce_keys [
      :position,
      :epoch_clocks,
      :fixed_ambiguities_cycles,
      :fixed_ambiguities_m,
      :residual_ionosphere_m,
      :ztd_residual_m,
      :tropo_gradient_north_m,
      :tropo_gradient_east_m,
      :float_solution,
      :residuals_m,
      :used_sats,
      :epochs,
      :metadata
    ]
    defstruct [
      :position,
      :position_covariance,
      :formal_position_covariance,
      :temporal_position_covariance,
      :epoch_clocks,
      :fixed_ambiguities_cycles,
      :fixed_ambiguities_m,
      :residual_ionosphere_m,
      :ztd_residual_m,
      :tropo_gradient_north_m,
      :tropo_gradient_east_m,
      :tropo_gradient_covariance_m2,
      :formal_tropo_gradient_covariance_m2,
      :float_solution,
      :residuals_m,
      :used_sats,
      :epochs,
      :metadata,
      :solved_epoch_indices,
      ssr_bias_exclusions: [],
      unplaced_observations: []
    ]

    @type position :: %{x_m: float(), y_m: float(), z_m: float()}

    @type epoch_clock :: MultiEpochSolution.epoch_clock()

    @type residual :: MultiEpochSolution.residual()

    @typedoc """
    A static integer-fixed solution. `epoch_clocks` holds one clock per solved
    epoch, in the order of `solved_epoch_indices`, and `ssr_bias_exclusions`
    the observations left out for an unresolved SSR/HAS bias, which this
    binding never requests.
    """
    @type t :: %__MODULE__{
            position: position(),
            epoch_clocks: [epoch_clock()],
            solved_epoch_indices: [non_neg_integer()],
            ssr_bias_exclusions: [MultiEpochSolution.ssr_bias_exclusion()],
            unplaced_observations: [MultiEpochSolution.unplaced_observation()],
            fixed_ambiguities_cycles: %{String.t() => integer()},
            fixed_ambiguities_m: %{String.t() => float()},
            ztd_residual_m: float() | nil,
            float_solution: MultiEpochSolution.t(),
            residuals_m: [residual()],
            used_sats: [String.t()],
            epochs: [NaiveDateTime.t()],
            metadata: %{
              required(:iterations) => pos_integer(),
              required(:converged) => boolean(),
              required(:status) => :state_tolerance | :max_iterations,
              required(:n_epochs) => pos_integer(),
              required(:n_observations) => pos_integer(),
              required(:code_rms_m) => float(),
              required(:phase_rms_m) => float(),
              required(:weighted_rms_m) => float(),
              required(:integer_status) => :fixed | :not_fixed,
              required(:integer_method) => :lambda,
              required(:integer_ratio) => float() | :infinity,
              required(:integer_best_score) => float(),
              required(:integer_second_best_score) => float() | nil,
              required(:integer_candidates) => pos_integer(),
              required(:troposphere_applied) => boolean(),
              required(:ztd_estimated) => boolean(),
              optional(:ambiguity_search) => %{
                required(:order) => [String.t()],
                required(:float_cycles) => %{String.t() => float()},
                required(:covariance_cycles) => [[float()]],
                required(:covariance_inverse_cycles) => [[float()]]
              }
            }
          }
  end

  @typedoc """
  A dual-frequency ionosphere-free code/phase observation.

  `:signals` names the tracking codes of the two pseudoranges and two carrier
  phases the combination was formed from, each a band and tracking attribute
  (`"1C"`) or a RINEX 3 observation code (`"C1C"`, `"L2W"`) read as written.
  It is optional and passed to the solver with the observation; a value of
  another shape raises `ArgumentError`.
  """
  @type observation ::
          %{
            required(:satellite_id) => String.t(),
            required(:code_m) => number(),
            required(:phase_m) => number(),
            optional(:signals) => observation_signals() | nil,
            optional(atom()) => term()
          }
          | {String.t(), number(), number()}

  @typedoc "Tracking codes of an ionosphere-free observation's measurements."
  @type observation_signals :: %{
          code1: String.t(),
          code2: String.t(),
          phase1: String.t(),
          phase2: String.t()
        }

  @typedoc "A receiver ECEF position in metres."
  @type receiver ::
          {number(), number(), number()} | %{x_m: number(), y_m: number(), z_m: number()}

  @typedoc "A set of code/phase observations for one epoch."
  @type epoch_observations ::
          %{epoch: NaiveDateTime.t(), observations: [observation()]}
          | {NaiveDateTime.t(), [observation()]}

  @doc """
  Solve a float-ambiguity carrier-phase position for one SP3-backed epoch.

  `source` is a loaded `Sidereon.GNSS.SP3` product. `observations` is a list of
  ionosphere-free code/phase pairs for one epoch. `epoch` is interpreted in the
  SP3 product's time scale.

  ## Options

    * `:initial_guess` - `{x_m, y_m, z_m, clock_m}`. If omitted, the code
      observations are first passed through `Sidereon.GNSS.Positioning.solve/4`
      with ionosphere/troposphere disabled, and that code-only solution seeds
      the float solve.
    * `:spp_initial_guess` - start of the code-only solve (default
      `{0, 0, 0, 0}`), refused beside `:initial_guess`.
    * `:code_sigma_m` - code row standard deviation (default `1.0` m).
    * `:phase_sigma_m` - phase row standard deviation (default `0.01` m).
    * `:code_weight`, `:phase_weight` - the weight `1 / sigma` in place of the standard
      deviation, per metre. Both for one kind return
      `{:error, {:incompatible_options, [:code_sigma_m, :code_weight]}}`.
    * `:elevation_weighting` - when `true`, scale both code and phase row
      standard deviations by `1 / sin(elevation)` so low-elevation
      observations contribute less to the float, fixed, and ambiguity-covariance
      solves (default `false`).
    * `:max_iterations` - maximum nonlinear iterations (default `8`).
    * `:position_tolerance_m` - position-update convergence threshold
      (default `1.0e-4` m).
    * `:clock_tolerance_m` - receiver-clock update threshold (default
      `1.0e-4` m).
    * `:troposphere` - apply an a-priori Saastamoinen/Niell slant
      tropospheric delay to both code and phase (default `false`).
    * `:pressure_hpa`, `:temperature_k`, `:relative_humidity` - the weather at the
      receiver when `:troposphere` is true: hPa, kelvin and a fraction. State all
      three or none; a part is `{:error, {:missing_field, key}}`. Without them the
      solve takes the standard atmosphere at the height of the receiver.
    * `:tropo_mapping` - the tropospheric mapping function when `:troposphere`
      is true: `:niell` (the climatological default) or `{:vmf1, samples}` where
      `samples` is a non-empty, ascending list of `%{mjd:, ah:, aw:}` site-wise
      VMF1 `a`-coefficient samples (the Saastamoinen zenith delays are unchanged;
      only the mapping differs).

      The surface values and the mapping need `troposphere: true` and return
      `{:error, {:option_requires, key, :troposphere}}` without it. With
      `troposphere: false` stated they may stay in place.
    * `:estimate_ztd` - on multi-epoch/fixed solves only, estimate one residual
      zenith troposphere delay in metres over the whole static arc, mapped with
      the Niell wet mapping factor. Requires `troposphere: true` (default
      `false`).
    * `:ztd_tolerance_m` - residual-ZTD update convergence threshold when
      `:estimate_ztd` is true (default `1.0e-4` m).
    * `:estimate_residual_ionosphere` - estimate one delay of the ionosphere in
      metres for each carrier arc, returned in `residual_ionosphere_m` (default
      `false`). The observations do not separate a common shift of these delays, the
      clocks and the ambiguities, so the delays of the arcs that share epochs sum to
      zero and the clocks hold their mean. Observations that do not determine the
      position beside them, as those of a single epoch, are
      `{:error, :singular_geometry}`.

  Returns `{:ok, %Solution{}}` or `{:error, reason}`. Reasons include
  `:no_observations`, `{:too_few_satellites, used, 4}`,
  `{:duplicate_observation, sat}`, `{:invalid_observation, entry}`,
  `:invalid_initial_guess`, `{:invalid_sigma, key}`, `{:invalid_option, key}`,
  `{:code_seed_failed, reason}`, `{:no_ephemeris, sat, reason}`,
  `{:troposphere_failed, sat, reason}`, and `:singular_geometry`. If the
  iteration limit is reached after a valid solve step, the function returns a
  solution with `metadata.converged == false` and
  `metadata.status == :max_iterations` so callers can inspect the residuals and
  decide whether to reject it.
  """
  @spec solve_float(SP3.t(), [observation()], NaiveDateTime.t(), keyword()) ::
          {:ok, Solution.t()} | {:error, term()}
  @option_keys [
    :ambiguity_tolerance_m,
    :clock_tolerance_m,
    :code_bias,
    :code_sigma_m,
    :code_weight,
    :elevation_cutoff_deg,
    :elevation_weighting,
    :estimate_residual_ionosphere,
    :estimate_tropo_gradients,
    :estimate_ztd,
    :initial_guess,
    :max_iterations,
    :ocean_loading,
    :phase_sigma_m,
    :phase_weight,
    :phase_windup,
    :pole_tide,
    :position_tolerance_m,
    :pressure_hpa,
    :receiver_antenna,
    :relative_humidity,
    :satellite_antenna,
    :satellite_clock,
    :satellite_clock_relativity,
    :solid_earth_tide,
    :spp_initial_guess,
    :temperature_k,
    :tropo_mapping,
    :troposphere,
    :ztd_tolerance_m
  ]
  def solve_float(source, observations, epoch, opts \\ [])

  def solve_float(%SP3{} = sp3, observations, %NaiveDateTime{} = epoch, opts) when is_list(observations) do
    with :ok <- ensure_nonempty(observations),
         {:ok, obs} <- normalize_observations(observations),
         :ok <- ensure_enough(obs),
         {:ok, weights} <- weights(opts),
         {:ok, solve_opts} <- solve_options(opts),
         {:ok, tropo} <- troposphere_options(opts),
         :ok <- ensure_single_epoch_troposphere(tropo),
         {:ok, state} <- initial_state(sp3, obs, epoch, opts) do
      solve_float_core(sp3, epoch, obs, state, weights, tropo, solve_opts)
    end
  end

  def solve_float(%SP3{}, observations, %NaiveDateTime{}, _opts) when not is_list(observations),
    do: {:error, :no_observations}

  @doc false
  def __raim_float_epoch__(kind, %SP3{} = sp3, observations, %NaiveDateTime{} = epoch, opts, raim)
      when kind in [:fde_float_epoch, :solve_float_epoch_with_raim] and is_list(observations) do
    with :ok <- ensure_nonempty(observations),
         {:ok, obs} <- normalize_observations(observations),
         :ok <- ensure_enough(obs),
         {:ok, weights} <- weights(opts),
         {:ok, solve_opts} <- solve_options(opts),
         {:ok, tropo} <- troposphere_options(opts),
         :ok <- ensure_single_epoch_troposphere(tropo),
         {:ok, state} <- initial_state(sp3, obs, epoch, opts) do
      [epoch_term] = core_epoch_terms([%{epoch: epoch, observations: obs}], tropo)

      arguments = [
        sp3.handle,
        epoch_term,
        core_single_initial_state_term(state),
        {weights.code, weights.phase, weights.elevation_weighting?},
        {solve_opts.max_iterations, solve_opts.position_tolerance_m, solve_opts.clock_tolerance_m,
         solve_opts.ambiguity_tolerance_m, solve_opts.ztd_tolerance_m, solve_opts.elevation_cutoff_deg,
         solve_opts.estimate_residual_ionosphere?},
        core_tropo_term(tropo),
        core_corrections_term(tropo),
        raim
      ]

      nif_fun =
        case kind do
          :fde_float_epoch -> :precise_positioning_fde_float_epoch
          :solve_float_epoch_with_raim -> :precise_positioning_solve_float_epoch_with_raim
        end

      result =
        try do
          apply(NIF, nif_fun, arguments)
        rescue
          e in ErlangError -> NifCall.error(e, __STACKTRACE__, nif_fun)
        end

      case result do
        {:ok, {payload, raim_result, excluded, status}} ->
          {:ok,
           %{
             solution: core_single_solution(payload, obs, tropo),
             raim: raim_result,
             excluded_sats: excluded,
             status: status
           }}

        error ->
          error
      end
    end
  end

  @doc false
  def __kinematic_ppp__(kind, %SP3{} = sp3, epoch_observations, epoch_index, state, covariance, base, opts)
      when kind in [:correct, :solve] do
    with {:ok, epochs} <- normalize_epoch_observations(epoch_observations),
         {:ok, tropo} <- troposphere_options(opts) do
      terms = core_epoch_terms(epochs, tropo)

      case kind do
        :correct ->
          try do
            NIF.precise_positioning_correct_kinematic_state(
              sp3.handle,
              terms,
              epoch_index,
              state,
              covariance,
              base,
              core_tropo_term(tropo),
              core_corrections_term(tropo)
            )
          rescue
            e in ErlangError -> NifCall.error(e, __STACKTRACE__, :precise_positioning_correct_kinematic_state)
          end

        :solve ->
          try do
            NIF.precise_positioning_solve_kinematic_ppp(
              sp3.handle,
              terms,
              base,
              core_tropo_term(tropo),
              core_corrections_term(tropo)
            )
          rescue
            e in ErlangError -> NifCall.error(e, __STACKTRACE__, :precise_positioning_solve_kinematic_ppp)
          end
      end
    end
  end

  @doc """
  The satellites of each epoch whose state a PPP solve extrapolates.

  The PPP solves take an SP3 product up to 900 seconds past its end, where the
  orbit error can reach decimetres. A satellite is named where both the receive
  epoch and the transmission epoch, which is the receive epoch less the code
  pseudorange, lie outside its records. `source` and `epoch_observations` are
  those of the solve; the result has one list of satellite ids for each epoch.
  """
  @spec extrapolated_sats(EphemerisSource.observable(), [epoch_observations()]) ::
          {:ok, [[String.t()]]} | {:error, term()}
  def extrapolated_sats(source, epoch_observations) when is_list(epoch_observations) do
    with {:ok, source_term} <- EphemerisSource.observable_to_nif_term(source),
         {:ok, epochs} <- normalize_epoch_observations(epoch_observations),
         {:ok, tropo} <- troposphere_options([]) do
      {:ok, NifCallback.call(NIF.precise_positioning_extrapolated_sats(source_term, core_epoch_terms(epochs, tropo)))}
    end
  rescue
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, :precise_positioning_extrapolated_sats)
  end

  def extrapolated_sats(_source, _epoch_observations), do: {:error, :no_epochs}

  @doc """
  Solve a static multi-epoch float-ambiguity carrier-phase position.

  `epoch_observations` is a list of `%{epoch: epoch, observations: obs}` maps or
  `{epoch, obs}` tuples. The receiver position is static across the whole arc,
  each epoch gets its own receiver clock, and each satellite gets one ambiguity
  held constant across every epoch where that satellite appears.

  This model is still float ambiguity only. It does not fix integer ambiguities
  or estimate a stochastic PPP process, but it lets changing geometry across the
  arc separate position from carrier ambiguities.

  Options are the same as `solve_float/4`, plus:

    * `:ambiguity_tolerance_m` - maximum ambiguity-update convergence threshold
      (default `1.0e-4` m).

  Returns `{:ok, %MultiEpochSolution{}}` or `{:error, reason}`. Reasons include
  `:no_epochs`, `{:too_few_epochs, used, 2}`, `{:duplicate_epoch, epoch}`,
  `{:too_few_epoch_observations, epoch, used, 4}`,
  `{:too_few_equations, equations, unknowns}`, and the same observation,
  option, ephemeris, seeding, and geometry errors as `solve_float/4`. The
  solver also returns
  `{:insufficient_observations_after_ssr_bias_exclusion, excluded, retained, required}`
  when leaving out observations without a required SSR/HAS bias leaves too few,
  and `{:ut1_outside_coverage, :before_coverage | :after_coverage}` when the
  ephemeris source refuses a satellite state because it reads UT1 outside the
  UT1 table.

  An observation whose code is zero or negative places no transmission epoch,
  as RTKLIB `satposs` reads it, and is left out and listed in
  `unplaced_observations`. An epoch left with no observations, by that, the
  elevation cutoff or the residual screen, is not solved: it has no entry in
  `epoch_clocks` and `solved_epoch_indices`, and the remaining epochs are
  solved.
  """
  @spec solve_float_epochs(SP3.t(), [epoch_observations()], keyword()) ::
          {:ok, MultiEpochSolution.t()} | {:error, term()}
  @option_keys @auto_init_float_keys
  def solve_float_epochs(source, epoch_observations, opts \\ [])

  def solve_float_epochs(%SP3{} = sp3, epoch_observations, opts) when is_list(epoch_observations) do
    solve_float_epochs_auto_init(sp3, epoch_observations, opts)
  end

  def solve_float_epochs(%SP3{}, _epoch_observations, _opts), do: {:error, :no_epochs}

  defp solve_float_epochs_auto_init(%SP3{} = sp3, epoch_observations, opts) do
    with {:ok, epochs} <- normalize_epoch_observations(epoch_observations),
         {:ok, tropo} <- troposphere_options(opts),
         :ok <- ensure_multi_enough(epochs, tropo),
         {:ok, weights} <- weights(opts),
         {:ok, solve_opts} <- solve_options(opts),
         {:ok, auto_init} <- auto_init_term(opts),
         {:ok, screen?} <- residual_screen_option(opts) do
      solve_ppp_auto_init_float_core(sp3.handle, epochs, auto_init, weights, tropo, solve_opts, screen?)
    end
  end

  defp position_tuple3(%{x_m: x, y_m: y, z_m: z}), do: {x, y, z}
  defp position_tuple3({x, y, z}), do: {x, y, z}

  defp solve_float_core(%SP3{handle: handle}, epoch, obs, state, weights, tropo, solve_opts) do
    [epoch_term] = core_epoch_terms([%{epoch: epoch, observations: obs}], tropo)

    case NIF.precise_positioning_solve_float(
           handle,
           epoch_term,
           core_single_initial_state_term(state),
           {weights.code, weights.phase, weights.elevation_weighting?},
           {solve_opts.max_iterations, solve_opts.position_tolerance_m, solve_opts.clock_tolerance_m,
            solve_opts.ambiguity_tolerance_m, solve_opts.ztd_tolerance_m, solve_opts.elevation_cutoff_deg,
            solve_opts.estimate_residual_ionosphere?},
           core_tropo_term(tropo),
           core_corrections_term(tropo)
         ) do
      {:ok, payload} -> {:ok, core_single_solution(payload, obs, tropo)}
      {:error, _reason} = err -> err
    end
  rescue
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, :precise_positioning_solve_float)
  end

  defp core_epoch_terms(epochs, tropo) do
    needs_observation_frequency? =
      get_in(tropo, [:corrections, :phase_windup?]) and
        is_nil(get_in(tropo, [:corrections, :satellite_antenna]))

    Enum.map(epochs, fn %{epoch: %NaiveDateTime{} = epoch, observations: observations} ->
      {:ok, {jd_whole, jd_fraction}} = Time.epoch_to_split_jd(epoch)

      {
        Epoch.datetime_tuple(epoch),
        jd_whole,
        jd_fraction,
        Enum.map(observations, &core_observation_term(&1, needs_observation_frequency?))
      }
    end)
  end

  defp core_observation_term(observation, needs_frequency?) do
    raw = Map.get(observation, :raw, observation)
    f1 = observation_frequency_float(raw, :f1_hz, needs_frequency?)
    f2 = observation_frequency_float(raw, :f2_hz, needs_frequency?)
    signals = observation_signals_term(if is_map(raw), do: Map.get(raw, :signals))
    glonass_channel = observation_glonass_channel(observation, raw)

    {
      Map.fetch!(observation, :satellite_id),
      ambiguity_id(observation),
      Map.fetch!(observation, :code_m),
      Map.fetch!(observation, :phase_m),
      f1,
      f2,
      {signals, glonass_channel}
    }
  end

  defp observation_frequency_float(raw, key, true) when is_map(raw), do: Map.fetch!(raw, key) / 1.0

  defp observation_frequency_float(raw, key, false) when is_map(raw) do
    case Map.get(raw, key) do
      nil -> 0.0
      value -> value / 1.0
    end
  end

  defp observation_frequency_float(_raw, _key, false), do: 0.0

  defp observation_glonass_channel(observation, raw) do
    raw_channel = if is_map(raw), do: Map.get(raw, :glonass_channel)
    if is_nil(raw_channel), do: Map.get(observation, :glonass_channel), else: raw_channel
  end

  # The tracking codes an ionosphere-free observation was formed from, as
  # `%{code1:, code2:, phase1:, phase2:}`, each a band and tracking attribute
  # (`"1C"`) or a RINEX 3 observation code (`"C1C"`, `"L1C"`).
  defp observation_signals_term(nil), do: nil

  defp observation_signals_term(%{code1: code1, code2: code2, phase1: phase1, phase2: phase2} = signals)
       when map_size(signals) == 4 do
    if Enum.all?([code1, code2, phase1, phase2], &is_binary/1) do
      {code1, code2, phase1, phase2}
    else
      invalid_observation_signals(signals)
    end
  end

  defp observation_signals_term(signals), do: invalid_observation_signals(signals)

  defp invalid_observation_signals(signals) do
    raise ArgumentError,
          "observation :signals must be nil or %{code1:, code2:, phase1:, phase2:} of strings, got: " <>
            inspect(signals)
  end

  defp core_single_initial_state_term(state) do
    {
      position_tuple3(state.position),
      [state.clock_m],
      Map.to_list(state.ambiguities),
      nil,
      nil,
      []
    }
  end

  defp explicit_initial_state_term(initial_state) do
    with {:ok, position} <- explicit_position(initial_state),
         {:ok, clocks} <- explicit_number_list(initial_state, :clocks_m),
         {:ok, ambiguities} <- explicit_number_map(initial_state, :ambiguities_m),
         {:ok, residual_ionosphere} <- optional_number_map(initial_state, :residual_ionosphere_m),
         {:ok, gradients} <- explicit_tropo_gradients(initial_state) do
      {:ok,
       {
         position,
         clocks,
         Map.to_list(ambiguities),
         Map.get(initial_state, :ztd_m),
         gradients,
         Map.to_list(residual_ionosphere)
       }}
    end
  end

  defp explicit_position(%{position_m: position}), do: {:ok, position_tuple3(position)}
  defp explicit_position(%{position: position}), do: {:ok, position_tuple3(position)}
  defp explicit_position(_initial_state), do: {:error, {:missing_field, :position_m}}

  defp explicit_number_list(map, key) do
    case Map.fetch(map, key) do
      {:ok, values} when is_list(values) ->
        if Enum.all?(values, &is_number/1) do
          {:ok, Enum.map(values, &(&1 / 1.0))}
        else
          {:error, {:invalid_field, key}}
        end

      {:ok, _values} ->
        {:error, {:invalid_field, key}}

      :error ->
        {:error, {:missing_field, key}}
    end
  end

  defp explicit_number_map(map, key) do
    case Map.fetch(map, key) do
      {:ok, values} when is_map(values) ->
        if Enum.all?(values, fn {id, value} -> is_binary(id) and is_number(value) end) do
          {:ok, Map.new(values, fn {id, value} -> {id, value / 1.0} end)}
        else
          {:error, {:invalid_field, key}}
        end

      {:ok, _values} ->
        {:error, {:invalid_field, key}}

      :error ->
        {:error, {:missing_field, key}}
    end
  end

  defp optional_number_map(map, key) do
    case Map.fetch(map, key) do
      {:ok, values} -> explicit_number_map(%{key => values}, key)
      :error -> {:ok, %{}}
    end
  end

  defp explicit_tropo_gradients(initial_state) do
    north = Map.get(initial_state, :tropo_gradient_north_m)
    east = Map.get(initial_state, :tropo_gradient_east_m)

    cond do
      is_nil(north) and is_nil(east) ->
        {:ok, nil}

      is_number(north) and is_number(east) ->
        {:ok, {north / 1.0, east / 1.0}}

      true ->
        {:error, {:invalid_field, :tropo_gradient}}
    end
  end

  defp float_solution_payload(%MultiEpochSolution{} = solution, epochs) do
    epoch_index =
      epochs
      |> Enum.map(& &1.epoch)
      |> Enum.with_index()
      |> Map.new()

    with {:ok, residuals} <- float_solution_residuals(solution.residuals_m, epoch_index),
         {:ok, solved_epoch_indices} <- float_solution_solved_epochs(solution, epoch_index) do
      {:ok,
       {
         position_tuple3(solution.position),
         Enum.map(solution.epoch_clocks, & &1.rx_clock_m),
         {
           Map.to_list(solution.ambiguities_m),
           Map.to_list(Map.get(solution, :residual_ionosphere_m, %{})),
           solution.ztd_residual_m,
           tropo_gradients_term(solution)
         },
         residuals,
         solution.used_sats,
         {
           Map.fetch!(solution.metadata, :iterations),
           Map.fetch!(solution.metadata, :converged),
           Map.fetch!(solution.metadata, :status),
           Map.fetch!(solution.metadata, :code_rms_m),
           Map.fetch!(solution.metadata, :phase_rms_m),
           Map.fetch!(solution.metadata, :weighted_rms_m),
           {
             {solution.position_covariance.ecef_m2, solution.position_covariance.enu_m2},
             {solution.formal_position_covariance.ecef_m2, solution.formal_position_covariance.enu_m2},
             {
               Map.fetch!(solution.metadata, :posterior_variance_factor),
               Map.fetch!(solution.metadata, :position_covariance_scale_factor),
               Map.fetch!(solution.metadata, :posterior_variance_factor_estimated)
             },
             {solution.temporal_position_covariance.ecef_m2, solution.temporal_position_covariance.enu_m2},
             {
               Map.fetch!(solution.metadata, :temporal_position_covariance_scale_factor),
               temporal_correlation_term(Map.fetch!(solution.metadata, :temporal_correlation))
             },
             solution.tropo_gradient_covariance_m2,
             solution.formal_tropo_gradient_covariance_m2
           }
         },
         {
           solution.ssr_bias_exclusions,
           Enum.map(solution.unplaced_observations, &unplaced_observation_term/1),
           Map.fetch!(solution.metadata, :residual_screen),
           float_solve_options_term(Map.fetch!(solution.metadata, :solve_options)),
           Enum.map(solution.residual_screen_removals, &observation_key_term/1),
           solved_epoch_indices
         }
       }}
    end
  end

  # The input epoch index of each solved epoch: the clocks' own indices, or,
  # for a solution whose clocks carry none, each clock's epoch in the arc.
  defp float_solution_solved_epochs(%MultiEpochSolution{solved_epoch_indices: indices}, _epoch_index)
       when is_list(indices), do: {:ok, indices}

  defp float_solution_solved_epochs(%MultiEpochSolution{epoch_clocks: clocks}, epoch_index) do
    Enum.reduce_while(clocks, {:ok, []}, fn clock, {:ok, acc} ->
      case Map.fetch(epoch_index, clock.epoch) do
        {:ok, idx} -> {:cont, {:ok, [idx | acc]}}
        :error -> {:halt, {:error, {:unknown_float_solution_epoch, clock.epoch}}}
      end
    end)
    |> case do
      {:ok, indices} -> {:ok, Enum.reverse(indices)}
      error -> error
    end
  end

  defp observation_key_term(%{epoch_index: epoch_index, ambiguity_id: ambiguity_id}), do: {epoch_index, ambiguity_id}

  defp observation_key_map({epoch_index, ambiguity_id}), do: %{epoch_index: epoch_index, ambiguity_id: ambiguity_id}

  defp unplaced_observation_term(observation) do
    {observation.epoch_index, observation.satellite_id, observation.ambiguity_id, observation.reason}
  end

  defp unplaced_observation_map({epoch_index, satellite_id, ambiguity_id, reason}) do
    %{epoch_index: epoch_index, satellite_id: satellite_id, ambiguity_id: ambiguity_id, reason: reason}
  end

  defp float_solve_options_term(options) do
    {Map.fetch!(options, :max_iterations), Map.fetch!(options, :position_tolerance_m),
     Map.fetch!(options, :clock_tolerance_m), Map.fetch!(options, :ambiguity_tolerance_m),
     Map.fetch!(options, :ztd_tolerance_m)}
  end

  defp float_solve_options_map(
         {max_iterations, position_tolerance_m, clock_tolerance_m, ambiguity_tolerance_m, ztd_tolerance_m}
       ) do
    %{
      max_iterations: max_iterations,
      position_tolerance_m: position_tolerance_m,
      clock_tolerance_m: clock_tolerance_m,
      ambiguity_tolerance_m: ambiguity_tolerance_m,
      ztd_tolerance_m: ztd_tolerance_m
    }
  end

  # Clocks, one per solved epoch, each with the input epoch it belongs to.
  defp solved_epoch_clocks(epochs, solved_epoch_indices, clocks_m) do
    epoch_by_index = epochs |> Enum.with_index() |> Map.new(fn {row, idx} -> {idx, row.epoch} end)

    solved_epoch_indices
    |> Enum.zip(clocks_m)
    |> Enum.map(fn {idx, clock_m} ->
      %{
        epoch: Map.fetch!(epoch_by_index, idx),
        epoch_index: idx,
        rx_clock_s: clock_m / Constants.speed_of_light_m_s(),
        rx_clock_m: clock_m
      }
    end)
  end

  defp residual_rows(residuals, epochs) do
    epoch_by_index = epochs |> Enum.with_index() |> Map.new(fn {row, idx} -> {idx, row.epoch} end)

    Enum.map(residuals, fn {idx, sat, ambiguity_id, code_m, phase_m, {code_weight, phase_weight}} ->
      %{
        epoch: Map.fetch!(epoch_by_index, idx),
        epoch_index: idx,
        satellite_id: sat,
        ambiguity_id: ambiguity_id,
        code_m: code_m,
        phase_m: phase_m,
        code_weight: code_weight,
        phase_weight: phase_weight
      }
    end)
  end

  defp tropo_gradients_term(%{tropo_gradient_north_m: north, tropo_gradient_east_m: east})
       when is_number(north) and is_number(east), do: {north, east}

  defp tropo_gradients_term(_solution), do: nil

  defp temporal_correlation_term(summary) do
    {
      Map.fetch!(summary, :lag1_autocorrelation),
      Map.fetch!(summary, :decorrelation_time_epochs),
      Map.get(summary, :decorrelation_time_s),
      Map.fetch!(summary, :nominal_sample_count),
      Map.fetch!(summary, :effective_sample_count),
      Map.fetch!(summary, :variance_inflation_factor),
      Map.fetch!(summary, :arcs_used)
    }
  end

  defp float_solution_residuals(residuals, epoch_index) do
    Enum.reduce_while(residuals, {:ok, []}, fn residual, {:ok, acc} ->
      case {residual_epoch_index(residual, epoch_index), residual} do
        {{:ok, idx}, %{ambiguity_id: ambiguity_id}} when is_binary(ambiguity_id) ->
          {:cont,
           {:ok,
            [
              {
                idx,
                residual.satellite_id,
                ambiguity_id,
                residual.code_m,
                residual.phase_m,
                {residual.code_weight, residual.phase_weight}
              }
              | acc
            ]}}

        {{:ok, _idx}, _residual} ->
          # A residual row names the observation it belongs to by its ambiguity
          # id; a row without one cannot be matched to an observation.
          {:halt, {:error, {:invalid_float_solution, :residual_ambiguity_id}}}

        {:error, _residual} ->
          {:halt, {:error, {:unknown_float_solution_epoch, residual.epoch}}}
      end
    end)
    |> case do
      {:ok, rows} -> {:ok, Enum.reverse(rows)}
      {:error, reason} -> {:error, reason}
    end
  end

  defp residual_epoch_index(%{epoch_index: idx}, _epoch_index) when is_integer(idx), do: {:ok, idx}
  defp residual_epoch_index(residual, epoch_index), do: Map.fetch(epoch_index, residual.epoch)

  defp core_tropo_term(%{enabled?: false} = tropo) do
    {false, false, false, nil, tropo_mapping_term(tropo)}
  end

  defp core_tropo_term(
         %{enabled?: true, estimate_ztd?: estimate_ztd?, estimate_tropo_gradients?: gradients?, met: met} = tropo
       ) do
    {true, estimate_ztd?, gradients?, met, tropo_mapping_term(tropo)}
  end

  # Tropospheric mapping selection. Absent or `:niell` is the Niell (1996)
  # climatological mapping (the default). `{:vmf1, samples}` selects VMF1 driven
  # by a site-wise `a`-coefficient series, each sample `%{mjd:, ah:, aw:}`.
  defp tropo_mapping_term(%{mapping: {:vmf1, samples}}) when is_list(samples) do
    Enum.map(samples, fn %{mjd: mjd, ah: ah, aw: aw} -> {mjd / 1.0, ah / 1.0, aw / 1.0} end)
  end

  defp tropo_mapping_term(_tropo), do: nil

  defp core_corrections_term(tropo) do
    corr = Map.get(tropo, :corrections, %{})

    {
      Map.get(corr, :sat_clock_relativity?, false),
      satellite_clock_term(Map.get(corr, :satellite_clock)),
      receiver_antenna_term(Map.get(corr, :receiver_antenna)),
      Map.get(corr, :solid_earth_tide?, false),
      Map.get(corr, :phase_windup?, false),
      satellite_antenna_term(Map.get(corr, :satellite_antenna)),
      {
        pole_tide_term(Map.get(corr, :pole_tide)),
        ocean_loading_term(Map.get(corr, :ocean_loading)),
        Map.get(corr, :code_bias)
      }
    }
  end

  defp pole_tide_term(nil), do: nil
  defp pole_tide_term({xp, yp}) when is_float(xp) and is_float(yp), do: {xp, yp}
  defp pole_tide_term(%{xp_arcsec: xp, yp_arcsec: yp}), do: {xp / 1.0, yp / 1.0}

  defp ocean_loading_term(nil), do: nil
  defp ocean_loading_term({amplitude, phase}) when is_list(amplitude) and is_list(phase), do: {amplitude, phase}

  defp ocean_loading_term(%{amplitude_m: amplitude, phase_deg: phase}) when is_list(amplitude) and is_list(phase) do
    {Enum.map(amplitude, fn row -> Enum.map(row, &(&1 / 1.0)) end),
     Enum.map(phase, fn row -> Enum.map(row, &(&1 / 1.0)) end)}
  end

  defp satellite_clock_term(nil), do: nil

  defp satellite_clock_term(%Clock{series: series}) do
    Enum.map(series, fn {sat, records} -> {sat, records} end)
  end

  defp receiver_antenna_term(nil), do: nil

  defp receiver_antenna_term(%{antenna: %Antex.Antenna{} = antenna, freq1: freq1, freq2: freq2})
       when is_binary(freq1) and is_binary(freq2) do
    {freq1, AntennaTerms.frequency_hz!(freq1), freq2, AntennaTerms.frequency_hz!(freq2),
     AntennaTerms.receiver_frequency_terms(antenna)}
  end

  defp satellite_antenna_term(nil), do: nil

  defp satellite_antenna_term(%{antex: %Antex{} = antex, freq1: freq1, freq2: freq2})
       when is_binary(freq1) and is_binary(freq2) do
    {freq1, AntennaTerms.frequency_hz!(freq1), freq2, AntennaTerms.frequency_hz!(freq2),
     AntennaTerms.satellite_terms(antex)}
  end

  defp core_multi_solution(
         {position, clocks_m, {ambiguities, residual_ionosphere, ztd, tropo_gradients}, residuals, used_sats,
          {iterations, converged, status, code_rms_m, phase_rms_m, weighted_rms_m, covariance_bundle},
          {exclusions, unplaced, residual_screen, solve_options, screen_removals, solved_epoch_indices}},
         epochs,
         tropo
       ) do
    {x, y, z} = position
    covariance = covariance_fields(covariance_bundle)
    {tropo_gradient_north_m, tropo_gradient_east_m} = tropo_gradient_fields(tropo_gradients)

    %MultiEpochSolution{
      position: %{x_m: x, y_m: y, z_m: z},
      position_covariance: covariance.position_covariance,
      formal_position_covariance: covariance.formal_position_covariance,
      temporal_position_covariance: covariance.temporal_position_covariance,
      epoch_clocks: solved_epoch_clocks(epochs, solved_epoch_indices, clocks_m),
      solved_epoch_indices: solved_epoch_indices,
      ssr_bias_exclusions: exclusions,
      unplaced_observations: Enum.map(unplaced, &unplaced_observation_map/1),
      residual_screen_removals: Enum.map(screen_removals, &observation_key_map/1),
      ambiguities_m: Map.new(ambiguities),
      residual_ionosphere_m: Map.new(residual_ionosphere),
      ztd_residual_m: ztd,
      tropo_gradient_north_m: tropo_gradient_north_m,
      tropo_gradient_east_m: tropo_gradient_east_m,
      tropo_gradient_covariance_m2: covariance.tropo_gradient_covariance_m2,
      formal_tropo_gradient_covariance_m2: covariance.formal_tropo_gradient_covariance_m2,
      residuals_m: residual_rows(residuals, epochs),
      used_sats: used_sats,
      epochs: Enum.map(epochs, & &1.epoch),
      metadata: %{
        iterations: iterations,
        converged: converged,
        status: status,
        residual_screen: residual_screen,
        solve_options: float_solve_options_map(solve_options),
        n_epochs: length(epochs),
        n_observations: multi_observation_count(epochs),
        code_rms_m: code_rms_m,
        phase_rms_m: phase_rms_m,
        weighted_rms_m: weighted_rms_m,
        posterior_variance_factor: covariance.posterior_variance_factor,
        posterior_variance_factor_estimated: covariance.posterior_variance_factor_estimated,
        position_covariance_scale_factor: covariance.position_covariance_scale_factor,
        temporal_position_covariance_scale_factor: covariance.temporal_position_covariance_scale_factor,
        temporal_correlation: covariance.temporal_correlation,
        troposphere_applied: tropo.enabled?,
        ztd_estimated: tropo.estimate_ztd?,
        tropo_gradients_estimated: tropo.estimate_tropo_gradients?
      }
    }
  end

  defp core_single_solution(
         {position, [clock_m], {ambiguities, residual_ionosphere, _ztd, tropo_gradients}, residuals, _used_sats,
          {iterations, converged, status, code_rms_m, phase_rms_m, weighted_rms_m, covariance_bundle}, _provenance},
         obs,
         tropo
       ) do
    {x, y, z} = position
    covariance = covariance_fields(covariance_bundle)
    {tropo_gradient_north_m, tropo_gradient_east_m} = tropo_gradient_fields(tropo_gradients)

    %Solution{
      position: %{x_m: x, y_m: y, z_m: z},
      position_covariance: covariance.position_covariance,
      formal_position_covariance: covariance.formal_position_covariance,
      temporal_position_covariance: covariance.temporal_position_covariance,
      rx_clock_s: clock_m / Constants.speed_of_light_m_s(),
      rx_clock_m: clock_m,
      ambiguities_m: Map.new(ambiguities),
      residual_ionosphere_m: Map.new(residual_ionosphere),
      tropo_gradient_north_m: tropo_gradient_north_m,
      tropo_gradient_east_m: tropo_gradient_east_m,
      tropo_gradient_covariance_m2: covariance.tropo_gradient_covariance_m2,
      formal_tropo_gradient_covariance_m2: covariance.formal_tropo_gradient_covariance_m2,
      residuals_m:
        Map.new(residuals, fn {_idx, sat, _ambiguity_id, code_m, phase_m, _weights} ->
          {sat, %{code_m: code_m, phase_m: phase_m}}
        end),
      used_sats: Enum.map(obs, & &1.satellite_id),
      metadata: %{
        iterations: iterations,
        converged: converged,
        status: core_single_status(status),
        code_rms_m: code_rms_m,
        phase_rms_m: phase_rms_m,
        weighted_rms_m: weighted_rms_m,
        troposphere_applied: tropo.enabled?,
        posterior_variance_factor: covariance.posterior_variance_factor,
        posterior_variance_factor_estimated: covariance.posterior_variance_factor_estimated,
        position_covariance_scale_factor: covariance.position_covariance_scale_factor,
        temporal_position_covariance_scale_factor: covariance.temporal_position_covariance_scale_factor,
        temporal_correlation: covariance.temporal_correlation,
        tropo_gradients_estimated: tropo.estimate_tropo_gradients?
      }
    }
  end

  defp covariance_fields(
         {{position_cov_ecef, position_cov_enu}, {formal_cov_ecef, formal_cov_enu},
          {posterior_variance_factor, position_covariance_scale_factor, posterior_variance_factor_estimated},
          {temporal_cov_ecef, temporal_cov_enu}, {temporal_position_covariance_scale_factor, temporal_correlation},
          tropo_gradient_covariance_m2, formal_tropo_gradient_covariance_m2}
       ) do
    %{
      position_covariance: %{ecef_m2: position_cov_ecef, enu_m2: position_cov_enu},
      formal_position_covariance: %{ecef_m2: formal_cov_ecef, enu_m2: formal_cov_enu},
      temporal_position_covariance: %{ecef_m2: temporal_cov_ecef, enu_m2: temporal_cov_enu},
      posterior_variance_factor: posterior_variance_factor,
      posterior_variance_factor_estimated: posterior_variance_factor_estimated,
      position_covariance_scale_factor: position_covariance_scale_factor,
      temporal_position_covariance_scale_factor: temporal_position_covariance_scale_factor,
      temporal_correlation: temporal_correlation_map(temporal_correlation),
      tropo_gradient_covariance_m2: tropo_gradient_covariance_m2,
      formal_tropo_gradient_covariance_m2: formal_tropo_gradient_covariance_m2
    }
  end

  defp temporal_correlation_map(
         {lag1_autocorrelation, decorrelation_time_epochs, decorrelation_time_s, nominal_sample_count,
          effective_sample_count, variance_inflation_factor, arcs_used}
       ) do
    %{
      lag1_autocorrelation: lag1_autocorrelation,
      decorrelation_time_epochs: decorrelation_time_epochs,
      decorrelation_time_s: decorrelation_time_s,
      nominal_sample_count: nominal_sample_count,
      effective_sample_count: effective_sample_count,
      variance_inflation_factor: variance_inflation_factor,
      arcs_used: arcs_used
    }
  end

  defp tropo_gradient_fields({north, east}), do: {north, east}
  defp tropo_gradient_fields(nil), do: {nil, nil}

  defp core_single_status(:state_tolerance), do: :position_tolerance
  defp core_single_status(status), do: status

  defp core_fixed_solution(
         {position, clocks_m, {fixed_cycles, fixed_m, residual_ionosphere},
          {ztd, tropo_gradients, float_payload, {exclusions, solved_epoch_indices, unplaced}}, residuals, used_sats,
          {iterations, converged, status, code_rms_m, phase_rms_m, weighted_rms_m,
           {{integer_status, integer_ratio, integer_best_score, integer_second_best_score, integer_candidates,
             {search_order, search_float_cycles, covariance_cycles, covariance_inverse_cycles}}, covariance_bundle}}},
         epochs,
         tropo
       ) do
    {x, y, z} = position
    covariance = covariance_fields(covariance_bundle)
    {tropo_gradient_north_m, tropo_gradient_east_m} = tropo_gradient_fields(tropo_gradients)

    %FixedSolution{
      position: %{x_m: x, y_m: y, z_m: z},
      position_covariance: covariance.position_covariance,
      formal_position_covariance: covariance.formal_position_covariance,
      temporal_position_covariance: covariance.temporal_position_covariance,
      epoch_clocks: solved_epoch_clocks(epochs, solved_epoch_indices, clocks_m),
      solved_epoch_indices: solved_epoch_indices,
      ssr_bias_exclusions: exclusions,
      unplaced_observations: Enum.map(unplaced, &unplaced_observation_map/1),
      fixed_ambiguities_cycles: Map.new(fixed_cycles),
      fixed_ambiguities_m: Map.new(fixed_m),
      residual_ionosphere_m: Map.new(residual_ionosphere),
      ztd_residual_m: ztd,
      tropo_gradient_north_m: tropo_gradient_north_m,
      tropo_gradient_east_m: tropo_gradient_east_m,
      tropo_gradient_covariance_m2: covariance.tropo_gradient_covariance_m2,
      formal_tropo_gradient_covariance_m2: covariance.formal_tropo_gradient_covariance_m2,
      float_solution: core_multi_solution(float_payload, epochs, tropo),
      residuals_m: residual_rows(residuals, epochs),
      used_sats: used_sats,
      epochs: Enum.map(epochs, & &1.epoch),
      metadata: %{
        iterations: iterations,
        converged: converged,
        status: status,
        n_epochs: length(epochs),
        n_observations: multi_observation_count(epochs),
        code_rms_m: code_rms_m,
        phase_rms_m: phase_rms_m,
        weighted_rms_m: weighted_rms_m,
        posterior_variance_factor: covariance.posterior_variance_factor,
        posterior_variance_factor_estimated: covariance.posterior_variance_factor_estimated,
        position_covariance_scale_factor: covariance.position_covariance_scale_factor,
        temporal_position_covariance_scale_factor: covariance.temporal_position_covariance_scale_factor,
        temporal_correlation: covariance.temporal_correlation,
        integer_status: integer_status,
        integer_method: :lambda,
        integer_ratio: integer_ratio,
        integer_best_score: integer_best_score,
        integer_second_best_score: integer_second_best_score,
        integer_candidates: integer_candidates,
        troposphere_applied: tropo.enabled?,
        ztd_estimated: tropo.estimate_ztd?,
        tropo_gradients_estimated: tropo.estimate_tropo_gradients?,
        ambiguity_search: %{
          order: search_order,
          float_cycles: Map.new(search_float_cycles),
          covariance_cycles: covariance_cycles,
          covariance_inverse_cycles: covariance_inverse_cycles
        }
      }
    }
  end

  @doc """
  Solve a static multi-epoch position with integer-fixed ambiguities.

  The function first solves the float multi-epoch model (`solve_float_epochs/3`),
  converts each float ambiguity from metres to cycles using the explicit
  `:ambiguity_wavelength_m` option, runs the LAMBDA/MLAMBDA integer
  least-squares search, and re-solves the receiver position and per-epoch clocks
  with the best integer ambiguities held fixed.

  ## Required option

    * `:ambiguity_wavelength_m` - either a positive scalar wavelength in metres
      for every satellite, or a map `%{"G05" => wavelength_m, ...}`.

  ## Additional options

    * `:integer_ratio_threshold` - minimum second-best / best weighted-score
      ratio for `metadata.integer_status == :fixed` (default `3.0`). `0` takes the best
      integers without a ratio test; a value between 0 and 1 is refused.
    * `:integer_search_radius_cycles` and `:integer_candidate_limit` are refused with
      `{:error, {:unsupported_option, key, :lambda_search}}`: the integers come from the
      LAMBDA search (decorrelation, reduction and MLAMBDA search), which finds the
      integer least-squares optimum without a search box or a candidate limit.
    * `:ambiguity_offset_m` - optional scalar or `%{"G05" => offset_m, ...}` map
      subtracted from each float ambiguity before converting to cycles and added
      back after fixing (default `0.0`). This is mainly for affine carrier-phase
      combinations such as wide-lane/narrow-lane fixing.
    * `:estimate_residual_ionosphere` is refused with
      `{:error, {:unsupported_option, :estimate_residual_ionosphere}}` in every fixed
      solve: the common shift it leaves open moves the ambiguities off the integers.
      `solve_ppp_fixed/4` refuses a float solution with these delays with
      `{:error, {:invalid_field, :residual_ionosphere_m}}`. `solve_ppp_fixed_detailed/4`
      returns both refusals as `{:error, {:invalid_input, field, reason, message}}`.

  The fixed solution is returned even when the ratio test is not met; in that
  case `metadata.integer_status` is `:not_fixed` so callers can reject it.
  """
  @spec solve_fixed_epochs(SP3.t(), [epoch_observations()], keyword()) ::
          {:ok, FixedSolution.t()} | {:error, term()}
  @option_keys @auto_init_fixed_keys
  def solve_fixed_epochs(source, epoch_observations, opts \\ [])

  def solve_fixed_epochs(%SP3{} = sp3, epoch_observations, opts) when is_list(epoch_observations) do
    solve_fixed_epochs_auto_init(sp3, epoch_observations, opts)
  end

  def solve_fixed_epochs(%SP3{}, _epoch_observations, _opts), do: {:error, :no_epochs}

  @doc """
  Solve a static multi-epoch float PPP arc from an explicit initial state.
  """
  @spec solve_ppp_float(SP3.t(), list(), map(), keyword()) ::
          {:ok, MultiEpochSolution.t()} | {:error, term()}
  @option_keys @solve_ppp_float_keys
  def solve_ppp_float(source, epoch_observations, initial_state, opts \\ [])

  def solve_ppp_float(%SP3{} = sp3, epoch_observations, initial_state, opts)
      when is_list(epoch_observations) and is_map(initial_state) do
    with {:ok, epochs} <- normalize_epoch_observations(epoch_observations),
         {:ok, initial} <- explicit_initial_state_term(initial_state),
         {:ok, tropo} <- troposphere_options(opts),
         :ok <- ensure_multi_enough(epochs, tropo),
         {:ok, weights} <- weights(opts),
         {:ok, solve_opts} <- solve_options(opts),
         {:ok, screen?} <- residual_screen_option(opts) do
      solve_ppp_float_core(sp3, epochs, initial, weights, tropo, solve_opts, screen?)
    end
  end

  def solve_ppp_float(%SP3{}, _epoch_observations, _initial_state, _opts), do: {:error, :no_epochs}

  @doc """
  Detailed form of `solve_ppp_float/4`.

  Success values are identical. Core `InvalidSolveOption` and `InvalidInput`
  failures retain their field, reason, and core display message; the released
  `solve_ppp_float/4` error shapes are unchanged.
  """
  @spec solve_ppp_float_detailed(SP3.t(), list(), map(), keyword()) ::
          {:ok, MultiEpochSolution.t()} | {:error, term()}
  @option_keys @solve_ppp_float_keys
  def solve_ppp_float_detailed(source, epoch_observations, initial_state, opts \\ [])

  def solve_ppp_float_detailed(%SP3{} = sp3, epoch_observations, initial_state, opts)
      when is_list(epoch_observations) and is_map(initial_state) do
    with {:ok, epochs} <- normalize_epoch_observations(epoch_observations),
         {:ok, initial} <- explicit_initial_state_term(initial_state),
         {:ok, tropo} <- troposphere_options(opts),
         :ok <- ensure_multi_enough(epochs, tropo),
         {:ok, weights} <- weights(opts),
         {:ok, solve_opts} <- solve_options_detailed(opts),
         {:ok, screen?} <- residual_screen_option(opts) do
      solve_ppp_float_detailed_core(sp3, epochs, initial, weights, tropo, solve_opts, screen?)
    end
  end

  def solve_ppp_float_detailed(%SP3{}, _epoch_observations, _initial_state, _opts), do: {:error, :no_epochs}

  @doc """
  Solve a static multi-epoch integer-fixed PPP arc from an existing float solution.
  """
  @spec solve_ppp_fixed(SP3.t(), list(), MultiEpochSolution.t(), keyword()) ::
          {:ok, FixedSolution.t()} | {:error, term()}
  @option_keys @solve_ppp_fixed_keys
  def solve_ppp_fixed(source, epoch_observations, float_solution, opts \\ [])

  def solve_ppp_fixed(%SP3{} = sp3, epoch_observations, %MultiEpochSolution{} = float_solution, opts)
      when is_list(epoch_observations) do
    with {:ok, epochs} <- normalize_epoch_observations(epoch_observations),
         {:ok, tropo} <- troposphere_options(opts),
         :ok <- ensure_multi_enough(epochs, tropo),
         {:ok, weights} <- weights(opts),
         {:ok, solve_opts} <- solve_options(opts),
         {:ok, integer_opts} <- integer_options(opts),
         sat_ids = multi_satellite_ids(epochs),
         {:ok, wavelengths} <- ambiguity_wavelengths(sat_ids, opts),
         {:ok, offsets} <- ambiguity_offsets(sat_ids, opts),
         {:ok, float_payload} <- float_solution_payload(float_solution, epochs) do
      solve_ppp_fixed_core(
        sp3,
        epochs,
        float_payload,
        weights,
        tropo,
        solve_opts,
        integer_opts,
        wavelengths,
        offsets
      )
    end
  end

  def solve_ppp_fixed(%SP3{}, _epoch_observations, _float_solution, _opts), do: {:error, :no_epochs}

  @doc """
  Detailed form of `solve_ppp_fixed/4`, preserving complete nested float-solve
  input and solve-option failures without changing the legacy function.
  """
  @spec solve_ppp_fixed_detailed(SP3.t(), list(), MultiEpochSolution.t(), keyword()) ::
          {:ok, FixedSolution.t()} | {:error, term()}
  @option_keys @solve_ppp_fixed_keys
  def solve_ppp_fixed_detailed(source, epoch_observations, float_solution, opts \\ [])

  def solve_ppp_fixed_detailed(%SP3{} = sp3, epoch_observations, %MultiEpochSolution{} = float_solution, opts)
      when is_list(epoch_observations) do
    with {:ok, epochs} <- normalize_epoch_observations(epoch_observations),
         {:ok, tropo} <- troposphere_options(opts),
         :ok <- ensure_multi_enough(epochs, tropo),
         {:ok, weights} <- weights(opts),
         {:ok, solve_opts} <- solve_options_detailed(opts),
         {:ok, integer_opts} <- integer_options(opts),
         sat_ids = multi_satellite_ids(epochs),
         {:ok, wavelengths} <- ambiguity_wavelengths(sat_ids, opts),
         {:ok, offsets} <- ambiguity_offsets(sat_ids, opts),
         {:ok, float_payload} <- float_solution_payload(float_solution, epochs) do
      solve_ppp_fixed_detailed_core(
        sp3,
        epochs,
        float_payload,
        weights,
        tropo,
        solve_opts,
        integer_opts,
        wavelengths,
        offsets
      )
    end
  end

  def solve_ppp_fixed_detailed(%SP3{}, _epoch_observations, _float_solution, _opts), do: {:error, :no_epochs}

  @doc false
  # Carries `float_solution` through the native float-solution payload the fixed
  # solve reads and back, as the fixed solve's own decoder and the float solve's
  # encoder do, so a test can check that the boundary keeps every field.
  @spec __float_solution_round_trip__(MultiEpochSolution.t(), [map()], keyword()) ::
          {:ok, MultiEpochSolution.t()} | {:error, term()}
  def __float_solution_round_trip__(%MultiEpochSolution{} = float_solution, epoch_observations, opts \\ []) do
    with {:ok, epochs} <- normalize_epoch_observations(epoch_observations),
         {:ok, tropo} <- troposphere_options(opts),
         {:ok, payload} <- float_solution_payload(float_solution, epochs) do
      case NIF.precise_positioning_float_solution_round_trip(payload) do
        {:error, _} = error -> error
        payload -> {:ok, core_multi_solution(payload, epochs, tropo)}
      end
    end
  rescue
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, :precise_positioning_float_solution_round_trip)
  end

  defp solve_fixed_epochs_auto_init(%SP3{} = sp3, epoch_observations, opts) do
    with {:ok, epochs} <- normalize_epoch_observations(epoch_observations),
         {:ok, tropo} <- troposphere_options(opts),
         :ok <- ensure_multi_enough(epochs, tropo),
         {:ok, weights} <- weights(opts),
         {:ok, solve_opts} <- solve_options(opts),
         {:ok, integer_opts} <- integer_options(opts),
         {:ok, auto_init} <- auto_init_term(opts),
         {:ok, screen?} <- residual_screen_option(opts),
         sat_ids = multi_satellite_ids(epochs),
         {:ok, wavelengths} <- ambiguity_wavelengths(sat_ids, opts),
         {:ok, offsets} <- ambiguity_offsets(sat_ids, opts) do
      solve_ppp_auto_init_fixed_core(
        sp3.handle,
        epochs,
        auto_init,
        weights,
        tropo,
        solve_opts,
        screen?,
        integer_opts,
        wavelengths,
        offsets
      )
    end
  end

  @doc """
  Solve a static multi-epoch float PPP arc with SPP auto-initialization,
  delegating the whole driver (the SPP code seed, the mean-position and per-epoch
  clock seeds, the phase-minus-code float ambiguity seeds, and the static float
  solve) to the `sidereon-core` `solve_ppp_auto_init_float` kernel.

  This is a thin delegation to the core auto-init driver: the seed the existing
  `solve_float_epochs/3` builds in Elixir is now formed inside the kernel. The
  `epoch_observations` and the measurement/tropo/correction options are the same
  as `solve_float_epochs/3`. Auto-init specific options:

    * `:initial_guess` - `%{position: {x, y, z}, clock_m: c}` to bypass the SPP
      seed entirely, or absent to run the per-epoch SPP auto-init
    * `:spp_initial_guess` - `{x, y, z, b}` SPP cold-start (default all-zero)
    * `:spp_troposphere` - whether the SPP seed corrects the troposphere. Left out,
      it does so where the PPP solve does, with the weather of the PPP solve.
      `true` takes the weather of `:spp_met`, `false` corrects none
    * `:spp_met` - `%{pressure_hpa:, temperature_k:, relative_humidity:}` for
      `spp_troposphere: true`, all three stated (default: the standard atmosphere
      at the height of the receiver). It needs
      `:spp_troposphere` and may stay in place with `spp_troposphere: false`
    * `:spp_policy` - a keyword list with the limits (`:max_pdop`, `:max_gdop`,
      `:min_plausible_radius_m`, `:max_plausible_radius_m`,
      `:max_converged_residual_rms_m`) and the `:coarse_search` of
      `Sidereon.GNSS.Positioning.solve/4` for each SPP seed solve

  Returns `{:ok, solution}` or `{:error, reason}`.
  """
  @spec solve_ppp_auto_init_float(EphemerisSource.observable(), list(), keyword()) ::
          {:ok, map()} | {:error, term()}
  @option_keys @auto_init_float_keys
  def solve_ppp_auto_init_float(source, epoch_observations, opts \\ [])

  def solve_ppp_auto_init_float(source, epoch_observations, opts) when is_list(epoch_observations) do
    with {:ok, source_term} <- EphemerisSource.observable_to_nif_term(source),
         {:ok, epochs} <- normalize_epoch_observations(epoch_observations),
         {:ok, tropo} <- troposphere_options(opts),
         :ok <- ensure_multi_enough(epochs, tropo),
         {:ok, weights} <- weights(opts),
         {:ok, solve_opts} <- solve_options(opts),
         {:ok, auto_init} <- auto_init_term(opts),
         {:ok, screen?} <- residual_screen_option(opts) do
      solve_ppp_auto_init_float_core(source_term, epochs, auto_init, weights, tropo, solve_opts, screen?)
    end
  end

  def solve_ppp_auto_init_float(source, _epoch_observations, _opts) do
    case EphemerisSource.observable_to_nif_term(source) do
      {:ok, _} -> {:error, :no_epochs}
      {:error, _} = err -> err
    end
  end

  @doc """
  Solve a static multi-epoch integer-fixed PPP arc with SPP auto-initialization,
  delegating the whole driver (auto-init seed, the float solve, the LAMBDA
  integer fix, and the ambiguity-conditioned re-solve) to the `sidereon-core`
  `solve_ppp_auto_init_fixed` kernel.

  Accepts any exposed `EphemerisSource + ObservableEphemerisSource` (`SP3`,
  `Broadcast`, `PreciseEphemeris`, `PreciseEphemeris.Interpolant`,
  `PreciseEphemeris.InterpolantArtifact`, `SSR.CorrectedEphemeris`, or
  `SBAS.CorrectedEphemeris`).

  Options match `solve_fixed_epochs/3` plus the auto-init options documented on
  `solve_ppp_auto_init_float/3`. Returns `{:ok, solution}` or `{:error, reason}`.
  """
  @spec solve_ppp_auto_init_fixed(EphemerisSource.observable(), list(), keyword()) ::
          {:ok, map()} | {:error, term()}
  @option_keys @auto_init_fixed_keys
  def solve_ppp_auto_init_fixed(source, epoch_observations, opts \\ [])

  def solve_ppp_auto_init_fixed(source, epoch_observations, opts) when is_list(epoch_observations) do
    with {:ok, source_term} <- EphemerisSource.observable_to_nif_term(source),
         {:ok, epochs} <- normalize_epoch_observations(epoch_observations),
         {:ok, tropo} <- troposphere_options(opts),
         :ok <- ensure_multi_enough(epochs, tropo),
         {:ok, weights} <- weights(opts),
         {:ok, solve_opts} <- solve_options(opts),
         {:ok, integer_opts} <- integer_options(opts),
         {:ok, auto_init} <- auto_init_term(opts),
         {:ok, screen?} <- residual_screen_option(opts),
         sat_ids = multi_satellite_ids(epochs),
         {:ok, wavelengths} <- ambiguity_wavelengths(sat_ids, opts),
         {:ok, offsets} <- ambiguity_offsets(sat_ids, opts) do
      solve_ppp_auto_init_fixed_core(
        source_term,
        epochs,
        auto_init,
        weights,
        tropo,
        solve_opts,
        screen?,
        integer_opts,
        wavelengths,
        offsets
      )
    end
  end

  def solve_ppp_auto_init_fixed(source, _epoch_observations, _opts) do
    case EphemerisSource.observable_to_nif_term(source) do
      {:ok, _} -> {:error, :no_epochs}
      {:error, _} = err -> err
    end
  end

  @doc """
  Solve an auto-initialized float PPP arc with the selected core strategy.

  `strategy` is `:reference` (the default strategy used by
  `solve_ppp_auto_init_float/3`) or `:canonical`. Strategy atoms are ordinary
  Elixir values, so equality and hashing use Elixir's value semantics.
  """
  @spec solve_ppp_auto_init_float_with_strategy(
          EphemerisSource.observable(),
          list(),
          :reference | :canonical,
          keyword()
        ) ::
          {:ok, map()} | {:error, term()}
  @option_keys @auto_init_float_keys
  def solve_ppp_auto_init_float_with_strategy(source, epoch_observations, strategy, opts \\ [])

  def solve_ppp_auto_init_float_with_strategy(source, epoch_observations, strategy, opts)
      when is_list(epoch_observations) do
    with {:ok, source_term} <- EphemerisSource.observable_to_nif_term(source),
         {:ok, strategy} <- auto_init_strategy(strategy),
         {:ok, epochs} <- normalize_epoch_observations(epoch_observations),
         {:ok, tropo} <- troposphere_options(opts),
         :ok <- ensure_multi_enough(epochs, tropo),
         {:ok, weights} <- weights(opts),
         {:ok, solve_opts} <- solve_options(opts),
         {:ok, auto_init} <- auto_init_term(opts),
         {:ok, screen?} <- residual_screen_option(opts) do
      solve_ppp_auto_init_float_with_strategy_core(
        source_term,
        epochs,
        auto_init,
        weights,
        tropo,
        solve_opts,
        screen?,
        strategy
      )
    end
  end

  def solve_ppp_auto_init_float_with_strategy(source, _epochs, _strategy, _opts) do
    case EphemerisSource.observable_to_nif_term(source) do
      {:ok, _} -> {:error, :no_epochs}
      {:error, _} = err -> err
    end
  end

  @doc """
  Solve an auto-initialized integer-fixed PPP arc with the selected core strategy.

  The accepted strategies and all solve options match
  `solve_ppp_auto_init_float_with_strategy/4` and
  `solve_ppp_auto_init_fixed/3`.
  """
  @spec solve_ppp_auto_init_fixed_with_strategy(
          EphemerisSource.observable(),
          list(),
          :reference | :canonical,
          keyword()
        ) ::
          {:ok, map()} | {:error, term()}
  @option_keys @auto_init_fixed_keys
  def solve_ppp_auto_init_fixed_with_strategy(source, epoch_observations, strategy, opts \\ [])

  def solve_ppp_auto_init_fixed_with_strategy(source, epoch_observations, strategy, opts)
      when is_list(epoch_observations) do
    with {:ok, source_term} <- EphemerisSource.observable_to_nif_term(source),
         {:ok, strategy} <- auto_init_strategy(strategy),
         {:ok, epochs} <- normalize_epoch_observations(epoch_observations),
         {:ok, tropo} <- troposphere_options(opts),
         :ok <- ensure_multi_enough(epochs, tropo),
         {:ok, weights} <- weights(opts),
         {:ok, solve_opts} <- solve_options(opts),
         {:ok, integer_opts} <- integer_options(opts),
         {:ok, auto_init} <- auto_init_term(opts),
         {:ok, screen?} <- residual_screen_option(opts),
         sat_ids = multi_satellite_ids(epochs),
         {:ok, wavelengths} <- ambiguity_wavelengths(sat_ids, opts),
         {:ok, offsets} <- ambiguity_offsets(sat_ids, opts) do
      solve_ppp_auto_init_fixed_with_strategy_core(
        source_term,
        epochs,
        auto_init,
        weights,
        tropo,
        solve_opts,
        screen?,
        integer_opts,
        wavelengths,
        offsets,
        strategy
      )
    end
  end

  def solve_ppp_auto_init_fixed_with_strategy(source, _epochs, _strategy, _opts) do
    case EphemerisSource.observable_to_nif_term(source) do
      {:ok, _} -> {:error, :no_epochs}
      {:error, _} = err -> err
    end
  end

  defp solve_ppp_float_core(%SP3{handle: handle}, epochs, initial, weights, tropo, solve_opts, screen?) do
    case NIF.precise_positioning_solve_ppp_float(
           handle,
           core_epoch_terms(epochs, tropo),
           initial,
           {weights.code, weights.phase, weights.elevation_weighting?},
           {solve_opts.max_iterations, solve_opts.position_tolerance_m, solve_opts.clock_tolerance_m,
            solve_opts.ambiguity_tolerance_m, solve_opts.ztd_tolerance_m, solve_opts.elevation_cutoff_deg,
            solve_opts.estimate_residual_ionosphere?},
           core_tropo_term(tropo),
           core_corrections_term(tropo),
           screen?
         ) do
      {:ok, payload} -> {:ok, core_multi_solution(payload, epochs, tropo)}
      {:error, _reason} = err -> err
    end
  rescue
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, :precise_positioning_solve_ppp_float)
  end

  defp solve_ppp_float_detailed_core(%SP3{handle: handle}, epochs, initial, weights, tropo, solve_opts, screen?) do
    case NIF.precise_positioning_solve_ppp_float_detailed(
           handle,
           core_epoch_terms(epochs, tropo),
           initial,
           {weights.code, weights.phase, weights.elevation_weighting?},
           {solve_opts.max_iterations, solve_opts.position_tolerance_m, solve_opts.clock_tolerance_m,
            solve_opts.ambiguity_tolerance_m, solve_opts.ztd_tolerance_m, solve_opts.elevation_cutoff_deg,
            solve_opts.estimate_residual_ionosphere?},
           core_tropo_term(tropo),
           core_corrections_term(tropo),
           screen?
         ) do
      {:ok, payload} -> {:ok, core_multi_solution(payload, epochs, tropo)}
      {:error, _reason} = err -> err
    end
  rescue
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, :precise_positioning_solve_ppp_float_detailed)
  end

  defp solve_ppp_fixed_core(
         %SP3{handle: handle},
         epochs,
         float_payload,
         weights,
         tropo,
         solve_opts,
         integer_opts,
         wavelengths,
         offsets
       ) do
    case NIF.precise_positioning_solve_ppp_fixed(
           handle,
           core_epoch_terms(epochs, tropo),
           float_payload,
           {weights.code, weights.phase, weights.elevation_weighting?},
           {solve_opts.max_iterations, solve_opts.position_tolerance_m, solve_opts.clock_tolerance_m,
            solve_opts.ambiguity_tolerance_m, solve_opts.ztd_tolerance_m, solve_opts.elevation_cutoff_deg,
            solve_opts.estimate_residual_ionosphere?},
           core_tropo_term(tropo),
           core_corrections_term(tropo),
           {Map.to_list(wavelengths), Map.to_list(offsets), integer_opts.ratio_threshold}
         ) do
      {:ok, payload} -> {:ok, core_fixed_solution(payload, epochs, tropo)}
      {:error, _reason} = err -> err
    end
  rescue
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, :precise_positioning_solve_ppp_fixed)
  end

  defp solve_ppp_fixed_detailed_core(
         %SP3{handle: handle},
         epochs,
         float_payload,
         weights,
         tropo,
         solve_opts,
         integer_opts,
         wavelengths,
         offsets
       ) do
    case NIF.precise_positioning_solve_ppp_fixed_detailed(
           handle,
           core_epoch_terms(epochs, tropo),
           float_payload,
           {weights.code, weights.phase, weights.elevation_weighting?},
           {solve_opts.max_iterations, solve_opts.position_tolerance_m, solve_opts.clock_tolerance_m,
            solve_opts.ambiguity_tolerance_m, solve_opts.ztd_tolerance_m, solve_opts.elevation_cutoff_deg,
            solve_opts.estimate_residual_ionosphere?},
           core_tropo_term(tropo),
           core_corrections_term(tropo),
           {Map.to_list(wavelengths), Map.to_list(offsets), integer_opts.ratio_threshold}
         ) do
      {:ok, payload} -> {:ok, core_fixed_solution(payload, epochs, tropo)}
      {:error, _reason} = err -> err
    end
  rescue
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, :precise_positioning_solve_ppp_fixed_detailed)
  end

  defp solve_ppp_auto_init_float_core(source_term, epochs, auto_init, weights, tropo, solve_opts, screen?) do
    case NifCallback.call(
           NIF.precise_positioning_solve_ppp_auto_init_float(
             source_term,
             core_epoch_terms(epochs, tropo),
             auto_init,
             {weights.code, weights.phase, weights.elevation_weighting?},
             {solve_opts.max_iterations, solve_opts.position_tolerance_m, solve_opts.clock_tolerance_m,
              solve_opts.ambiguity_tolerance_m, solve_opts.ztd_tolerance_m, solve_opts.elevation_cutoff_deg,
              solve_opts.estimate_residual_ionosphere?},
             core_tropo_term(tropo),
             core_corrections_term(tropo),
             screen?
           )
         ) do
      {:ok, payload} -> {:ok, core_multi_solution(payload, epochs, tropo)}
      {:error, _reason} = err -> err
    end
  rescue
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, :precise_positioning_solve_ppp_auto_init_float)
  end

  defp solve_ppp_auto_init_fixed_core(
         source_term,
         epochs,
         auto_init,
         weights,
         tropo,
         solve_opts,
         screen?,
         integer_opts,
         wavelengths,
         offsets
       ) do
    case NifCallback.call(
           NIF.precise_positioning_solve_ppp_auto_init_fixed(
             source_term,
             core_epoch_terms(epochs, tropo),
             auto_init,
             {weights.code, weights.phase, weights.elevation_weighting?},
             {solve_opts.max_iterations, solve_opts.position_tolerance_m, solve_opts.clock_tolerance_m,
              solve_opts.ambiguity_tolerance_m, solve_opts.ztd_tolerance_m, solve_opts.elevation_cutoff_deg,
              solve_opts.estimate_residual_ionosphere?},
             core_tropo_term(tropo),
             core_corrections_term(tropo),
             screen?,
             {Map.to_list(wavelengths), Map.to_list(offsets), integer_opts.ratio_threshold}
           )
         ) do
      {:ok, payload} -> {:ok, core_fixed_solution(payload, epochs, tropo)}
      {:error, _reason} = err -> err
    end
  rescue
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, :precise_positioning_solve_ppp_auto_init_fixed)
  end

  defp solve_ppp_auto_init_float_with_strategy_core(
         source_term,
         epochs,
         auto_init,
         weights,
         tropo,
         solve_opts,
         screen?,
         strategy
       ) do
    case NifCallback.call(
           NIF.precise_positioning_solve_ppp_auto_init_float_with_strategy(
             source_term,
             core_epoch_terms(epochs, tropo),
             auto_init,
             {weights.code, weights.phase, weights.elevation_weighting?},
             {solve_opts.max_iterations, solve_opts.position_tolerance_m, solve_opts.clock_tolerance_m,
              solve_opts.ambiguity_tolerance_m, solve_opts.ztd_tolerance_m, solve_opts.elevation_cutoff_deg,
              solve_opts.estimate_residual_ionosphere?},
             core_tropo_term(tropo),
             core_corrections_term(tropo),
             screen?,
             Atom.to_string(strategy)
           )
         ) do
      {:ok, payload} -> {:ok, core_multi_solution(payload, epochs, tropo)}
      {:error, _reason} = err -> err
    end
  rescue
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, :precise_positioning_solve_ppp_auto_init_float_with_strategy)
  end

  defp solve_ppp_auto_init_fixed_with_strategy_core(
         source_term,
         epochs,
         auto_init,
         weights,
         tropo,
         solve_opts,
         screen?,
         integer_opts,
         wavelengths,
         offsets,
         strategy
       ) do
    case NifCallback.call(
           NIF.precise_positioning_solve_ppp_auto_init_fixed_with_strategy(
             source_term,
             core_epoch_terms(epochs, tropo),
             auto_init,
             {weights.code, weights.phase, weights.elevation_weighting?},
             {solve_opts.max_iterations, solve_opts.position_tolerance_m, solve_opts.clock_tolerance_m,
              solve_opts.ambiguity_tolerance_m, solve_opts.ztd_tolerance_m, solve_opts.elevation_cutoff_deg,
              solve_opts.estimate_residual_ionosphere?},
             core_tropo_term(tropo),
             core_corrections_term(tropo),
             screen?,
             {Map.to_list(wavelengths), Map.to_list(offsets), integer_opts.ratio_threshold},
             Atom.to_string(strategy)
           )
         ) do
      {:ok, payload} -> {:ok, core_fixed_solution(payload, epochs, tropo)}
      {:error, _reason} = err -> err
    end
  rescue
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, :precise_positioning_solve_ppp_auto_init_fixed_with_strategy)
  end

  defp auto_init_strategy(:reference), do: {:ok, :reference}
  defp auto_init_strategy(:canonical), do: {:ok, :canonical}
  defp auto_init_strategy(_strategy), do: {:error, {:invalid_option, :strategy}}

  defp velocity_observation_terms(observations) do
    Enum.reduce_while(observations, {:ok, []}, fn observation, {:ok, terms} ->
      case velocity_observation_term(observation) do
        {:ok, term} -> {:cont, {:ok, [term | terms]}}
        {:error, _reason} = error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, terms} -> {:ok, Enum.reverse(terms)}
      error -> error
    end
  end

  defp velocity_observation_term(%{
         satellite_id: satellite_id,
         satellite_position_m: position,
         satellite_velocity_m_s: velocity,
         measured_range_rate_m_s: measured,
         sigma_m_s: sigma,
         satellite_clock_drift_m_s: clock_drift
       })
       when is_binary(satellite_id) and is_number(measured) and is_number(sigma) and is_number(clock_drift) do
    with :ok <- validate_velocity_satellite_id(satellite_id),
         {:ok, position} <- velocity_vec3(position, :satellite_position_m),
         {:ok, velocity} <- velocity_vec3(velocity, :satellite_velocity_m_s) do
      {:ok, {satellite_id, position, velocity, measured / 1.0, sigma / 1.0, clock_drift / 1.0}}
    end
  end

  defp velocity_observation_term(_observation), do: {:error, {:invalid_input, :velocity_observation}}

  defp validate_velocity_satellite_id(satellite_id) do
    case CoreTypes.parse_sat_id(satellite_id) do
      {:ok, _system, _prn} -> :ok
      {:error, _reason} -> {:error, {:invalid_input, :satellite_id}}
    end
  end

  defp receiver_velocity_state_term(%{position_m: position, velocity_m_s: velocity, clock_drift_m_s: clock_drift})
       when is_number(clock_drift) do
    with {:ok, position} <- velocity_vec3(position, :position_m),
         {:ok, velocity} <- velocity_vec3(velocity, :velocity_m_s) do
      {:ok, {position, velocity, clock_drift / 1.0}}
    end
  end

  defp receiver_velocity_state_term(_state), do: {:error, {:invalid_input, :receiver_state}}

  defp velocity_vec3({x, y, z}, _field) when is_number(x) and is_number(y) and is_number(z),
    do: {:ok, {x / 1.0, y / 1.0, z / 1.0}}

  defp velocity_vec3(_value, field), do: {:error, {:invalid_input, field}}

  defp velocity_config_term(%{minimum_observations: minimum} = config) when is_integer(minimum) and minimum >= 0 do
    with {:ok, robust} <- velocity_robust_config_term(Map.get(config, :robust)) do
      {:ok, {minimum, robust}}
    end
  end

  defp velocity_config_term(_config), do: {:error, {:invalid_input, :velocity_config}}

  defp velocity_robust_config_term(nil), do: {:ok, nil}

  defp velocity_robust_config_term(%{
         huber_k: huber_k,
         scale_floor_m_s: scale_floor,
         max_outer: max_outer,
         outer_tol_m_s: outer_tol
       })
       when is_number(huber_k) and is_number(scale_floor) and is_integer(max_outer) and max_outer >= 0 and
              is_number(outer_tol) do
    {:ok, {huber_k / 1.0, scale_floor / 1.0, max_outer, outer_tol / 1.0}}
  end

  defp velocity_robust_config_term(_config), do: {:error, {:invalid_input, :velocity_robust_config}}

  defp decode_velocity_robust_config(nil), do: nil

  defp decode_velocity_robust_config({huber_k, scale_floor_m_s, max_outer, outer_tol_m_s}) do
    %{
      huber_k: huber_k,
      scale_floor_m_s: scale_floor_m_s,
      max_outer: max_outer,
      outer_tol_m_s: outer_tol_m_s
    }
  end

  @no_initial_guess {0.0, 0.0, 0.0, 0.0}
  @spp_policy_keys [
    :max_pdop,
    :max_gdop,
    :min_plausible_radius_m,
    :max_plausible_radius_m,
    :max_converged_residual_rms_m,
    :coarse_search
  ]

  # The troposphere of the start is `nil` where it is not stated: the core then
  # follows the troposphere of the solve.
  defp auto_init_term(opts) do
    with {:ok, initial_guess} <- auto_init_guess(Keyword.get(opts, :initial_guess)),
         {:ok, spp_initial_guess} <- auto_init_spp_guess(Keyword.get(opts, :spp_initial_guess)),
         {:ok, spp_troposphere} <- auto_init_spp_troposphere(Keyword.get(opts, :spp_troposphere)),
         {:ok, met} <- auto_init_met(Keyword.get(opts, :spp_met)),
         {:ok, limits, coarse_search_seeds} <- auto_init_policy(Keyword.get(opts, :spp_policy, [])),
         :ok <- auto_init_in_use(opts, initial_guess) do
      {:ok, {initial_guess, spp_initial_guess, spp_troposphere, met, limits, coarse_search_seeds}}
    end
  end

  # An initial guess takes the place of the point solves that would give one, and
  # their meteorology belongs to their troposphere.
  defp auto_init_in_use(opts, guess) when guess != nil do
    # `false` is what happens without the point solves, and leaves the meteorology in place.
    troposphere = if opts[:spp_troposphere] == false, do: [], else: [:spp_met, :spp_troposphere]
    OptionKeys.idle(opts, [spp_initial_guess: @no_initial_guess, spp_policy: []] ++ troposphere)
  end

  defp auto_init_in_use(opts, nil) do
    if opts[:spp_troposphere] == true or (opts[:spp_troposphere] == nil and opts[:troposphere] == false),
      do: :ok,
      else: OptionKeys.needs(opts, [:spp_met], :spp_troposphere)
  end

  defp auto_init_policy(policy) do
    with {:ok, policy} <- OptionKeys.nested(policy, @spp_policy_keys, false), do: Inputs.solve_policy(policy)
  end

  defp auto_init_guess(nil), do: {:ok, nil}

  defp auto_init_guess({x, y, z, clock_m}) when is_number(x) and is_number(y) and is_number(z) and is_number(clock_m),
    do: {:ok, {{x / 1.0, y / 1.0, z / 1.0}, clock_m / 1.0}}

  defp auto_init_guess(%{position: {x, y, z}, clock_m: clock_m})
       when is_number(x) and is_number(y) and is_number(z) and is_number(clock_m),
       do: {:ok, {{x / 1.0, y / 1.0, z / 1.0}, clock_m / 1.0}}

  defp auto_init_guess(_guess), do: {:error, :invalid_initial_guess}

  defp auto_init_spp_guess(nil), do: {:ok, @no_initial_guess}

  defp auto_init_spp_guess({x, y, z, b}) when is_number(x) and is_number(y) and is_number(z) and is_number(b),
    do: {:ok, {x / 1.0, y / 1.0, z / 1.0, b / 1.0}}

  defp auto_init_spp_guess(_guess), do: {:error, :invalid_initial_guess}

  defp auto_init_spp_troposphere(value) when is_boolean(value) or value == nil, do: {:ok, value}
  defp auto_init_spp_troposphere(_value), do: {:error, {:invalid_option, :spp_troposphere}}

  defp auto_init_met(nil), do: {:ok, nil}

  defp auto_init_met(met) do
    with {:ok, met} <- OptionKeys.nested(met, [:pressure_hpa, :temperature_k, :relative_humidity]),
         {:ok, _stated?} <- CoreDefaults.solve_weather(met) do
      case met do
        met when met == %{} ->
          {:ok, nil}

        %{pressure_hpa: p, temperature_k: t, relative_humidity: rh}
        when is_number(p) and is_number(t) and is_number(rh) ->
          {:ok, {p / 1.0, t / 1.0, rh / 1.0}}

        _incomplete ->
          {:error, {:invalid_option, :spp_met}}
      end
    end
  end

  # --- input normalization -------------------------------------------------

  defp ensure_nonempty([]), do: {:error, :no_observations}
  defp ensure_nonempty(_), do: :ok

  defp normalize_observations(observations) do
    with {:ok, normalized} <-
           CoreObservations.normalize_code_phase(observations,
             container: :list,
             sort?: true,
             include_raw?: true,
             lli: :none
           ),
         :ok <- validate_observation_extras(normalized) do
      {:ok, normalized}
    end
  end

  defp validate_observation_extras(observations) do
    Enum.reduce_while(observations, :ok, fn obs, :ok ->
      raw = Map.get(obs, :raw, obs)
      channel = observation_glonass_channel(obs, raw)

      with {:ok, _} <- PPPCorrections.normalize_glonass_channel(channel),
           :ok <- validate_optional_frequency(raw, :f1_hz),
           :ok <- validate_optional_frequency(raw, :f2_hz) do
        {:cont, :ok}
      else
        {:error, _} = err -> {:halt, err}
      end
    end)
  end

  defp validate_optional_frequency(raw, key) when is_map(raw) do
    case Map.get(raw, key) do
      nil -> :ok
      value -> with {:ok, _} <- Numbers.finite_float(value, on_error: fn _ -> {:invalid_field, key, value} end), do: :ok
    end
  end

  defp validate_optional_frequency(_raw, _key), do: :ok

  defp ensure_enough(obs) when length(obs) >= 4, do: :ok
  defp ensure_enough(obs), do: {:error, {:too_few_satellites, length(obs), 4}}

  defp normalize_epoch_observations([]), do: {:error, :no_epochs}

  defp normalize_epoch_observations(epoch_observations) do
    epoch_observations
    |> Enum.reduce_while({:ok, [], MapSet.new()}, fn entry, {:ok, acc, seen} ->
      case normalize_epoch_entry(entry) do
        {:ok, epoch, observations} ->
          if MapSet.member?(seen, epoch) do
            {:halt, {:error, {:duplicate_epoch, epoch}}}
          else
            with {:ok, obs} <- normalize_observations(observations),
                 :ok <- ensure_epoch_enough(epoch, obs) do
              {:cont, {:ok, [%{epoch: epoch, observations: obs} | acc], MapSet.put(seen, epoch)}}
            else
              {:error, _} = err -> {:halt, err}
            end
          end

        {:error, _} = err ->
          {:halt, err}
      end
    end)
    |> case do
      {:ok, acc, _seen} ->
        {:ok, Enum.sort_by(acc, &NaiveDateTime.to_iso8601(&1.epoch))}

      {:error, _} = err ->
        err
    end
  end

  defp normalize_epoch_entry(%{epoch: %NaiveDateTime{} = epoch, observations: observations}) when is_list(observations),
    do: {:ok, epoch, observations}

  defp normalize_epoch_entry({%NaiveDateTime{} = epoch, observations}) when is_list(observations),
    do: {:ok, epoch, observations}

  defp normalize_epoch_entry(entry), do: {:error, {:invalid_epoch_observations, entry}}

  defp ensure_epoch_enough(_epoch, obs) when length(obs) >= 4, do: :ok

  defp ensure_epoch_enough(epoch, obs), do: {:error, {:too_few_epoch_observations, epoch, length(obs), 4}}

  defp ensure_multi_enough(epochs, _tropo) when length(epochs) < 2, do: {:error, {:too_few_epochs, length(epochs), 2}}

  defp ensure_multi_enough(epochs, tropo) do
    n_epochs = length(epochs)
    n_sats = length(multi_satellite_ids(epochs))
    n_observations = multi_observation_count(epochs)
    equations = 2 * n_observations
    unknowns = 3 + n_epochs + ztd_unknown_count(tropo) + tropo_gradient_unknown_count(tropo) + n_sats

    cond do
      n_sats < 4 ->
        {:error, {:too_few_satellites, n_sats, 4}}

      equations < unknowns ->
        {:error, {:too_few_equations, equations, unknowns}}

      true ->
        :ok
    end
  end

  # The noise of each kind is stated as a standard deviation or as its weight.
  defp weights(opts) do
    elevation_weighting = Keyword.get(opts, :elevation_weighting, false)

    with :ok <- one_noise(opts, :code_sigma_m, :code_weight),
         :ok <- one_noise(opts, :phase_sigma_m, :phase_weight),
         {:ok, code_sigma} <- sigma(opts, :code_sigma_m, @default_code_sigma_m),
         {:ok, phase_sigma} <- sigma(opts, :phase_sigma_m, @default_phase_sigma_m),
         {:ok, {code, phase}} <- NIF.precise_positioning_weights_from_sigmas(code_sigma, phase_sigma),
         {:ok, code} <- weight(opts, :code_weight, code),
         {:ok, phase} <- weight(opts, :phase_weight, phase) do
      if is_boolean(elevation_weighting),
        do: {:ok, %{code: code, phase: phase, elevation_weighting?: elevation_weighting}},
        else: {:error, {:invalid_option, :elevation_weighting}}
    end
  end

  defp one_noise(opts, sigma, weight) do
    if opts[sigma] != nil and opts[weight] != nil,
      do: {:error, {:incompatible_options, [sigma, weight]}},
      else: :ok
  end

  defp sigma(opts, key, default) do
    case Numbers.finite_float(Keyword.get(opts, key, default), on_error: fn _ -> {:invalid_sigma, key} end) do
      {:ok, sigma} when sigma <= 0.0 -> {:error, {:invalid_sigma, key}}
      result -> result
    end
  end

  defp weight(opts, key, default) do
    case Numbers.finite_float(Keyword.get(opts, key, default), on_error: fn _ -> {:invalid_option, key} end) do
      {:ok, weight} when weight <= 0.0 -> {:error, {:invalid_option, key}}
      result -> result
    end
  end

  defp solve_options(opts) do
    max_iterations = Keyword.get(opts, :max_iterations, CoreDefaults.get(:ppp, :max_iterations))
    pos_tol = Keyword.get(opts, :position_tolerance_m, CoreDefaults.get(:ppp, :position_tolerance_m))
    clock_tol = Keyword.get(opts, :clock_tolerance_m, CoreDefaults.get(:ppp, :clock_tolerance_m))
    ambiguity_tol = Keyword.get(opts, :ambiguity_tolerance_m, CoreDefaults.get(:ppp, :position_tolerance_m))
    ztd_tol = Keyword.get(opts, :ztd_tolerance_m, CoreDefaults.get(:ppp, :ztd_tolerance_m))
    elevation_cutoff = Keyword.get(opts, :elevation_cutoff_deg)
    estimate_residual_ionosphere = Keyword.get(opts, :estimate_residual_ionosphere, false)

    cond do
      not is_integer(max_iterations) or max_iterations < 1 ->
        {:error, {:invalid_option, :max_iterations}}

      not is_number(pos_tol) or pos_tol < 0.0 ->
        {:error, {:invalid_option, :position_tolerance_m}}

      not is_number(clock_tol) or clock_tol < 0.0 ->
        {:error, {:invalid_option, :clock_tolerance_m}}

      not is_number(ambiguity_tol) or ambiguity_tol < 0.0 ->
        {:error, {:invalid_option, :ambiguity_tolerance_m}}

      not is_number(ztd_tol) or ztd_tol < 0.0 ->
        {:error, {:invalid_option, :ztd_tolerance_m}}

      not valid_elevation_cutoff?(elevation_cutoff) ->
        {:error, {:invalid_option, :elevation_cutoff_deg}}

      estimate_residual_ionosphere not in [true, false] ->
        {:error, {:invalid_option, :estimate_residual_ionosphere}}

      true ->
        {:ok,
         %{
           max_iterations: max_iterations,
           position_tolerance_m: pos_tol / 1.0,
           clock_tolerance_m: clock_tol / 1.0,
           ambiguity_tolerance_m: ambiguity_tol / 1.0,
           ztd_tolerance_m: ztd_tol / 1.0,
           elevation_cutoff_deg: normalize_elevation_cutoff(elevation_cutoff),
           estimate_residual_ionosphere?: estimate_residual_ionosphere
         }}
    end
  end

  # Detailed calls leave semantic range validation to the core so its stable
  # field/reason pair can cross the boundary. Shape/type failures remain host
  # boundary errors and never reach the NIF.
  defp solve_options_detailed(opts) do
    max_iterations = Keyword.get(opts, :max_iterations, CoreDefaults.get(:ppp, :max_iterations))
    pos_tol = Keyword.get(opts, :position_tolerance_m, CoreDefaults.get(:ppp, :position_tolerance_m))
    clock_tol = Keyword.get(opts, :clock_tolerance_m, CoreDefaults.get(:ppp, :clock_tolerance_m))
    ambiguity_tol = Keyword.get(opts, :ambiguity_tolerance_m, CoreDefaults.get(:ppp, :position_tolerance_m))
    ztd_tol = Keyword.get(opts, :ztd_tolerance_m, CoreDefaults.get(:ppp, :ztd_tolerance_m))
    elevation_cutoff = Keyword.get(opts, :elevation_cutoff_deg)
    estimate_residual_ionosphere = Keyword.get(opts, :estimate_residual_ionosphere, false)

    if is_integer(max_iterations) and max_iterations >= 0 and is_number(pos_tol) and is_number(clock_tol) and
         is_number(ambiguity_tol) and is_number(ztd_tol) and
         (is_nil(elevation_cutoff) or is_number(elevation_cutoff)) and
         estimate_residual_ionosphere in [true, false] do
      {:ok,
       %{
         max_iterations: max_iterations,
         position_tolerance_m: pos_tol / 1.0,
         clock_tolerance_m: clock_tol / 1.0,
         ambiguity_tolerance_m: ambiguity_tol / 1.0,
         ztd_tolerance_m: ztd_tol / 1.0,
         elevation_cutoff_deg: normalize_elevation_cutoff(elevation_cutoff),
         estimate_residual_ionosphere?: estimate_residual_ionosphere
       }}
    else
      {:error, {:invalid_option, :solve_options}}
    end
  end

  defp valid_elevation_cutoff?(nil), do: true
  defp valid_elevation_cutoff?(value) when is_number(value), do: value >= -90.0 and value <= 90.0
  defp valid_elevation_cutoff?(_value), do: false

  defp normalize_elevation_cutoff(nil), do: nil
  defp normalize_elevation_cutoff(value), do: value / 1.0

  defp integer_options(opts) do
    ratio = Keyword.get(opts, :integer_ratio_threshold, CoreDefaults.get(:ppp, :integer_ratio_threshold))

    box_option = Enum.find([:integer_search_radius_cycles, :integer_candidate_limit], &Keyword.has_key?(opts, &1))

    cond do
      # The LAMBDA search has no box and no candidate limit.
      box_option != nil ->
        {:error, {:unsupported_option, box_option, :lambda_search}}

      # The core refuses a threshold between 0 and 1.
      not is_number(ratio) ->
        {:error, {:invalid_option, :integer_ratio_threshold}}

      true ->
        {:ok, %{ratio_threshold: ratio / 1.0}}
    end
  end

  # Parse the troposphere config and fold in the per-one-way-range correction
  # config under `:corrections`, so the single bundle threads to every
  # build/residual site (all of which already carry `tropo`) and into the shared
  # `range_corrections_m/7` chokepoint.
  defp troposphere_options(opts) do
    with {:ok, tropo} <- base_troposphere_options(opts),
         {:ok, corrections} <- corrections_options(opts) do
      {:ok, Map.put(tropo, :corrections, corrections)}
    end
  end

  defp base_troposphere_options(opts) do
    estimate_ztd = Keyword.get(opts, :estimate_ztd, false)
    estimate_tropo_gradients = Keyword.get(opts, :estimate_tropo_gradients, false)

    case Keyword.get(opts, :troposphere, false) do
      false ->
        estimation = [
          ztd_tolerance_m: CoreDefaults.get(:ppp, :ztd_tolerance_m),
          estimate_ztd: false,
          estimate_tropo_gradients: false
        ]

        with :ok <-
               OptionKeys.needs(
                 opts,
                 [{:tropo_mapping, :niell}, :pressure_hpa, :temperature_k, :relative_humidity],
                 :troposphere
               ),
             :ok <- OptionKeys.idle(opts, estimation),
             do: {:ok, %{enabled?: false, met: nil, estimate_ztd?: false, estimate_tropo_gradients?: false}}

      true ->
        pressure = opts[:pressure_hpa]
        temperature = opts[:temperature_k]
        humidity = opts[:relative_humidity]
        mapping = Keyword.get(opts, :tropo_mapping, :niell)

        cond do
          pressure != nil and (not is_number(pressure) or pressure <= 0.0) ->
            {:error, {:invalid_option, :pressure_hpa}}

          temperature != nil and (not is_number(temperature) or temperature <= 0.0) ->
            {:error, {:invalid_option, :temperature_k}}

          humidity != nil and (not is_number(humidity) or humidity < 0.0 or humidity > 1.0) ->
            {:error, {:invalid_option, :relative_humidity}}

          estimate_ztd not in [true, false] ->
            {:error, {:invalid_option, :estimate_ztd}}

          estimate_tropo_gradients not in [true, false] ->
            {:error, {:invalid_option, :estimate_tropo_gradients}}

          not valid_tropo_mapping?(mapping) ->
            {:error, {:invalid_option, :tropo_mapping}}

          not estimate_ztd and not OptionKeys.agrees?(opts[:ztd_tolerance_m], CoreDefaults.get(:ppp, :ztd_tolerance_m)) ->
            {:error, {:invalid_option, :ztd_tolerance_m}}

          true ->
            with {:ok, stated?} <- CoreDefaults.stated_weather(opts) do
              {:ok,
               %{
                 enabled?: true,
                 estimate_ztd?: estimate_ztd,
                 estimate_tropo_gradients?: estimate_tropo_gradients,
                 mapping: mapping,
                 met: if(stated?, do: {pressure / 1.0, temperature / 1.0, humidity / 1.0})
               }}
            end
        end

      _other ->
        {:error, {:invalid_option, :troposphere}}
    end
  end

  # The tropospheric mapping selection (default Niell): `:niell`, or
  # `{:vmf1, samples}` with a non-empty list of `%{mjd:, ah:, aw:}` site-wise
  # VMF1 `a`-coefficient samples (the core validates ordering and positivity).
  defp valid_tropo_mapping?(:niell), do: true

  defp valid_tropo_mapping?({:vmf1, samples}) when is_list(samples) and samples != [] do
    Enum.all?(samples, fn
      %{mjd: mjd, ah: ah, aw: aw} -> is_number(mjd) and is_number(ah) and is_number(aw)
      _ -> false
    end)
  end

  defp valid_tropo_mapping?(_other), do: false

  # Per-one-way-range correction configuration, parsed once per solve and
  # threaded alongside the troposphere config to every build/residual site that
  # calls `range_corrections_m/7`.
  #
  #   * `:receiver_antenna` - `%{antenna: %Antex.Antenna{}, freq1: "G01",
  #     freq2: "G02"}` applies the receiver PCO/PCV as the ionosphere-free
  #     combination of the two single-frequency corrections. `nil` (default)
  #     applies no antenna correction.
  #   * `:satellite_clock_relativity` - `true` adds the eccentricity
  #     -2*dot(r_sat, v_sat)/c^2 term to the satellite clock. IGS final SP3/CLK
  #     products EXCLUDE this term, so it must be applied here in the forward
  #     model; broadcast ephemeris already carries it (do not double-apply).
  #     Default `false`.
  defp corrections_options(opts) do
    with {:ok, receiver_antenna} <- receiver_antenna_option(opts),
         {:ok, sat_clock_relativity?} <- sat_clock_relativity_option(opts),
         {:ok, satellite_clock} <- satellite_clock_option(opts),
         {:ok, solid_earth_tide?} <- solid_earth_tide_option(opts),
         {:ok, phase_windup?} <- phase_windup_option(opts),
         {:ok, satellite_antenna} <- satellite_antenna_option(opts),
         {:ok, pole_tide} <- PPPCorrections.normalize_pole_tide_option(Keyword.get(opts, :pole_tide)),
         {:ok, ocean_loading} <- PPPCorrections.normalize_ocean_loading_option(Keyword.get(opts, :ocean_loading)),
         {:ok, code_bias} <- PPPCorrections.normalize_code_bias_option(Keyword.get(opts, :code_bias)) do
      {:ok,
       %{
         receiver_antenna: receiver_antenna,
         sat_clock_relativity?: sat_clock_relativity?,
         satellite_clock: satellite_clock,
         solid_earth_tide?: solid_earth_tide?,
         phase_windup?: phase_windup?,
         satellite_antenna: satellite_antenna,
         pole_tide: pole_tide,
         ocean_loading: ocean_loading,
         code_bias: code_bias,
         # Filled in by the solve entry after the arc + seed are known.
         precomputed: nil
       }}
    end
  end

  defp solid_earth_tide_option(opts) do
    case Keyword.get(opts, :solid_earth_tide, false) do
      v when is_boolean(v) -> {:ok, v}
      _ -> {:error, {:invalid_option, :solid_earth_tide}}
    end
  end

  defp phase_windup_option(opts) do
    case Keyword.get(opts, :phase_windup, false) do
      v when is_boolean(v) -> {:ok, v}
      _ -> {:error, {:invalid_option, :phase_windup}}
    end
  end

  # Satellite antenna PCO/PCV source: %{antex: %Antex{}, freq1: "G01", freq2:
  # "G02"}. The PCO is projected onto the satellite->receiver line of sight,
  # iono-free-combined, plus the nadir PCV, through the shared chokepoint.
  defp satellite_antenna_option(opts) do
    case Keyword.get(opts, :satellite_antenna) do
      nil ->
        {:ok, nil}

      %{antex: %Antex{} = antex, freq1: f1, freq2: f2}
      when is_binary(f1) and is_binary(f2) ->
        with {:ok, _hz1} <- AntennaTerms.frequency_hz(f1),
             {:ok, _hz2} <- AntennaTerms.frequency_hz(f2) do
          {:ok, %{antex: antex, freq1: f1, freq2: f2}}
        end

      _ ->
        {:error, {:invalid_option, :satellite_antenna}}
    end
  end

  defp receiver_antenna_option(opts) do
    case Keyword.get(opts, :receiver_antenna) do
      nil ->
        {:ok, nil}

      %{antenna: %Antex.Antenna{} = antenna, freq1: f1, freq2: f2}
      when is_binary(f1) and is_binary(f2) ->
        with {:ok, hz1} <- AntennaTerms.frequency_hz(f1),
             {:ok, hz2} <- AntennaTerms.frequency_hz(f2),
             {:ok, gamma} <- IonosphereFree.gamma(hz1, hz2) do
          {:ok, %{antenna: antenna, freq1: f1, freq2: f2, gamma: gamma}}
        else
          {:error, {:unsupported_frequency, _frequency}} = err -> err
          _ -> {:error, {:invalid_option, :receiver_antenna}}
        end

      _ ->
        {:error, {:invalid_option, :receiver_antenna}}
    end
  end

  defp sat_clock_relativity_option(opts) do
    case Keyword.get(opts, :satellite_clock_relativity, false) do
      v when is_boolean(v) -> {:ok, v}
      _ -> {:error, {:invalid_option, :satellite_clock_relativity}}
    end
  end

  # A precise RINEX clock product (`Sidereon.GNSS.RINEX.Clock`) whose finer-cadence
  # satellite clocks are preferred over the SP3-interpolated clock through the
  # shared range-corrections chokepoint. `nil` (default) keeps the SP3 clock.
  defp satellite_clock_option(opts) do
    case Keyword.get(opts, :satellite_clock) do
      nil -> {:ok, nil}
      %Clock{} = clock -> {:ok, clock}
      _ -> {:error, {:invalid_option, :satellite_clock}}
    end
  end

  defp ambiguity_wavelengths(sat_ids, opts) do
    case Keyword.fetch(opts, :ambiguity_wavelength_m) do
      {:ok, wavelength} when is_number(wavelength) and wavelength > 0.0 ->
        {:ok, Map.new(sat_ids, &{&1, wavelength / 1.0})}

      {:ok, wavelength_by_sat} when is_map(wavelength_by_sat) ->
        sat_ids
        |> Enum.reduce_while({:ok, %{}}, fn sat, {:ok, acc} ->
          case Map.fetch(wavelength_by_sat, sat) do
            {:ok, value} when is_number(value) and value > 0.0 ->
              {:cont, {:ok, Map.put(acc, sat, value / 1.0)}}

            _ ->
              {:halt, {:error, {:invalid_ambiguity_wavelength, sat}}}
          end
        end)

      {:ok, _other} ->
        {:error, {:invalid_option, :ambiguity_wavelength_m}}

      :error ->
        {:error, :ambiguity_wavelength_required}
    end
  end

  defp ambiguity_offsets(sat_ids, opts) do
    case Keyword.fetch(opts, :ambiguity_offset_m) do
      {:ok, offset} when is_number(offset) ->
        {:ok, Map.new(sat_ids, &{&1, offset / 1.0})}

      {:ok, offset_by_sat} when is_map(offset_by_sat) ->
        sat_ids
        |> Enum.reduce_while({:ok, %{}}, fn sat, {:ok, acc} ->
          case Map.fetch(offset_by_sat, sat) do
            {:ok, value} when is_number(value) ->
              {:cont, {:ok, Map.put(acc, sat, value / 1.0)}}

            _ ->
              {:halt, {:error, {:invalid_ambiguity_offset, sat}}}
          end
        end)

      {:ok, _other} ->
        {:error, {:invalid_option, :ambiguity_offset_m}}

      :error ->
        {:ok, Map.new(sat_ids, &{&1, 0.0})}
    end
  end

  defp ambiguity_id(obs), do: Map.get(obs, :ambiguity_id, obs.satellite_id)

  # --- initialization ------------------------------------------------------

  defp initial_state(sp3, obs, epoch, opts) do
    case Keyword.fetch(opts, :initial_guess) do
      {:ok, guess} ->
        with :ok <- OptionKeys.idle(opts, spp_initial_guess: @no_initial_guess),
             {:ok, {x, y, z, clock_m}} <- normalize_guess(guess) do
          {:ok, state_from_guess(obs, {x, y, z}, clock_m)}
        end

      :error ->
        spp_seed(sp3, obs, epoch, opts)
    end
  end

  defp normalize_guess({x, y, z, clock_m}) when is_number(x) and is_number(y) and is_number(z) and is_number(clock_m),
    do: {:ok, {x / 1.0, y / 1.0, z / 1.0, clock_m / 1.0}}

  defp normalize_guess(_guess), do: {:error, :invalid_initial_guess}

  defp state_from_guess(obs, position, clock_m) do
    ambiguities =
      Map.new(obs, fn o ->
        {ambiguity_id(o), o.phase_m - o.code_m}
      end)

    %{position: position, clock_m: clock_m, ambiguities: ambiguities}
  end

  defp spp_seed(sp3, obs, epoch, opts) do
    observations = Enum.map(obs, &{&1.satellite_id, &1.code_m})
    spp_initial = Keyword.get(opts, :spp_initial_guess, @no_initial_guess)

    case Positioning.solve(sp3, observations, epoch, spp_seed_options(opts, spp_initial)) do
      {:ok, sol} ->
        pos = {sol.position.x_m, sol.position.y_m, sol.position.z_m}
        state = state_from_guess(obs, pos, sol.rx_clock_s * Constants.speed_of_light_m_s())
        {:ok, state}

      {:error, reason} ->
        {:error, {:code_seed_failed, reason}}
    end
  end

  # The seed takes the troposphere of the PPP solve, whose code is ionosphere-free.
  defp spp_seed_options(opts, initial_guess) do
    opts
    |> Keyword.take([:troposphere, :pressure_hpa, :temperature_k, :relative_humidity])
    |> Keyword.put_new(:troposphere, false)
    |> Keyword.merge(ionosphere: false, initial_guess: initial_guess, with_geodetic: false)
  end

  defp ztd_unknown_count(%{estimate_ztd?: true}), do: 1
  defp ztd_unknown_count(_tropo), do: 0

  defp tropo_gradient_unknown_count(%{estimate_tropo_gradients?: true}), do: 2
  defp tropo_gradient_unknown_count(_tropo), do: 0

  defp ensure_single_epoch_troposphere(%{estimate_ztd?: true}), do: {:error, {:invalid_option, :estimate_ztd}}

  defp ensure_single_epoch_troposphere(%{estimate_tropo_gradients?: true}),
    do: {:error, {:invalid_option, :estimate_tropo_gradients}}

  defp ensure_single_epoch_troposphere(_tropo), do: :ok

  defp residual_screen_option(opts) do
    case Keyword.get(opts, :residual_screen, false) do
      v when is_boolean(v) -> {:ok, v}
      _ -> {:error, {:invalid_option, :residual_screen}}
    end
  end

  defp multi_satellite_ids(epochs) do
    epochs
    |> Enum.flat_map(& &1.observations)
    |> Enum.map(&ambiguity_id/1)
    |> Enum.uniq()
    |> Enum.sort()
  end

  defp multi_observation_count(epochs) do
    Enum.reduce(epochs, 0, fn epoch, acc -> acc + length(epoch.observations) end)
  end
end

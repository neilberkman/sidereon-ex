defmodule Sidereon.GNSS.Positioning do
  @moduledoc """
  GNSS single-point positioning (SPP): recover a receiver position, clock bias,
  and geometry diagnostics from one epoch of pseudorange observations.

  This is the Elixir surface over the `sidereon-core` SPP solver. Given an
  ephemeris source (`t:Sidereon.GNSS.EphemerisSource.t/0`), a set of
  pseudoranges, the receive epoch and the parameters of the atmosphere, it
  runs the transmit-time iteration and trust-region least-squares solve in the
  crate and returns a `Sidereon.GNSS.Positioning.Solution`. A mixed-constellation
  set is solved together with one receiver clock per system. No positioning math
  lives on the Elixir side; this module marshals units and epoch arguments and
  decodes the result.

  Every solve corrects the ionosphere and the troposphere unless the caller
  states `ionosphere: false` or `troposphere: false`. The coefficients of the
  ionosphere come from the products behind the source; a source without them,
  such as an SP3 product alone, needs `:klobuchar_alpha` and `:klobuchar_beta`,
  and the solve returns `{:error, :missing_klobuchar_coefficients}` without them.
  `Sidereon.GNSS.Ionosphere.klobuchar_gps_2004_01_01/0` is a set to state where
  none of the day is at hand.

  Default SPP solves use RTKLIB demo5 `pntpos` (`estpos`) iteration for every
  ephemeris source, with `satposs` placement for broadcast ephemerides. This
  applies to single-epoch, batch, and broadcast solves.

  ## Units at the boundary

    * pseudoranges and the initial guess position/clock are **meters**;
    * the recovered `position` is ITRF/IGS ECEF **meters**, matching the SP3 frame;
    * `geodetic` latitude/longitude are **radians** and height is **meters**;
    * `rx_clock_s` is **seconds**;
    * pressure is **hPa**, temperature is **kelvin**, relative humidity is a
      fraction in `[0, 1]`;
    * the Klobuchar `alpha`/`beta` coefficients are passed in their broadcast
      units.

  The epoch is interpreted in the time scale of the source (typically GPST);
  no leap-second shifting is applied. The seconds-since-J2000, second-of-day, and
  fractional day-of-year arguments the crate needs are derived from the supplied
  epoch via `Sidereon.GNSS.Time`.

  ## Example

      {:ok, sp3} = Sidereon.GNSS.SP3.load("igs.sp3")

      observations = [{"G01", 2.41e7}, {"G02", 2.49e7}, {"G05", 2.05e7}, {"G07", 2.30e7}]

      {:ok, solution} =
        Sidereon.GNSS.Positioning.solve(sp3, observations, ~N[2020-06-24 12:00:00],
          klobuchar_alpha: {1.0e-8, 2.2e-8, -6.0e-8, -1.2e-7},
          klobuchar_beta: {96_256.0, 131_072.0, -65_536.0, -589_824.0}
        )

      solution.position.x_m
      solution.rx_clock_s
  """

  use Sidereon.Validation.OptionKeys

  alias Sidereon.CoreDefaults
  alias Sidereon.GeometryQuality
  alias Sidereon.GNSS.Broadcast
  alias Sidereon.GNSS.Core.Types
  alias Sidereon.GNSS.EphemerisSource
  alias Sidereon.GNSS.EstimationStrategy
  alias Sidereon.GNSS.Positioning.Decode
  alias Sidereon.GNSS.Positioning.Inputs
  alias Sidereon.GNSS.QC
  alias Sidereon.GNSS.SP3
  alias Sidereon.GNSS.SSR
  alias Sidereon.GNSS.Staleness
  alias Sidereon.GNSS.Staleness.StalenessMetadata
  alias Sidereon.GNSS.Time.ExactEpoch
  alias Sidereon.GNSS.Time.RtklibEpoch
  alias Sidereon.NIF
  alias Sidereon.NifCall
  alias Sidereon.NifCallback
  alias Sidereon.Validation.{Numbers, OptionKeys, Terms}

  require NifCallback

  defmodule Solution do
    @moduledoc """
    A single-point-positioning solution at one receive epoch.

    `position` is the converged ITRF/IGS ECEF position in meters. `geodetic` is
    the same point as `%{lat_rad, lon_rad, height_m}` when geodetic output was
    requested (the default), otherwise `nil`. `rx_clock_s` is the reference-system
    receiver clock bias in seconds; `system_clocks_s` is a map of GNSS letter
    (e.g. `"G"`, `"E"`) to that system's **absolute** receiver clock in seconds (a
    single entry for a one-system solve, one per constellation for a mixed solve).
    These are per-system clocks, not biases: the inter-system bias of a system is
    its clock minus the reference system's (`rx_clock_s`). `dop` carries the
    dilution-of-precision scalars for any full-rank geometry; a single-system
    solve uses the bit-exact four-state cofactor, a multi-system solve a general
    inverse with one clock column per constellation, and is `nil` only when the
    geometry is rank-deficient. `system_tdops` is a map of GNSS letter to that
    system's time DOP (the square root of its clock cofactor variance), one entry
    per constellation in the solve; the reference system's value equals
    `dop.tdop`, and the map is empty when the geometry is rank-deficient.
    `rx_clock_drift_s_s` is populated by `solve_with_doppler/5` and is `nil` for
    pseudorange-only solves. `position_covariance` carries the unit-variance ECEF
    and local ENU position covariance blocks in square metres.
    `residuals_m` are the post-fit
    pseudorange residuals in meters, in `used_sats` order, and `residual_rms_m` is
    their root mean square. `estpos_residuals`
    preserves the last pre-update `estpos` residuals paired with their satellite
    ids when produced by the default `estpos` estimator (otherwise `nil`), so
    `Sidereon.GNSS.QC.raim/2` and `Sidereon.GNSS.QC.raim_for_solution/2` match
    `sidereon_core::quality::raim_for_solution` under `weights: :solution`.
    `pseudorange_variances_m2` and effective `weights` are aligned to the same
    satellites; the former are the estimator's code variances in square metres,
    while the latter are inverse variances and include final Huber factors when
    robust reweighting is enabled. `used_sats` are the
    contributing satellite id strings (e.g. `"G01"`). `extrapolated_sats` are those
    of them whose orbit or clock was extrapolated past the records of the SP3
    product, which the solves allow for up to 900 seconds and where the orbit
    error can reach decimetres. `rejected_sats` pairs each
    excluded satellite id with its reason. `:non_finite_pseudorange` and
    `:non_positive_pseudorange` identify invalid measurements.
    `rtklib_single_clock_dop` contains RTKLIB shared-clock DOP, independently
    of the multi-clock `dop`. Strict SSR size refusals retain
    `{:ssr_correction_exceeds_limit, %{orbit_m: value, clock_m: value}}`.
    `:ionosphere_carrier_unresolved` is a satellite without a resolvable carrier
    for the ionosphere correction, such as a GLONASS satellite with no channel or a channel outside
    `-7..6`. A satellite is reported with the first reason that applies, tested
    in that order. `metadata` reports solver iterations, convergence, the
    corrections applied, and the geometry redundancy: `used_count`, the distinct
    `systems`, the `redundancy` (degrees of freedom, `used_count - (3 + systems)`),
    `raim_checkable?` (`redundancy >= 1`), and `geometry_quality` with the
    core observability tier, rank, condition number, GDOP, RAIM checkability, and
    covariance-validation flag. `ionosphere_models` maps the letter of each used
    constellation to the model that corrected its ionosphere; it is empty without
    the correction. An exactly determined fix has
    `redundancy < 1`, forcing the residuals near zero and leaving the fix
    unverifiable by RAIM. When the opt-in `:huber` reweighting runs, `metadata`
    also carries `:huber` with the `outer_iterations` count and the
    `final_scale_m` (the last MAD robust scale in meters); the key is absent on
    the default static path.
    """
    @enforce_keys [
      :position,
      :geodetic,
      :rx_clock_s,
      :rx_clock_drift_s_s,
      :system_clocks_s,
      :system_tdops,
      :position_covariance,
      :dop,
      :rtklib_single_clock_dop,
      :residuals_m,
      :pseudorange_variances_m2,
      :weights,
      :used_sats,
      :rejected_sats,
      :metadata
    ]
    defstruct [
      :position,
      :geodetic,
      :rx_clock_s,
      :rx_clock_drift_s_s,
      :system_clocks_s,
      :system_tdops,
      :position_covariance,
      :dop,
      :rtklib_single_clock_dop,
      :residuals_m,
      :residual_rms_m,
      :pseudorange_variances_m2,
      :weights,
      :used_sats,
      :rejected_sats,
      :metadata,
      estpos_residuals: nil,
      extrapolated_sats: []
    ]

    @typedoc "Receiver ECEF position in metres."
    @type position :: %{x_m: float(), y_m: float(), z_m: float()}

    @typedoc "Receiver geodetic position in radians and metres."
    @type geodetic :: %{lat_rad: float(), lon_rad: float(), height_m: float()}

    @typedoc "Dilution-of-precision scalars for the solved geometry."
    @type dop :: %{
            gdop: float(),
            pdop: float(),
            hdop: float(),
            vdop: float(),
            tdop: float()
          }

    @typedoc "Unit-variance receiver position covariance blocks."
    @type position_covariance :: %{
            ecef_m2: [[float()]],
            enu_m2: [[float()]]
          }

    @typedoc "Why a satellite was left out of the solve, the first reason that applies in this order."
    @type rejection_reason ::
            :non_finite_pseudorange
            | :non_positive_pseudorange
            | :no_ephemeris
            | :low_elevation
            | :sbas_withdrawn
            | :sbas_iono_uncovered
            | :ionosphere_carrier_unresolved
            | {:ssr_correction_exceeds_limit, %{orbit_m: float(), clock_m: float()}}

    @typedoc """
    How a solve ended. The first four are the trust-region solver's own
    termination states. `:selection_settled` is a converged SPP or static
    solve: a least-squares step below 1e-4 m at a satellite selection that
    held, RTKLIB `estpos`'s `norm(dx) < 1E-4`. `:outer_budget_exhausted` is a
    robust-reweighted solve that ran out of outer iterations before it
    settled; `converged` is then `false`.
    """
    @type status ::
            :gradient_tolerance
            | :cost_tolerance
            | :step_tolerance
            | :max_evaluations
            | :selection_settled
            | :outer_budget_exhausted
            | :outer_oscillation

    @typedoc "The model that corrected the ionosphere of a constellation."
    @type ionosphere_model ::
            :gps_klobuchar
            | :beidou_klobuchar
            | :nequick_g
            | :qzss_wide_area_klobuchar
            | :qzss_japan_area_klobuchar
            | :navic_klobuchar
            | :sbas_grid

    @typedoc "Solver metadata and applied correction flags. `converged` describes how the whole solve ended."
    @type metadata :: %{
            :iterations => non_neg_integer(),
            :converged => boolean(),
            :status => status(),
            :ionosphere_applied => boolean(),
            :troposphere_applied => boolean(),
            :used_count => non_neg_integer(),
            :systems => [String.t()],
            :redundancy => integer(),
            :raim_checkable? => boolean(),
            :geometry_quality => GeometryQuality.t(),
            :ut1_degraded => nil | :before_coverage | :after_coverage,
            :ionosphere_models => %{String.t() => ionosphere_model()},
            optional(:fde) => %{
              excluded: [{String.t(), :raim_excluded}],
              iterations: non_neg_integer(),
              raim: QC.raim_result()
            },
            optional(:huber) => %{
              outer_iterations: non_neg_integer(),
              final_scale_m: float()
            }
          }

    @typedoc "Decoded single-point-positioning receiver solution."
    @type t :: %__MODULE__{
            position: position(),
            geodetic: geodetic() | nil,
            rx_clock_s: float(),
            rx_clock_drift_s_s: float() | nil,
            system_clocks_s: %{String.t() => float()},
            system_tdops: %{String.t() => float()},
            position_covariance: position_covariance(),
            dop: dop() | nil,
            rtklib_single_clock_dop: dop() | nil,
            residuals_m: [float()],
            residual_rms_m: float(),
            estpos_residuals: [{String.t(), float()}] | nil,
            pseudorange_variances_m2: [float()] | nil,
            weights: [float()] | nil,
            used_sats: [String.t()],
            extrapolated_sats: [String.t()],
            rejected_sats: [{String.t(), rejection_reason()}],
            metadata: metadata()
          }
  end

  defmodule SourcedSolution do
    @moduledoc """
    A single-point-positioning solution paired with the provenance of the
    ephemeris that produced it.

    Returned by `Sidereon.GNSS.Positioning.solve_with_fallback/5`. `solution` is
    the usual `Sidereon.GNSS.Positioning.Solution`; `source` records which source
    produced the fix and how it related to the requested epoch, so a degraded or
    substituted source is never reported silently:

      * `{:precise, %Sidereon.GNSS.Staleness.StalenessMetadata{}}` - a precise SP3
        product produced the fix. The metadata `kind` is `:exact` (zero staleness,
        the product covered the epoch) or `:nearest_prior` (a stale-but-within-cap
        product was used), with its source epoch and staleness.
      * `{:broadcast, {:precise_unavailable, selection_error}}` - the precise
        selection was declined outright (no precise products, none covering or
        preceding the epoch, or the nearest beyond the cap), so broadcast produced
        the fix. `selection_error` is the typed
        `t:Sidereon.GNSS.Staleness.selection_error/0` reason.
      * `{:broadcast, {:precise_degraded_unusable, staleness, spp_reason}}` - a
        stale-but-within-cap precise product was selected but could not serve the
        requested epoch (its coverage ends before it), so broadcast produced the
        fix. `staleness` is the tried product's
        `Sidereon.GNSS.Staleness.StalenessMetadata`, and `spp_reason` is the
        precise solve error that triggered the fallback.
    """

    alias Sidereon.GNSS.Positioning.Solution
    alias Sidereon.GNSS.Staleness

    @enforce_keys [:solution, :source]
    defstruct [:solution, :source]

    @type source ::
            {:precise, StalenessMetadata.t()}
            | {:broadcast, {:precise_unavailable, Staleness.selection_error()}}
            | {:broadcast, {:precise_degraded_unusable, StalenessMetadata.t(), term()}}

    @type t :: %__MODULE__{
            solution: Solution.t(),
            source: source()
          }
  end

  defmodule DopplerSolution do
    @moduledoc """
    A receiver position solution paired with an optional Doppler velocity solve.

    `receiver` is the normal `Sidereon.GNSS.Positioning.Solution`. When Doppler
    rows are supplied and the velocity geometry is solvable, `velocity` contains
    the ECEF velocity, speed, receiver clock drift, unit-variance state
    covariance, residuals, and used satellites. When no Doppler rows are supplied
    or the velocity geometry is not solvable, `velocity` is `nil` and
    `velocity_error` carries the typed reason when there was a Doppler attempt.
    """

    alias Sidereon.GNSS.Positioning.Solution

    @enforce_keys [:receiver, :velocity, :velocity_error]
    defstruct [:receiver, :velocity, :velocity_error]

    @typedoc "Doppler-derived receiver velocity solve result."
    @type velocity :: %{
            velocity_m_s: {float(), float(), float()},
            speed_m_s: float(),
            clock_drift_s_s: float(),
            state_covariance: [[float()]],
            residuals_m_s: %{String.t() => float()},
            used_sats: [String.t()],
            extrapolated_sats: [String.t()],
            n_satellites: non_neg_integer()
          }

    @typedoc "Pseudorange receiver solution plus optional Doppler velocity result."
    @type t :: %__MODULE__{
            receiver: Solution.t(),
            velocity: velocity() | nil,
            velocity_error: term() | nil
          }
  end

  defmodule RtklibFaultExclusion do
    @moduledoc "Single-satellite fault exclusion policy for the RTKLIB SPP solver."
    @type t :: :off | :on_failure | :always
  end

  defmodule RtklibSppOptions do
    @moduledoc "Options for the RTKLIB single-point-positioning solver. This struct compares by value."
    alias Sidereon.GNSS.Positioning.RtklibFaultExclusion
    alias Sidereon.NIF

    @enforce_keys [:elevation_mask_rad, :fault_exclusion]
    defstruct [:elevation_mask_rad, :fault_exclusion]

    @type t :: %__MODULE__{
            elevation_mask_rad: float(),
            fault_exclusion: RtklibFaultExclusion.t()
          }

    @doc "Return the default RTKLIB SPP solver options."
    @spec default() :: t()
    def default do
      {elevation_mask_rad, fault_exclusion} = NIF.rtklib_spp_options_default()
      %__MODULE__{elevation_mask_rad: elevation_mask_rad, fault_exclusion: fault_exclusion}
    end
  end

  defmodule RtklibSppSolution do
    @moduledoc """
    Solution returned by `Sidereon.GNSS.Positioning.solve_rtklib/4`.
    This struct compares by value.
    """
    alias Sidereon.GNSS.Positioning.Solution

    @enforce_keys [
      :position_m,
      :gps_clock_s,
      :inter_system_clock_s,
      :iterations,
      :chi_square,
      :used_satellites,
      :residuals_m,
      :variances_m2,
      :excluded,
      :dop
    ]
    defstruct @enforce_keys

    @type t :: %__MODULE__{
            position_m: {float(), float(), float()},
            gps_clock_s: float(),
            inter_system_clock_s: [float()],
            iterations: non_neg_integer(),
            chi_square: float(),
            used_satellites: [String.t()],
            residuals_m: [float()],
            variances_m2: [float()],
            excluded: String.t() | nil,
            dop: Solution.dop()
          }
  end

  defmodule RtklibSppError do
    @moduledoc "A refusal from `Sidereon.GNSS.Positioning.solve_rtklib/4`."
    defstruct [:kind, :detail, :message]

    @type kind :: :invalid_input | :singular | :iteration_limit | :gdop | :missing_group_delay
    @type t :: %__MODULE__{kind: kind(), detail: map(), message: String.t()}

    defimpl String.Chars do
      def to_string(error), do: error.message
    end
  end

  defmodule SppPlacementOptions do
    @moduledoc """
    Explicit satellite-placement pseudoranges for
    `Sidereon.GNSS.Positioning.solve_with_placement_pseudoranges/5`.

    `pseudoranges_m` maps satellite id strings (such as `"C05"` or `"G01"`) to
    the raw pseudorange in metres used to place each satellite's transmit epoch,
    independent of the combined pseudorange solved in `observations`.
    Set `beidou_if_bias_corrected: true` when BeiDou ionosphere-free
    pseudoranges were already corrected for broadcast `TGD1`/`TGD2` via
    `Sidereon.GNSS.Broadcast.beidou_ionosphere_free_code_at/5`.
    """

    use Sidereon.Validation.OptionKeys

    defstruct pseudoranges_m: %{}, beidou_if_bias_corrected: false

    @type t :: %__MODULE__{
            pseudoranges_m: %{String.t() => number()},
            beidou_if_bias_corrected: boolean()
          }

    @doc "Build placement options from a `%{sat_id => pr_m}` map or `{sat_id, pr_m}` list."
    @spec new(%{String.t() => number()} | [{String.t(), number()}], keyword()) :: t()
    @option_keys {[:beidou_if_bias_corrected], raise: true}
    def new(pseudoranges_m, opts \\ []) when (is_map(pseudoranges_m) or is_list(pseudoranges_m)) and is_list(opts) do
      opts = Keyword.validate!(opts, beidou_if_bias_corrected: false)
      flag = Keyword.fetch!(opts, :beidou_if_bias_corrected)

      if !is_boolean(flag) do
        raise ArgumentError, "beidou_if_bias_corrected must be a boolean, got: #{inspect(flag)}"
      end

      entries = if is_map(pseudoranges_m), do: Map.to_list(pseudoranges_m), else: pseudoranges_m

      {map, _seen} =
        Enum.reduce(entries, {%{}, MapSet.new()}, fn
          {sat, pr}, {acc, seen} when is_binary(sat) ->
            canonical =
              case Types.parse_core_sat_id(sat) do
                {:ok, sys, prn} -> {:sat, sys, prn}
                :error -> {:raw, sat}
              end

            if MapSet.member?(seen, canonical) do
              raise ArgumentError, "duplicate placement satellite: #{inspect(sat)}"
            end

            {Map.put(acc, sat, pr), MapSet.put(seen, canonical)}

          other, _state ->
            raise ArgumentError, "invalid placement entry: #{inspect(other)}"
        end)

      %__MODULE__{
        pseudoranges_m: map,
        beidou_if_bias_corrected: flag
      }
    end
  end

  @typedoc "Earth-rotation model for Doppler velocity residuals (`:rtklib_resdop` or `:range_derivative`)."
  @type doppler_earth_rotation :: :rtklib_resdop | :range_derivative

  @typedoc "A `{satellite_id, pseudorange_m}` pseudorange observation."
  @type observation :: {String.t(), number()}

  @typedoc "The arithmetic of NeQuick-G, see `Sidereon.GNSS.Ionosphere.nequick_g_stec/3`."
  @type nequick_g_arithmetic :: :exact | :fast

  @typedoc """
  A Doppler observation as `{satellite_id, doppler_hz, carrier_hz}` or
  `{satellite_id, doppler_hz, carrier_hz, sat_clock_drift_s_s}`.
  """
  @type doppler_observation ::
          {String.t(), number(), number()}
          | {String.t(), number(), number(), number()}

  @typedoc "An epoch as a `NaiveDateTime` or `{{y, m, d}, {h, min, s}}` tuple."
  @type epoch :: NaiveDateTime.t() | tuple()

  @typedoc """
  One epoch's request in a `solve_batch/3` call: a `{observations, epoch}` pair,
  or a `{observations, epoch, epoch_opts}` triple whose `epoch_opts` are merged
  over the batch-wide options for that epoch only.
  """
  @type batch_request ::
          {[observation()], epoch()} | {[observation()], epoch(), keyword()}

  # What the exclusion solve behind `robust: true` reads besides the options of the solve.
  @robust_solve_options [
    :weights,
    :unsafe_unit_weights,
    :p_fa,
    :max_exclusions,
    :max_exclusion_rms_m,
    :n_systems,
    :a,
    :b,
    :model,
    :cn0,
    :cn0_scale
  ]
  @huber_tuning_options Inputs.huber_tuning_options()
  @epoch_solve_options Inputs.model_options() ++ [:with_geodetic] ++ Inputs.policy_options() ++ @huber_tuning_options
  @solve_options @epoch_solve_options ++ @robust_solve_options

  # The operation order of `solve/4`.
  @order_options [:solver, :strategy]
  @solvers [:owned_deterministic_trf, :nalgebra_trf_legacy, :scipy_host_lapack_reference, :minpack_lmpar]

  # The options of `Sidereon.GNSS.QC.robust_fde/4`.
  @doc false
  def exclusion_solve_options, do: @solve_options -- [:robust, :unsafe_unit_weights]

  @doc """
  Solve single-point positioning for one receive epoch.

  `source` is any ephemeris source, see `t:Sidereon.GNSS.EphemerisSource.t/0`.
  `observations` is a list of `{satellite_id, pseudorange_m}` pairs (ids like
  `"G01"`, pseudoranges in meters), and `epoch` is a `NaiveDateTime` or
  `{{y, m, d}, {h, min, s}}` tuple in the time scale of the source.

  ## Options

    * `:ionosphere` - correct the ionosphere (default `true`). Each constellation
      takes the model of its own message: GPS the Klobuchar model, BeiDou its
      Klobuchar set, Galileo NeQuick-G, QZSS and NavIC their Klobuchar sets. A
      constellation without coefficients of its own takes the GPS set. The delay
      is scaled to the carrier of the satellite by `(f_L1/f)^2`.
      `metadata.ionosphere_models` of the solution names the model of each
      constellation. Without the GPS set, from the source or stated, the solve
      returns `{:error, :missing_klobuchar_coefficients}`. A GLONASS satellite
      without a channel, or with one outside `-7..6`, is left out of the solve
      and reported in `rejected_sats` as `{sat, :ionosphere_carrier_unresolved}`.
      An epoch left with too few satellites fails with
      `{:too_few_satellites, used, required}`.
    * `:troposphere` - correct the troposphere (default `true`).
    * `:klobuchar_alpha`, `:klobuchar_beta` - the GPS coefficients, two 4-tuples
      in the units of the message. They take the place of the set of the source.
      One without the other returns `{:error, {:missing_field, key}}`, and eight
      zeros state none.
    * `:beidou_klobuchar` - the BeiDou coefficients as
      `%{alpha: tuple4 | list4, beta: tuple4 | list4}` or `{alpha, beta}`, in
      place of the set of the source.
    * `:galileo_ionosphere` - the model of Galileo: `:broadcast` (default), which is
      NeQuick-G where the source or `:galileo_nequick` gives coefficients and the
      GPS set elsewhere, `:nequick_g`, which returns
      `{:error, {:missing_galileo_nequick_coefficients, 0}}` without them, or
      `:gps_klobuchar`.
    * `:galileo_nequick` - the NeQuick-G coefficients as
      `%{ai0: num, ai1: num, ai2: num}` or `{ai0, ai1, ai2}`, in place of those of
      the source.
    * `:nequick_g_arithmetic` - the arithmetic of NeQuick-G, `:exact` (default)
      or `:fast`, see `Sidereon.GNSS.Ionosphere.nequick_g_stec/3`. `:fast` is
      refused where the solve has no coefficients for NeQuick-G or takes another
      model.
    * `:sbas_iono_grid` - a `Sidereon.GNSS.SBAS.IonoGrid`. By default it is the grid
      that the GEO of a `Sidereon.GNSS.SBAS.CorrectedEphemeris` broadcasts, while it is
      fresh and unless coefficients or a Galileo model are stated. A grid
      gives the whole ionosphere: a satellite outside it is rejected with
      `:sbas_iono_uncovered`, and beside a stated grid
      the coefficients of another model return `{:error, {:invalid_option, key}}`
      beside it.
    * `:sbas_iono_variance_model` - how the variance of the grid is taken, `:do229`
      or `:rtklib_age_scaled`. It needs a grid, stated or of the source.
    * `:glonass_channels` - the GLONASS FDMA channel map `%{slot => channel}`
      (default `%{}`), where `slot` is the GLONASS satellite slot/PRN and
      `channel` is its FDMA frequency channel `k` (valid `[-7, +6]`), as carried
      in the broadcast nav `freq_channel` field or a RINEX `GLONASS SLOT / FRQ #`
      header. It gives the carrier of the GLONASS pseudoranges: for the
      `(f_L1/f_k)^2` scaling of the ionospheric correction and, with
      `ionosphere: false`, for the variance of the uncorrected delay and so for the
      weights. It has no effect on the other constellations. A value that is not
      a `%{integer => integer}` map returns
      `{:error, {:invalid_option, :glonass_channels}}`.
    * `:pressure_hpa` - pressure at the receiver, hPa
    * `:temperature_k` - temperature at the receiver, kelvin
    * `:relative_humidity` - relative humidity fraction `[0, 1]`

      Without any of these three the solve takes the standard atmosphere at the
      height of the receiver. One or two of them without the rest return
      `{:error, {:missing_field, key}}`, and zero for all three returns
      `{:error, {:invalid_option, :pressure_hpa}}`.

      `troposphere_model: :rtklib` takes no surface values. The data of a
      correction that is stated to be off may stay in place, except
      `:beidou_klobuchar`, which returns
      `{:error, {:option_requires, :beidou_klobuchar, :ionosphere}}`. Any other
      setting that the solve would not use returns `{:error, {:invalid_option, key}}`,
      unless it states the default. An option that is `nil` is not stated.
    * `:initial_guess` - `{x_m, y_m, z_m, b_m}` start point (default all zeros)
    * `:with_geodetic` - also return the geodetic position (default `true`)
    * `:pseudorange_code` - which code the pseudoranges are:
      `:single_frequency` (default), from which the broadcast single-frequency
      group delay (GPS/QZSS TGD, Galileo BGD, BeiDou TGD1, NavIC `(f_S/f_L5)^2`
      TGD) of the record the satellite clock came from is subtracted, as RTKLIB
      `prange` does, or `:ionosphere_free`, to which none applies and which needs
      `ionosphere: false`: with the correction the solve returns
      `{:error, {:incompatible_options, [:pseudorange_code, :ionosphere]}}`. Any other
      value returns `{:error, {:invalid_option, :pseudorange_code}}`.
    * `:qzss_clock` - `:gps` (default) or `:separate` receiver-clock grouping.
    * `:troposphere_model` - `:saastamoinen_niell` (default), the Saastamoinen
      zenith delay with the Niell mapping, which reads the surface values above,
      or `:rtklib`, the model of RTKLIB `tropmodel`. Without stated surface values
      the first takes the standard atmosphere at the height of the receiver.
    * `:max_gdop` - optional positive shared-clock GDOP ceiling (unset by default); rejection is `{:degenerate_geometry_gdop, gdop}`.
    * `:max_pdop` - optional positive PDOP ceiling. When set, a fix whose
      geometry is rank-deficient or whose PDOP exceeds the ceiling is refused
      with `{:error, {:degenerate_geometry, pdop}}` (a non-positive value is
      `{:error, {:invalid_option, :max_pdop}}`); default unset.
    * `:min_plausible_radius_m` - optional lower geocentric radius bound in
      metres for solution validation (defaults to the core bound `6_344_752.0`).
    * `:max_plausible_radius_m` - optional upper geocentric radius bound in
      metres for solution validation (defaults to the core bound `8_378_137.0`).
    * `:max_converged_residual_rms_m` - optional upper residual RMS bound in
      metres for solution validation (defaults to the core bound `10_000.0`).
    * `:huber_outer_tol_m` - optional positive outer-loop position step
      tolerance in metres when `:huber` or `:robust` is active (default `1.0e-4`).
    * `:robust` - run the core robust SPP FDE driver. Requires an explicit
      `:weights` map unless `:unsafe_unit_weights` is set. Accepts `:huber_k`,
      `:huber_sigma`, `:huber_max_iter`, and `:huber_outer_tol_m`, and the
      exclusion options of `Sidereon.GNSS.QC.robust_fde/4`. Without
      `robust: true` these exclusion options, `:weights` among them, are refused.

  ### Operation order

    * `:strategy` - `:reference` (the default), `:canonical` or `:owned_deterministic`, see
      `Sidereon.GNSS.EstimationStrategy`.
    * `:solver` - solve each new selection of satellites by a trust region in place of the
      least-squares steps of RTKLIB, which follow for a selection that holds:
      `:owned_deterministic_trf` with scalar operations in a fixed order,
      `:nalgebra_trf_legacy` with an LU factorization, `:scipy_host_lapack_reference` with
      the trust region and the step of SciPy, or `:minpack_lmpar` with the trust region of
      SciPy and the step of MINPACK.

  The two return `{:error, {:incompatible_options, [:strategy, :solver]}}` together, and
  neither goes with `robust: true`.

  ### Optional convergence aids

    * `:coarse_search` - cold-start convergence-basin widening for a degraded or
      absent position prior (default `nil` = off, exact single solve from
      `:initial_guess`). The crate freezes its elevation mask and weights at the
      seed geometry, so a seed far from the true surface point (the `{0,0,0,0}`
      earth-center default, an antipodal last-known fix) either starves on the
      horizon or is refused by the integrity gates. When set, the solve runs
      once from each of a deterministic golden-spiral lattice of near-surface
      seeds (plus the caller's `:initial_guess`), routes every per-seed candidate
      through the same integrity gates, and selects the best redundant
      (`redundancy >= 1`) converged fix, so no hardcoded prior is needed.
      Accepts `true` (the default seed count), a positive integer seed count, or
      a keyword list `[seeds: n]`. Each seed is one extra crate solve, so the
      cost scales with the seed count, of which there may be 10,000; leave it off
      on the hot path where a good
      prior is known. Composes with the integrity gates (including `:max_pdop`)
      per candidate. A non-positive or non-integer value returns
      `{:error, {:invalid_option, :coarse_search}}`.
    * `:huber` - when `true` (default `false`), apply opt-in crate-layer
      Huber/IRLS robust reweighting: the per-satellite weight is recomputed each
      outer iteration from the post-fit residual. Tuning, used only when
      `:huber` is set: `:huber_k` (Huber constant, default `1.345`),
      `:huber_sigma` (MAD scale floor in metres, default `1.0`, the canonical
      core robust scale floor), `:huber_max_iter` (outer-loop cap,
      default `100`), and `:huber_outer_tol_m` (outer-loop step tolerance in
      metres, default `1.0e-4`). A malformed `:huber`/`:huber_k`/`:huber_sigma`/
      `:huber_max_iter`/`:huber_outer_tol_m`
      value returns `{:error, {:invalid_option, key}}` before any solve.

  An option the solve does not have, or a setting whose option is off (as
  `:huber_k` without `huber: true`), returns `{:error, {:invalid_option, key}}`.

  Regardless of options, a fix that did not converge to a physical receiver
  position is refused rather than returned: one whose geocentric radius is
  outside the plausible band (for example from the earth-center default seed, or
  a wrong-root least-squares fix) gives `{:error, {:implausible_position, radius_m}}`,
  and a converged-flagged fix whose post-fit residual RMS is physically
  implausible gives `{:error, {:no_convergence, rms_m}}`.

  A mixed GPS+Galileo+BeiDou+GLONASS observation set is solved together with one
  receiver clock per GNSS (an inter-system bias is the difference between a
  system's clock and the reference system's), and dilution of precision is
  reported for the combined geometry as well.

  Returns `{:ok, %Sidereon.GNSS.Positioning.Solution{}}` or `{:error, reason}`,
  where `reason` is one of `{:too_few_satellites, used, required}` (`required` is
  `3 + n_systems`), `:singular_geometry`, `{:duplicate_observation, sat}`,
  `{:ephemeris_lost, sat}`, `{:degenerate_geometry, reason}` (the geometry is rank-deficient, so
  `reason` is `:rank_deficient`, or exceeds the optional `:max_pdop` ceiling, so
  `reason` is the PDOP), `{:implausible_position, radius_m}` (the fix is outside
  the plausible geocentric-radius band), `{:no_convergence, rms_m}` (a
  converged-flagged fix with physically implausible post-fit residual RMS),
  `{:invalid_option, :max_pdop}`, `{:invalid_option, :coarse_search}`,
  `{:robust_requires_noise_model, :no_weights}`, `:missing_klobuchar_coefficients`,
  `:missing_broadcast_group_delay`,
  `{:ut1_outside_coverage, :before_coverage | :after_coverage}` (the ephemeris
  source refused a satellite state that reads UT1 outside the UT1 table),
  `{:selection_unsettled, passes}` (the satellite selection, re-made at every
  iterate as RTKLIB `estpos` makes it, did not settle within `passes` passes), or
  `{:invalid_option, key}` for a malformed `:huber`, `:huber_k`, `:huber_sigma`,
  `:huber_max_iter`, `:pseudorange_code` or `:nequick_g_arithmetic`.

  On a precise (SP3) source the satellite clock takes the relativistic term
  `-2 r·v / c²` RTKLIB `peph2pos` applies, formed from the interpolated
  positions at the transmit epoch and 1 ms later; a satellite within 1 ms of
  the end of the product's coverage, where that term cannot be formed, has no
  ephemeris for the solve. `metadata.ut1_degraded` is `nil`, or the side of the
  UT1 table a state read outside it under a permissive UT1 policy.
  """
  @spec solve(EphemerisSource.t(), [observation()], epoch(), keyword()) ::
          {:ok, Solution.t()} | {:error, term()}
  @option_keys @order_options ++ @solve_options
  def solve(source, observations, epoch, opts \\ [])

  def solve(source, observations, epoch, opts) when is_list(observations) do
    with {:ok, method} <- solve_method(opts) do
      case method do
        :robust ->
          with :ok <- Inputs.refuse_stated(opts, @order_options),
               do: run_robust_solve(source, observations, epoch, opts)

        {:single, huber} ->
          solve_epoch(source, observations, epoch, opts, robust: huber)
      end
    end
  rescue
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, :spp_solve)
  end

  # The solve that the options select: with the fault exclusion, or one with the tuning
  # of its reweighting. A setting of the other is refused.
  defp solve_method(opts) do
    robust? = Keyword.get(opts, :robust, false)
    huber? = Keyword.get(opts, :huber, false)

    with {:ok, _} <- Terms.boolean(robust?, fn _ -> {:invalid_option, :robust} end),
         {:ok, _} <- Terms.boolean(huber?, fn _ -> {:invalid_option, :huber} end),
         :ok <- settings_in_use(opts, huber?, robust?) do
      cond do
        robust? and huber? ->
          {:error, {:incompatible_options, [:robust, :huber]}}

        robust? ->
          {:ok, :robust}

        true ->
          with {:ok, huber} <- Inputs.optional_huber_tuple(opts), do: {:ok, {:single, huber}}
      end
    end
  end

  defp solve_epoch(source, observations, epoch, opts, settings) do
    with {:ok, source} <- EphemerisSource.to_nif_term(source),
         {:ok, limits, coarse_search_seeds} <- Inputs.solve_policy(opts),
         {:ok, with_geodetic} <- Inputs.with_geodetic(opts),
         {:ok, order} <- operation_order(opts[:strategy], opts[:solver]),
         {:ok, inputs} <- Inputs.epoch(opts, observations, epoch, settings) do
      NifCallback.call(NIF.spp_solve(source, inputs, with_geodetic, limits, coarse_search_seeds, order))
      |> Decode.decode()
    end
  end

  defp operation_order(nil, nil), do: {:ok, :default}

  defp operation_order(strategy, nil) do
    with {:ok, strategy} <- EstimationStrategy.option([strategy: strategy], :spp), do: {:ok, {:strategy, strategy}}
  end

  defp operation_order(nil, solver) when solver in @solvers, do: {:ok, {:solver, solver}}
  defp operation_order(nil, _solver), do: {:error, {:invalid_option, :solver}}
  defp operation_order(_strategy, _solver), do: {:error, {:incompatible_options, [:strategy, :solver]}}

  @doc """
  Solve single-point positioning from broadcast ephemeris ALONE.

  The explicit, named broadcast-only entry point: the supported real-time /
  offline mode, where the satellite states come from a parsed broadcast
  navigation product (`Sidereon.GNSS.Broadcast`) rather than a precise SP3
  product. Broadcast ephemeris is decoded from the navigation message a receiver
  already tracks, so it needs no network.

  This is a thin wrapper over `solve/4` with a `Sidereon.GNSS.Broadcast` source,
  bit-for-bit identical to calling `solve/4` directly; it makes the
  broadcast-only contract explicit in the call site. `observations`, `epoch`, and
  `opts` are exactly as in `solve/4`. Returns
  `{:ok, %Sidereon.GNSS.Positioning.Solution{}}` or `{:error, reason}`.
  """
  @spec solve_broadcast(Broadcast.t(), [observation()], epoch(), keyword()) ::
          {:ok, Solution.t()} | {:error, term()}
  @option_keys @order_options ++ @solve_options
  def solve_broadcast(%Broadcast{} = source, observations, epoch, opts \\ []) when is_list(observations) do
    solve(source, observations, epoch, opts)
  end

  @doc """
  Solve single-point positioning from broadcast navigation data using the
  RTKLIB `pntpos` solver.

  `observations` is a list of `{satellite_id, pseudorange_m}` pairs and
  `receive_epoch` is an `Sidereon.GNSS.Time.RtklibEpoch`.

  ## Options

    * `:options` - `%Sidereon.GNSS.Positioning.RtklibSppOptions{}` (default `RtklibSppOptions.default/0`)
    * `:elevation_mask_rad` - overrides `options.elevation_mask_rad` when given
    * `:fault_exclusion` - overrides `options.fault_exclusion` (`:off`, `:on_failure`, `:always`)
    * `:initial_guess` - `{x_m, y_m, z_m}` starting ECEF position in metres (default `{0.0, 0.0, 0.0}`)
    * `:ionosphere` - apply the Klobuchar ionosphere model with the GPS set for every
      constellation, as `pntpos` does (default `true`)
    * `:troposphere` - apply the RTKLIB Saastamoinen troposphere model (default `true`)
    * `:klobuchar_alpha`, `:klobuchar_beta` - the GPS coefficients, two 4-tuples, in
      place of the set of the navigation product. They belong together.
    * `:pseudorange_code` - `:single_frequency` (default) or `:ionosphere_free`

  The limits, the start search and the reweighting of `solve/4` are not part of
  `pntpos`. Stating one of them is an `:invalid_input` error, and so is a
  `:sbas_iono_grid`. The inputs of an epoch that `Sidereon.GNSS.SPP` assembled over a
  `Sidereon.GNSS.SBAS.CorrectedEphemeris` have one: assemble the epoch over the navigation
  product, or leave the grid out.
  """
  @spec solve_rtklib(Broadcast.t(), [observation()], RtklibEpoch.t(), keyword()) ::
          {:ok, RtklibSppSolution.t()} | {:error, RtklibSppError.t()}
  @option_keys {[
                  :options,
                  :elevation_mask_rad,
                  :fault_exclusion,
                  :initial_guess,
                  :ionosphere,
                  :troposphere,
                  :klobuchar_alpha,
                  :klobuchar_beta,
                  :pseudorange_code,
                  :nequick_g_arithmetic
                ] ++ Inputs.policy_options(), error: :rtklib_option_error}
  def solve_rtklib(source, observations, receive_epoch, opts \\ [])

  def solve_rtklib(%Broadcast{handle: handle}, observations, %RtklibEpoch{handle: epoch}, opts)
      when is_list(observations) and is_list(opts) do
    with {:ok, obs} <- normalize_rtklib_observations(observations),
         {:ok, initial_guess} <- normalize_rtklib_guess(Keyword.get(opts, :initial_guess, {0.0, 0.0, 0.0})),
         {:ok, pseudorange_code} <- rtklib_pseudorange_code(opts),
         {:ok, elevation_mask_rad, fault_exclusion} <- rtklib_options(opts),
         {:ok, apply_iono} <- rtklib_bool(Inputs.applied?(opts, :ionosphere), :ionosphere),
         {:ok, apply_tropo} <- rtklib_bool(Inputs.applied?(opts, :troposphere), :troposphere),
         {:ok, klobuchar} <- rtklib_klobuchar(opts, apply_iono) do
      case NIF.spp_solve_rtklib(
             handle,
             obs,
             epoch,
             initial_guess,
             apply_iono,
             apply_tropo,
             klobuchar,
             pseudorange_code,
             elevation_mask_rad,
             fault_exclusion
           ) do
        {:ok, solution} -> {:ok, struct!(RtklibSppSolution, solution)}
        {:error, fields} -> {:error, struct!(RtklibSppError, fields)}
      end
    end
  rescue
    e in ErlangError ->
      {:error, %RtklibSppError{kind: :invalid_input, detail: %{}, message: NifCall.describe(e)}}
  end

  def solve_rtklib(_source, _observations, _receive_epoch, _opts) do
    {:error, %RtklibSppError{kind: :invalid_input, detail: %{}, message: "invalid RTKLIB SPP arguments"}}
  end

  # The stated GPS coefficients, `nil` for those of the navigation product.
  defp rtklib_klobuchar(opts, ionosphere) do
    with {:ok, alpha} <- normalize_rtklib_tuple4(opts[:klobuchar_alpha]),
         {:ok, beta} <- normalize_rtklib_tuple4(opts[:klobuchar_beta]) do
      if ionosphere and alpha == nil != (beta == nil) do
        {:error,
         %RtklibSppError{
           kind: :invalid_input,
           detail: %{},
           message: "klobuchar_alpha and klobuchar_beta belong together"
         }}
      else
        {:ok, if(alpha != nil and beta != nil, do: {alpha, beta})}
      end
    end
  end

  defp normalize_rtklib_observations(observations) do
    Enum.reduce_while(observations, {:ok, []}, fn
      {sat, pr}, {:ok, acc} when is_binary(sat) and is_number(pr) ->
        {:cont, {:ok, [{sat, pr / 1.0} | acc]}}

      _other, _acc ->
        {:halt, {:error, %RtklibSppError{kind: :invalid_input, detail: %{}, message: "invalid observation entry"}}}
    end)
    |> case do
      {:ok, list} -> {:ok, Enum.reverse(list)}
      {:error, _} = err -> err
    end
  end

  defp normalize_rtklib_guess({x, y, z}) when is_number(x) and is_number(y) and is_number(z),
    do: {:ok, {x / 1.0, y / 1.0, z / 1.0}}

  defp normalize_rtklib_guess(_other),
    do: {:error, %RtklibSppError{kind: :invalid_input, detail: %{}, message: "invalid initial_guess"}}

  defp normalize_rtklib_tuple4(nil), do: {:ok, nil}

  defp normalize_rtklib_tuple4({a, b, c, d}) when is_number(a) and is_number(b) and is_number(c) and is_number(d),
    do: {:ok, {a / 1.0, b / 1.0, c / 1.0, d / 1.0}}

  defp normalize_rtklib_tuple4([a, b, c, d]) when is_number(a) and is_number(b) and is_number(c) and is_number(d),
    do: {:ok, {a / 1.0, b / 1.0, c / 1.0, d / 1.0}}

  defp normalize_rtklib_tuple4(_other),
    do: {:error, %RtklibSppError{kind: :invalid_input, detail: %{}, message: "expected 4-element Klobuchar tuple"}}

  defp rtklib_pseudorange_code(opts) do
    case Inputs.pseudorange_code_option(opts) do
      {:ok, code} -> {:ok, code}
      {:error, _} -> {:error, %RtklibSppError{kind: :invalid_input, detail: %{}, message: "invalid pseudorange_code"}}
    end
  end

  defp rtklib_option_error(reason),
    do: %RtklibSppError{kind: :invalid_input, detail: %{}, message: OptionKeys.message(reason)}

  defp rtklib_bool(value, _key) when is_boolean(value), do: {:ok, value}

  defp rtklib_bool(_value, key),
    do: {:error, %RtklibSppError{kind: :invalid_input, detail: %{}, message: "expected boolean for #{key}"}}

  defp rtklib_options(opts) do
    base = Keyword.get(opts, :options)

    with :ok <- rtklib_no_nequick(opts),
         :ok <- rtklib_no_solve_policy(opts),
         {:ok, %RtklibSppOptions{elevation_mask_rad: base_mask, fault_exclusion: base_excl}} <-
           normalize_rtklib_struct(base) do
      mask = Keyword.get(opts, :elevation_mask_rad, base_mask)
      excl = Keyword.get(opts, :fault_exclusion, base_excl)

      if is_number(mask) do
        {:ok, mask / 1.0, excl}
      else
        {:error, %RtklibSppError{kind: :invalid_input, detail: %{}, message: "invalid elevation_mask_rad"}}
      end
    end
  end

  defp rtklib_no_solve_policy(opts) do
    with {:error, {:unsupported_option, key}} <- Inputs.refuse_stated(opts, Inputs.policy_options()) do
      {:error, %RtklibSppError{kind: :invalid_input, detail: %{}, message: "solve_rtklib has no #{key} option"}}
    end
  end

  # RTKLIB corrects every system with the Klobuchar model.
  defp rtklib_no_nequick(opts) do
    with {:error, _reason} <- Inputs.refuse_stated(opts, [:nequick_g_arithmetic]) do
      {:error,
       %RtklibSppError{
         kind: :invalid_input,
         detail: %{},
         message: "solve_rtklib does not evaluate NeQuick-G and has no nequick_g_arithmetic option"
       }}
    end
  end

  defp normalize_rtklib_struct(nil), do: {:ok, RtklibSppOptions.default()}
  defp normalize_rtklib_struct(%RtklibSppOptions{} = options), do: {:ok, options}

  defp normalize_rtklib_struct(_other),
    do: {:error, %RtklibSppError{kind: :invalid_input, detail: %{}, message: "invalid RtklibSppOptions"}}

  @doc """
  Solve one receive epoch with an exact receive label.

  `civil_epoch` is the same instant as a civil time, from which the models take the
  day; another one returns `{:error, :epoch_label_mismatch}`. The source and the options
  are those of `solve/4` without `:robust` and its settings.
  """
  @spec solve_at_exact_epoch(
          EphemerisSource.t(),
          [observation()],
          epoch(),
          ExactEpoch.t(),
          keyword()
        ) :: {:ok, Solution.t()} | {:error, term()}
  @option_keys @epoch_solve_options
  def solve_at_exact_epoch(source, observations, civil_epoch, exact_epoch, opts \\ [])

  def solve_at_exact_epoch(source, observations, civil_epoch, %ExactEpoch{} = exact_epoch, opts)
      when is_list(observations) do
    with {:ok, _} <- Terms.boolean(Keyword.get(opts, :robust, false), fn _ -> {:invalid_option, :robust} end),
         :ok <- Inputs.refuse_stated(opts, [:robust]),
         {:ok, huber} <- Inputs.optional_huber_tuple(opts),
         do: solve_epoch(source, observations, civil_epoch, opts, robust: huber, exact_epoch: exact_epoch)
  rescue
    error in ErlangError -> NifCall.error(error, __STACKTRACE__, :spp_solve)
  end

  def solve_at_exact_epoch(_source, _observations, _civil_epoch, _exact_epoch, _opts),
    do: {:error, :invalid_exact_epoch}

  @doc """
  Solve one receive epoch over broadcast ephemerides with SSR corrections, with an exact
  receive label.

  Options are those of `solve_at_exact_epoch/5` and, for the source,
  `:fallback_to_broadcast`, `:regional_providers` and `:correction_size_policy` of
  `Sidereon.GNSS.SSR.CorrectedEphemeris`.
  """
  @spec solve_ssr_at_exact_epoch(
          Broadcast.t(),
          SSR.t(),
          [observation()],
          epoch(),
          ExactEpoch.t(),
          keyword()
        ) :: {:ok, Solution.t()} | {:error, term()}
  @ssr_source_options [:fallback_to_broadcast, :regional_providers, :correction_size_policy]
  @option_keys @ssr_source_options ++ @epoch_solve_options
  def solve_ssr_at_exact_epoch(broadcast, ssr, observations, civil_epoch, exact_epoch, opts \\ [])

  def solve_ssr_at_exact_epoch(
        %Broadcast{} = broadcast,
        %SSR{} = ssr,
        observations,
        civil_epoch,
        %ExactEpoch{} = exact_epoch,
        opts
      )
      when is_list(observations) do
    {source_opts, opts} = Keyword.split(opts, @ssr_source_options)

    cond do
      not is_boolean(Keyword.get(source_opts, :fallback_to_broadcast, false)) ->
        {:error, {:invalid_option, :fallback_to_broadcast}}

      not is_list(Keyword.get(source_opts, :regional_providers, [])) ->
        {:error, {:invalid_option, :regional_providers}}

      Keyword.get(source_opts, :correction_size_policy, :strict) not in [:strict, :lenient] ->
        {:error, {:invalid_option, :correction_size_policy}}

      true ->
        broadcast
        |> SSR.CorrectedEphemeris.new(ssr, source_opts)
        |> solve_at_exact_epoch(observations, civil_epoch, exact_epoch, opts)
    end
  end

  def solve_ssr_at_exact_epoch(_broadcast, _ssr, _observations, _civil_epoch, _exact_epoch, _opts),
    do: {:error, :invalid_exact_epoch}

  @doc """
  Solve receiver position from pseudoranges and attach a Doppler velocity solve.

  `doppler_observations` are `{satellite_id, doppler_hz, carrier_hz}` rows, with the
  drift of the satellite clock `sat_clock_drift_s_s` as an optional fourth element,
  zero without it. A row without its carrier gives
  `{:error, {:missing_carrier, satellite_id}}`.

  `source` is any ephemeris source,
  `t:Sidereon.GNSS.EphemerisSource.t/0`.

  Options are those of `solve/4` without `:robust` and its settings, plus
  `:earth_rotation`: `:range_derivative` (default), the exact time derivative of the
  Sagnac range term, or `:rtklib_resdop`, the term of RTKLIB's `resdop`.
  `:max_pdop`, `:max_gdop`, `:min_plausible_radius_m`,
  `:max_plausible_radius_m`, `:max_converged_residual_rms_m` and
  `:coarse_search` apply to the position as in `solve/4`; a refused position
  returns its error without a velocity. The fault exclusion of `:robust` is not
  part of this solve and gives `{:error, {:unsupported_option, :robust}}`. An
  unknown option gives `{:error, {:invalid_option, key}}`.
  """
  @spec solve_with_doppler(
          EphemerisSource.t(),
          [observation()],
          [doppler_observation()],
          epoch(),
          keyword()
        ) :: {:ok, DopplerSolution.t()} | {:error, term()}
  @option_keys [:earth_rotation, :noise_model, :beidou_if_bias_corrected | @epoch_solve_options]
  def solve_with_doppler(source, observations, doppler_observations, epoch, opts \\ [])

  def solve_with_doppler(source, observations, doppler_observations, epoch, opts)
      when is_list(observations) and is_list(doppler_observations) do
    with :ok <- Inputs.refuse_stated(opts, [:robust, :noise_model, :beidou_if_bias_corrected]),
         {:ok, source} <- EphemerisSource.to_nif_term(source),
         {:ok, limits, coarse_search_seeds} <- Inputs.solve_policy(opts),
         {:ok, with_geodetic} <- Inputs.with_geodetic(opts),
         {:ok, huber} <- Inputs.optional_huber_tuple(opts),
         {:ok, earth_rotation} <- doppler_earth_rotation_option(opts),
         {:ok, doppler_rows} <- normalize_doppler_observations(doppler_observations),
         {:ok, inputs} <- Inputs.epoch(opts, observations, epoch, robust: huber) do
      NifCallback.call(
        NIF.spp_solve_with_doppler(
          source,
          inputs,
          doppler_rows,
          earth_rotation,
          with_geodetic,
          limits,
          coarse_search_seeds
        )
      )
      |> decode_doppler_solution()
    end
  rescue
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, :spp_solve_with_doppler)
  end

  def solve_with_doppler(_source, _observations, _doppler_observations, _epoch, _opts), do: {:error, :invalid_input}

  @doc """
  Solve single-point positioning using separate satellite-placement pseudoranges.

  `placement` is a `%Sidereon.GNSS.Positioning.SppPlacementOptions{}` (or a
  `%{sat_id => pr_m}` map / `[{sat_id, pr_m}]` list, with optional
  `:beidou_if_bias_corrected` in `opts`). This allows solving ionosphere-free
  combinations while placing satellite transmit epochs from the raw first-code
  pseudorange and honoring pre-applied BeiDou `TGD1`/`TGD2` corrections.

  Options are those of `solve/4` without `:robust` and its settings, plus
  `:beidou_if_bias_corrected`. The ionosphere correction is on by default as in every
  solve, so an ionosphere-free combination needs `ionosphere: false`. `:robust` is not
  part of this solve and returns `{:error, {:unsupported_option, :robust}}`;
  unknown or inactive options return `{:error, {:invalid_option, key}}`.
  """
  @spec solve_with_placement_pseudoranges(
          EphemerisSource.t(),
          [observation()],
          SppPlacementOptions.t() | %{String.t() => number()} | [observation()],
          epoch(),
          keyword()
        ) :: {:ok, Solution.t()} | {:error, term()}
  @option_keys [:beidou_if_bias_corrected, :noise_model, :earth_rotation | @epoch_solve_options]
  def solve_with_placement_pseudoranges(source, observations, placement, epoch, opts \\ [])

  def solve_with_placement_pseudoranges(source, observations, placement, epoch, opts) when is_list(observations) do
    with :ok <- Inputs.refuse_stated(opts, [:robust, :noise_model, :earth_rotation]),
         {:ok, source} <- EphemerisSource.to_nif_term(source),
         {:ok, limits, coarse_search_seeds} <- Inputs.solve_policy(opts),
         {:ok, with_geodetic} <- Inputs.with_geodetic(opts),
         {:ok, huber} <- Inputs.optional_huber_tuple(opts),
         {:ok, placement_pairs, beidou_if_bias_corrected} <- normalize_placement_options(placement, opts),
         {:ok, inputs} <- Inputs.epoch(opts, observations, epoch, robust: huber) do
      NifCallback.call(
        NIF.spp_solve_with_placement(
          source,
          inputs,
          placement_pairs,
          beidou_if_bias_corrected,
          with_geodetic,
          limits,
          coarse_search_seeds
        )
      )
      |> Decode.decode()
    end
  rescue
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, :spp_solve_with_placement)
  end

  def solve_with_placement_pseudoranges(_source, _observations, _placement, _epoch, _opts), do: {:error, :invalid_input}

  @doc """
  Solve preferring precise SP3 products, falling back to broadcast ephemeris,
  reporting which source produced the fix and how stale it is.

  The precise path is tried first through the product-staleness selection layer
  (`Sidereon.GNSS.Staleness`) at the receive `epoch`:

    * if a precise product covers the epoch it is used, and the result's source is
      `{:precise, metadata}` with `:exact` (zero staleness) metadata. The solve is
      bit-for-bit identical to `solve/4` on that SP3, and a solve failure here is a
      genuine error returned as `{:error, {:precise, reason}}`, never masked by a
      silent broadcast re-solve;
    * if a stale-but-within-cap precise product is selected and produces a fix,
      the source is `{:precise, metadata}` with `:nearest_prior` (nonzero
      staleness) metadata;
    * if the selected stale product cannot serve the epoch, or the precise
      selection is declined outright, broadcast produces the fix and the source is
      `{:broadcast, reason}` recording why precise was not used.

  `precise` is a list of `Sidereon.GNSS.SP3` products (it may be empty, forcing the
  second source); `fallback` is any ephemeris source, usually a `Sidereon.GNSS.Broadcast`
  product. The results name it `:broadcast` whatever it is.

  ## Options

    * `:policy` - a `Sidereon.GNSS.Staleness.Policy` bounding how stale a precise
      product may be before the second source is preferred (default: a three-day cap). A
      zero-second cap forces the second source whenever no product covers the exact epoch.
    * `:broadcast_options` - options of the solve on the second source, over those of the
      call: `:ionosphere`, `:troposphere` and the coefficients, models, surface values,
      GLONASS channels, clocks, pseudorange code and initial guess of `solve/4`. The
      arithmetic of NeQuick-G is one for both.

  The remaining options are those of `solve/4` and hold for both sources. Without stated
  coefficients of the ionosphere both solves take those of the second source, and the
  grid of the GEO of a `Sidereon.GNSS.SBAS.CorrectedEphemeris` is taken by the second solve
  alone. Stated coefficients hold for both solves. Eight zeros for them in
  `:broadcast_options` leave the second one those of its source. A stated
  `:sbas_iono_grid` holds for both solves too. The inputs of an epoch that
  `Sidereon.GNSS.SPP` assembled over such a source state the grid: take it in
  `:broadcast_options` alone, if the precise solve is to do without.

  Returns `{:ok, %Sidereon.GNSS.Positioning.SourcedSolution{}}` or
  `{:error, {:precise, reason}}` / `{:error, {:broadcast, reason}}` where `reason`
  is the SPP solve error from the path that failed.

  `:max_pdop`, `:max_gdop`, `:min_plausible_radius_m`,
  `:max_plausible_radius_m`, `:max_converged_residual_rms_m` and
  `:coarse_search` apply to the solve on either source as in `solve/4`. A precise
  fix that a limit refuses is `{:error, {:precise, reason}}`, from a stale product
  too: broadcast is not tried in its place. The fault exclusion of `:robust` is
  refused with `{:error, {:unsupported_option, :robust}}`.
  """
  @spec solve_with_fallback([SP3.t()], EphemerisSource.t(), [observation()], epoch(), keyword()) ::
          {:ok, SourcedSolution.t()} | {:error, term()}
  @option_keys [:policy, :broadcast_options | @epoch_solve_options]
  def solve_with_fallback(precise, fallback, observations, epoch, opts \\ [])
      when is_list(precise) and is_list(observations) do
    with :ok <- Inputs.refuse_stated(opts, [:robust]),
         {:ok, precise} <- precise_handles(precise),
         {:ok, fallback} <- EphemerisSource.to_nif_term(fallback),
         {:ok, limits, coarse_search_seeds} <- Inputs.solve_policy(opts),
         {:ok, with_geodetic} <- Inputs.with_geodetic(opts),
         {:ok, huber} <- Inputs.optional_huber_tuple(opts),
         {:ok, policy} <- staleness_policy(Keyword.get_lazy(opts, :policy, &Staleness.Policy.default/0)),
         {:ok, second_opts} <- fallback_options(opts),
         {:ok, precise_inputs} <- Inputs.epoch(opts, observations, epoch, robust: huber),
         {:ok, fallback_inputs} <- Inputs.epoch(second_opts, observations, epoch, robust: huber) do
      NifCallback.call(
        NIF.spp_solve_with_fallback(
          precise,
          fallback,
          precise_inputs,
          fallback_inputs,
          policy.max_staleness_s,
          with_geodetic,
          limits,
          coarse_search_seeds
        )
      )
      |> decode_sourced_solution()
    end
  rescue
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, :spp_solve_with_fallback)
  end

  defp precise_handles(products) do
    if Enum.all?(products, &is_struct(&1, SP3)),
      do: {:ok, Enum.map(products, & &1.handle)},
      else: {:error, :invalid_source}
  end

  # The options of the solve on the second source. The arithmetic of NeQuick-G is one for
  # both solves.
  defp fallback_options(opts) do
    keys = Inputs.model_options() -- [:nequick_g_arithmetic]

    case OptionKeys.nested(Keyword.get(opts, :broadcast_options, []), keys, false) do
      {:ok, second} -> {:ok, Inputs.epoch_options(opts, second)}
      {:error, _reason} -> {:error, {:invalid_option, :broadcast_options}}
    end
  end

  defp staleness_policy(%Staleness.Policy{} = policy), do: {:ok, policy}
  defp staleness_policy(_other), do: {:error, {:invalid_option, :policy}}

  @doc """
  Solve many independent SPP epochs against one shared ephemeris source in a single
  call.

  Each epoch is solved exactly as `solve/4` would solve it (the crate's reference
  trust-region path), independently: the receiver clock and position are
  re-estimated per epoch, so the epochs share only the immutable ephemeris and
  policy. `requests` is a list of `t:batch_request/0` (a `{observations, epoch}`
  pair, or a `{observations, epoch, epoch_opts}` triple whose `epoch_opts`
  override the batch-wide options for that epoch, under the same rules as in
  `solve/4`). The result list is in request
  order, one `{:ok, %Solution{}} | {:error, reason}` per epoch with the same
  reasons `solve/4` returns; a per-epoch solve failure does not fail the batch.

  ## Options

  The options of `solve/4` apply to every epoch unless the `epoch_opts` of a request
  override them.

    * `:parallel` - fan the independent per-epoch solves across the crate's thread
      pool (default `true`). Element `i` is byte-for-byte identical to the serial
      result; this only changes throughput. A `Sidereon.GNSS.SBAS.CorrectedEphemeris` is
      solved serially. Set `false` to force the serial path.
      It holds for the whole batch: another value in the `epoch_opts` of a
      request is refused with `{:error, {:unsupported_option, :parallel}}`.

  A batch-wide configuration error (a malformed `:robust`, `:huber`,
  `:coarse_search`, `:parallel`, `:max_pdop`, `:max_gdop`,
  `:min_plausible_radius_m`, `:max_plausible_radius_m`,
  `:max_converged_residual_rms_m`, `:glonass_channels`, `:pseudorange_code` or
  model selector) fails the whole call with `{:error, reason}`, with an empty
  `requests` list too and before any epoch is read. This holds even if every epoch
  overrides the bad value. Without `:robust`, a malformed epoch or `epoch_opts`
  value fails the whole call as well; with it, batch-wide or for that epoch, the
  epoch alone returns an error.

  Returns `{:ok, [per_epoch_result]}` or `{:error, reason}`.
  """
  @spec solve_batch(EphemerisSource.t(), [batch_request()], keyword()) ::
          {:ok, [{:ok, Solution.t()} | {:error, term()}]} | {:error, term()}
  @option_keys {[:parallel | @solve_options], epochs: 1}
  def solve_batch(source, requests, opts \\ [])

  def solve_batch(source, requests, opts) when is_list(requests) do
    parallel? = Keyword.get(opts, :parallel, CoreDefaults.get(:batch, :parallel))

    with {:ok, term} <- EphemerisSource.to_nif_term(source),
         {:ok, parallel?} <- Terms.boolean(parallel?, fn _ -> {:invalid_option, :parallel} end),
         {:ok, common, base_policy} <- batch_options(requests, opts),
         :ok <- Enum.find_value(requests, :ok, &epoch_option_error(&1, opts)),
         :ok <- Inputs.check(common),
         {:ok, epochs} <- batch_epochs(source, requests, opts) do
      {solved, epochs} = Enum.split_with(epochs, &match?({:solved, _result, _index}, &1))
      solved = Enum.map(solved, fn {:solved, result, index} -> {result, index} end)

      # The core takes one policy for a batch, so the epochs go to it in groups of the
      # same policy. The batch-wide one is always among them: the core checks it without
      # epochs too.
      results =
        epochs
        |> Enum.group_by(&elem(&1, 0), fn {_policy, inputs, index} -> {inputs, index} end)
        |> Map.put_new(base_policy, [])
        |> Enum.flat_map(fn {{with_geodetic, limits, coarse_search_seeds}, group} ->
          {inputs, indices} = Enum.unzip(group)

          NifCallback.call(NIF.spp_solve_batch(term, inputs, with_geodetic, limits, coarse_search_seeds, parallel?))
          |> Enum.map(&Decode.decode/1)
          |> Enum.zip(indices)
        end)

      {:ok, (solved ++ results) |> Enum.sort_by(&elem(&1, 1)) |> Enum.map(&elem(&1, 0))}
    end
  rescue
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, :spp_solve_batch)
  end

  # The options that hold for the whole batch, without the settings that only some epochs
  # use, and the policy of an epoch without one of its own.
  defp batch_options(requests, opts) do
    huber? = Keyword.get(opts, :huber, false)
    robust? = Keyword.get(opts, :robust, false)

    with {:ok, _} <- Terms.boolean(robust?, fn _ -> {:invalid_option, :robust} end),
         {:ok, _} <- Terms.boolean(huber?, fn _ -> {:invalid_option, :huber} end),
         :ok <- if(robust? and huber?, do: {:error, {:incompatible_options, [:robust, :huber]}}, else: :ok),
         :ok <- settings_in_use(opts, any_active?(requests, opts, :huber), any_active?(requests, opts, :robust)),
         {:ok, _tuning} <- if(huber?, do: Inputs.huber_tuple(opts), else: {:ok, nil}),
         {:ok, policy} <- batch_policy(opts),
         do: {:ok, Inputs.common_options(opts, epochs_options(requests)), policy}
  end

  defp batch_policy(opts) do
    with {:ok, limits, coarse_search_seeds} <- Inputs.solve_policy(opts),
         {:ok, with_geodetic} <- Inputs.with_geodetic(opts),
         do: {:ok, {with_geodetic, limits, coarse_search_seeds}}
  end

  # The keys of one epoch's options. The epochs of a batch share the choice of
  # the thread pool, which one of them may repeat.
  defp epoch_option_error({_observations, _epoch, epoch_opts}, opts) when is_list(epoch_opts) do
    with :ok <- OptionKeys.check(epoch_opts, [:parallel | @solve_options], false),
         :ok <-
           OptionKeys.idle(
             epoch_opts,
             [parallel: Keyword.get(opts, :parallel, CoreDefaults.get(:batch, :parallel))],
             :unsupported_option
           ),
         combined = Keyword.merge(opts, epoch_opts),
         :ok <- settings_in_use(epoch_opts, combined[:huber] == true, combined[:robust] == true),
         do: nil
  end

  defp epoch_option_error(_request, _opts), do: nil

  defp epochs_options(requests) do
    Enum.map(requests, fn
      {_observations, _epoch, opts} when is_list(opts) -> opts
      _request -> []
    end)
  end

  defp any_active?(requests, opts, key), do: Enum.any?([opts | epochs_options(requests)], &(&1[key] == true))

  # Refuses a setting that the solve does not read: one of the reweighting without it, or
  # of the exclusion solve without `:robust`.
  defp settings_in_use(opts, huber?, robust?) do
    huber = if huber? or robust?, do: [], else: @huber_tuning_options
    robust = if robust?, do: [], else: @robust_solve_options
    OptionKeys.idle(opts, Inputs.with_defaults(huber ++ robust))
  end

  # The epochs of a batch, each with its policy. The first configuration error, such as a
  # bad epoch time, fails the whole batch rather than silently dropping an epoch. The core
  # has no batch of solves with the fault exclusion, so such an epoch is solved alone, with
  # an error of its own.
  defp batch_epochs(source, requests, opts) do
    requests
    |> Enum.with_index()
    |> Enum.reduce_while({:ok, []}, fn {request, index}, {:ok, acc} ->
      case batch_epoch(source, request, index, opts) do
        {:error, _} = error -> {:halt, error}
        epoch -> {:cont, {:ok, [epoch | acc]}}
      end
    end)
  end

  defp batch_epoch(source, {observations, epoch}, index, opts),
    do: batch_epoch(source, {observations, epoch, []}, index, opts)

  defp batch_epoch(source, {observations, epoch, epoch_opts}, index, base_opts) when is_list(epoch_opts) do
    # A setting that holds for other epochs of the batch does not belong to this one.
    opts = base_opts |> Inputs.epoch_options(epoch_opts) |> Keyword.delete(:parallel) |> own_settings()

    case Keyword.get(opts, :robust, false) do
      false ->
        with {:ok, policy} <- batch_policy(opts),
             {:ok, huber} <- Inputs.optional_huber_tuple(opts),
             {:ok, inputs} <- Inputs.epoch(opts, observations, epoch, robust: huber, epoch_index: index),
             do: {policy, inputs, index}

      true ->
        {:solved, solve(source, observations, epoch, opts), index}

      _other ->
        {:error, {:invalid_option, :robust}}
    end
  end

  defp batch_epoch(_source, _request, _index, _opts), do: {:error, :invalid_input}

  defp own_settings(opts) do
    robust? = opts[:robust] == true
    settings = if robust?, do: [], else: @robust_solve_options
    tuning = if robust? or opts[:huber] == true, do: [], else: @huber_tuning_options
    Keyword.drop(opts, settings ++ tuning)
  end

  # Decode the `{:ok, {solution_body, source}}` / `{:error, {path, reason}}` term
  # the fallback NIF returns. The solution body reuses the SPP decoder; the source
  # provenance reuses the staleness metadata / selection-error decoders so the
  # `{:precise, _}` and `{:broadcast, _}` shapes carry the same structs as the
  # standalone selection layer.
  defp decode_sourced_solution({:ok, {body, source}}) do
    case Decode.decode({:ok, body}) do
      {:ok, solution} ->
        {:ok, %SourcedSolution{solution: solution, source: decode_source(source)}}

      {:error, _} = error ->
        error
    end
  end

  defp decode_sourced_solution({:error, {path, reason}}) when path in [:precise, :broadcast],
    do: {:error, {path, reason}}

  defp decode_sourced_solution({:error, _} = error), do: error
  defp decode_sourced_solution(other), do: {:error, other}

  defp decode_source({:precise, metadata}), do: {:precise, Staleness.decode_metadata(metadata)}

  defp decode_source({:broadcast, {:precise_unavailable, selection_error}}),
    do: {:broadcast, {:precise_unavailable, Staleness.decode_selection_error(selection_error)}}

  defp decode_source({:broadcast, {:precise_degraded_unusable, metadata, spp_reason}}),
    do: {:broadcast, {:precise_degraded_unusable, Staleness.decode_metadata(metadata), spp_reason}}

  defp doppler_earth_rotation_option(opts) do
    Terms.member(
      Keyword.get(opts, :earth_rotation, CoreDefaults.get(:positioning, :earth_rotation)),
      [:rtklib_resdop, :range_derivative],
      fn _ ->
        {:invalid_option, :earth_rotation}
      end
    )
  end

  defp normalize_placement_options(%SppPlacementOptions{pseudoranges_m: map, beidou_if_bias_corrected: corrected}, opts)
       when is_map(map) and is_boolean(corrected) do
    # An option that contradicts the struct is refused.
    if Keyword.get(opts, :beidou_if_bias_corrected, corrected) == corrected,
      do: normalize_placement_pairs(Map.to_list(map), corrected),
      else: {:error, {:invalid_option, :beidou_if_bias_corrected}}
  end

  defp normalize_placement_options(map, opts) when is_map(map) and not is_struct(map) do
    flag = Keyword.get(opts, :beidou_if_bias_corrected, false)

    if is_boolean(flag) do
      normalize_placement_pairs(Map.to_list(map), flag)
    else
      {:error, {:invalid_option, :beidou_if_bias_corrected}}
    end
  end

  defp normalize_placement_options(list, opts) when is_list(list) do
    flag = Keyword.get(opts, :beidou_if_bias_corrected, false)

    if is_boolean(flag) do
      normalize_placement_pairs(list, flag)
    else
      {:error, {:invalid_option, :beidou_if_bias_corrected}}
    end
  end

  defp normalize_placement_options(_other, _opts), do: {:error, {:invalid_option, :placement}}

  defp normalize_placement_pairs(pairs, flag) do
    pairs
    |> Enum.reduce_while({:ok, []}, fn
      {sat, pr}, {:ok, acc} when is_binary(sat) ->
        case Numbers.finite_float(pr, on_error: fn _ -> {:invalid_option, :placement} end) do
          {:ok, pr_f} -> {:cont, {:ok, [{sat, pr_f} | acc]}}
          {:error, _} = err -> {:halt, err}
        end

      _other, _acc ->
        {:halt, {:error, {:invalid_option, :placement}}}
    end)
    |> case do
      {:ok, entries} -> {:ok, Enum.reverse(entries), flag}
      {:error, _} = err -> err
    end
  end

  defp normalize_doppler_observations(observations) when is_list(observations) do
    observations
    |> Enum.reduce_while({:ok, []}, fn observation, {:ok, acc} ->
      case normalize_doppler_observation(observation) do
        {:ok, row} -> {:cont, {:ok, [row | acc]}}
        {:error, _} = err -> {:halt, err}
      end
    end)
    |> case do
      {:ok, rows} -> {:ok, Enum.reverse(rows)}
      {:error, _} = err -> err
    end
  end

  defp normalize_doppler_observation({sat, _doppler_hz}) when is_binary(sat), do: {:error, {:missing_carrier, sat}}

  defp normalize_doppler_observation({sat, _doppler_hz, nil}) when is_binary(sat), do: {:error, {:missing_carrier, sat}}

  defp normalize_doppler_observation({sat, _doppler_hz, nil, _drift}) when is_binary(sat),
    do: {:error, {:missing_carrier, sat}}

  defp normalize_doppler_observation({sat, doppler_hz, carrier_hz} = obs) when is_binary(sat) do
    with {:ok, d} <- Numbers.finite_float(doppler_hz, on_error: fn _ -> {:invalid_doppler_observation, obs} end),
         {:ok, c} <- Numbers.finite_float(carrier_hz, on_error: fn _ -> {:invalid_doppler_observation, obs} end) do
      {:ok, {sat, d, c, 0.0}}
    end
  end

  defp normalize_doppler_observation({sat, doppler_hz, carrier_hz, sat_clock_drift_s_s} = obs) when is_binary(sat) do
    with {:ok, d} <- Numbers.finite_float(doppler_hz, on_error: fn _ -> {:invalid_doppler_observation, obs} end),
         {:ok, c} <- Numbers.finite_float(carrier_hz, on_error: fn _ -> {:invalid_doppler_observation, obs} end),
         {:ok, drift} <-
           Numbers.finite_float(sat_clock_drift_s_s, on_error: fn _ -> {:invalid_doppler_observation, obs} end) do
      {:ok, {sat, d, c, drift}}
    end
  end

  defp normalize_doppler_observation(other), do: {:error, {:invalid_doppler_observation, other}}

  defp decode_doppler_solution({:ok, {receiver_body, velocity, velocity_error}}) do
    with {:ok, receiver} <- Decode.decode({:ok, receiver_body}) do
      {:ok,
       %DopplerSolution{
         receiver: receiver,
         velocity: decode_velocity_payload(velocity),
         velocity_error: velocity_error
       }}
    end
  end

  defp decode_doppler_solution(other), do: Decode.map_solve_error(other)

  defp decode_velocity_payload(nil), do: nil

  defp decode_velocity_payload({velocity, speed, clock_drift, state_covariance, residuals, used_sats, extrapolated}) do
    %{
      velocity_m_s: velocity,
      speed_m_s: speed,
      clock_drift_s_s: clock_drift,
      state_covariance: state_covariance,
      residuals_m_s: Map.new(residuals),
      used_sats: used_sats,
      extrapolated_sats: extrapolated,
      n_satellites: length(used_sats)
    }
  end

  defp run_robust_solve(source, observations, epoch, opts) do
    cond do
      Keyword.has_key?(opts, :weights) and opts[:unsafe_unit_weights] == true ->
        {:error, {:incompatible_options, [:unsafe_unit_weights, :weights]}}

      Keyword.has_key?(opts, :weights) ->
        run_core_robust_solve(source, observations, epoch, opts)

      Keyword.get(opts, :unsafe_unit_weights, false) == true ->
        run_core_robust_solve(source, observations, epoch, Keyword.put(opts, :weights, :unit))

      true ->
        {:error, {:robust_requires_noise_model, :no_weights}}
    end
  end

  defp run_core_robust_solve(source, observations, epoch, opts) do
    solve_only = [:robust, :huber, :unsafe_unit_weights]

    case QC.robust_fde(source, observations, epoch, Keyword.drop(opts, solve_only)) do
      {:ok, %{solution: solution, excluded: excluded, iterations: iterations, raim: raim}} ->
        metadata =
          Map.put(solution.metadata, :fde, %{
            excluded: excluded,
            iterations: iterations,
            raim: raim
          })

        {:ok, %{solution | metadata: metadata}}

      {:error, reason} ->
        {:error, reason}
    end
  end
end

defmodule Sidereon.GNSS.Positioning do
  @moduledoc """
  GNSS single-point positioning (SPP): recover a receiver position, clock bias,
  and geometry diagnostics from one epoch of pseudorange observations against a
  precise SP3 ephemeris or a broadcast navigation product.

  This is the Elixir surface over the `sidereon-core` SPP solver. Given an
  ephemeris source, an `Sidereon.GNSS.SP3` product or an `Sidereon.GNSS.Broadcast`
  handle (GPS / Galileo / BeiDou / GLONASS), a set of single-frequency
  pseudoranges, the receive epoch, and the broadcast/atmosphere parameters, it
  runs the transmit-time iteration and trust-region least-squares solve in the
  crate and returns an `Sidereon.GNSS.Positioning.Solution`. A mixed-constellation
  set is solved together with one receiver clock per system. No positioning math
  lives on the Elixir side; this module marshals units and epoch arguments and
  decodes the result.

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

  The epoch is interpreted in the SP3 product's own time scale (typically GPST);
  no leap-second shifting is applied. The seconds-since-J2000, second-of-day, and
  fractional day-of-year arguments the crate needs are derived from the supplied
  epoch via `Sidereon.GNSS.Time`.

  ## Example

      {:ok, sp3} = Sidereon.GNSS.SP3.load("igs.sp3")

      observations = [{"G01", 2.41e7}, {"G02", 2.49e7}, {"G05", 2.05e7}, {"G07", 2.30e7}]

      {:ok, solution} =
        Sidereon.GNSS.Positioning.solve(sp3, observations, ~N[2020-06-24 12:00:00],
          ionosphere: true,
          troposphere: true,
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
  alias Sidereon.GNSS.Positioning.Decode
  alias Sidereon.GNSS.QC
  alias Sidereon.GNSS.SBAS.IonoGrid, as: SbasIonoGrid
  alias Sidereon.GNSS.SP3
  alias Sidereon.GNSS.SSR
  alias Sidereon.GNSS.Staleness
  alias Sidereon.GNSS.Staleness.StalenessMetadata
  alias Sidereon.GNSS.Time
  alias Sidereon.GNSS.Time.ExactEpoch
  alias Sidereon.GNSS.Time.RtklibEpoch
  alias Sidereon.NIF
  alias Sidereon.NifCall
  alias Sidereon.Validation.{Numbers, OptionKeys, Options, Terms}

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
    pseudorange residuals in meters, in `used_sats` order. `estpos_residuals`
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
    (the ionosphere correction was requested and the satellite has no resolvable
    carrier, such as a GLONASS satellite with no channel or a channel outside
    `-7..6`). A satellite is reported with the first reason that applies, tested
    in that order. `metadata` reports solver iterations, convergence, the
    corrections applied, and the geometry redundancy: `used_count`, the distinct
    `systems`, the `redundancy` (degrees of freedom, `used_count - (3 + systems)`),
    `raim_checkable?` (`redundancy >= 1`), and `geometry_quality` with the
    core observability tier, rank, condition number, GDOP, RAIM checkability, and
    covariance-validation flag. An exactly determined fix has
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

  @default_initial_guess {0.0, 0.0, 0.0, 0.0}
  # Default number of golden-spiral surface seeds when `:coarse_search` is on
  # without an explicit count. Pinned by the cold-start measurement: this many
  # seeds cover the sphere finely enough that at least one lands in the
  # convergence basin on the ESBC00DNK GPS-L1 arc, with margin under the bar.
  @default_coarse_seeds 24
  @solve_policy_options [
    :max_pdop,
    :max_gdop,
    :min_plausible_radius_m,
    :max_plausible_radius_m,
    :max_converged_residual_rms_m,
    :coarse_search,
    :huber,
    :robust
  ]
  @huber_tuning_options [:huber_k, :huber_sigma, :huber_max_iter, :huber_outer_tol_m]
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
  @model_options [
    :ionosphere,
    :galileo_ionosphere,
    :nequick_g_arithmetic,
    :glonass_channels,
    :troposphere,
    :troposphere_model,
    :klobuchar_alpha,
    :klobuchar_beta,
    :beidou_klobuchar,
    :galileo_nequick,
    :sbas_iono_grid,
    :pressure_hpa,
    :temperature_k,
    :relative_humidity,
    :initial_guess,
    :with_geodetic,
    :pseudorange_code,
    :qzss_clock
  ]
  @exact_epoch_options @model_options ++ @solve_policy_options ++ @huber_tuning_options
  @solve_options @exact_epoch_options ++ @robust_solve_options
  @default_alpha {0.0, 0.0, 0.0, 0.0}
  @default_beta {0.0, 0.0, 0.0, 0.0}

  @doc """
  Solve single-point positioning for one receive epoch.

  `source` is a loaded ephemeris product, an `Sidereon.GNSS.SP3` precise product or an
  `Sidereon.GNSS.Broadcast` broadcast-navigation product. `observations` is a
  list of `{satellite_id, pseudorange_m}` pairs (ids like `"G01"`, pseudoranges
  in meters), and `epoch` is a `NaiveDateTime` or `{{y, m, d}, {h, min, s}}`
  tuple in the product's time scale.

  ## Options

    * `:ionosphere` - apply the broadcast Klobuchar ionosphere correction (default
      `false`); the L1 delay is scaled to each satellite's carrier by `(f_L1/f)^2`,
      covering GPS L1, Galileo E1, and BeiDou B1I. A GLONASS satellite's FDMA
      carrier is resolved per satellite from `:glonass_channels`; with the
      ionosphere requested, a GLONASS observation with no channel or a channel
      outside `-7..6` is left out of the solve and reported in `rejected_sats` as
      `{sat, :ionosphere_carrier_unresolved}`, and the rest of the epoch is
      solved. An epoch left with too few satellites fails with
      `{:too_few_satellites, used, required}`.
    * `:galileo_ionosphere` - for broadcast solves, use `:gps_klobuchar`
      (default) or `:nequick_g`. When `:ionosphere` is enabled and the epoch
      contains Galileo pseudoranges, NeQuick-G requires GAL coefficients in
      effect at reception. Missing coefficients give
      `{:error, {:missing_galileo_nequick_coefficients, 0}}`.
    * `:nequick_g_arithmetic` - the arithmetic of NeQuick-G, `:exact` (default)
      or `:fast`, see `Sidereon.GNSS.Ionosphere.nequick_g_stec/3`. It applies
      where the solve evaluates NeQuick-G: a broadcast solve with
      `galileo_ionosphere: :nequick_g` or an SP3 solve with `:galileo_nequick`,
      for the Galileo pseudoranges when `:ionosphere` is enabled. In every other
      solve `:fast` is refused. Any other value returns
      `{:error, {:invalid_option, :nequick_g_arithmetic}}`.
    * `:glonass_channels` - the GLONASS FDMA channel map `%{slot => channel}`
      (default `%{}`), where `slot` is the GLONASS satellite slot/PRN and
      `channel` is its FDMA frequency channel `k` (valid `[-7, +6]`), as carried
      in the broadcast nav `freq_channel` field or a RINEX `GLONASS SLOT / FRQ #`
      header. It gives the carrier of the GLONASS pseudoranges: for the
      `(f_L1/f_k)^2` scaling of the ionospheric correction and, without
      `:ionosphere`, for the variance of the uncorrected delay and so for the
      weights. It has no effect on the other constellations. A value that is not
      a `%{integer => integer}` map returns
      `{:error, {:invalid_option, :glonass_channels}}`.
    * `:troposphere` - apply the Saastamoinen/Niell troposphere correction (default `false`)
    * `:klobuchar_alpha` - broadcast alpha coefficients, 4-tuple (default zeros)
    * `:klobuchar_beta` - broadcast beta coefficients, 4-tuple (default zeros)
    * `:beidou_klobuchar` - optional BeiDou Klobuchar coefficients as
      `%{alpha: tuple4 | list4, beta: tuple4 | list4}` or `{alpha, beta}`
      (default `nil`). Without them a broadcast solve uses the BeiDou
      coefficients of the navigation product in effect at reception, and an SP3
      solve `:klobuchar_alpha` and `:klobuchar_beta`
    * `:galileo_nequick` - optional Galileo NeQuick-G coefficients for SP3
      solves as `%{ai0: num, ai1: num, ai2: num}` or `{ai0, ai1, ai2}`
      (default `nil`)
    * `:sbas_iono_grid` - optional `%Sidereon.GNSS.SBAS.IonoGrid{}` for SP3
      solves (default `nil`). It gives the whole ionosphere: a satellite outside
      the grid is rejected, and the coefficients of another ionosphere model
      return `{:error, {:invalid_option, key}}` beside it.
    * `:pressure_hpa` - pressure at the receiver, hPa
    * `:temperature_k` - temperature at the receiver, kelvin
    * `:relative_humidity` - relative humidity fraction `[0, 1]`

      Without any of these three the solve takes the standard atmosphere at the
      height of the receiver. One or two of them without the rest return
      `{:error, {:missing_field, key}}`, and zero for all three returns
      `{:error, {:invalid_option, :pressure_hpa}}`.

      The coefficients, the grid and the Galileo model above need
      `:ionosphere`, the surface values and `:troposphere_model` need
      `:troposphere`, and `troposphere_model: :rtklib` takes no surface values.
      A setting of a correction that is not switched on returns
      `{:error, {:option_requires, key, :ionosphere}}` or, for the troposphere,
      `{:error, {:option_requires, key, :troposphere}}`, unless it states the
      default; the surface values have none. With `ionosphere: false` or `troposphere: false` stated it may
      stay in place, except `:beidou_klobuchar`, which returns
      `{:error, {:option_requires, :beidou_klobuchar, :ionosphere}}` then too. Any other
      setting that the solve would not use returns `{:error, {:invalid_option, key}}`. An
      option that is `nil` is not stated.
    * `:initial_guess` - `{x_m, y_m, z_m, b_m}` start point (default all zeros)
    * `:with_geodetic` - also return the geodetic position (default `true`)
    * `:pseudorange_code` - which code the pseudoranges are:
      `:single_frequency` (default), from which the broadcast single-frequency
      group delay (GPS/QZSS TGD, Galileo BGD, BeiDou TGD1, NavIC `(f_S/f_L5)^2`
      TGD) of the record the satellite clock came from is subtracted, as RTKLIB
      `prange` does, or `:ionosphere_free`, to which none applies. Any other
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
  `{:robust_requires_noise_model, :no_weights}`,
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
  @spec solve(SP3.t() | Broadcast.t(), [observation()], epoch(), keyword()) ::
          {:ok, Solution.t()} | {:error, term()}
  @option_keys @solve_options
  def solve(source, observations, epoch, opts \\ [])

  def solve(%SP3{handle: handle} = source, observations, epoch, opts) when is_list(observations) do
    dispatch(source, :sp3, handle, observations, epoch, opts)
  end

  def solve(%Broadcast{handle: handle} = source, observations, epoch, opts) when is_list(observations) do
    dispatch(source, :broadcast, handle, observations, epoch, opts)
  end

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
  @option_keys @solve_options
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
    * `:ionosphere` - apply the Klobuchar ionosphere model (default `false`)
    * `:troposphere` - apply the RTKLIB Saastamoinen troposphere model (default `false`)
    * `:klobuchar_alpha` - 4-tuple of broadcast alpha coefficients (default zeros)
    * `:klobuchar_beta` - 4-tuple of broadcast beta coefficients (default zeros).
      Coefficients need `ionosphere: true`, unless `ionosphere: false` is stated.
    * `:pseudorange_code` - `:single_frequency` (default) or `:ionosphere_free`

  The limits, the start search and the reweighting of `solve/4` are not part of
  `pntpos`. Stating one of them is an `:invalid_input` error.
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
                ] ++ @solve_policy_options, error: :rtklib_option_error}
  def solve_rtklib(source, observations, receive_epoch, opts \\ [])

  def solve_rtklib(%Broadcast{handle: handle}, observations, %RtklibEpoch{handle: epoch}, opts)
      when is_list(observations) and is_list(opts) do
    with {:ok, obs} <- normalize_rtklib_observations(observations),
         {:ok, initial_guess} <- normalize_rtklib_guess(Keyword.get(opts, :initial_guess, {0.0, 0.0, 0.0})),
         {:ok, alpha} <- normalize_rtklib_tuple4(Keyword.get(opts, :klobuchar_alpha, @default_alpha)),
         {:ok, beta} <- normalize_rtklib_tuple4(Keyword.get(opts, :klobuchar_beta, @default_beta)),
         {:ok, pseudorange_code} <- rtklib_pseudorange_code(opts),
         {:ok, elevation_mask_rad, fault_exclusion} <- rtklib_options(opts),
         {:ok, apply_iono} <- rtklib_bool(Keyword.get(opts, :ionosphere, false), :ionosphere),
         {:ok, apply_tropo} <- rtklib_bool(Keyword.get(opts, :troposphere, false), :troposphere),
         :ok <- rtklib_klobuchar_in_use(opts, apply_iono) do
      case NIF.spp_solve_rtklib(
             handle,
             obs,
             epoch,
             initial_guess,
             apply_iono,
             apply_tropo,
             alpha,
             beta,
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

  defp rtklib_klobuchar_in_use(_opts, true), do: :ok

  defp rtklib_klobuchar_in_use(opts, false) do
    with {:error, reason} <- OptionKeys.needs(opts, with_defaults([:klobuchar_alpha, :klobuchar_beta]), :ionosphere),
         do: {:error, rtklib_option_error(reason)}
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

  defp normalize_rtklib_tuple4({a, b, c, d}) when is_number(a) and is_number(b) and is_number(c) and is_number(d),
    do: {:ok, {a / 1.0, b / 1.0, c / 1.0, d / 1.0}}

  defp normalize_rtklib_tuple4([a, b, c, d]) when is_number(a) and is_number(b) and is_number(c) and is_number(d),
    do: {:ok, {a / 1.0, b / 1.0, c / 1.0, d / 1.0}}

  defp normalize_rtklib_tuple4(_other),
    do: {:error, %RtklibSppError{kind: :invalid_input, detail: %{}, message: "expected 4-element Klobuchar tuple"}}

  defp rtklib_pseudorange_code(opts) do
    case pseudorange_code_option(opts) do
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
    with {:error, {:unsupported_option, key}} <- refuse_stated(opts, @solve_policy_options) do
      {:error, %RtklibSppError{kind: :invalid_input, detail: %{}, message: "solve_rtklib has no #{key} option"}}
    end
  end

  # RTKLIB corrects every system with the Klobuchar model.
  defp rtklib_no_nequick(opts) do
    with {:error, _reason} <- refuse_stated(opts, [:nequick_g_arithmetic]) do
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

  @doc "Solve SPP using an exact receive label and separate civil-day model fields."
  @spec solve_at_exact_epoch(
          SP3.t() | Broadcast.t(),
          [observation()],
          epoch(),
          ExactEpoch.t(),
          keyword()
        ) :: {:ok, Solution.t()} | {:error, term()}
  @option_keys @exact_epoch_options
  def solve_at_exact_epoch(source, observations, civil_epoch, exact_epoch, opts \\ [])

  def solve_at_exact_epoch(source, observations, civil_epoch, %ExactEpoch{handle: exact_handle} = exact_epoch, opts)
      when is_list(observations) and (is_struct(source, SP3) or is_struct(source, Broadcast)) do
    robust? = Keyword.get(opts, :robust, false)
    huber? = Keyword.get(opts, :huber, false)
    coarse = coarse_search_count(Keyword.get(opts, :coarse_search))

    cond do
      not is_boolean(robust?) ->
        {:error, {:invalid_option, :robust}}

      robust? ->
        {:error, {:unsupported_option, :robust}}

      not is_boolean(huber?) ->
        {:error, {:invalid_option, :huber}}

      huber_opt_error(opts) != nil ->
        huber_opt_error(opts)

      coarse == :invalid ->
        {:error, {:invalid_option, :coarse_search}}

      true ->
        run_exact_solve(
          source,
          observations,
          civil_epoch,
          exact_epoch,
          exact_handle,
          opts,
          coarse
        )
    end
  rescue
    error in ErlangError -> NifCall.error(error, __STACKTRACE__, :spp_solve_exact)
  end

  def solve_at_exact_epoch(_source, _observations, _civil_epoch, _exact_epoch, _opts),
    do: {:error, :invalid_exact_epoch}

  @doc "Solve SPP from an SSR-corrected source at an exact receive-epoch label."
  @spec solve_ssr_at_exact_epoch(
          Broadcast.t(),
          SSR.t(),
          [observation()],
          epoch(),
          ExactEpoch.t(),
          keyword()
        ) :: {:ok, Solution.t()} | {:error, term()}
  @option_keys [:fallback_to_broadcast, :regional_providers, :correction_size_policy | @exact_epoch_options]
  def solve_ssr_at_exact_epoch(broadcast, ssr, observations, civil_epoch, exact_epoch, opts \\ [])

  def solve_ssr_at_exact_epoch(
        %Broadcast{} = broadcast,
        %SSR{} = ssr,
        observations,
        civil_epoch,
        %ExactEpoch{handle: exact_handle} = exact_epoch,
        opts
      )
      when is_list(observations) do
    robust? = Keyword.get(opts, :robust, false)
    huber? = Keyword.get(opts, :huber, false)
    coarse = coarse_search_count(Keyword.get(opts, :coarse_search))

    cond do
      not is_boolean(robust?) ->
        {:error, {:invalid_option, :robust}}

      robust? ->
        {:error, {:unsupported_option, :robust}}

      not is_boolean(huber?) ->
        {:error, {:invalid_option, :huber}}

      huber_opt_error(opts) != nil ->
        huber_opt_error(opts)

      coarse == :invalid ->
        {:error, {:invalid_option, :coarse_search}}

      not is_boolean(Keyword.get(opts, :fallback_to_broadcast, false)) ->
        {:error, {:invalid_option, :fallback_to_broadcast}}

      not is_list(Keyword.get(opts, :regional_providers, [])) ->
        {:error, {:invalid_option, :regional_providers}}

      Keyword.get(opts, :correction_size_policy, :strict) not in [:strict, :lenient] ->
        {:error, {:invalid_option, :correction_size_policy}}

      true ->
        run_exact_solve(
          {:ssr, broadcast, ssr, opts},
          observations,
          civil_epoch,
          exact_epoch,
          exact_handle,
          opts,
          coarse
        )
    end
  rescue
    error in ErlangError -> NifCall.error(error, __STACKTRACE__, :spp_solve_ssr_exact)
  end

  def solve_ssr_at_exact_epoch(_broadcast, _ssr, _observations, _civil_epoch, _exact_epoch, _opts),
    do: {:error, :invalid_exact_epoch}

  @doc """
  Solve receiver position from pseudoranges and attach a Doppler velocity solve.

  `doppler_observations` are `{satellite_id, doppler_hz, carrier_hz}` rows, with the
  drift of the satellite clock `sat_clock_drift_s_s` as an optional fourth element,
  zero without it. A row without its carrier gives
  `{:error, {:missing_carrier, satellite_id}}`.

  Options match the atmospheric, initial-guess, geodetic, GLONASS-channel,
  `:pseudorange_code`, `:qzss_clock`, `:troposphere_model`,
  `:nequick_g_arithmetic` and Huber options from `solve/4`, plus `:earth_rotation`:
  `:range_derivative` (default), the exact time derivative of the Sagnac range term, or
  `:rtklib_resdop`, the term of RTKLIB's `resdop`.
  `:max_pdop`, `:max_gdop`, `:min_plausible_radius_m`,
  `:max_plausible_radius_m`, `:max_converged_residual_rms_m` and
  `:coarse_search` apply to the position as in `solve/4`; a refused position
  returns its error without a velocity. The fault exclusion of `:robust` is not
  part of this solve and gives `{:error, {:unsupported_option, :robust}}`. An
  unknown option gives `{:error, {:invalid_option, key}}`.
  """
  @spec solve_with_doppler(
          SP3.t() | Broadcast.t(),
          [observation()],
          [doppler_observation()],
          epoch(),
          keyword()
        ) :: {:ok, DopplerSolution.t()} | {:error, term()}
  def solve_with_doppler(source, observations, doppler_observations, epoch, opts \\ [])

  def solve_with_doppler(%SP3{handle: handle}, observations, doppler_observations, epoch, opts)
      when is_list(observations) and is_list(doppler_observations) do
    run_solve_with_doppler(:sp3, handle, observations, doppler_observations, epoch, opts)
  end

  def solve_with_doppler(%Broadcast{handle: handle}, observations, doppler_observations, epoch, opts)
      when is_list(observations) and is_list(doppler_observations) do
    run_solve_with_doppler(:broadcast, handle, observations, doppler_observations, epoch, opts)
  end

  def solve_with_doppler(_source, _observations, _doppler_observations, _epoch, _opts), do: {:error, :invalid_input}

  @doc """
  Solve single-point positioning using separate satellite-placement pseudoranges.

  `placement` is a `%Sidereon.GNSS.Positioning.SppPlacementOptions{}` (or a
  `%{sat_id => pr_m}` map / `[{sat_id, pr_m}]` list, with optional
  `:beidou_if_bias_corrected` in `opts`). This allows solving ionosphere-free
  combinations while placing satellite transmit epochs from the raw first-code
  pseudorange and honoring pre-applied BeiDou `TGD1`/`TGD2` corrections.

  Supported options match the core placement-SPP primitive: `:initial_guess`,
  `:ionosphere`, `:troposphere`, `:klobuchar_alpha`, `:klobuchar_beta`,
  `:beidou_klobuchar`, `:pressure_hpa`, `:temperature_k`, `:relative_humidity`,
  `:with_geodetic`, `:huber` (and `:huber_k`, `:huber_sigma`, `:huber_max_iter` only when
  `huber: true`), `:glonass_channels`, `:pseudorange_code`, `:qzss_clock`,
  `:troposphere_model`, `:nequick_g_arithmetic`,
  `:beidou_if_bias_corrected`, and `:galileo_ionosphere`
  (broadcast sources only). `:max_pdop`, `:max_gdop`, `:min_plausible_radius_m`,
  `:max_plausible_radius_m`, `:max_converged_residual_rms_m` and
  `:coarse_search` apply as in `solve/4`. The fault exclusion of `:robust` is not
  part of this solve and returns `{:error, {:unsupported_option, :robust}}`;
  unknown or inactive options return `{:error, {:invalid_option, key}}`.
  """
  @spec solve_with_placement_pseudoranges(
          SP3.t() | Broadcast.t(),
          [observation()],
          SppPlacementOptions.t() | %{String.t() => number()} | [observation()],
          epoch(),
          keyword()
        ) :: {:ok, Solution.t()} | {:error, term()}
  def solve_with_placement_pseudoranges(source, observations, placement, epoch, opts \\ [])

  def solve_with_placement_pseudoranges(%SP3{handle: handle}, observations, placement, epoch, opts)
      when is_list(observations) do
    run_solve_with_placement(:sp3, handle, observations, placement, epoch, opts)
  end

  def solve_with_placement_pseudoranges(%Broadcast{handle: handle}, observations, placement, epoch, opts)
      when is_list(observations) do
    run_solve_with_placement(:broadcast, handle, observations, placement, epoch, opts)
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

  `precise` is a list of `Sidereon.GNSS.SP3` products (it may be empty, forcing
  broadcast); `broadcast` is a `Sidereon.GNSS.Broadcast` product.

  ## Options

    * `:policy` - a `Sidereon.GNSS.Staleness.Policy` bounding how stale a precise
      product may be before broadcast is preferred (default: a three-day cap). A
      zero-second cap forces broadcast whenever no product covers the exact epoch.

  The remaining options match `solve/4`: `:ionosphere`, `:troposphere`,
  `:klobuchar_alpha`, `:klobuchar_beta`, `:pressure_hpa`, `:temperature_k`,
  `:relative_humidity`, `:initial_guess`, `:with_geodetic`, `:glonass_channels`,
  `:pseudorange_code`, `:qzss_clock`, `:troposphere_model`,
  `:nequick_g_arithmetic`, and `:huber` with its settings, which apply to both
  paths.
  `:beidou_klobuchar` applies to both paths too; without it, only a broadcast fix
  uses the BeiDou coefficients of the navigation product. The `:galileo_ionosphere`
  selection holds for a broadcast fix as in `solve_broadcast/4`.
  A precise fix uses the same Klobuchar inputs as a direct SP3 solve.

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
  @spec solve_with_fallback([SP3.t()], Broadcast.t(), [observation()], epoch(), keyword()) ::
          {:ok, SourcedSolution.t()} | {:error, term()}
  @option_keys [:policy | @exact_epoch_options]
  def solve_with_fallback(precise, %Broadcast{} = broadcast, observations, epoch, opts \\ [])
      when is_list(precise) and is_list(observations) do
    with :ok <- refuse_stated(opts, [:robust]),
         {:ok, limits, coarse_search_seeds} <- solve_policy(opts),
         {:ok, robust} <- optional_huber_tuple(opts),
         {:ok, policy} <- staleness_policy(Keyword.get_lazy(opts, :policy, &Staleness.Policy.default/0)),
         {:ok, observations} <- normalize_observations(observations),
         {:ok, pseudorange_code} <- pseudorange_code_option(opts),
         {:ok, qzss_clock, troposphere_model} <- model_options(opts),
         {:ok, extra_iono} <- extra_iono_options(opts),
         {:ok, broadcast_iono} <- broadcast_ionosphere(opts),
         {:ok, glonass_channels} <-
           validate_glonass_channels(Keyword.get(opts, :glonass_channels, %{})),
         {:ok, t_rx_j2000_s} <- Time.epoch_to_j2000_seconds_fractional(epoch),
         {:ok, second_of_day} <- Time.second_of_day(epoch),
         {:ok, day_of_year} <- Time.day_of_year(epoch) do
      args = [
        Enum.map(precise, & &1.handle),
        broadcast.handle,
        observations,
        t_rx_j2000_s,
        second_of_day,
        day_of_year,
        to_tuple4(Keyword.get(opts, :initial_guess, @default_initial_guess)),
        Keyword.get(opts, :ionosphere, false),
        Keyword.get(opts, :troposphere, false),
        to_tuple4(Keyword.get(opts, :klobuchar_alpha, @default_alpha)),
        to_tuple4(Keyword.get(opts, :klobuchar_beta, @default_beta)),
        CoreDefaults.surface_met(opts, :pressure_hpa) / 1.0,
        CoreDefaults.surface_met(opts, :temperature_k) / 1.0,
        CoreDefaults.surface_met(opts, :relative_humidity) / 1.0,
        Keyword.get(opts, :with_geodetic, CoreDefaults.get(:positioning, :with_geodetic)),
        policy.max_staleness_s,
        glonass_channels,
        pseudorange_code,
        qzss_clock,
        troposphere_model,
        broadcast_iono,
        extra_iono,
        robust,
        limits,
        coarse_search_seeds
      ]

      NIF
      |> apply(:spp_solve_with_fallback, args)
      |> decode_sourced_solution()
    end
  rescue
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, :spp_solve_with_fallback)
  end

  defp staleness_policy(%Staleness.Policy{} = policy), do: {:ok, policy}
  defp staleness_policy(_other), do: {:error, {:invalid_option, :policy}}

  @doc """
  Solve many independent SPP epochs against one shared SP3 product in a single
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

  The correction and geometry options match `solve/4` and apply to every epoch
  unless a request's `epoch_opts` overrides them: `:ionosphere`, `:troposphere`,
  `:klobuchar_alpha`, `:klobuchar_beta`, `:pressure_hpa`, `:temperature_k`,
  `:relative_humidity`, `:initial_guess`, `:glonass_channels`, `:with_geodetic`,
  `:pseudorange_code`, `:qzss_clock`, `:troposphere_model`, `:galileo_nequick`,
  `:nequick_g_arithmetic`, `:max_pdop`, `:max_gdop`, `:min_plausible_radius_m`,
  `:max_plausible_radius_m`, `:max_converged_residual_rms_m`, `:coarse_search`,
  `:robust`, and the `:huber` reweighting levers (`:huber`, `:huber_k`,
  `:huber_sigma`, `:huber_max_iter`, `:huber_outer_tol_m`).

    * `:parallel` - fan the independent per-epoch solves across the crate's thread
      pool (default `true`). Element `i` is byte-for-byte identical to the serial
      result; this only changes throughput. Set `false` to force the serial path.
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
  @spec solve_batch(SP3.t(), [batch_request()], keyword()) ::
          {:ok, [{:ok, Solution.t()} | {:error, term()}]} | {:error, term()}
  @option_keys {[:parallel | @solve_options], epochs: 1}
  def solve_batch(source, requests, opts \\ [])

  def solve_batch(%SP3{} = source, requests, opts) when is_list(requests) do
    robust? = Keyword.get(opts, :robust, false)
    huber? = Keyword.get(opts, :huber, false)
    parallel? = Keyword.get(opts, :parallel, CoreDefaults.get(:batch, :parallel))
    coarse = coarse_search_count(Keyword.get(opts, :coarse_search))
    huber_opt_error = if huber? == true, do: invalid_huber_opt(opts)
    epoch_error = Enum.find_value(requests, &epoch_option_error(&1, opts))

    cond do
      not is_boolean(robust?) ->
        {:error, {:invalid_option, :robust}}

      not is_boolean(huber?) ->
        {:error, {:invalid_option, :huber}}

      not is_boolean(parallel?) ->
        {:error, {:invalid_option, :parallel}}

      coarse == :invalid ->
        {:error, {:invalid_option, :coarse_search}}

      huber_opt_error != nil ->
        huber_opt_error

      robust? and huber? ->
        {:error, {:incompatible_options, [:robust, :huber]}}

      epoch_error != nil ->
        epoch_error

      key = inactive_option(opts, any_active?(requests, opts, :huber), any_active?(requests, opts, :robust)) ->
        {:error, {:invalid_option, key}}

      robust? ->
        run_robust_batch(source, requests, opts)

      true ->
        run_batch(source, requests, opts, coarse, parallel?)
    end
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
         nil <- inactive_option(epoch_opts, combined[:huber] == true, combined[:robust] == true) do
      nil
    else
      {:error, _} = error -> error
      key -> {:error, {:invalid_option, key}}
    end
  end

  defp epoch_option_error(_request, _opts), do: nil

  defp epochs_options(requests) do
    Enum.map(requests, fn
      {_observations, _epoch, opts} when is_list(opts) -> opts
      _request -> []
    end)
  end

  defp any_active?(requests, opts, key) do
    opts[key] == true or
      Enum.any?(requests, fn
        {_observations, _epoch, epoch_opts} when is_list(epoch_opts) -> epoch_opts[key] == true
        _request -> false
      end)
  end

  # The first of `opts` that sets something the solve does not run: a setting of
  # the reweighting without it, or of the exclusion solve without `:robust`.
  defp inactive_option(opts, huber?, robust?) do
    huber = if huber? or robust?, do: [], else: @huber_tuning_options
    robust = if robust?, do: [], else: @robust_solve_options

    case OptionKeys.idle(opts, with_defaults(huber ++ robust)) do
      :ok -> nil
      {:error, {_reason, key}} -> key
    end
  end

  # A setting that holds for other epochs of the batch does not belong to this one.
  defp solve_alone(source, observations, epoch, opts) do
    robust? = opts[:robust] == true
    settings = if robust?, do: [], else: @robust_solve_options
    tuning = if robust? or opts[:huber] == true, do: [], else: @huber_tuning_options
    solve(source, observations, epoch, Keyword.drop(opts, [:parallel | settings ++ tuning]))
  end

  defp run_robust_batch(source, requests, opts) do
    with {:ok, _validation_tuple} <- validation_policy_options(opts),
         {:ok, _models} <- epoch_model_options(common_options(opts, epochs_options(requests))) do
      results =
        Enum.map(requests, fn
          {observations, epoch} ->
            solve_alone(source, observations, epoch, epoch_options(opts, []))

          {observations, epoch, epoch_opts} when is_list(epoch_opts) ->
            solve_alone(source, observations, epoch, epoch_options(opts, epoch_opts))
        end)

      {:ok, results}
    end
  end

  defp run_batch(source, requests, opts, coarse, parallel?) do
    with {:ok, validation_tuple} <- validation_policy_options(opts),
         {:ok, _models} <- epoch_model_options(common_options(opts, epochs_options(requests))),
         base_policy =
           {Keyword.get(opts, :with_geodetic, CoreDefaults.get(:positioning, :with_geodetic)), huber_arg(opts),
            validation_tuple, coarse},
         {:ok, epochs} <- build_batch_epochs(source, requests, opts, base_policy) do
      nif = if parallel?, do: :spp_solve_batch_parallel, else: :spp_solve_batch_serial
      {solved, epochs} = epochs |> Enum.with_index() |> Enum.split_with(&match?({{:solved, _}, _}, &1))

      # The core takes one policy for a batch, so the epochs go to it in groups of
      # the same policy. The batch-wide one is always among them: the core checks
      # it without epochs too.
      results =
        epochs
        |> Enum.group_by(fn {{policy, _epoch}, _index} -> policy end, fn {{_policy, epoch}, index} -> {epoch, index} end)
        |> Map.put_new(base_policy, [])
        |> Enum.flat_map(fn {{with_geodetic, huber, validation, coarse}, group} ->
          {inputs, indices} = Enum.unzip(group)

          NIF
          |> apply(nif, [source.handle, inputs, with_geodetic, huber, validation, coarse])
          |> Enum.map(&Decode.decode/1)
          |> Enum.zip(indices)
        end)

      solved = Enum.map(solved, fn {{:solved, result}, index} -> {result, index} end)

      {:ok, (solved ++ results) |> Enum.sort_by(&elem(&1, 1)) |> Enum.map(&elem(&1, 0))}
    end
  rescue
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, :spp_solve_batch)
  end

  # The policy of one epoch, under the same rules as in `solve/4`.
  defp epoch_policy(opts) do
    coarse = coarse_search_count(Keyword.get(opts, :coarse_search))

    with {:ok, huber} <- epoch_huber(Keyword.get(opts, :huber, false), opts),
         false <- coarse == :invalid,
         {:ok, validation} <- validation_policy_options(opts) do
      {:ok,
       {Keyword.get(opts, :with_geodetic, CoreDefaults.get(:positioning, :with_geodetic)), huber, validation, coarse}}
    else
      true -> {:error, {:invalid_option, :coarse_search}}
      {:error, _} = error -> error
    end
  end

  defp epoch_huber(false, _opts), do: {:ok, nil}
  defp epoch_huber(true, opts), do: validate_huber_tuning(opts)
  defp epoch_huber(_other, _opts), do: {:error, {:invalid_option, :huber}}

  # The options that an epoch may override. The batch-wide values are read once
  # before the epochs, so that a batch without epochs refuses them as well.
  defp epoch_model_options(opts) do
    with {:ok, pseudorange_code} <- pseudorange_code_option(opts),
         {:ok, qzss_clock, troposphere_model} <- model_options(opts),
         {:ok, extra_iono} <- extra_iono_options_for_source(:sp3, opts),
         {:ok, glonass_channels} <- validate_glonass_channels(Keyword.get(opts, :glonass_channels, %{})) do
      {:ok,
       %{
         pseudorange_code: pseudorange_code,
         qzss_clock: Atom.to_string(qzss_clock),
         troposphere_model: Atom.to_string(troposphere_model),
         extra_iono: extra_iono,
         glonass_channels: glonass_channels
       }}
    end
  end

  # Build the per-epoch NIF input maps, aborting on the first configuration error
  # (a bad epoch time or GLONASS channel map) so a malformed request fails the
  # whole batch rather than silently dropping an epoch.
  defp build_batch_epochs(source, requests, base_opts, base_policy) do
    requests
    |> Enum.reduce_while({:ok, []}, fn request, {:ok, acc} ->
      case build_batch_request(source, request, base_opts, base_policy) do
        {:ok, epoch} -> {:cont, {:ok, [epoch | acc]}}
        {:error, _} = error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, epochs} -> {:ok, Enum.reverse(epochs)}
      {:error, _} = error -> error
    end
  end

  defp build_batch_request(_source, {observations, epoch}, base_opts, base_policy) when is_list(observations) do
    with {:ok, input} <- build_batch_epoch(observations, epoch, epoch_options(base_opts, [])),
         do: {:ok, {base_policy, input}}
  end

  defp build_batch_request(source, {observations, epoch, epoch_opts}, base_opts, _base_policy)
       when is_list(observations) and is_list(epoch_opts) do
    opts = epoch_options(base_opts, epoch_opts)

    # The core has no batch of robust solves, so such an epoch is solved alone.
    case Keyword.get(opts, :robust, false) do
      false ->
        with {:ok, policy} <- epoch_policy(opts),
             {:ok, input} <- build_batch_epoch(observations, epoch, opts),
             do: {:ok, {policy, input}}

      true ->
        {:ok, {:solved, solve_alone(source, observations, epoch, opts)}}

      _other ->
        {:error, {:invalid_option, :robust}}
    end
  end

  defp build_batch_epoch(observations, epoch, opts) do
    with {:ok, models} <- epoch_model_options(opts),
         {:ok, observations} <- normalize_observations(observations),
         {:ok, t_rx_j2000_s} <- Time.epoch_to_j2000_seconds_fractional(epoch),
         {:ok, second_of_day} <- Time.second_of_day(epoch),
         {:ok, day_of_year} <- Time.day_of_year(epoch) do
      {:ok,
       Map.merge(models, %{
         observations: observations,
         t_rx_j2000_s: t_rx_j2000_s,
         t_rx_second_of_day_s: second_of_day,
         day_of_year: day_of_year,
         initial_guess: to_tuple4(Keyword.get(opts, :initial_guess, @default_initial_guess)),
         apply_iono: Keyword.get(opts, :ionosphere, false),
         apply_tropo: Keyword.get(opts, :troposphere, false),
         alpha: to_tuple4(Keyword.get(opts, :klobuchar_alpha, @default_alpha)),
         beta: to_tuple4(Keyword.get(opts, :klobuchar_beta, @default_beta)),
         pressure_hpa: CoreDefaults.surface_met(opts, :pressure_hpa) / 1.0,
         temperature_k: CoreDefaults.surface_met(opts, :temperature_k) / 1.0,
         relative_humidity: CoreDefaults.surface_met(opts, :relative_humidity) / 1.0
       })}
    end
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

  defp run_solve_with_doppler(source, handle, observations, doppler_observations, epoch, opts) do
    with {:ok, opts, scalars} <- validate_primitive_spp_opts(:doppler, source, opts),
         {:ok, limits, coarse_search_seeds} <- solve_policy(opts),
         {:ok, obs} <- normalize_observations(observations),
         {:ok, pseudorange_code} <- pseudorange_code_option(opts),
         {:ok, extra_iono} <- extra_iono_options_for_source(source, opts),
         {:ok, qzss_clock, troposphere_model} <- model_options(opts),
         {:ok, earth_rotation} <- doppler_earth_rotation_option(opts),
         {:ok, glonass_channels} <-
           validate_glonass_channels(Keyword.get(opts, :glonass_channels, %{})),
         {:ok, doppler_rows} <- normalize_doppler_observations(doppler_observations),
         {:ok, t_rx_j2000_s} <- Time.epoch_to_j2000_seconds_fractional(epoch),
         {:ok, second_of_day} <- Time.second_of_day(epoch),
         {:ok, day_of_year} <- Time.day_of_year(epoch) do
      args = [
        handle,
        obs,
        doppler_rows,
        t_rx_j2000_s,
        second_of_day,
        day_of_year,
        scalars.initial_guess,
        scalars.ionosphere,
        scalars.troposphere,
        scalars.klobuchar_alpha,
        scalars.klobuchar_beta,
        scalars.pressure_hpa,
        scalars.temperature_k,
        scalars.relative_humidity,
        scalars.with_geodetic,
        huber_arg(opts),
        glonass_channels,
        pseudorange_code,
        qzss_clock,
        troposphere_model
      ]

      result =
        case source do
          :sp3 ->
            apply(NIF, :spp_solve_with_doppler, args ++ [earth_rotation, extra_iono, limits, coarse_search_seeds])

          :broadcast ->
            apply(
              NIF,
              :spp_solve_broadcast_with_doppler,
              args ++ [extra_iono, earth_rotation, limits, coarse_search_seeds]
            )
        end

      decode_doppler_solution(result)
    end
  rescue
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, :spp_solve_with_doppler)
  end

  defp doppler_earth_rotation_option(opts) do
    Terms.member(
      Keyword.get(opts, :earth_rotation, CoreDefaults.get(:positioning, :earth_rotation)),
      [:rtklib_resdop, :range_derivative],
      fn _ ->
        {:invalid_option, :earth_rotation}
      end
    )
  end

  @primitive_unsupported_policy_options [:robust, :noise_model]
  @primitive_common_options [
    :max_pdop,
    :max_gdop,
    :min_plausible_radius_m,
    :max_plausible_radius_m,
    :max_converged_residual_rms_m,
    :coarse_search,
    :initial_guess,
    :ionosphere,
    :troposphere,
    :klobuchar_alpha,
    :klobuchar_beta,
    :pressure_hpa,
    :temperature_k,
    :relative_humidity,
    :beidou_klobuchar,
    :with_geodetic,
    :huber,
    :huber_k,
    :huber_sigma,
    :huber_max_iter,
    :huber_outer_tol_m,
    :glonass_channels,
    :pseudorange_code,
    :qzss_clock,
    :troposphere_model,
    :galileo_ionosphere,
    :nequick_g_arithmetic
  ]
  @sp3_extra_iono_options [:galileo_nequick, :sbas_iono_grid]

  defp validate_primitive_spp_opts(mode, source, opts, check_data \\ nil) do
    {mode_allowed, mode_unsupported} =
      case mode do
        :placement -> {[:beidou_if_bias_corrected], [:earth_rotation]}
        :doppler -> {[:earth_rotation], [:beidou_if_bias_corrected]}
      end

    {source_allowed, source_unsupported} =
      case source do
        :sp3 -> {@sp3_extra_iono_options, [:galileo_ionosphere]}
        :broadcast -> {[], @sp3_extra_iono_options}
      end

    # The data of a correction may stay in place where the caller states that it is off.
    {source_allowed, source_unsupported} =
      if Keyword.keyword?(opts) and opts[:ionosphere] == false,
        do: {source_allowed ++ source_unsupported, []},
        else: {source_allowed, source_unsupported}

    unsupported = @primitive_unsupported_policy_options ++ mode_unsupported ++ source_unsupported

    with {:ok, opts} <-
           Options.validate(drop_defaults(opts, unsupported),
             allowed: @primitive_common_options ++ mode_allowed ++ source_allowed,
             unsupported: unsupported,
             check_data: check_data,
             on_error: fn
               {:unsupported, key} -> {:unsupported_option, key}
               {:unknown, key} -> {:invalid_option, key}
               {:contradicts_data, key, _reason} -> {:invalid_option, key}
               _ -> {:invalid_option, :opts}
             end
           ),
         {:ok, scalars} <- validate_primitive_opt_values(opts) do
      {:ok, opts, scalars}
    end
  end

  defp validate_primitive_opt_values(opts) do
    huber? = Keyword.get(opts, :huber, false)
    huber_opt_error = if huber? == true, do: invalid_huber_opt(opts)

    cond do
      not is_boolean(huber?) ->
        {:error, {:invalid_option, :huber}}

      huber_opt_error != nil ->
        huber_opt_error

      true ->
        with :ok <- if(huber?, do: :ok, else: OptionKeys.idle(opts, with_defaults(@huber_tuning_options))),
             {:ok, ionosphere} <-
               Terms.boolean(Keyword.get(opts, :ionosphere, false), fn _ -> {:invalid_option, :ionosphere} end),
             {:ok, troposphere} <-
               Terms.boolean(Keyword.get(opts, :troposphere, false), fn _ -> {:invalid_option, :troposphere} end),
             {:ok, with_geodetic} <-
               Terms.boolean(Keyword.get(opts, :with_geodetic, CoreDefaults.get(:positioning, :with_geodetic)), fn _ ->
                 {:invalid_option, :with_geodetic}
               end),
             {:ok, initial_guess} <-
               Numbers.finite_tuple4(Keyword.get(opts, :initial_guess, @default_initial_guess),
                 on_error: fn _ -> {:invalid_option, :initial_guess} end
               ),
             {:ok, klobuchar_alpha} <-
               Numbers.finite_tuple4(Keyword.get(opts, :klobuchar_alpha, @default_alpha),
                 on_error: fn _ -> {:invalid_option, :klobuchar_alpha} end
               ),
             {:ok, klobuchar_beta} <-
               Numbers.finite_tuple4(Keyword.get(opts, :klobuchar_beta, @default_beta),
                 on_error: fn _ -> {:invalid_option, :klobuchar_beta} end
               ),
             {:ok, pressure_hpa} <-
               Numbers.finite_float(CoreDefaults.surface_met(opts, :pressure_hpa),
                 on_error: fn _ -> {:invalid_option, :pressure_hpa} end
               ),
             {:ok, temperature_k} <-
               Numbers.finite_float(CoreDefaults.surface_met(opts, :temperature_k),
                 on_error: fn _ -> {:invalid_option, :temperature_k} end
               ),
             {:ok, relative_humidity} <-
               Numbers.finite_float(CoreDefaults.surface_met(opts, :relative_humidity),
                 on_error: fn _ -> {:invalid_option, :relative_humidity} end
               ) do
          {:ok,
           %{
             ionosphere: ionosphere,
             troposphere: troposphere,
             with_geodetic: with_geodetic,
             initial_guess: initial_guess,
             klobuchar_alpha: klobuchar_alpha,
             klobuchar_beta: klobuchar_beta,
             pressure_hpa: pressure_hpa,
             temperature_k: temperature_k,
             relative_humidity: relative_humidity
           }}
        end
    end
  end

  defp run_solve_with_placement(source, handle, observations, placement, epoch, opts) do
    check_placement_contradiction = fn kw ->
      case {placement, Keyword.fetch(kw, :beidou_if_bias_corrected)} do
        {%SppPlacementOptions{beidou_if_bias_corrected: struct_flag}, {:ok, opt_flag}}
        when is_boolean(struct_flag) and is_boolean(opt_flag) and struct_flag != opt_flag ->
          {:error, {:beidou_if_bias_corrected, "contradicts SppPlacementOptions.beidou_if_bias_corrected"}}

        _ ->
          :ok
      end
    end

    with {:ok, opts, scalars} <- validate_primitive_spp_opts(:placement, source, opts, check_placement_contradiction),
         {:ok, limits, coarse_search_seeds} <- solve_policy(opts),
         {:ok, obs} <- normalize_observations(observations),
         {:ok, placement_pairs, beidou_if_bias_corrected} <- normalize_placement_options(placement, opts),
         {:ok, pseudorange_code} <- pseudorange_code_option(opts),
         {:ok, extra_iono} <- extra_iono_options_for_source(source, opts),
         {:ok, qzss_clock, troposphere_model} <- model_options(opts),
         {:ok, glonass_channels} <-
           validate_glonass_channels(Keyword.get(opts, :glonass_channels, %{})),
         {:ok, t_rx_j2000_s} <- Time.epoch_to_j2000_seconds_fractional(epoch),
         {:ok, second_of_day} <- Time.second_of_day(epoch),
         {:ok, day_of_year} <- Time.day_of_year(epoch) do
      args = [
        handle,
        obs,
        placement_pairs,
        beidou_if_bias_corrected,
        t_rx_j2000_s,
        second_of_day,
        day_of_year,
        scalars.initial_guess,
        scalars.ionosphere,
        scalars.troposphere,
        scalars.klobuchar_alpha,
        scalars.klobuchar_beta,
        scalars.pressure_hpa,
        scalars.temperature_k,
        scalars.relative_humidity,
        scalars.with_geodetic,
        huber_arg(opts),
        glonass_channels,
        pseudorange_code,
        qzss_clock,
        troposphere_model
      ]

      policy = [limits, coarse_search_seeds]

      result =
        case source do
          :sp3 -> apply(NIF, :spp_solve_with_placement, args ++ [extra_iono | policy])
          :broadcast -> apply(NIF, :spp_solve_broadcast_with_placement, args ++ [extra_iono | policy])
        end

      Decode.decode(result)
    end
  rescue
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, :spp_solve_with_placement)
  end

  @doc false
  def normalize_observations(observations) when is_list(observations) do
    observations
    |> Enum.reduce_while({:ok, []}, fn
      {sat, pr}, {:ok, acc} when is_binary(sat) ->
        case Numbers.finite_float(pr, on_error: fn _ -> :invalid_input end) do
          {:ok, pr_f} -> {:cont, {:ok, [{sat, pr_f} | acc]}}
          {:error, _} = err -> {:halt, err}
        end

      _other, _acc ->
        {:halt, {:error, :invalid_input}}
    end)
    |> case do
      {:ok, entries} -> {:ok, Enum.reverse(entries)}
      {:error, _} = err -> err
    end
  end

  def normalize_observations(_other), do: {:error, :invalid_input}

  defp normalize_placement_options(%SppPlacementOptions{pseudoranges_m: map, beidou_if_bias_corrected: corrected}, opts)
       when is_map(map) and is_boolean(corrected) do
    flag = Keyword.get(opts, :beidou_if_bias_corrected, corrected)

    if is_boolean(flag) do
      normalize_placement_pairs(Map.to_list(map), flag)
    else
      {:error, {:invalid_option, :beidou_if_bias_corrected}}
    end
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

  defp normalize_doppler_observations(other), do: {:error, {:invalid_doppler_observation, other}}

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

  defp dispatch(source, source_tag, handle, observations, epoch, opts) do
    robust? = Keyword.get(opts, :robust, false)
    huber? = Keyword.get(opts, :huber, false)
    coarse = coarse_search_count(Keyword.get(opts, :coarse_search))
    huber_opt_error = if huber? == true, do: invalid_huber_opt(opts)
    inactive = inactive_option(opts, huber? == true, robust? == true)

    cond do
      not is_boolean(robust?) ->
        {:error, {:invalid_option, :robust}}

      not is_boolean(huber?) ->
        {:error, {:invalid_option, :huber}}

      inactive != nil ->
        {:error, {:invalid_option, inactive}}

      coarse == :invalid ->
        {:error, {:invalid_option, :coarse_search}}

      huber_opt_error != nil ->
        huber_opt_error

      robust? and huber? ->
        {:error, {:incompatible_options, [:robust, :huber]}}

      robust? ->
        run_robust_solve(source, observations, epoch, opts)

      true ->
        run_solve(source_tag, handle, observations, epoch, opts, coarse)
    end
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

  # What is wrong with the Huber options of a solve without `:robust`, or nil.
  # Validate the crate-layer Huber/IRLS option values BEFORE the solve so a
  # malformed value returns a tagged error from solve/4 rather than raising in
  # the Elixir arithmetic or sending a nonsensical config into the NIF/crate.
  defp huber_opt_error(opts) do
    with {:ok, _tuple} <- optional_huber_tuple(opts), do: nil
  end

  defp invalid_huber_opt(opts) do
    cond do
      not valid_pos_number(Keyword.get(opts, :huber_k, CoreDefaults.get(:robust, :huber_k))) ->
        {:error, {:invalid_option, :huber_k}}

      not valid_pos_number(Keyword.get(opts, :huber_sigma, CoreDefaults.get(:robust, :huber_sigma))) ->
        {:error, {:invalid_option, :huber_sigma}}

      not valid_pos_integer(Keyword.get(opts, :huber_max_iter, CoreDefaults.get(:robust, :huber_max_iter))) ->
        {:error, {:invalid_option, :huber_max_iter}}

      not valid_pos_number(Keyword.get(opts, :huber_outer_tol_m, CoreDefaults.get(:robust, :huber_outer_tol_m))) ->
        {:error, {:invalid_option, :huber_outer_tol_m}}

      true ->
        nil
    end
  end

  @doc false
  def validate_huber_tuning(opts) do
    case invalid_huber_opt(opts) do
      nil ->
        {:ok,
         {
           Keyword.get(opts, :huber_k, CoreDefaults.get(:robust, :huber_k)) / 1.0,
           Keyword.get(opts, :huber_sigma, CoreDefaults.get(:robust, :huber_sigma)) / 1.0,
           Keyword.get(opts, :huber_max_iter, CoreDefaults.get(:robust, :huber_max_iter)),
           Keyword.get(opts, :huber_outer_tol_m, CoreDefaults.get(:robust, :huber_outer_tol_m)) / 1.0
         }}

      {:error, _} = err ->
        err
    end
  end

  @doc false
  def optional_huber_tuple(opts) do
    case Keyword.get(opts, :huber, false) do
      false ->
        with :ok <- OptionKeys.idle(opts, with_defaults(@huber_tuning_options)), do: {:ok, nil}

      true ->
        validate_huber_tuning(opts)

      _other ->
        {:error, {:invalid_option, :huber}}
    end
  end

  # A positive number that a double holds, which is what the core accepts. BEAM
  # integers are unbounded, so an integer above the largest double is refused
  # here instead of raising in the float conversion.
  defp valid_pos_number(v), do: match?({:ok, float} when float > 0.0, Numbers.finite_float(v))

  # A positive integer that fits the core's iteration count, a `usize`.
  defp valid_pos_integer(v), do: is_integer(v) and v > 0 and Numbers.fits_usize?(v)

  # Normalize the :coarse_search option to a seed count, or nil when off.
  @doc false
  def coarse_search_count(value)
  def coarse_search_count(nil), do: nil
  def coarse_search_count(false), do: nil
  def coarse_search_count(true), do: @default_coarse_seeds
  # A count that does not fit the core's `usize` is none.
  def coarse_search_count(n) when is_integer(n) and n >= 1, do: if(Numbers.fits_usize?(n), do: n, else: :invalid)

  def coarse_search_count(opts) when is_list(opts) do
    # Only a proper keyword list is the [seeds: n] form; any other list (a
    # charlist, a positional list) is an invalid request, not a default.
    if Keyword.keyword?(opts) and Enum.all?(Keyword.keys(opts), &(&1 == :seeds)) do
      coarse_search_count(Keyword.get(OptionKeys.stated(opts), :seeds, true))
    else
      :invalid
    end
  end

  # Any other value (0, negative, non-integer) is an invalid request, surfaced
  # as a tagged error by dispatch rather than crashing solve/4.
  def coarse_search_count(_other), do: :invalid

  defp run_solve(source, handle, observations, epoch, opts, coarse_search_seeds) do
    with {:ok, validation_tuple} <- validation_policy_options(opts),
         {:ok, pseudorange_code} <- pseudorange_code_option(opts),
         {:ok, extra_iono} <- extra_iono_options_for_source(source, opts),
         {:ok, qzss_clock, troposphere_model} <- model_options(opts),
         {:ok, glonass_channels} <-
           validate_glonass_channels(Keyword.get(opts, :glonass_channels, %{})),
         {:ok, obs} <- normalize_observations(observations),
         {:ok, t_rx_j2000_s} <- Time.epoch_to_j2000_seconds_fractional(epoch),
         {:ok, sod} <- Time.second_of_day(epoch),
         {:ok, doy} <- Time.day_of_year(epoch) do
      apply_iono = Keyword.get(opts, :ionosphere, false)
      apply_tropo = Keyword.get(opts, :troposphere, false)
      alpha = Keyword.get(opts, :klobuchar_alpha, @default_alpha)
      beta = Keyword.get(opts, :klobuchar_beta, @default_beta)
      pressure = CoreDefaults.surface_met(opts, :pressure_hpa)
      temperature = CoreDefaults.surface_met(opts, :temperature_k)
      humidity = CoreDefaults.surface_met(opts, :relative_humidity)
      initial_guess = Keyword.get(opts, :initial_guess, @default_initial_guess)
      with_geodetic = Keyword.get(opts, :with_geodetic, CoreDefaults.get(:positioning, :with_geodetic))

      args = [
        handle,
        obs,
        t_rx_j2000_s,
        sod,
        doy,
        to_tuple4(initial_guess),
        apply_iono,
        apply_tropo,
        to_tuple4(alpha),
        to_tuple4(beta),
        pressure / 1.0,
        temperature / 1.0,
        humidity / 1.0,
        with_geodetic,
        huber_arg(opts),
        validation_tuple,
        optional_count(coarse_search_seeds),
        glonass_channels,
        pseudorange_code,
        qzss_clock,
        troposphere_model
      ]

      result =
        case source do
          :sp3 -> apply(NIF, :spp_solve, args ++ [extra_iono])
          :broadcast -> apply(NIF, :spp_solve_broadcast, args ++ [extra_iono])
        end

      Decode.decode(result)
    end
  rescue
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, :spp_solve)
  end

  defp run_exact_solve(source, observations, civil_epoch, exact_epoch, exact_handle, opts, coarse_search_seeds) do
    with {:ok, validation_tuple} <- validation_policy_options(opts),
         {:ok, pseudorange_code} <- pseudorange_code_option(opts),
         {:ok, extra_iono} <- extra_iono_options_for_source(source, opts),
         {:ok, qzss_clock, troposphere_model} <- model_options(opts),
         {:ok, glonass_channels} <-
           validate_glonass_channels(Keyword.get(opts, :glonass_channels, %{})),
         {:ok, observations} <- normalize_observations(observations),
         {:ok, civil_exact_epoch} <- exact_civil_epoch(civil_epoch),
         true <-
           ExactEpoch.compare(civil_exact_epoch, exact_epoch) == :equal ||
             {:error, :epoch_label_mismatch},
         {:ok, second_of_day} <- Time.second_of_day(civil_epoch),
         {:ok, day_of_year} <- Time.day_of_year(civil_epoch) do
      common_args = [
        observations,
        second_of_day,
        day_of_year,
        to_tuple4(Keyword.get(opts, :initial_guess, @default_initial_guess)),
        Keyword.get(opts, :ionosphere, false),
        Keyword.get(opts, :troposphere, false),
        to_tuple4(Keyword.get(opts, :klobuchar_alpha, @default_alpha)),
        to_tuple4(Keyword.get(opts, :klobuchar_beta, @default_beta)),
        CoreDefaults.surface_met(opts, :pressure_hpa) / 1.0,
        CoreDefaults.surface_met(opts, :temperature_k) / 1.0,
        CoreDefaults.surface_met(opts, :relative_humidity) / 1.0,
        Keyword.get(opts, :with_geodetic, CoreDefaults.get(:positioning, :with_geodetic)),
        huber_arg(opts),
        validation_tuple,
        optional_count(coarse_search_seeds),
        glonass_channels,
        pseudorange_code,
        qzss_clock,
        troposphere_model
      ]

      {nif, source_args, trailing_args} =
        case source do
          %SP3{handle: handle} ->
            {:spp_solve_exact, [handle, exact_handle], [extra_iono]}

          %Broadcast{handle: handle} ->
            {:spp_solve_broadcast_exact, [handle, exact_handle], [extra_iono]}

          {:ssr, %Broadcast{handle: broadcast}, %SSR{handle: store}, ssr_opts} ->
            size_policy =
              case Keyword.get(ssr_opts, :correction_size_policy, :strict) do
                :strict -> "strict"
                :lenient -> "lenient"
              end

            {:spp_solve_ssr_exact, [broadcast, store, exact_handle],
             [
               extra_iono,
               Keyword.get(ssr_opts, :fallback_to_broadcast, false),
               Keyword.get(ssr_opts, :regional_providers, []),
               size_policy
             ]}
        end

      NIF |> apply(nif, source_args ++ common_args ++ trailing_args) |> Decode.decode()
    else
      {:error, _reason} = error -> error
      false -> {:error, :epoch_label_mismatch}
    end
  end

  defp exact_civil_epoch(%NaiveDateTime{
         year: year,
         month: month,
         day: day,
         hour: hour,
         minute: minute,
         second: second,
         microsecond: {microsecond, _precision}
       }) do
    ExactEpoch.from_civil(year, month, day, hour, minute, second + microsecond / 1_000_000)
  end

  defp exact_civil_epoch({{year, month, day}, {hour, minute, second}}) do
    ExactEpoch.from_civil(year, month, day, hour, minute, second)
  end

  defp exact_civil_epoch(_epoch), do: {:error, :invalid_epoch}

  @doc false
  # The `:pseudorange_code` option: `:single_frequency` (the default), whose
  # pseudoranges take the broadcast single-frequency group delay, or
  # `:ionosphere_free`, which takes none.
  @spec pseudorange_code_option(keyword()) ::
          {:ok, :single_frequency | :ionosphere_free}
          | {:error, {:invalid_option, :pseudorange_code}}
  def pseudorange_code_option(opts) do
    case Keyword.get(opts, :pseudorange_code, :single_frequency) do
      code when code in [:single_frequency, :ionosphere_free] -> {:ok, code}
      _other -> {:error, {:invalid_option, :pseudorange_code}}
    end
  end

  # The crate `robust` NIF argument: `nil` (off, byte-identical to the static
  # elevation-weighted solve) unless `:huber` is set, in which case a
  # `{huber_k, scale_floor_m, max_outer, outer_tol_m}` tuple drives the opt-in
  # outer IRLS.
  defp huber_arg(opts) do
    if Keyword.get(opts, :huber, false) do
      {
        Keyword.get(opts, :huber_k, CoreDefaults.get(:robust, :huber_k)) / 1.0,
        Keyword.get(opts, :huber_sigma, CoreDefaults.get(:robust, :huber_sigma)) / 1.0,
        Keyword.get(opts, :huber_max_iter, CoreDefaults.get(:robust, :huber_max_iter)),
        Keyword.get(opts, :huber_outer_tol_m, CoreDefaults.get(:robust, :huber_outer_tol_m)) / 1.0
      }
    end
  end

  defp optional_float(nil), do: nil
  defp optional_float(value), do: value / 1.0

  defp optional_count(nil), do: nil
  defp optional_count(value), do: value

  @ionosphere_settings [
    :klobuchar_alpha,
    :klobuchar_beta,
    :beidou_klobuchar,
    :galileo_nequick,
    :sbas_iono_grid,
    :galileo_ionosphere
  ]
  @ionosphere_left_in_place [:nequick_g_arithmetic | @ionosphere_settings -- [:beidou_klobuchar]]
  @surface_met [:pressure_hpa, :temperature_k, :relative_humidity]

  # The options of `solve/4` that `pntpos` has no way to take.
  @doc false
  def solve_policy_options, do: @solve_policy_options

  # The options of `Sidereon.GNSS.QC.robust_fde/4`.
  @doc false
  def exclusion_solve_options, do: @solve_options -- [:robust, :unsafe_unit_weights]

  # Refuses options that a solve has no way to take, unless they state the default.
  @doc false
  def refuse_stated(opts, keys) do
    # The data of a correction may stay in place where the caller states that it is off,
    # except the coefficients of BeiDou, which every solve without the ionosphere refuses.
    off =
      if(opts[:ionosphere] == false, do: @ionosphere_left_in_place, else: []) ++
        if opts[:troposphere] == false, do: [:troposphere_model | @surface_met], else: []

    OptionKeys.idle(opts, with_defaults(keys -- off), :unsupported_option)
  end

  # `opts` without those of `keys` that state the default.
  @doc false
  def drop_defaults(opts, keys) do
    if Keyword.keyword?(opts) do
      Enum.reject(opts, fn {key, value} -> key in keys and OptionKeys.agrees?(value, option_defaults()[key]) end)
    else
      opts
    end
  end

  # The names with the default of each, `nil` for one without a default.
  @doc false
  def with_defaults(keys) do
    defaults = option_defaults()
    Enum.map(keys, &{&1, defaults[&1]})
  end

  defp option_defaults do
    variance = CoreDefaults.group(:variance)

    [
      ionosphere: false,
      troposphere: false,
      klobuchar_alpha: @default_alpha,
      klobuchar_beta: @default_beta,
      galileo_ionosphere: :gps_klobuchar,
      nequick_g_arithmetic: :exact,
      pseudorange_code: :single_frequency,
      beidou_if_bias_corrected: false,
      huber: false,
      robust: false,
      coarse_search: false,
      unsafe_unit_weights: false,
      a: variance.a_m,
      b: variance.b_m,
      cn0_scale: variance.cn0_scale_m2,
      model: :elevation
    ] ++ Enum.flat_map([:positioning, :robust, :fde], &CoreDefaults.settings/1)
  end

  # The limits of a solution and the count of its starts, for the NIF.
  @doc false
  def solve_policy(opts) do
    with {:ok, limits} <- validation_policy_options(opts) do
      case coarse_search_count(Keyword.get(opts, :coarse_search)) do
        :invalid -> {:error, {:invalid_option, :coarse_search}}
        count -> {:ok, limits, count}
      end
    end
  end

  @doc false
  def validation_policy_options(opts) do
    max_pdop = Keyword.get(opts, :max_pdop)
    max_gdop = Keyword.get(opts, :max_gdop)
    min_radius = Keyword.get(opts, :min_plausible_radius_m)
    max_radius = Keyword.get(opts, :max_plausible_radius_m)
    max_rms = Keyword.get(opts, :max_converged_residual_rms_m)

    with :ok <- validate_max_pdop(max_pdop),
         :ok <- validate_max_gdop(max_gdop),
         {:ok, min_r} <- optional_finite_number(min_radius, :min_plausible_radius_m),
         {:ok, max_r} <- optional_finite_number(max_radius, :max_plausible_radius_m),
         {:ok, max_res} <- optional_finite_number(max_rms, :max_converged_residual_rms_m) do
      {:ok, {optional_float(max_pdop), optional_float(max_gdop), min_r, max_r, max_res}}
    end
  end

  defp optional_finite_number(nil, _key), do: {:ok, nil}

  defp optional_finite_number(value, key) do
    Numbers.finite_float(value, on_error: fn _ -> {:invalid_option, key} end)
  end

  @doc false
  def extra_iono_options_for_source(source, opts) when source == :sp3 or is_struct(source, SP3) do
    # The Galileo model of an SP3 solve is stated by its coefficients.
    if opts[:ionosphere] == false or Keyword.get(opts, :galileo_ionosphere, :gps_klobuchar) == :gps_klobuchar,
      do: extra_iono_options(opts),
      else: {:error, {:unsupported_option, :galileo_ionosphere}}
  end

  def extra_iono_options_for_source(_source, opts) do
    with :ok <- refuse_stated(opts, @sp3_extra_iono_options), do: broadcast_ionosphere(opts)
  end

  # The ionosphere options of a broadcast solve at the NIF: the stated BeiDou
  # coefficients, and the arithmetic of NeQuick-G where Galileo uses that model.
  @doc false
  def broadcast_ionosphere(opts) do
    nequick = if Keyword.get(opts, :galileo_ionosphere) == :nequick_g, do: nequick_g_arithmetic(opts)

    with {:ok, beidou} <- parse_beidou_klobuchar(Keyword.get(opts, :beidou_klobuchar)),
         do: {:ok, {beidou, nequick}}
  end

  @doc false
  def extra_iono_options(opts) do
    with {:ok, beidou} <- parse_beidou_klobuchar(Keyword.get(opts, :beidou_klobuchar)),
         {:ok, galileo} <- parse_galileo_nequick(Keyword.get(opts, :galileo_nequick)),
         {:ok, sbas} <- parse_sbas_iono_grid(Keyword.get(opts, :sbas_iono_grid)) do
      if beidou == nil and galileo == nil and sbas == nil do
        {:ok, nil}
      else
        {:ok, {beidou, galileo, sbas, nequick_g_arithmetic(opts)}}
      end
    end
  end

  defp parse_beidou_klobuchar(nil), do: {:ok, nil}

  defp parse_beidou_klobuchar(%{alpha: alpha, beta: beta}) do
    parse_beidou_klobuchar({alpha, beta})
  end

  defp parse_beidou_klobuchar({alpha, beta}) do
    with {:ok, a} <- Numbers.finite_tuple4(alpha, on_error: fn _ -> {:invalid_option, :beidou_klobuchar} end),
         {:ok, b} <- Numbers.finite_tuple4(beta, on_error: fn _ -> {:invalid_option, :beidou_klobuchar} end) do
      {:ok, {a, b}}
    end
  end

  defp parse_beidou_klobuchar(_other), do: {:error, {:invalid_option, :beidou_klobuchar}}

  defp parse_galileo_nequick(nil), do: {:ok, nil}

  defp parse_galileo_nequick(%{ai0: a0, ai1: a1, ai2: a2}) do
    parse_galileo_nequick({a0, a1, a2})
  end

  defp parse_galileo_nequick({a0, a1, a2}) do
    with {:ok, f0} <- Numbers.finite_float(a0, on_error: fn _ -> {:invalid_option, :galileo_nequick} end),
         {:ok, f1} <- Numbers.finite_float(a1, on_error: fn _ -> {:invalid_option, :galileo_nequick} end),
         {:ok, f2} <- Numbers.finite_float(a2, on_error: fn _ -> {:invalid_option, :galileo_nequick} end) do
      {:ok, {f0, f1, f2}}
    end
  end

  defp parse_galileo_nequick(_other), do: {:error, {:invalid_option, :galileo_nequick}}

  defp parse_sbas_iono_grid(nil), do: {:ok, nil}
  defp parse_sbas_iono_grid(%SbasIonoGrid{handle: handle}) when is_reference(handle), do: {:ok, handle}
  defp parse_sbas_iono_grid(_other), do: {:error, {:invalid_option, :sbas_iono_grid}}

  defp validate_max_gdop(nil), do: :ok

  defp validate_max_gdop(value), do: if(valid_pos_number(value), do: :ok, else: {:error, {:invalid_option, :max_gdop}})

  defp validate_max_pdop(nil), do: :ok

  defp validate_max_pdop(value), do: if(valid_pos_number(value), do: :ok, else: {:error, {:invalid_option, :max_pdop}})

  # The GLONASS FDMA channel map, `%{slot => channel}`. Slots are GLONASS PRNs
  # (`u8`) and channels are the FDMA `k` index decoded as `i8` at the NIF; only
  # the type/range that the NIF boundary can carry is enforced here. Whether a
  # channel is a *valid* GLONASS index ([-7, +6]) is the crate's concern; with
  # the ionosphere requested, an observed GLONASS satellite with an out-of-range
  # channel is reported in `rejected_sats` as `:ionosphere_carrier_unresolved`,
  # not an option error.
  # Returned as a `[{slot, channel}]` list (the codebase idiom for map NIF args).
  @doc false
  def validate_glonass_channels(channels) when is_map(channels) and not is_struct(channels) do
    if Enum.all?(channels, fn
         {slot, ch}
         when is_integer(slot) and slot >= 0 and slot <= 255 and is_integer(ch) and ch >= -128 and
                ch <= 127 ->
           true

         _ ->
           false
       end) do
      {:ok, Enum.sort(Map.to_list(channels))}
    else
      {:error, {:invalid_option, :glonass_channels}}
    end
  end

  def validate_glonass_channels(_other), do: {:error, {:invalid_option, :glonass_channels}}

  @doc false
  @spec nequick_g_arithmetic(keyword()) :: nequick_g_arithmetic()
  def nequick_g_arithmetic(opts), do: Keyword.get(opts, :nequick_g_arithmetic, :exact)

  @doc false
  def validate_galileo_model(opts) do
    cond do
      Keyword.get(opts, :galileo_ionosphere, :gps_klobuchar) not in [:gps_klobuchar, :nequick_g] ->
        {:error, {:invalid_option, :galileo_ionosphere}}

      nequick_g_arithmetic(opts) not in [:exact, :fast] ->
        {:error, {:invalid_option, :nequick_g_arithmetic}}

      true ->
        :ok
    end
  end

  # The settings of the atmosphere that a solve with `opts` does not read. The
  # GLONASS channels are none of them: without the ionosphere they still give the
  # carrier of the variance that its missing correction adds.
  # `defaults` tells whether it corrects the ionosphere and the troposphere when
  # `opts` do not say. The RTKLIB troposphere has a standard atmosphere of its own,
  # and a stated SBAS grid gives the whole ionosphere: a satellite outside it is
  # left out of the solve.
  defp idle_atmosphere(opts, defaults \\ {false, false}) do
    idle_ionosphere(opts, defaults) ++ idle_troposphere(opts, defaults)
  end

  defp idle_ionosphere(opts, {default, _troposphere}) do
    cond do
      Keyword.get(opts, :ionosphere, default) == false -> @ionosphere_settings ++ [:nequick_g_arithmetic]
      opts[:sbas_iono_grid] != nil -> [:nequick_g_arithmetic | @ionosphere_settings -- [:sbas_iono_grid]]
      opts[:galileo_ionosphere] == :nequick_g or opts[:galileo_nequick] != nil -> []
      true -> [:nequick_g_arithmetic]
    end
  end

  defp idle_troposphere(opts, {_ionosphere, default}) do
    cond do
      Keyword.get(opts, :troposphere, default) == false -> [:troposphere_model | @surface_met]
      opts[:troposphere_model] == :rtklib -> @surface_met
      true -> []
    end
  end

  # Refuses the settings of the atmosphere that `opts` state for nothing.
  defp atmosphere_in_use(opts, {ionosphere, troposphere} = defaults) do
    with :ok <- beidou_in_use(opts, ionosphere),
         :ok <- correction_in_use(opts, idle_ionosphere(opts, defaults), :ionosphere, ionosphere),
         :ok <- correction_in_use(opts, idle_troposphere(opts, defaults), :troposphere, troposphere),
         do: whole_weather(opts, troposphere)
  end

  # The coefficients of BeiDou are refused without the ionosphere, also where the
  # caller states that it is off.
  defp beidou_in_use(opts, default) do
    if opts[:beidou_klobuchar] != nil and Keyword.get(opts, :ionosphere, default) == false,
      do: {:error, {:option_requires, :beidou_klobuchar, :ionosphere}},
      else: :ok
  end

  # Data left in place beside a troposphere that is off need not be whole.
  defp whole_weather(opts, default) do
    if Keyword.get(opts, :troposphere, default) == true do
      with {:ok, _stated?} <- CoreDefaults.solve_weather(opts), do: :ok
    else
      :ok
    end
  end

  defp correction_in_use(opts, idle, switch, default) do
    if Keyword.get(opts, switch, default) == false,
      do: OptionKeys.needs(opts, with_defaults(idle), switch),
      else: OptionKeys.idle(opts, with_defaults(idle))
  end

  # The options of one epoch: a setting of the whole call that this epoch
  # switches off does not reach it, one the epoch states itself does.
  @doc false
  def epoch_options(opts, epoch_opts) do
    combined = Keyword.merge(opts, epoch_opts)
    Keyword.drop(combined, idle_atmosphere(combined) -- Keyword.keys(epoch_opts))
  end

  # The options of the whole call without the settings that only some epochs use,
  # and without those of a correction that every epoch states to be off.
  @doc false
  def common_options(opts, epochs_opts) do
    epochs = Enum.map(epochs_opts, &Keyword.merge(opts, &1))
    used = Enum.flat_map(epochs, &(idle_atmosphere(opts) -- idle_atmosphere(&1)))

    off =
      for {switch, settings} <- [
            ionosphere: @ionosphere_left_in_place,
            troposphere: [:troposphere_model | @surface_met]
          ],
          epochs != [] and Enum.all?(epochs, &(&1[switch] == false)),
          setting <- settings,
          do: setting

    # An epoch may complete the weather of the whole call, and is checked for that.
    completed = if Enum.any?(epochs_opts, &states_weather?/1), do: @surface_met, else: []
    Keyword.drop(opts, used ++ off ++ completed)
  end

  defp states_weather?(opts), do: Enum.any?(@surface_met, &(opts[&1] != nil))

  @doc false
  def troposphere_model_option(opts) do
    model = Keyword.get(opts, :troposphere_model, CoreDefaults.get(:positioning, :troposphere_model))

    if model in [:rtklib, :saastamoinen_niell],
      do: {:ok, model},
      else: {:error, {:invalid_option, :troposphere_model}}
  end

  @doc false
  def qzss_clock_option(opts) do
    qzss_clock = Keyword.get(opts, :qzss_clock, :gps)

    if qzss_clock in [:gps, :separate],
      do: {:ok, qzss_clock},
      else: {:error, {:invalid_option, :qzss_clock}}
  end

  @doc false
  def model_options(opts, defaults \\ {false, false}) do
    with :ok <- validate_galileo_model(opts),
         {:ok, troposphere_model} <- troposphere_model_option(opts),
         :ok <- atmosphere_in_use(opts, defaults),
         {:ok, qzss_clock} <- qzss_clock_option(opts) do
      {:ok, qzss_clock, troposphere_model}
    else
      {:error, _} = error -> error
    end
  end

  # --- helpers -------------------------------------------------------------

  defp to_tuple4({_a, _b, _c, _d} = t), do: t

  defp to_tuple4([a, b, c, d]), do: {a / 1.0, b / 1.0, c / 1.0, d / 1.0}
end

defmodule Sidereon.GNSS.RTK do
  @moduledoc """
  RTK-facing carrier/code double-difference primitives.

  A base receiver and a rover receiver observing the same satellites have
  receiver-clock terms that differ by station but are common to every satellite.
  A *single difference* subtracts base from rover for the same satellite; a
  *double difference* subtracts a reference satellite's single difference:

      DD_s = (rover_s - base_s) - (rover_ref - base_ref)

  The receiver clocks cancel in the second subtraction. Satellite-clock,
  ephemeris, and short-baseline atmosphere errors that are common between base
  and rover also cancel in the receiver single difference. The remaining
  carrier-phase double differences are the measurement surface used by RTK
  baseline estimation and integer ambiguity fixing.

  `double_differences/3` returns normalized measurements. `solve_rtk_float/1`
  and `solve_rtk_fixed/1` operate on already prepared RTK epochs.

  ## Example

      iex> base = [
      ...>   {"G01", 20_100.0, 20_103.0},
      ...>   {"G02", 21_105.0, 21_110.0}
      ...> ]
      iex> rover = [
      ...>   {"G01", 20_040.0, 20_044.0},
      ...>   {"G02", 21_060.0, 21_066.0}
      ...> ]
      iex> {:ok, result} = Sidereon.GNSS.RTK.double_differences(base, rover, reference_satellite_id: "G01")
      iex> result.double_differences
      [%{satellite_id: "G02", reference_satellite_id: "G01", ambiguity_id: "G02", code_m: 15.0, phase_m: 17.0}]
  """

  use Sidereon.Validation.OptionKeys

  alias Sidereon.CoreDefaults
  alias Sidereon.GeometryQuality
  alias Sidereon.GNSS.Antex
  alias Sidereon.GNSS.Core.AntennaTerms
  alias Sidereon.GNSS.Core.Observations
  alias Sidereon.GNSS.Core.Types
  alias Sidereon.GNSS.EphemerisSource
  alias Sidereon.GNSS.EstimationStrategy
  alias Sidereon.GNSS.Positioning.Inputs
  alias Sidereon.GNSS.RINEX.Observations, as: RinexObservations
  alias Sidereon.GNSS.RTK
  alias Sidereon.GNSS.RTK.{ArcConfig, DualFrequencyRinexArc, RinexArc}
  alias Sidereon.GNSS.Time.ExactEpoch
  alias Sidereon.NIF
  alias Sidereon.NifCall
  alias Sidereon.NifCallback
  alias Sidereon.Validation.Numbers
  alias Sidereon.Validation.OptionKeys

  require NifCallback

  @rinex_arc_keys [:signal_pairs, :max_epochs, :min_common_satellites, :include_prediction_time]
  @build_rinex_rtk_arc_keys [:arc_options | @rinex_arc_keys]
  @iteration_keys [:position_tol_m, :position_tolerance_m, :ambiguity_tol_m, :ambiguity_tolerance_m, :max_iterations]
  @model_keys [
    :code_sigma_m,
    :phase_sigma_m,
    :stochastic_model,
    :stochastic,
    :elevation_weighting?,
    :elevation_weighting,
    :sagnac?,
    :sagnac
  ]
  @rinex_nested_keys %{
    arc_options: @rinex_arc_keys,
    preprocessing: [:cycle_slip, :hatch_window_cap, :elevation_mask_deg],
    float_options: @iteration_keys,
    fixed_options:
      @iteration_keys ++
        [:ratio_threshold, :partial_ambiguity_resolution?, :partial_ambiguity_resolution, :partial_min_ambiguities],
    residual_options: [:threshold_sigma, :max_exclusions],
    wide_lane_options: [:min_epochs, :tolerance_cycles, :skip_short_fragments],
    cycle_slip: [:policy, :gf_threshold_m, :mw_threshold_cycles, :min_arc_gap_s],
    update_options: [
      :hold_sigma_m,
      :position_tol_m,
      :ambiguity_tol_m,
      :max_iterations,
      :process_noise_baseline_sigma_m,
      :ratio_threshold,
      :dynamics_model,
      :dynamics,
      :ar_arming_sigma_m,
      :report_residuals?,
      :report_residuals
    ]
  }

  # The settings an arc or a direct solve takes, and those below them.
  @arc_config_keys [
    :base_m,
    :reference,
    :model,
    :baseline_prior_sigma_m,
    :ambiguity_prior_sigma_m,
    :initial_baseline_m,
    :wavelengths_m,
    :offsets_m,
    :update_opts,
    :preprocessing,
    :min_ambiguity_epochs,
    :receiver_antenna_corrections
  ]
  @static_arc_config_keys @arc_config_keys ++ [:float_opts, :fixed_opts, :residual_opts, :float_only_systems]
  @wide_lane_options_keys @rinex_nested_keys.wide_lane_options
  @wide_lane_config_keys [:base_m, :reference, :options, :cycle_slip | @wide_lane_options_keys]
  @ionosphere_free_config_keys [:base_m, :initial_baseline_m, :reference, :apply_troposphere]
  @direct_float_keys [
    :epochs,
    :base,
    :base_m,
    :ambiguity_ids,
    :initial_baseline_m,
    :model,
    :options,
    :receiver_antenna_corrections,
    :strategy
  ]
  @direct_fixed_keys [
    :epochs,
    :base,
    :base_m,
    :ambiguity_ids,
    :ambiguity_satellites,
    :wavelengths_m,
    :offsets_m,
    :initial_baseline_m,
    :model,
    :float_options,
    :fixed_options,
    :residual_options,
    :float_only_systems,
    :receiver_antenna_corrections,
    :strategy
  ]
  @nested_config_keys %{
    model: @model_keys,
    update_opts: [:float_only_systems | @rinex_nested_keys.update_options],
    preprocessing: @rinex_nested_keys.preprocessing,
    options: @iteration_keys,
    float_options: @iteration_keys,
    float_opts: @iteration_keys,
    fixed_options: @rinex_nested_keys.fixed_options,
    fixed_opts: @rinex_nested_keys.fixed_options,
    residual_options: @rinex_nested_keys.residual_options,
    residual_opts: @rinex_nested_keys.residual_options,
    cycle_slip: @rinex_nested_keys.cycle_slip
  }

  @default_prior_sigma_m 30.0
  @max_native_usize Integer.pow(2, :erlang.system_info(:wordsize) * 8) - 1
  @gap_reference ~N[2000-01-01 00:00:00]
  @min_elevation_sin 0.05
  @double_difference_options [:reference_satellite_id, :elevations]

  defmodule RinexUnresolvedCarrier do
    @moduledoc """
    A satellite measurement a RINEX RTK arc builder left out of one epoch
    because no configured phase observable had a carrier frequency.

    A GLONASS slot with no `GLONASS SLOT / FRQ #` channel, or with a channel
    outside the `-7..6` FDMA allocation (real IGS headers give `R28` channel
    `7`), has no carrier. The builder forms each satellite's measurement from
    the first configured signal pair whose values are present and whose
    carriers resolve, so only a satellite no configured pair resolves for is
    left out and reported here; the rest of the epoch and the arc are built as
    usual. A left-out satellite has one entry for each phase observable, among
    the pairs whose values it held, with no carrier frequency, in pair order.
    `receiver` is `:base` or `:rover`, the file holding the measurement;
    `epoch_index` is the epoch's zero-based index in that receiver's file;
    `observable_code` is the full RINEX phase observable code, such as `"L1C"`.
    """

    @enforce_keys [:receiver, :epoch_index, :satellite_id, :observable_code]
    defstruct [:receiver, :epoch_index, :satellite_id, :observable_code]

    @typedoc "A satellite measurement left out for want of a carrier frequency."
    @type t :: %__MODULE__{
            receiver: :base | :rover,
            epoch_index: non_neg_integer(),
            satellite_id: String.t(),
            observable_code: String.t()
          }

    @doc false
    @spec from_native({:base | :rover, non_neg_integer(), String.t(), String.t()}) :: t()
    def from_native({receiver, epoch_index, satellite_id, observable_code}) do
      %__MODULE__{
        receiver: receiver,
        epoch_index: epoch_index,
        satellite_id: satellite_id,
        observable_code: observable_code
      }
    end
  end

  defmodule RinexArc do
    @moduledoc """
    A single-frequency RTK arc built from paired RINEX observation handles and
    an ephemeris source.

    The resource retains the core-generated arc. Accessors expose the core
    epoch ordering and observation lists without re-reading either input file.
    `unresolved_carriers/1` lists each satellite measurement left out of an
    epoch because no configured phase observable had a carrier frequency.
    """

    alias Sidereon.GNSS.RTK.RinexUnresolvedCarrier
    alias Sidereon.NIF

    @enforce_keys [:handle]
    defstruct [:handle]

    @typedoc "Single-frequency RINEX RTK arc resource handle."
    @type t :: %__MODULE__{handle: reference()}

    @typedoc "Core-generated single-frequency RTK epoch."
    @type epoch :: %{
            required(:base) => [map()],
            required(:rover) => [map()],
            required(:satellite_positions_m) => %{String.t() => {float(), float(), float()}},
            required(:base_satellite_positions_m) => %{String.t() => {float(), float(), float()}},
            required(:rover_satellite_positions_m) => %{String.t() => {float(), float(), float()}},
            optional(:velocity_mps) => {float(), float(), float()} | nil,
            optional(:prediction_time_s) => float() | nil,
            optional(:prediction_epoch) => ExactEpoch.t() | nil
          }

    @doc false
    @spec from_handle(reference()) :: t()
    def from_handle(handle), do: %__MODULE__{handle: handle}

    @doc "Return core-generated epochs in engine order."
    @spec epochs(t()) :: [epoch()]
    def epochs(%__MODULE__{handle: handle}) do
      handle
      |> NIF.rtk_rinex_arc_epochs()
      |> Enum.map(&decode_epoch/1)
    end

    @doc "Alias for `epochs/1`, useful when passing the arc to a solver."
    @spec to_epochs(t()) :: [epoch()]
    def to_epochs(arc), do: epochs(arc)

    @doc "Return the retained epoch count."
    @spec epoch_count(t()) :: non_neg_integer()
    def epoch_count(%__MODULE__{handle: handle}), do: NIF.rtk_rinex_arc_epoch_count(handle)

    @doc "Return the base-epoch count skipped by the core builder."
    @spec skipped_epoch_count(t()) :: non_neg_integer()
    def skipped_epoch_count(%__MODULE__{handle: handle}), do: NIF.rtk_rinex_arc_skipped_epoch_count(handle)

    @doc """
    Return the satellite measurements left out because no configured phase
    observable had a carrier frequency, in the order the builder met them.
    """
    @spec unresolved_carriers(t()) :: [RinexUnresolvedCarrier.t()]
    def unresolved_carriers(%__MODULE__{handle: handle}) do
      handle
      |> NIF.rtk_rinex_arc_unresolved_carriers()
      |> Enum.map(&RinexUnresolvedCarrier.from_native/1)
    end

    @doc "Return ambiguity wavelengths as a map keyed by core ambiguity id."
    @spec wavelengths_m(t()) :: %{String.t() => float()}
    def wavelengths_m(%__MODULE__{handle: handle}), do: handle |> NIF.rtk_rinex_arc_wavelengths_m() |> Map.new()

    @doc "Return ambiguity wavelengths in the core's deterministic map order."
    @spec wavelength_pairs(t()) :: [{String.t(), float()}]
    def wavelength_pairs(%__MODULE__{handle: handle}), do: NIF.rtk_rinex_arc_wavelengths_m(handle)

    @doc "Return code-to-phase offsets as a map keyed by core ambiguity id."
    @spec offsets_m(t()) :: %{String.t() => float()}
    def offsets_m(%__MODULE__{handle: handle}), do: handle |> NIF.rtk_rinex_arc_offsets_m() |> Map.new()

    @doc "Return code-to-phase offsets in the core's deterministic map order."
    @spec offset_pairs(t()) :: [{String.t(), float()}]
    def offset_pairs(%__MODULE__{handle: handle}), do: NIF.rtk_rinex_arc_offsets_m(handle)

    defp decode_epoch(%{satellite_positions_m: positions} = epoch) do
      %{
        epoch
        | satellite_positions_m: Map.new(positions),
          base_satellite_positions_m: Map.new(epoch.base_satellite_positions_m),
          rover_satellite_positions_m: Map.new(epoch.rover_satellite_positions_m),
          prediction_epoch: exact_epoch_from_handle(epoch.prediction_epoch)
      }
    end

    defp exact_epoch_from_handle(nil), do: nil
    defp exact_epoch_from_handle(handle), do: ExactEpoch.from_handle(handle)
  end

  defmodule DualFrequencyRinexArc do
    @moduledoc """
    A dual-frequency RTK arc built from paired RINEX observation handles and
    an ephemeris source.

    `epochs/1` exposes the exact core records, including ordered paired
    observations and Julian/sort metadata. `baseline_epochs/1` adapts those
    records to the existing dual-frequency RTK preparation helpers.
    `unresolved_carriers/1` lists each satellite measurement left out of an
    epoch because no configured phase-observable pair had both carrier
    frequencies.
    """

    alias Sidereon.GNSS.RTK.RinexUnresolvedCarrier
    alias Sidereon.NIF

    @enforce_keys [:handle]
    defstruct [:handle]

    @typedoc "Dual-frequency RINEX RTK arc resource handle."
    @type t :: %__MODULE__{handle: reference()}

    @typedoc "One ordered dual-frequency observation pair for a satellite."
    @type satellite_observation :: %{
            required(:satellite_id) => String.t(),
            required(:base) => map(),
            required(:rover) => map()
          }

    @typedoc "Core-generated dual-frequency RTK epoch."
    @type epoch :: %{
            required(:jd_whole) => float(),
            required(:jd_fraction) => float(),
            required(:epoch_sort_key) => String.t() | nil,
            required(:gap_time_s) => float() | nil,
            required(:gap_epoch) => ExactEpoch.t() | nil,
            required(:observations) => [satellite_observation()],
            required(:satellite_positions_m) => %{String.t() => {float(), float(), float()}},
            required(:base_satellite_positions_m) => %{String.t() => {float(), float(), float()}},
            required(:rover_satellite_positions_m) => %{String.t() => {float(), float(), float()}},
            required(:velocity_mps) => {float(), float(), float()} | nil,
            required(:prediction_time_s) => float() | nil,
            required(:prediction_epoch) => ExactEpoch.t() | nil
          }

    @doc false
    @spec from_handle(reference()) :: t()
    def from_handle(handle), do: %__MODULE__{handle: handle}

    @doc "Return exact core-generated dual-frequency epochs in engine order."
    @spec epochs(t()) :: [epoch()]
    def epochs(%__MODULE__{handle: handle}) do
      handle
      |> NIF.rtk_rinex_dual_frequency_arc_epochs()
      |> Enum.map(&decode_epoch/1)
    end

    @doc "Alias for `epochs/1`."
    @spec to_epochs(t()) :: [epoch()]
    def to_epochs(arc), do: epochs(arc)

    @doc "Return dual-frequency epochs in the shape accepted by RTK helpers."
    @spec baseline_epochs(t()) :: [map()]
    def baseline_epochs(arc) do
      arc
      |> epochs()
      |> Enum.with_index()
      |> Enum.map(&to_baseline_epoch/1)
    end

    @doc "Return the retained epoch count."
    @spec epoch_count(t()) :: non_neg_integer()
    def epoch_count(%__MODULE__{handle: handle}), do: NIF.rtk_rinex_dual_frequency_arc_epoch_count(handle)

    @doc "Return the base-epoch count skipped by the core builder."
    @spec skipped_epoch_count(t()) :: non_neg_integer()
    def skipped_epoch_count(%__MODULE__{handle: handle}),
      do: NIF.rtk_rinex_dual_frequency_arc_skipped_epoch_count(handle)

    @doc """
    Return the satellite measurements left out because no configured
    phase-observable pair had both carrier frequencies, in the order the builder
    met them, one entry for each phase observable without a carrier frequency.
    """
    @spec unresolved_carriers(t()) :: [RinexUnresolvedCarrier.t()]
    def unresolved_carriers(%__MODULE__{handle: handle}) do
      handle
      |> NIF.rtk_rinex_dual_frequency_arc_unresolved_carriers()
      |> Enum.map(&RinexUnresolvedCarrier.from_native/1)
    end

    defp decode_epoch(%{satellite_positions_m: positions} = epoch) do
      %{
        epoch
        | satellite_positions_m: Map.new(positions),
          base_satellite_positions_m: Map.new(epoch.base_satellite_positions_m),
          rover_satellite_positions_m: Map.new(epoch.rover_satellite_positions_m),
          gap_epoch: exact_epoch_from_handle(epoch.gap_epoch),
          prediction_epoch: exact_epoch_from_handle(epoch.prediction_epoch)
      }
    end

    defp exact_epoch_from_handle(nil), do: nil
    defp exact_epoch_from_handle(handle), do: ExactEpoch.from_handle(handle)

    defp to_baseline_epoch({epoch, index}) do
      {base, rover} =
        Enum.reduce(epoch.observations, {[], []}, fn observation, {base, rover} ->
          base_observation = Map.put(observation.base, :satellite_id, observation.satellite_id)
          rover_observation = Map.put(observation.rover, :satellite_id, observation.satellite_id)
          {[base_observation | base], [rover_observation | rover]}
        end)

      %{
        epoch: epoch.gap_time_s || index,
        gap_epoch: epoch.gap_epoch,
        prediction_epoch: epoch.prediction_epoch,
        jd_whole: epoch.jd_whole,
        jd_fraction: epoch.jd_fraction,
        base_observations: Enum.reverse(base),
        rover_observations: Enum.reverse(rover),
        satellite_positions_m: epoch.satellite_positions_m,
        base_satellite_positions_m: epoch.base_satellite_positions_m,
        rover_satellite_positions_m: epoch.rover_satellite_positions_m
      }
      |> rename_phase_fields()
    end

    defp rename_phase_fields(epoch) do
      update = fn observation ->
        observation
        |> Map.put(:phi1_cyc, Map.fetch!(observation, :phi1_cycles))
        |> Map.put(:phi2_cyc, Map.fetch!(observation, :phi2_cycles))
        |> Map.drop([:phi1_cycles, :phi2_cycles])
      end

      %{
        epoch
        | base_observations: Enum.map(epoch.base_observations, update),
          rover_observations: Enum.map(epoch.rover_observations, update)
      }
    end
  end

  defmodule MeasurementModel do
    @moduledoc """
    RTK measurement weighting and correction model. `sagnac?` left at `nil` is the
    default of `sidereon-core`, `true`.
    """

    defstruct code_sigma_m: nil,
              phase_sigma_m: nil,
              stochastic_model: :simple,
              elevation_weighting?: false,
              sagnac?: nil

    @type stochastic_model :: :simple | :rtklib
    @type t :: %__MODULE__{
            code_sigma_m: number(),
            phase_sigma_m: number(),
            stochastic_model: stochastic_model(),
            elevation_weighting?: boolean(),
            sagnac?: boolean() | nil
          }
  end

  defmodule FloatOptions do
    @moduledoc """
    Iteration controls for an RTK float solve.

    A field left at `nil` takes the default of `sidereon-core`:
    `position_tolerance_m` `1.0e-4`, `ambiguity_tolerance_m` `1.0e-4`,
    `max_iterations` `10`.
    """

    defstruct position_tolerance_m: nil,
              ambiguity_tolerance_m: nil,
              max_iterations: nil

    @type t :: %__MODULE__{
            position_tolerance_m: number() | nil,
            ambiguity_tolerance_m: number() | nil,
            max_iterations: pos_integer() | nil
          }
  end

  defmodule FixedOptions do
    @moduledoc """
    Iteration and integer-search controls for RTK fixed solving.

    A field left at `nil` takes the default of `sidereon-core`:
    `position_tolerance_m` `1.0e-4`, `ambiguity_tolerance_m` `1.0e-4`,
    `max_iterations` `10`, `ratio_threshold` `3.0`, `partial_ambiguity_resolution?` `false`, `partial_min_ambiguities` `4`.
    A `ratio_threshold` of `0` takes the best integers without a ratio test, and one
    between 0 and 1 is refused.
    """

    defstruct position_tolerance_m: nil,
              ambiguity_tolerance_m: nil,
              max_iterations: nil,
              ratio_threshold: nil,
              partial_ambiguity_resolution?: nil,
              partial_min_ambiguities: nil

    @type t :: %__MODULE__{
            position_tolerance_m: number() | nil,
            ambiguity_tolerance_m: number() | nil,
            max_iterations: pos_integer() | nil,
            ratio_threshold: number() | nil,
            partial_ambiguity_resolution?: boolean() | nil,
            partial_min_ambiguities: pos_integer() | nil
          }
  end

  defmodule ResidualValidationOptions do
    @moduledoc """
    Residual validation controls for RTK fixed solving.

    `threshold_sigma` turns the check on. `max_exclusions` is the number of
    satellites the solve may leave out to pass it; `nil`, the default, takes
    the default of `sidereon-core`, `0`: a solution that fails the check is
    returned as `{:error, {:residual_validation_failed, _}}`.
    """

    defstruct threshold_sigma: nil, max_exclusions: nil

    @type t :: %__MODULE__{
            threshold_sigma: number() | nil,
            max_exclusions: non_neg_integer() | nil
          }
  end

  defmodule ArcUpdateOptions do
    @moduledoc """
    Per-epoch sequential-update controls for the RTK arc driver.

    A field left at `nil` takes the default of `sidereon-core`:
    `hold_sigma_m` `1.0e-4`, `position_tol_m` `1.0e-4`, `ambiguity_tol_m` `1.0e-4`,
    `max_iterations` `10`, `process_noise_baseline_sigma_m` `0.0`,
    `ratio_threshold` `3.0`; `0` states no ratio test, and a value between 0 and 1 is refused.
    """

    defstruct hold_sigma_m: nil,
              position_tol_m: nil,
              ambiguity_tol_m: nil,
              max_iterations: nil,
              process_noise_baseline_sigma_m: nil,
              ratio_threshold: nil,
              dynamics_model: :constant_position,
              float_only_systems: [],
              ar_arming_sigma_m: nil,
              report_residuals?: false

    @type dynamics_model :: :constant_position | :velocity_propagated
    @type t :: %__MODULE__{
            hold_sigma_m: number() | nil,
            position_tol_m: number() | nil,
            ambiguity_tol_m: number() | nil,
            max_iterations: pos_integer() | nil,
            process_noise_baseline_sigma_m: number() | nil,
            ratio_threshold: number() | nil,
            dynamics_model: dynamics_model(),
            float_only_systems: [String.t()],
            ar_arming_sigma_m: number() | nil,
            report_residuals?: boolean()
          }
  end

  defmodule ArcPreprocessing do
    @moduledoc """
    Preprocessing chained ahead of the RTK arc solves.

    `cycle_slip` states what happens at a cycle slip: `:split_arc` starts a new
    ambiguity, `:drop_satellite` leaves the satellite out, `:error` refuses the
    arc, and `false` does not look for slips. Left at `nil` it is the default of
    `sidereon-core`, `:split_arc`. The other two stages are off at `nil`.
    """

    defstruct cycle_slip: nil, hatch_window_cap: nil, elevation_mask_deg: nil

    @type cycle_slip_policy :: :error | :drop_satellite | :split_arc
    @type t :: %__MODULE__{
            cycle_slip: cycle_slip_policy() | false | nil,
            hatch_window_cap: pos_integer() | nil,
            elevation_mask_deg: number() | nil
          }
  end

  defmodule ArcConfig do
    @moduledoc """
    Complete typed configuration for a sequential RTK arc solve.

    `min_ambiguity_epochs` is the fewest epochs of a part of a satellite's arc that
    a slip or a gap has cut off, where `cycle_slip` is `:split_arc`; shorter parts are
    left out, unless an epoch would keep fewer than four double differences. Left at
    `nil` it is the default of `sidereon-core`, `2`; `1` keeps every part.
    """

    alias RTK.{ArcPreprocessing, ArcUpdateOptions, MeasurementModel}

    defstruct base_m: nil,
              reference: :auto,
              model: nil,
              baseline_prior_sigma_m: nil,
              ambiguity_prior_sigma_m: nil,
              initial_baseline_m: {0.0, 0.0, 0.0},
              wavelengths_m: %{},
              offsets_m: %{},
              update_opts: %ArcUpdateOptions{},
              preprocessing: %ArcPreprocessing{},
              min_ambiguity_epochs: nil,
              receiver_antenna_corrections: nil

    @type reference_selection :: :auto | {:satellite, String.t()} | {:per_system, %{String.t() => String.t()}}
    @type t :: %__MODULE__{
            base_m: RTK.ecef_input(),
            reference: reference_selection(),
            model: MeasurementModel.t() | map(),
            baseline_prior_sigma_m: number(),
            ambiguity_prior_sigma_m: number(),
            initial_baseline_m: RTK.ecef_input(),
            wavelengths_m: %{String.t() => number()},
            offsets_m: %{String.t() => number()},
            update_opts: ArcUpdateOptions.t() | map(),
            preprocessing: ArcPreprocessing.t() | map(),
            min_ambiguity_epochs: pos_integer() | nil,
            receiver_antenna_corrections: map() | nil
          }
  end

  defmodule StaticArcConfig do
    @moduledoc """
    Complete typed configuration for a static RTK arc solve.
    """

    alias RTK.{ArcConfig, FixedOptions, FloatOptions, ResidualValidationOptions}

    defstruct arc: nil,
              float_options: %FloatOptions{},
              fixed_options: %FixedOptions{},
              residual_options: %ResidualValidationOptions{},
              float_only_systems: []

    @type t :: %__MODULE__{
            arc: ArcConfig.t(),
            float_options: FloatOptions.t() | map(),
            fixed_options: FixedOptions.t() | map(),
            residual_options: ResidualValidationOptions.t() | map(),
            float_only_systems: [String.t()]
          }
  end

  defmodule WideLaneOptions do
    @moduledoc """
    Wide-lane integer estimation controls.

    A field left at `nil` takes the default of `sidereon-core`: `min_epochs` `10`,
    `tolerance_cycles` `0.5`, `skip_short_fragments` `true`.
    """

    defstruct min_epochs: nil, tolerance_cycles: nil, skip_short_fragments: nil

    @type t :: %__MODULE__{
            min_epochs: pos_integer() | nil,
            tolerance_cycles: number() | nil,
            skip_short_fragments: boolean() | nil
          }
  end

  defmodule DualCycleSlipConfig do
    @moduledoc """
    Dual-frequency cycle-slip preprocessing controls.

    A field left at `nil` takes the default of `sidereon-core`: `policy` `:split_arc`,
    `gf_threshold_m` `0.05`, `mw_threshold_cycles` `4.0`, `min_arc_gap_s` `300.0`.
    """

    defstruct policy: nil,
              gf_threshold_m: nil,
              mw_threshold_cycles: nil,
              min_arc_gap_s: nil

    @type policy :: :error | :drop_satellite | :split_arc
    @type t :: %__MODULE__{
            policy: policy() | nil,
            gf_threshold_m: number() | nil,
            mw_threshold_cycles: number() | nil,
            min_arc_gap_s: number() | nil
          }
  end

  defmodule WideLaneArcConfig do
    @moduledoc """
    Complete typed configuration for wide-lane RTK arc fixing.

    `options` and `cycle_slip` left at `nil` are the defaults of `WideLaneOptions`
    and `DualCycleSlipConfig`; `cycle_slip: false` does not look for slips.
    """

    alias RTK.{ArcConfig, DualCycleSlipConfig, WideLaneOptions}

    defstruct base_m: nil,
              reference: :auto,
              options: nil,
              cycle_slip: nil

    @type t :: %__MODULE__{
            base_m: RTK.ecef_input(),
            reference: ArcConfig.reference_selection(),
            options: WideLaneOptions.t() | map() | nil,
            cycle_slip: DualCycleSlipConfig.t() | map() | false | nil
          }
  end

  defmodule IonosphereFreeArcConfig do
    @moduledoc """
    Complete typed configuration for ionosphere-free RTK arc setup.
    `apply_troposphere` left at `nil` is the default of `sidereon-core`, `true`.
    """

    defstruct base_m: nil,
              initial_baseline_m: {0.0, 0.0, 0.0},
              reference: :auto,
              apply_troposphere: nil

    @type t :: %__MODULE__{
            base_m: RTK.ecef_input(),
            initial_baseline_m: RTK.ecef_input(),
            reference: ArcConfig.reference_selection(),
            apply_troposphere: boolean() | nil
          }
  end

  defmodule FloatBaselineSolution do
    @moduledoc """
    Float RTK baseline solution from code/carrier double differences.

    `:baseline_covariance_m2` is the covariance of `:baseline_m` in ECEF, in square metres.
    """

    @enforce_keys [
      :baseline_m,
      :baseline_covariance_m2,
      :rover_position_m,
      :reference_satellite_id,
      :used_sats,
      :ambiguities_m,
      :residuals_m,
      :metadata
    ]
    defstruct [
      :baseline_m,
      :baseline_covariance_m2,
      :rover_position_m,
      :reference_satellite_id,
      :used_sats,
      :ambiguities_m,
      :residuals_m,
      :metadata
    ]

    @type ecef :: %{x_m: float(), y_m: float(), z_m: float()}

    @type residual :: %{
            epoch: term(),
            satellite_id: String.t(),
            reference_satellite_id: String.t(),
            ambiguity_id: String.t(),
            code_m: float(),
            phase_m: float(),
            code_sigma_m: float(),
            phase_sigma_m: float(),
            code_normalized: float(),
            phase_normalized: float()
          }

    @type t :: %__MODULE__{
            baseline_m: ecef(),
            baseline_covariance_m2: [[float()]],
            rover_position_m: ecef(),
            reference_satellite_id: String.t() | %{String.t() => String.t()},
            used_sats: [String.t()],
            ambiguities_m: %{String.t() => float()},
            residuals_m: [residual()],
            metadata: %{
              iterations: pos_integer(),
              converged: boolean(),
              status: :state_tolerance | :max_iterations,
              physical_sats: [String.t()],
              reference_satellites: %{String.t() => String.t()},
              ambiguity_satellites: %{String.t() => String.t()},
              ambiguity_float: %{
                order: [String.t()],
                covariance_m: [[float()]],
                covariance_inverse_m: [[float()]]
              },
              measurement_covariance: %{
                model: :double_difference,
                code_sigma_m: float(),
                phase_sigma_m: float(),
                stochastic_model: :simple | :rtklib,
                elevation_weighting: boolean(),
                sagnac: boolean(),
                min_elevation_sin: float()
              },
              code_rms_m: float(),
              phase_rms_m: float(),
              weighted_rms_m: float(),
              geometry_quality: GeometryQuality.t(),
              n_epochs: pos_integer(),
              n_observations: pos_integer(),
              dropped_sats: [String.t()],
              dropped_cycle_slip_sats: [String.t()],
              elevation_mask_deg: float() | nil,
              elevation_masked_sats: [String.t()],
              split_cycle_slip_arcs: [map()]
            }
          }
  end

  defmodule FixedBaselineSolution do
    @moduledoc """
    Integer-fixed RTK baseline solution from code/carrier double differences.

    `:baseline_covariance_m2` is the covariance of `:baseline_m` in ECEF, in square metres.
    """

    @enforce_keys [
      :baseline_m,
      :baseline_covariance_m2,
      :rover_position_m,
      :reference_satellite_id,
      :used_sats,
      :fixed_ambiguities_cycles,
      :fixed_ambiguities_m,
      :float_solution,
      :residuals_m,
      :metadata
    ]
    defstruct [
      :baseline_m,
      :baseline_covariance_m2,
      :rover_position_m,
      :reference_satellite_id,
      :used_sats,
      :fixed_ambiguities_cycles,
      :fixed_ambiguities_m,
      :float_solution,
      :residuals_m,
      :metadata
    ]

    @type ecef :: %{x_m: float(), y_m: float(), z_m: float()}

    @type t :: %__MODULE__{
            baseline_m: ecef(),
            baseline_covariance_m2: [[float()]],
            rover_position_m: ecef(),
            reference_satellite_id: String.t() | %{String.t() => String.t()},
            used_sats: [String.t()],
            fixed_ambiguities_cycles: %{String.t() => integer()},
            fixed_ambiguities_m: %{String.t() => float()},
            float_solution: FloatBaselineSolution.t(),
            residuals_m: [FloatBaselineSolution.residual()],
            metadata: %{
              required(:iterations) => pos_integer(),
              required(:converged) => boolean(),
              required(:status) => :state_tolerance | :max_iterations,
              required(:integer_status) => :fixed | :not_fixed,
              required(:integer_method) => :lambda,
              required(:integer_ratio) => float() | :infinity,
              required(:integer_best_score) => float(),
              required(:integer_second_best_score) => float() | nil,
              required(:integer_candidates) => pos_integer(),
              required(:code_rms_m) => float(),
              required(:phase_rms_m) => float(),
              required(:weighted_rms_m) => float(),
              required(:n_epochs) => pos_integer(),
              required(:n_observations) => pos_integer(),
              required(:measurement_covariance) => %{
                model: :double_difference,
                code_sigma_m: float(),
                phase_sigma_m: float(),
                stochastic_model: :simple | :rtklib,
                elevation_weighting: boolean(),
                sagnac: boolean(),
                min_elevation_sin: float()
              },
              required(:ambiguity_search) => %{
                order: [String.t()],
                float_cycles: %{String.t() => float()},
                covariance_cycles: [[float()]],
                covariance_inverse_cycles: [[float()]]
              },
              required(:ambiguity_offsets_m) => %{String.t() => float()},
              optional(:physical_sats) => [String.t()],
              optional(:reference_satellites) => %{String.t() => String.t()},
              optional(:ambiguity_satellites) => %{String.t() => String.t()},
              optional(:partial_ambiguity_resolution) => boolean(),
              optional(:partial_fixed) => boolean(),
              optional(:partial_fixed_ambiguities) => [String.t()],
              optional(:partial_free_ambiguities) => [String.t()],
              optional(:partial_full_set) => map(),
              optional(:dropped_cycle_slip_sats) => [String.t()],
              optional(:elevation_mask_deg) => float() | nil,
              optional(:elevation_masked_sats) => [String.t()],
              optional(:split_cycle_slip_arcs) => [map()]
            }
          }
  end

  defmodule StaticReferenceStationCovariance do
    @moduledoc """
    Position covariance blocks for a static reference-station coordinate.
    """

    @enforce_keys [:position_ecef_m2, :position_enu_m2]
    defstruct [:position_ecef_m2, :position_enu_m2]

    @type t :: %__MODULE__{
            position_ecef_m2: [[float()]],
            position_enu_m2: [[float()]]
          }
  end

  defmodule StaticReferenceEpochDiagnostic do
    @moduledoc """
    Per-epoch diagnostic row from a static reference-station mode.
    """

    @enforce_keys [
      :mode,
      :epoch_index,
      :used_satellites,
      :rejected_satellite_count,
      :code_residual_rms_m,
      :phase_residual_rms_m,
      :residual_rms_m
    ]
    defstruct [
      :mode,
      :epoch_index,
      :used_satellites,
      :rejected_satellite_count,
      :code_residual_rms_m,
      :phase_residual_rms_m,
      :residual_rms_m
    ]

    @type t :: %__MODULE__{
            mode: :code_dgnss | :carrier_float | :carrier_fixed,
            epoch_index: non_neg_integer(),
            used_satellites: [String.t()],
            rejected_satellite_count: non_neg_integer(),
            code_residual_rms_m: float() | nil,
            phase_residual_rms_m: float() | nil,
            residual_rms_m: float() | nil
          }
  end

  defmodule StaticReferenceModeReport do
    @moduledoc """
    Per-mode attempt report for the static reference-station solver.
    """

    @enforce_keys [:mode, :status, :used_epochs, :skipped_epochs, :used_measurements, :error]
    defstruct [:mode, :status, :used_epochs, :skipped_epochs, :used_measurements, :error]

    @type mode_error ::
            {:rinex_assembly, String.t(), String.t()}
            | :no_matched_code_epochs
            | {:code_dgnss, String.t()}
            | {:static_solve, String.t()}
            | {:carrier_arc, String.t()}
            | {:carrier_solve, String.t()}
            | {:frame, String.t(), String.t()}
            | {:corrected_observation, String.t()}
            | {:invalid_corrected_satellite_id, String.t()}
            | {:ut1_outside_coverage, :before_coverage | :after_coverage}

    @type t :: %__MODULE__{
            mode: :code_dgnss | :carrier_float | :carrier_fixed,
            status: :solved | :failed,
            used_epochs: non_neg_integer(),
            skipped_epochs: non_neg_integer(),
            used_measurements: non_neg_integer(),
            error: mode_error() | nil
          }
  end

  defmodule StaticReferenceCodeSolution do
    @moduledoc """
    Code-DGNSS detail from a static reference-station solve.
    """

    @enforce_keys [:position_m, :geodetic, :covariance, :baseline_vector_m, :baseline_m, :diagnostics]
    defstruct [:position_m, :geodetic, :covariance, :baseline_vector_m, :baseline_m, :diagnostics, :ut1_degraded]

    @typedoc """
    `ut1_degraded` is `nil`, or the side of the UT1 table a satellite state
    was read outside under a permissive UT1 policy.
    """
    @type t :: %__MODULE__{
            position_m: ecef(),
            geodetic: map() | nil,
            covariance: StaticReferenceStationCovariance.t(),
            baseline_vector_m: ecef(),
            baseline_m: float(),
            diagnostics: [StaticReferenceEpochDiagnostic.t()],
            ut1_degraded: nil | :before_coverage | :after_coverage
          }

    @type ecef :: %{x_m: float(), y_m: float(), z_m: float()}
  end

  defmodule StaticReferenceCarrierSolution do
    @moduledoc """
    Carrier RTK detail from a static reference-station solve.
    """

    @enforce_keys [
      :position_m,
      :geodetic,
      :covariance,
      :baseline_vector_m,
      :baseline_m,
      :integer_status,
      :integer_ratio,
      :diagnostics
    ]
    defstruct [
      :position_m,
      :geodetic,
      :covariance,
      :baseline_vector_m,
      :baseline_m,
      :integer_status,
      :integer_ratio,
      :diagnostics,
      :ut1_degraded
    ]

    @typedoc """
    `ut1_degraded` is `nil`, or the side of the UT1 table a satellite state
    was read outside under a permissive UT1 policy.
    """
    @type t :: %__MODULE__{
            position_m: ecef(),
            geodetic: map() | nil,
            covariance: StaticReferenceStationCovariance.t(),
            baseline_vector_m: ecef(),
            baseline_m: float(),
            integer_status: :fixed | :not_fixed,
            integer_ratio: float() | nil,
            diagnostics: [StaticReferenceEpochDiagnostic.t()],
            ut1_degraded: nil | :before_coverage | :after_coverage
          }

    @type ecef :: %{x_m: float(), y_m: float(), z_m: float()}
  end

  defmodule StaticReferenceStationSolution do
    @moduledoc """
    Static reference-station coordinate with covariance and mode diagnostics.
    """

    @enforce_keys [
      :mode,
      :fix_status,
      :position_m,
      :geodetic,
      :covariance,
      :baseline_vector_m,
      :baseline_m,
      :code_solution,
      :carrier_solution,
      :mode_reports,
      :diagnostics
    ]
    defstruct [
      :mode,
      :fix_status,
      :position_m,
      :geodetic,
      :covariance,
      :baseline_vector_m,
      :baseline_m,
      :code_solution,
      :carrier_solution,
      :mode_reports,
      :diagnostics,
      :ut1_degraded
    ]

    @typedoc """
    `ut1_degraded` is `nil`, or the side of the UT1 table a satellite state
    was read outside under a permissive UT1 policy.
    """
    @type t :: %__MODULE__{
            mode: :code_dgnss | :carrier_float | :carrier_fixed,
            fix_status: :code_dgnss | :carrier_float | :carrier_fixed,
            position_m: ecef(),
            geodetic: map() | nil,
            covariance: StaticReferenceStationCovariance.t(),
            baseline_vector_m: ecef(),
            baseline_m: float(),
            code_solution: StaticReferenceCodeSolution.t() | nil,
            carrier_solution: StaticReferenceCarrierSolution.t() | nil,
            mode_reports: [StaticReferenceModeReport.t()],
            diagnostics: [StaticReferenceEpochDiagnostic.t()],
            ut1_degraded: nil | :before_coverage | :after_coverage
          }

    @type ecef :: %{x_m: float(), y_m: float(), z_m: float()}
  end

  defmodule ArcCycleSlipSplit do
    @moduledoc """
    Cycle-slip split interval reported while preparing or solving an RTK arc.
    """

    @enforce_keys [:receiver, :satellite_id, :ambiguity_id, :n_epochs]
    defstruct [
      :receiver,
      :satellite_id,
      :ambiguity_id,
      :start_epoch_index,
      :end_epoch_index,
      :start_epoch,
      :end_epoch,
      :n_epochs
    ]

    @type receiver :: :base | :rover
    @type t :: %__MODULE__{
            receiver: receiver(),
            satellite_id: String.t(),
            ambiguity_id: String.t(),
            start_epoch_index: non_neg_integer() | nil,
            end_epoch_index: non_neg_integer() | nil,
            start_epoch: term() | nil,
            end_epoch: term() | nil,
            n_epochs: non_neg_integer()
          }
  end

  defmodule ArcEpochSolution do
    @moduledoc """
    One epoch of a sequential RTK arc solution. `reference_satellite_ids` and
    `elevation_masked_satellite_ids` report the completed rover mask. A false
    `elevation_mask_converged` denotes a capped iteration. Each released hold
    identifies its ambiguity and either `:unheld_reference` or
    `:incompatible_wavelengths`.
    """

    alias Sidereon.GeometryQuality

    @enforce_keys [
      :reported_baseline_m,
      :float_baseline_m,
      :integer_fixed,
      :integer_ratio,
      :newly_fixed,
      :fixed_ids,
      :sd_ambiguities_m,
      :fixed_double_difference_ids,
      :used_satellite_ids,
      :reference_satellite_ids,
      :elevation_masked_satellite_ids,
      :elevation_mask_converged,
      :released_holds,
      :search,
      :residuals,
      :geometry_quality
    ]
    defstruct [
      :reported_baseline_m,
      :float_baseline_m,
      :integer_fixed,
      :integer_ratio,
      :newly_fixed,
      :fixed_ids,
      :sd_ambiguities_m,
      :fixed_double_difference_ids,
      :used_satellite_ids,
      :reference_satellite_ids,
      :elevation_masked_satellite_ids,
      :elevation_mask_converged,
      :released_holds,
      :search,
      :residuals,
      :geometry_quality
    ]

    @type vec3 :: {float(), float(), float()}
    @type t :: %__MODULE__{
            reported_baseline_m: vec3(),
            float_baseline_m: vec3(),
            integer_fixed: boolean(),
            integer_ratio: float() | nil,
            newly_fixed: [String.t()],
            fixed_ids: [String.t()],
            sd_ambiguities_m: %{String.t() => float()} | [{String.t(), float()}],
            fixed_double_difference_ids: [String.t()],
            used_satellite_ids: [String.t()],
            reference_satellite_ids: [String.t()],
            elevation_masked_satellite_ids: [String.t()],
            elevation_mask_converged: boolean(),
            released_holds: [%{ambiguity_id: String.t(), reason: :unheld_reference | :incompatible_wavelengths}],
            search: map() | nil,
            residuals: [map()],
            geometry_quality: GeometryQuality.t()
          }
  end

  defmodule ArcState do
    @moduledoc """
    Final carried sequential RTK arc state.
    """

    @enforce_keys [
      :version,
      :references,
      :sd_ambiguity_ids,
      :ambiguity_prior_sigma_m,
      :epoch_count,
      :baseline_m,
      :sd_ambiguities_m,
      :information,
      :fixed_cycles,
      :fixed_m
    ]
    defstruct [
      :version,
      :references,
      :sd_ambiguity_ids,
      :ambiguity_prior_sigma_m,
      :epoch_count,
      :baseline_m,
      :sd_ambiguities_m,
      :information,
      :fixed_cycles,
      :fixed_m
    ]

    @type vec3 :: {float(), float(), float()}
    @type t :: %__MODULE__{
            version: non_neg_integer(),
            references: %{String.t() => String.t()},
            sd_ambiguity_ids: [String.t()],
            ambiguity_prior_sigma_m: float(),
            epoch_count: non_neg_integer(),
            baseline_m: vec3(),
            sd_ambiguities_m: [float()],
            information: [float()],
            fixed_cycles: %{String.t() => integer()},
            fixed_m: %{String.t() => float()}
          }
  end

  defmodule ArcSolution do
    @moduledoc """
    Solved sequential RTK arc.
    """

    alias RTK.{ArcCycleSlipSplit, ArcEpochSolution, ArcState}

    @enforce_keys [
      :references,
      :epochs,
      :final_state,
      :dropped_sats,
      :split_cycle_slip_arcs,
      :elevation_masked_sats,
      :measurement_covariance
    ]
    defstruct [
      :references,
      :epochs,
      :final_state,
      :dropped_sats,
      :split_cycle_slip_arcs,
      :elevation_masked_sats,
      :measurement_covariance
    ]

    @type t :: %__MODULE__{
            references: %{String.t() => String.t()},
            epochs: [ArcEpochSolution.t()],
            final_state: ArcState.t(),
            dropped_sats: [String.t()],
            split_cycle_slip_arcs: [ArcCycleSlipSplit.t()],
            elevation_masked_sats: [String.t()],
            measurement_covariance: map()
          }
  end

  defmodule StaticArcSolution do
    @moduledoc """
    Solved static RTK arc. `elevation_mask_converged` reports whether the mask stabilized.

    `:float_term` and `:fixed_term` are the decoded native static float/fixed
    terms retained for the RINEX baseline convenience wrappers.
    """

    alias Sidereon.GeometryQuality
    alias Sidereon.GNSS.RTK.ArcCycleSlipSplit

    @enforce_keys [
      :references,
      :ambiguity_ids,
      :ambiguity_satellites,
      :float_term,
      :fixed_term,
      :dropped_sats,
      :split_cycle_slip_arcs,
      :elevation_masked_sats,
      :elevation_mask_converged,
      :geometry_quality
    ]
    defstruct [
      :references,
      :ambiguity_ids,
      :ambiguity_satellites,
      :float_term,
      :fixed_term,
      :dropped_sats,
      :split_cycle_slip_arcs,
      :elevation_masked_sats,
      :elevation_mask_converged,
      :geometry_quality
    ]

    @type t :: %__MODULE__{
            references: %{String.t() => String.t()},
            ambiguity_ids: [String.t()],
            ambiguity_satellites: %{String.t() => String.t()},
            float_term: term(),
            fixed_term: term(),
            dropped_sats: [String.t()],
            split_cycle_slip_arcs: [ArcCycleSlipSplit.t()],
            elevation_masked_sats: [String.t()],
            elevation_mask_converged: boolean(),
            geometry_quality: GeometryQuality.t()
          }
  end

  defmodule WideLaneArcSolution do
    @moduledoc """
    Fixed wide-lane ambiguity solution for a dual-frequency RTK arc.
    """

    alias Sidereon.GeometryQuality
    alias Sidereon.GNSS.RTK.ArcCycleSlipSplit

    @enforce_keys [:references, :wide_lane_cycles, :epochs, :dropped_sats, :split_arcs, :geometry_quality]
    defstruct [:references, :wide_lane_cycles, :epochs, :dropped_sats, :split_arcs, :geometry_quality]

    @type t :: %__MODULE__{
            references: %{String.t() => String.t()},
            wide_lane_cycles: %{String.t() => integer()},
            epochs: [map()],
            dropped_sats: [String.t()],
            split_arcs: [ArcCycleSlipSplit.t()],
            geometry_quality: GeometryQuality.t()
          }
  end

  defmodule IonosphereFreeArcSolution do
    @moduledoc """
    Ionosphere-free single-frequency-equivalent RTK arc prepared from fixed
    wide-lane ambiguities.
    """

    @enforce_keys [:references, :epochs, :wavelengths_m, :offsets_m]
    defstruct [:references, :epochs, :wavelengths_m, :offsets_m]

    @type t :: %__MODULE__{
            references: %{String.t() => String.t()},
            epochs: [map()],
            wavelengths_m: %{String.t() => float()},
            offsets_m: %{String.t() => float()}
          }
  end

  defmodule WideLaneFixedMetadata do
    @moduledoc """
    Wide-lane integer metadata attached to a static RINEX RTK solve.
    """

    @enforce_keys [
      :integer_method,
      :fixed?,
      :cycles,
      :ambiguity_count,
      :dropped_cycle_slip_sats,
      :split_cycle_slip_arcs
    ]
    defstruct [
      :integer_method,
      :fixed?,
      :cycles,
      :ambiguity_count,
      :dropped_cycle_slip_sats,
      :split_cycle_slip_arcs
    ]

    @type t :: %__MODULE__{
            integer_method: :wide_lane_narrow_lane_lambda | :wide_lane_narrow_lane_sequential | atom(),
            fixed?: boolean(),
            cycles: %{String.t() => integer()},
            ambiguity_count: non_neg_integer(),
            dropped_cycle_slip_sats: [String.t()],
            split_cycle_slip_arcs: [map()]
          }
  end

  @typedoc """
  Code and carrier-phase observation in metres.

  Map observations may optionally carry `:ambiguity_id` to identify a carrier
  arc and `:lli` (or `:loss_of_lock_indicator`) for single-frequency
  loss-of-lock handling. Tuple observations use the satellite id as the
  ambiguity id and have no LLI.
  """
  @type observation ::
          %{
            required(:satellite_id) => String.t(),
            required(:code_m) => number(),
            required(:phase_m) => number(),
            optional(:ambiguity_id) => String.t(),
            optional(:lli) => integer() | nil,
            optional(:loss_of_lock_indicator) => integer() | nil
          }
          | {String.t(), number(), number()}

  @typedoc "ECEF position in metres."
  @type ecef_input ::
          {number(), number(), number()} | %{x_m: number(), y_m: number(), z_m: number()}

  @typedoc "Satellite ECEF position keyed by satellite id."
  @type satellite_positions :: %{required(String.t()) => ecef_input()}

  @typedoc """
  One RTK epoch carrying paired base/rover observations and satellite positions.

  `:epoch` is preserved in residual diagnostics; it is not interpreted by this
  first solver layer because satellite positions are supplied by the caller.
  `:satellite_positions_m` is used for satellite selection and elevation
  weighting. When the caller has receiver-specific transmit-time positions, it
  may also provide `:base_satellite_positions_m` and
  `:rover_satellite_positions_m`; otherwise both default to
  `:satellite_positions_m`. A stated empty map is refused with
  `{:error, {:empty_satellite_positions, key, epoch_index}}`.
  """
  @type baseline_epoch :: %{
          required(:base_observations) => [observation()],
          required(:rover_observations) => [observation()],
          required(:satellite_positions_m) => satellite_positions(),
          optional(:base_satellite_positions_m) => satellite_positions(),
          optional(:rover_satellite_positions_m) => satellite_positions(),
          optional(:velocity_mps) => ecef_input(),
          optional(:epoch) => term()
        }

  @typedoc """
  Raw dual-frequency code/carrier observation for wide-lane/narrow-lane RTK.

  `p1_m` / `p2_m` are code pseudoranges in metres, `phi1_cyc` / `phi2_cyc` are
  carrier phases in cycles, and `f1_hz` / `f2_hz` are the corresponding carrier
  frequencies. `:ambiguity_id` is normally omitted; the wide-lane solver sets it
  internally when `:on_cycle_slip` is `:split_arc`.
  """
  @type dual_frequency_observation :: %{
          required(:satellite_id) => String.t(),
          required(:p1_m) => number(),
          required(:p2_m) => number(),
          required(:phi1_cyc) => number(),
          required(:phi2_cyc) => number(),
          required(:f1_hz) => number(),
          required(:f2_hz) => number(),
          optional(:ambiguity_id) => String.t(),
          optional(:lli1) => integer() | nil,
          optional(:lli2) => integer() | nil
        }

  @typedoc """
  One RTK epoch carrying raw dual-frequency base/rover observations.

  RINEX-derived epochs may include the optional numeric `:jd_whole` and
  `:jd_fraction` split-Julian-date fields. The pair is used for troposphere
  preparation when `:apply_troposphere` is true. Optional `:gap_epoch` and
  `:prediction_epoch` accept `ExactEpoch.t()` values and remain exact through
  dual-frequency preprocessing. Legacy caller-authored maps using the civil
  `:epoch` field remain supported.
  """
  @type dual_frequency_baseline_epoch :: %{
          required(:base_observations) => [dual_frequency_observation()],
          required(:rover_observations) => [dual_frequency_observation()],
          required(:satellite_positions_m) => satellite_positions(),
          optional(:base_satellite_positions_m) => satellite_positions(),
          optional(:rover_satellite_positions_m) => satellite_positions(),
          optional(:jd_whole) => number(),
          optional(:jd_fraction) => number(),
          optional(:epoch) => term(),
          optional(:gap_epoch) => ExactEpoch.t() | nil,
          optional(:prediction_epoch) => ExactEpoch.t() | nil
        }

  @typedoc "One non-reference satellite's double-difference observation."
  @type double_difference :: %{
          satellite_id: String.t(),
          reference_satellite_id: String.t(),
          ambiguity_id: String.t(),
          code_m: float(),
          phase_m: float()
        }

  @typedoc "Double-difference result with deterministic satellite ordering."
  @type result :: %{
          reference_satellite_id: String.t(),
          double_differences: [double_difference()],
          dropped_sats: [String.t()]
        }

  @doc """
  Solve a static float RTK baseline from normalized RTK epochs.

  `:strategy` states another operation order, `:canonical`, see
  `Sidereon.GNSS.EstimationStrategy`. The default is `:reference`.
  """
  @spec solve_rtk_float(map()) :: {:ok, FloatBaselineSolution.t()} | {:error, term()}
  @option_keys {@direct_float_keys, other: true}
  def solve_rtk_float(config) when is_map(config) do
    with {:ok, config} <- nested_config(config),
         {:ok, epochs} <- direct_epochs(config),
         {:ok, base} <- direct_base(config),
         {:ok, ambiguity_ids} <- direct_ambiguity_ids(config),
         {:ok, initial_baseline} <- direct_initial_baseline(config),
         {:ok, model} <- direct_model(config),
         {:ok, weights} <- direct_weights(config),
         {:ok, strategy} <- EstimationStrategy.option(config, :rtk),
         {:ok, float_opts} <- direct_float_opts(Map.get(config, :options, %{}), initial_baseline),
         {:ok, receiver_antenna_corrections} <- direct_receiver_antenna_corrections(config) do
      case NIF.rtk_solve_float(
             Enum.map(epochs, &rtk_epoch_term/1),
             base,
             ambiguity_ids,
             initial_baseline,
             model,
             float_opts,
             rust_receiver_antenna_corrections_term(receiver_antenna_corrections),
             strategy
           ) do
        {:ok, term} ->
          decode_rtk_float_solution(
            term,
            base,
            static_decode_epochs(epochs),
            direct_references(epochs),
            direct_physical_sats(epochs),
            ambiguity_ids,
            Map.new(ambiguity_ids, &{&1, &1}),
            weights,
            direct_preprocess_meta()
          )

        {:error, reason} ->
          {:error, reason}
      end
    end
  rescue
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, :rtk_solve_float)
  end

  @doc """
  Solve a static integer-fixed RTK baseline from normalized RTK epochs.

  `:strategy` is that of `solve_rtk_float/1`, for the float and the fixed baseline.
  """
  @spec solve_rtk_fixed(map()) :: {:ok, FixedBaselineSolution.t()} | {:error, term()}
  @option_keys {@direct_fixed_keys, other: true}
  def solve_rtk_fixed(config) when is_map(config) do
    with {:ok, config} <- nested_config(config),
         {:ok, epochs} <- direct_epochs(config),
         {:ok, base} <- direct_base(config),
         {:ok, ambiguity_ids} <- direct_ambiguity_ids(config),
         {:ok, ambiguity_satellites} <- direct_string_map(config, :ambiguity_satellites),
         {:ok, wavelengths_m} <- direct_number_map(config, :wavelengths_m),
         {:ok, offsets_m} <- direct_number_map(config, :offsets_m),
         {:ok, initial_baseline} <- direct_initial_baseline(config),
         {:ok, model} <- direct_model(config),
         {:ok, weights} <- direct_weights(config),
         {:ok, strategy} <- EstimationStrategy.option(config, :rtk),
         {:ok, float_opts} <- direct_float_opts(Map.get(config, :float_options, %{}), initial_baseline),
         {:ok, fixed_opts} <-
           direct_fixed_opts(Map.get(config, :fixed_options, %{}), Map.get(config, :float_only_systems, [])),
         {:ok, residual_opts} <- direct_residual_opts(Map.get(config, :residual_options, %{})),
         {:ok, float_only_systems} <- direct_float_only_systems(Map.get(config, :float_only_systems, [])),
         {:ok, receiver_antenna_corrections} <- direct_receiver_antenna_corrections(config) do
      case NIF.rtk_solve_fixed(
             Enum.map(epochs, &rtk_epoch_term/1),
             base,
             ambiguity_ids,
             Map.to_list(ambiguity_satellites),
             Map.to_list(wavelengths_m),
             Map.to_list(offsets_m),
             float_only_systems,
             initial_baseline,
             model,
             float_opts,
             fixed_opts,
             residual_opts,
             rust_receiver_antenna_corrections_term(receiver_antenna_corrections),
             strategy
           ) do
        {:ok, {float_term, fixed_term, validation_term, used_ids, used_satellite_terms}} ->
          used_satellites = Map.new(used_satellite_terms)
          used_physical_sats = used_satellites |> Map.values() |> Enum.uniq() |> Enum.sort()

          with {:ok, float_solution} <-
                 decode_rtk_float_solution(
                   float_term,
                   base,
                   static_decode_epochs(epochs),
                   direct_references(epochs),
                   used_physical_sats,
                   used_ids,
                   used_satellites,
                   weights,
                   direct_preprocess_meta()
                 ),
               {:ok, fixed_solution} <-
                 decode_rtk_fixed_solution(
                   fixed_term,
                   base,
                   static_decode_epochs(epochs),
                   direct_references(epochs),
                   used_physical_sats,
                   used_ids,
                   used_satellites,
                   weights,
                   float_solution
                 ) do
            {:ok,
             %{
               fixed_solution
               | metadata:
                   maybe_put_residual_validation(
                     fixed_solution.metadata,
                     validation_term,
                     static_decode_epochs(epochs)
                   )
             }}
          end

        {:error, reason} ->
          {:error, reason}
      end
    end
  rescue
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, :rtk_solve_fixed)
  end

  @doc """
  Solve a sequential RTK baseline arc from raw rover+base epochs, delegating the
  whole driver (epoch normalization, reference selection, sequential filter, and
  per-epoch ambiguity search) to the `sidereon-core` `solve_rtk_arc` kernel.

  This is a thin delegation to the core arc driver. `epochs` is a list of raw
  epoch maps:

    * `:base`, `:rover` - lists of observation maps
      `%{satellite_id:, ambiguity_id:, code_m:, phase_m:}`
    * `:satellite_positions_m` - `%{satellite_id => {x, y, z}}` shared-position map
    * `:base_satellite_positions_m`, `:rover_satellite_positions_m` - optional
      per-receiver transmit-time position maps (default to the shared map)
    * `:velocity_mps` - optional rover ECEF velocity `{vx, vy, vz}`
    * `:prediction_time_s` - optional legacy epoch time coordinate
    * `:prediction_epoch` - optional `ExactEpoch.t()` used for exact prediction
      deltas when both adjacent epochs provide one

  `config` is a map:

    * `:base_m` - base station ECEF `{x, y, z}`
    * `:reference` - `:auto` (default), `{:satellite, id}`, or
      `{:per_system, %{letter => id}}`
    * `:model` - `%{code_sigma_m:, phase_sigma_m:, stochastic_model:,
      elevation_weighting?:, sagnac?:}`
    * `:baseline_prior_sigma_m`, `:ambiguity_prior_sigma_m`
    * `:initial_baseline_m` - `{x, y, z}` (default `{0, 0, 0}`)
    * `:wavelengths_m`, `:offsets_m` - `%{ambiguity_id => value}`
    * `:update_opts` - the per-epoch update controls (see `arc_update_opts`)

  Returns `{:ok, solution}` with `:references`, per-epoch `:epochs`, and the
  carried `:final_state`, or `{:error, reason}`. Each epoch struct includes
  `:geometry_quality`.
  """
  @spec solve_arc([map()] | RinexArc.t(), ArcConfig.t() | map()) ::
          {:ok, ArcSolution.t()} | {:error, term()}
  @option_keys {@arc_config_keys, other: true}
  def solve_arc(%RinexArc{} = arc, config) when is_map(config), do: solve_arc(RinexArc.to_epochs(arc), config)

  def solve_arc(epochs, config) when is_list(epochs) and is_map(config) do
    with {:ok, config} <- nested_config(config),
         :ok <- stated_positions(epochs),
         {:ok, solution} <- NIF.rtk_solve_arc(Enum.map(epochs, &arc_epoch_term/1), arc_config_term(config)) do
      {:ok, decode_arc_solution(solution)}
    end
  rescue
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, :rtk_solve_arc)
  end

  @typedoc "One raw epoch of `solve_arc/2`."
  @type arc_epoch :: map()

  @doc """
  Handle the cycle slips of base and rover on one frequency, as `solve_arc/2` does before
  its solve.

  `epochs` are those of `solve_arc/2`. A slip is an observation whose `:lli` has bit 0 set.
  `policy` is `:split_arc`, which starts a new ambiguity there, `:drop_satellite`, which
  leaves the satellite out of every epoch, or `:error`, which returns
  `{:error, {:cycle_slip_detected, receiver, satellite, epoch_index, reasons}}`. A satellite
  that comes back after an epoch without it starts a new ambiguity under every policy.
  """
  @spec prepare_cycle_slips([arc_epoch()] | RinexArc.t(), :split_arc | :drop_satellite | :error) ::
          {:ok, %{epochs: [arc_epoch()], dropped_sats: [String.t()], split_arcs: [ArcCycleSlipSplit.t()]}}
          | {:error, term()}
  def prepare_cycle_slips(epochs, policy) do
    with {:ok, policy} <- stated_policy(policy),
         {:ok, {epochs, dropped, split_arcs, _masked}} <- preprocess(epochs, {0.0, 0.0, 0.0}, %{cycle_slip: policy}) do
      {:ok, %{epochs: epochs, dropped_sats: dropped, split_arcs: split_arcs}}
    end
  end

  @doc """
  Smooth the code of base and rover with their carrier phase.

  `epochs` are those of `solve_arc/2`, and `window_cap` is the largest weight of the filter
  in epochs. The filter of an ambiguity starts again at an observation whose `:lli` has bit 0
  set. Handle the slips first with `prepare_cycle_slips/2`.
  """
  @spec smooth_code([arc_epoch()] | RinexArc.t(), pos_integer()) :: {:ok, [arc_epoch()]} | {:error, term()}
  def smooth_code(epochs, window_cap) when is_integer(window_cap) and window_cap in 1..@max_native_usize do
    with {:ok, {epochs, _dropped, _split_arcs, _masked}} <-
           preprocess(epochs, {0.0, 0.0, 0.0}, %{hatch_window_cap: window_cap}),
         do: {:ok, epochs}
  end

  def smooth_code(_epochs, _window_cap), do: {:error, {:invalid_option, :window_cap}}

  @doc """
  Leave out the satellites below an elevation at the base.

  `epochs` are those of `solve_arc/2`. A satellite stays in an epoch when its elevation above
  the horizon of the base at `base_m` is at least `mask_deg`. `:masked_sats` lists those left
  out of at least one epoch.
  """
  @spec apply_elevation_mask([arc_epoch()] | RinexArc.t(), ecef_input(), number()) ::
          {:ok, %{epochs: [arc_epoch()], masked_sats: [String.t()]}} | {:error, term()}
  def apply_elevation_mask(epochs, base_m, mask_deg) do
    with {:ok, base} <- Types.normalize_ecef(base_m, :invalid_base_position),
         {:ok, mask_deg} <- Numbers.finite_float(mask_deg, on_error: fn _ -> {:invalid_option, :mask_deg} end),
         {:ok, {epochs, _dropped, _split_arcs, masked}} <- preprocess(epochs, base, %{elevation_mask_deg: mask_deg}),
         do: {:ok, %{epochs: epochs, masked_sats: masked}}
  end

  @doc """
  Select the reference satellite of each system over an arc, by the letter of the system.

  `epochs` are those of `solve_arc/2`.

  ## Options

    * `:reference` - `:auto` (the default) takes the satellite with the highest mean elevation
      at the base among those that every epoch of the system has. `{:satellite, id}` and
      `{:per_system, %{letter => id}}` state satellites, which are refused where an epoch of
      their system lacks them.
  """
  @spec reference_satellites([arc_epoch()] | RinexArc.t(), ecef_input(), keyword()) ::
          {:ok, %{String.t() => String.t()}} | {:error, term()}
  @option_keys [:reference]
  def reference_satellites(epochs, base_m, opts \\ [])

  def reference_satellites(%RinexArc{} = arc, base_m, opts),
    do: reference_satellites(RinexArc.to_epochs(arc), base_m, opts)

  def reference_satellites(epochs, base_m, opts) do
    with :ok <- ensure_nonempty_epochs(epochs),
         :ok <- arc_epoch_shapes(epochs),
         :ok <- stated_positions(epochs),
         {:ok, base} <- Types.normalize_ecef(base_m, :invalid_base_position),
         {:ok, reference} <- stated_reference(Keyword.get(opts, :reference, :auto)),
         {:ok, references} <- NIF.rtk_reference_satellites(Enum.map(epochs, &arc_epoch_term/1), base, reference),
         do: {:ok, Map.new(references)}
  rescue
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, :rtk_reference_satellites)
  end

  @doc """
  Handle the cycle slips of base and rover on two frequencies, as `fix_wide_lane_rtk_arc/2`
  does before its estimate.

  `epochs` are those of `fix_wide_lane_rtk_arc/2`. Slips are found from the loss-of-lock
  indicators, from gaps in the data, and from steps of the geometry-free and the
  Melbourne-Wubbena combination. The result has the epochs with the satellites that both
  receivers have.

  ## Options

  The settings of `DualCycleSlipConfig`: `:policy`, as for `prepare_cycle_slips/2`,
  `:gf_threshold_m`, `:mw_threshold_cycles` and `:min_arc_gap_s`.
  """
  @spec prepare_dual_cycle_slips([dual_frequency_baseline_epoch()] | DualFrequencyRinexArc.t(), keyword()) ::
          {:ok,
           %{
             epochs: [dual_frequency_baseline_epoch()],
             dropped_sats: [String.t()],
             split_arcs: [ArcCycleSlipSplit.t()]
           }}
          | {:error, term()}
  @option_keys [:gf_threshold_m, :min_arc_gap_s, :mw_threshold_cycles, :policy]
  def prepare_dual_cycle_slips(epochs, opts \\ [])

  def prepare_dual_cycle_slips(%DualFrequencyRinexArc{} = arc, opts),
    do: prepare_dual_cycle_slips(DualFrequencyRinexArc.baseline_epochs(arc), opts)

  def prepare_dual_cycle_slips(epochs, _opts) when not is_list(epochs), do: {:error, :invalid_epochs}

  def prepare_dual_cycle_slips(epochs, opts) do
    with :ok <- ensure_nonempty_epochs(epochs),
         {:ok, config} <- dual_cycle_slip_options(opts),
         {:ok, normalized} <- normalize_dual_baseline_epochs(epochs),
         {:ok, {prepared, dropped, split_arcs}} <-
           NIF.rtk_prepare_dual_cycle_slips(dual_frequency_arc_epoch_terms(normalized, false), config) do
      {:ok,
       %{
         epochs: Enum.zip_with([epochs, normalized, prepared], &prepared_dual_epoch/1),
         dropped_sats: dropped,
         split_arcs: decode_rtk_cycle_slip_split_arcs(normalized, split_arcs)
       }}
    else
      {:error, reason} -> {:error, decode_cycle_slip_refusal(reason)}
    end
  rescue
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, :rtk_prepare_dual_cycle_slips)
  end

  defp dual_cycle_slip_options(opts) do
    [:gf_threshold_m, :min_arc_gap_s, :mw_threshold_cycles]
    |> Enum.reduce_while(:ok, fn key, :ok ->
      case Numbers.optional_finite_float(opts[key], on_error: fn _ -> {:invalid_option, key} end) do
        {:ok, _value} -> {:cont, :ok}
        error -> {:halt, error}
      end
    end)
    |> case do
      :ok ->
        with {:ok, _policy} <- stated_policy(Keyword.get(opts, :policy, :error)),
             do: {:ok, dual_cycle_slip_config_term(Map.new(opts))}

      error ->
        error
    end
  end

  # The epoch of the caller with the observations and the positions that are left.
  defp prepared_dual_epoch([epoch, normalized, observations]) do
    observations = decode_dual_frequency_observations(observations)
    kept = Enum.map(observations, &elem(&1, 0))

    epoch
    |> Map.merge(%{
      base_observations: Enum.map(observations, &elem(&1, 1)),
      rover_observations: Enum.map(observations, &elem(&1, 2)),
      satellite_positions_m: Map.take(normalized.positions, kept)
    })
    |> put_positions(:base_satellite_positions_m, Map.take(normalized.base_positions, kept))
    |> put_positions(:rover_satellite_positions_m, Map.take(normalized.rover_positions, kept))
  end

  # Positions of one receiver that the caller stated, and none where no satellite is left.
  defp put_positions(epoch, key, positions) do
    if Map.get(epoch, key),
      do: Map.put(epoch, key, if(!Enum.empty?(positions), do: positions)),
      else: epoch
  end

  defp arc_epoch_shapes(epochs) when is_list(epochs) do
    case Enum.find_index(epochs, &(not arc_epoch?(&1))) do
      nil -> :ok
      idx -> {:error, {:invalid_epoch_observations, idx}}
    end
  end

  defp arc_epoch_shapes(_epochs), do: {:error, :invalid_epochs}

  defp arc_epoch?(%{base: base, rover: rover, satellite_positions_m: positions})
       when is_list(base) and is_list(rover) and is_map(positions),
       do: Enum.all?(base, &arc_observation?/1) and Enum.all?(rover, &arc_observation?/1)

  defp arc_epoch?(_epoch), do: false

  defp arc_observation?(%{satellite_id: satellite, ambiguity_id: ambiguity, code_m: code, phase_m: phase}),
    do: is_binary(satellite) and is_binary(ambiguity) and is_number(code) and is_number(phase)

  defp arc_observation?(_observation), do: false

  defp stated_policy(policy) when policy in [:error, :drop_satellite, :split_arc], do: {:ok, policy}
  defp stated_policy(_policy), do: {:error, {:invalid_option, :policy}}

  defp stated_reference(:auto), do: {:ok, arc_reference_term(:auto)}
  defp stated_reference({:satellite, id} = reference) when is_binary(id), do: {:ok, arc_reference_term(reference)}

  defp stated_reference({:per_system, satellites} = reference) when is_map(satellites) and map_size(satellites) > 0 do
    if Enum.all?(satellites, fn {system, id} -> is_binary(system) and is_binary(id) end),
      do: {:ok, arc_reference_term(reference)},
      else: {:error, {:invalid_option, :reference}}
  end

  defp stated_reference(_reference), do: {:error, {:invalid_option, :reference}}

  # One step of the preprocessing of `solve_arc/2`.
  defp preprocess(%RinexArc{} = arc, base, step), do: preprocess(RinexArc.to_epochs(arc), base, step)

  defp preprocess(epochs, base, step) do
    step = Map.merge(%{cycle_slip: nil, hatch_window_cap: nil, elevation_mask_deg: nil, min_ambiguity_epochs: 1}, step)
    step = if step.cycle_slip, do: Map.update!(step, :cycle_slip, &arc_cycle_slip_policy_term/1), else: step

    with :ok <- ensure_nonempty_epochs(epochs),
         :ok <- arc_epoch_shapes(epochs),
         :ok <- stated_positions(epochs),
         {:ok, {prepared, dropped, split_arcs, masked}} <-
           NIF.rtk_preprocess_arc_epochs(Enum.map(epochs, &arc_epoch_term/1), base, step) do
      {:ok,
       {Enum.zip_with(epochs, prepared, &prepared_epoch/2), dropped,
        Enum.map(split_arcs, &decode_arc_split_cycle_slip_arc/1), masked}}
    else
      {:error, reason} -> {:error, decode_cycle_slip_refusal(reason)}
    end
  rescue
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, :rtk_preprocess_arc_epochs)
  end

  defp prepared_epoch(epoch, {base, rover, positions, base_positions, rover_positions, _velocity, _time, _exact}) do
    epoch
    |> Map.merge(%{
      base: Enum.map(base, &prepared_observation/1),
      rover: Enum.map(rover, &prepared_observation/1),
      satellite_positions_m: Map.new(positions)
    })
    |> put_positions(:base_satellite_positions_m, Map.new(base_positions))
    |> put_positions(:rover_satellite_positions_m, Map.new(rover_positions))
  end

  defp prepared_observation({satellite_id, ambiguity_id, code_m, phase_m, lli}),
    do: %{satellite_id: satellite_id, ambiguity_id: ambiguity_id, code_m: code_m, phase_m: phase_m, lli: lli}

  defp decode_cycle_slip_refusal({:cycle_slip_detected, receiver, satellite, epoch_index, reasons})
       when is_binary(receiver) do
    {:cycle_slip_detected, decode_rtk_cycle_slip_receiver(receiver), satellite, epoch_index,
     Enum.map(reasons, &decode_rtk_cycle_slip_reason/1)}
  end

  defp decode_cycle_slip_refusal(reason), do: reason

  @doc """
  Solve a static RTK arc with a typed core-style configuration map.

  The returned struct includes `:geometry_quality` for the static batch design.
  """
  @spec solve_static_arc([map()] | RinexArc.t(), StaticArcConfig.t() | map()) ::
          {:ok, StaticArcSolution.t()} | {:error, term()}
  @option_keys {@static_arc_config_keys, other: true}
  def solve_static_arc(%RinexArc{} = arc, config) when is_map(config),
    do: solve_static_arc(RinexArc.to_epochs(arc), config)

  def solve_static_arc(epochs, config) when is_list(epochs) and is_map(config) do
    with {:ok, config} <- nested_config(config),
         :ok <- static_settings(config),
         :ok <- stated_positions(epochs),
         {:ok, solution} <-
           NIF.rtk_solve_static_arc(Enum.map(epochs, &arc_epoch_term/1), static_arc_config_term(config)) do
      {:ok, decode_static_arc_solution(solution)}
    end
  rescue
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, :rtk_solve_static_arc)
  end

  @doc """
  Update a carried sequential RTK state with one prepared double-difference
  epoch. `config` is a config of `solve_arc/2`, of which the base, model,
  wavelength, offset, update and receiver antenna settings hold for one epoch; the
  reference, the priors, the preprocessing and `:min_ambiguity_epochs` belong to the arc. Missing held cycles return
  `{:invalid_input, "state.fixed_cycles", "missing"}`; a missing gauge column
  returns `{:missing_ambiguity_column, id}`. A `:version` of the state that is no integer
  from 0 to 65535 returns `{:invalid_input, "state.version", "out of range"}`.
  """
  @spec update_epoch(ArcState.t(), map(), map()) :: {:ok, map()} | {:error, term()}
  @option_keys {@arc_config_keys, other: true}
  def update_epoch(%ArcState{} = state, epoch, config) when is_map(epoch) and is_map(config) do
    with {:ok, _version} <-
           Numbers.integer(state.version, :u16, on_error: fn _ -> {:invalid_input, "state.version", "out of range"} end),
         {:ok, config} <- nested_config(config),
         do: updated_epoch(state, epoch, config)
  end

  defp updated_epoch(state, epoch, config) do
    term =
      {{state.version, Map.to_list(state.references), state.sd_ambiguity_ids, state.ambiguity_prior_sigma_m,
        state.epoch_count}, state.baseline_m, state.sd_ambiguities_m, state.information,
       Map.to_list(state.fixed_cycles), Map.to_list(state.fixed_m)}

    case NIF.rtk_filter_update_epoch(
           term,
           rtk_epoch_term(epoch),
           arc_vec3(OptionKeys.required!(config, :base_m)),
           arc_model_term(OptionKeys.required!(config, :model)),
           arc_float_pairs(OptionKeys.required!(config, :wavelengths_m)),
           arc_float_pairs(OptionKeys.required!(config, :offsets_m)),
           arc_update_opts_term(OptionKeys.required!(config, :update_opts)),
           rust_receiver_antenna_corrections_term(Map.get(config, :receiver_antenna_corrections))
         ) do
      {:ok, {state, baseline, ambiguities, ratio, fixed, newly_fixed, fixed_ids, search, residuals}} ->
        {:ok,
         %{
           state: decode_arc_state(state),
           reported_baseline_m: baseline,
           reported_sd_ambiguities_m: ambiguities,
           integer_ratio: ratio,
           integer_fixed: fixed,
           newly_fixed: newly_fixed,
           fixed_ids: fixed_ids,
           search: search,
           residuals: residuals
         }}

      {:error, reason} ->
        {:error, reason}
    end
  rescue
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, :rtk_filter_update_epoch)
  end

  @doc """
  Fix wide-lane RTK arc ambiguities by delegating to the core arc helper.

  The returned struct includes `:geometry_quality` for the wide-lane ambiguity
  design.
  """
  @spec fix_wide_lane_rtk_arc(
          [dual_frequency_baseline_epoch()] | DualFrequencyRinexArc.t(),
          WideLaneArcConfig.t() | map()
        ) ::
          {:ok, WideLaneArcSolution.t()} | {:error, term()}
  @option_keys {@wide_lane_config_keys, other: true}
  def fix_wide_lane_rtk_arc(%DualFrequencyRinexArc{} = arc, config) when is_map(config),
    do: fix_wide_lane_rtk_arc(DualFrequencyRinexArc.baseline_epochs(arc), config)

  def fix_wide_lane_rtk_arc(epochs, config) when is_list(epochs) and is_map(config) do
    with {:ok, config} <- wide_lane_nested(config),
         :ok <- ensure_nonempty_epochs(epochs),
         {:ok, normalized_epochs} <- normalize_dual_baseline_epochs(epochs) do
      case NIF.rtk_fix_wide_lane_arc(
             dual_frequency_arc_epoch_terms(normalized_epochs, false),
             wide_lane_arc_config_term(config)
           ) do
        {:ok, solution} -> {:ok, decode_wide_lane_arc_solution(solution, normalized_epochs)}
        {:error, reason} -> decode_wide_lane_arc_error(reason, normalized_epochs)
      end
    end
  rescue
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, :rtk_fix_wide_lane_arc)
  end

  def fix_wide_lane_rtk_arc(_epochs, _config), do: {:error, :invalid_epochs}

  @doc """
  Solve a dual-frequency arc through the core combined wide-lane, ionosphere-free,
  and sequential or static RTK driver (`solve_wide_lane_fixed_rtk_arc`).

  The three configs control each stage. Pass `%StaticArcConfig{}` or
  `{:static, static_config}` as the final argument to select
  `RtkWideLaneFixedArcSolveConfig::Static`; pass `%ArcConfig{}`,
  `{:sequential, arc_config}`, or a sequential arc config map to select
  `RtkWideLaneFixedArcSolveConfig::Sequential`. Multiple constellations use
  their own reference satellites.
  """
  @spec solve_wide_lane_fixed_arc(
          [dual_frequency_baseline_epoch()] | DualFrequencyRinexArc.t(),
          WideLaneArcConfig.t() | map(),
          IonosphereFreeArcConfig.t() | map(),
          ArcConfig.t()
          | StaticArcConfig.t()
          | {:sequential, ArcConfig.t() | map()}
          | {:static, StaticArcConfig.t() | map()}
          | map()
        ) ::
          {:ok, map()} | {:error, term()}
  @option_keys [
    {@wide_lane_config_keys, at: 1, other: true},
    {@ionosphere_free_config_keys, at: 2, other: true}
  ]
  def solve_wide_lane_fixed_arc(%DualFrequencyRinexArc{} = arc, wide, ionosphere, solve_config),
    do: solve_wide_lane_fixed_arc(DualFrequencyRinexArc.baseline_epochs(arc), wide, ionosphere, solve_config)

  def solve_wide_lane_fixed_arc(epochs, wide, ionosphere, %StaticArcConfig{} = static_config)
      when is_list(epochs) and is_map(wide) and is_map(ionosphere) do
    solve_wide_lane_fixed_static_arc(epochs, wide, ionosphere, static_config)
  end

  def solve_wide_lane_fixed_arc(epochs, wide, ionosphere, {:static, static_config})
      when is_list(epochs) and is_map(wide) and is_map(ionosphere) and is_map(static_config) and
             not is_struct(static_config, ArcConfig) do
    solve_wide_lane_fixed_static_arc(epochs, wide, ionosphere, static_config)
  end

  def solve_wide_lane_fixed_arc(epochs, wide, ionosphere, {:sequential, arc})
      when is_list(epochs) and is_map(wide) and is_map(ionosphere) and is_map(arc) and
             not is_struct(arc, StaticArcConfig) do
    solve_wide_lane_fixed_sequential_arc(epochs, wide, ionosphere, arc)
  end

  def solve_wide_lane_fixed_arc(epochs, wide, ionosphere, arc)
      when is_list(epochs) and is_map(wide) and is_map(ionosphere) and is_map(arc) do
    solve_wide_lane_fixed_sequential_arc(epochs, wide, ionosphere, arc)
  end

  defp solve_wide_lane_fixed_sequential_arc(epochs, wide, ionosphere, arc) do
    with {:ok, arc} <- OptionKeys.nested(arc, @arc_config_keys),
         {:ok, arc} <- nested_config(arc),
         {:ok, wide} <- wide_lane_nested(wide),
         :ok <- ensure_nonempty_epochs(epochs),
         {:ok, normalized} <- normalize_dual_baseline_epochs(epochs) do
      case NIF.rtk_solve_wide_lane_fixed_arc(
             dual_frequency_arc_epoch_terms(normalized, apply_troposphere(ionosphere)),
             wide_lane_arc_config_term(wide),
             ionosphere_free_arc_config_term(ionosphere),
             arc_config_term(arc)
           ) do
        {:ok, {wide_result, if_result, solution, metadata}} ->
          {if_epochs, wavelengths, offsets, references} = decode_ionosphere_free_arc_solution(if_result, normalized)

          {:ok,
           %{
             wide_lane: decode_wide_lane_arc_solution(wide_result, normalized),
             ionosphere_free: %IonosphereFreeArcSolution{
               references: references,
               epochs: if_epochs,
               wavelengths_m: wavelengths,
               offsets_m: offsets
             },
             solution: decode_arc_solution(solution),
             metadata: decode_wide_lane_fixed_metadata(metadata)
           }}

        {:error, reason} ->
          decode_wide_lane_arc_error(reason, normalized)
      end
    end
  rescue
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, :rtk_solve_wide_lane_fixed_arc)
  end

  @doc """
  Solve a caller-built dual-frequency arc through the core combined wide-lane,
  ionosphere-free, and static RTK driver (`RtkWideLaneFixedArcSolveConfig::Static`).
  """
  @spec solve_wide_lane_fixed_static_arc(
          [dual_frequency_baseline_epoch()] | DualFrequencyRinexArc.t(),
          WideLaneArcConfig.t() | map(),
          IonosphereFreeArcConfig.t() | map(),
          StaticArcConfig.t() | map()
        ) :: {:ok, map()} | {:error, term()}
  @option_keys [
    {@wide_lane_config_keys, at: 1, other: true},
    {@ionosphere_free_config_keys, at: 2, other: true}
  ]
  def solve_wide_lane_fixed_static_arc(%DualFrequencyRinexArc{} = arc, wide, ionosphere, static_config),
    do: solve_wide_lane_fixed_static_arc(DualFrequencyRinexArc.baseline_epochs(arc), wide, ionosphere, static_config)

  def solve_wide_lane_fixed_static_arc(epochs, wide, ionosphere, static_config)
      when is_list(epochs) and is_map(wide) and is_map(ionosphere) and is_map(static_config) and
             not is_struct(static_config, ArcConfig) do
    with {:ok, static_config} <- OptionKeys.nested(static_config, @static_arc_config_keys),
         {:ok, static_config} <- nested_config(static_config),
         :ok <- static_settings(static_config),
         {:ok, wide} <- wide_lane_nested(wide),
         :ok <- ensure_nonempty_epochs(epochs),
         {:ok, normalized} <- normalize_dual_baseline_epochs(epochs) do
      case NIF.rtk_solve_wide_lane_fixed_static_arc(
             dual_frequency_arc_epoch_terms(normalized, apply_troposphere(ionosphere)),
             wide_lane_arc_config_term(wide),
             ionosphere_free_arc_config_term(ionosphere),
             wide_lane_static_arc_config_term(static_config)
           ) do
        {:ok, {wide_result, if_result, solution, metadata}} ->
          {if_epochs, wavelengths, offsets, references} = decode_ionosphere_free_arc_solution(if_result, normalized)

          {:ok,
           %{
             wide_lane: decode_wide_lane_arc_solution(wide_result, normalized),
             ionosphere_free: %IonosphereFreeArcSolution{
               references: references,
               epochs: if_epochs,
               wavelengths_m: wavelengths,
               offsets_m: offsets
             },
             solution: decode_static_arc_solution(solution),
             metadata: decode_wide_lane_fixed_metadata(metadata)
           }}

        {:error, reason} ->
          decode_wide_lane_arc_error(reason, normalized)
      end
    end
  rescue
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, :rtk_solve_wide_lane_fixed_static_arc)
  end

  @doc """
  Build ionosphere-free RTK arc epochs from dual-frequency epochs and fixed wide-lane integers.
  """
  @spec prepare_ionosphere_free_rtk_arc(
          [dual_frequency_baseline_epoch()] | DualFrequencyRinexArc.t(),
          %{String.t() => integer()},
          IonosphereFreeArcConfig.t() | map()
        ) ::
          {:ok, IonosphereFreeArcSolution.t()} | {:error, term()}
  @option_keys {@ionosphere_free_config_keys, other: true}
  def prepare_ionosphere_free_rtk_arc(%DualFrequencyRinexArc{} = arc, wide_lane_cycles, config)
      when is_map(wide_lane_cycles) and is_map(config) do
    prepare_ionosphere_free_rtk_arc(DualFrequencyRinexArc.baseline_epochs(arc), wide_lane_cycles, config)
  end

  def prepare_ionosphere_free_rtk_arc(epochs, wide_lane_cycles, config)
      when is_list(epochs) and is_map(wide_lane_cycles) and is_map(config) do
    with {:ok, apply_troposphere?} <-
           boolean_option(apply_troposphere(config), :apply_troposphere),
         :ok <- ensure_nonempty_epochs(epochs),
         {:ok, normalized_epochs} <- normalize_dual_baseline_epochs(epochs) do
      wide_lane_terms = wide_lane_cycles |> Map.to_list() |> Enum.sort()

      case NIF.rtk_prepare_ionosphere_free_arc(
             dual_frequency_arc_epoch_terms(normalized_epochs, apply_troposphere?),
             wide_lane_terms,
             ionosphere_free_arc_config_term(config)
           ) do
        {:ok, solution} ->
          {if_epochs, wavelengths, offsets, references} =
            decode_ionosphere_free_arc_solution(solution, normalized_epochs)

          {:ok,
           %IonosphereFreeArcSolution{
             references: references,
             epochs: if_epochs,
             wavelengths_m: wavelengths,
             offsets_m: offsets
           }}

        {:error, reason} ->
          {:error, reason}
      end
    end
  rescue
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, :rtk_prepare_ionosphere_free_arc)
  end

  def prepare_ionosphere_free_rtk_arc(_epochs, _wide_lane_cycles, _config), do: {:error, :invalid_epochs}

  @doc """
  Build a single-frequency RTK arc from parsed RINEX observation handles.

  `source` is any ephemeris source, see `t:Sidereon.GNSS.EphemerisSource.t/0`.

  The returned `%RinexArc{}` retains the core-generated intermediate arc, including
  engine epoch/observation order, ambiguity wavelengths and offsets, and skipped
  epoch accounting. Options may be supplied directly or under `:arc_options` and
  accept `:signal_pairs`, `:max_epochs`, `:min_common_satellites`, and
  `:include_prediction_time`.
  """
  @spec build_rinex_rtk_arc(
          EphemerisSource.t(),
          RinexObservations.t(),
          RinexObservations.t(),
          keyword() | map()
        ) :: {:ok, RinexArc.t()} | {:error, term()}
  @option_keys {@build_rinex_rtk_arc_keys, other: true}
  def build_rinex_rtk_arc(source, base_obs, rover_obs, opts \\ [])

  def build_rinex_rtk_arc(
        source,
        %RinexObservations{handle: base_handle},
        %RinexObservations{handle: rover_handle},
        opts
      ) do
    with {:ok, source} <- EphemerisSource.to_nif_term(source),
         {:ok, opts} <- rinex_opts_map(opts),
         {:ok, options_term} <- rinex_builder_options(opts, :single) do
      case NifCallback.call(NIF.rtk_build_rinex_rtk_arc(source, base_handle, rover_handle, options_term)) do
        {:ok, handle} -> {:ok, RinexArc.from_handle(handle)}
        {:error, reason} -> {:error, reason}
      end
    end
  rescue
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, :rtk_build_rinex_rtk_arc)
  end

  def build_rinex_rtk_arc(_source, _base_obs, _rover_obs, _opts), do: {:error, :invalid_input}

  @doc """
  Build a dual-frequency RTK arc from parsed RINEX observation handles.

  `source` is any ephemeris source, see `t:Sidereon.GNSS.EphemerisSource.t/0`.

  The returned `%DualFrequencyRinexArc{}` retains the core-generated ordered
  epochs and paired observations, carrier frequencies, positions, prediction
  metadata, and skipped epoch accounting. Options mirror `build_rinex_rtk_arc/4`
  and use dual-frequency signal-pair terms.
  """
  @spec build_dual_frequency_rinex_rtk_arc(
          EphemerisSource.t(),
          RinexObservations.t(),
          RinexObservations.t(),
          keyword() | map()
        ) :: {:ok, DualFrequencyRinexArc.t()} | {:error, term()}
  @option_keys {@build_rinex_rtk_arc_keys, other: true}
  def build_dual_frequency_rinex_rtk_arc(source, base_obs, rover_obs, opts \\ [])

  def build_dual_frequency_rinex_rtk_arc(
        source,
        %RinexObservations{handle: base_handle},
        %RinexObservations{handle: rover_handle},
        opts
      ) do
    with {:ok, source} <- EphemerisSource.to_nif_term(source),
         {:ok, opts} <- rinex_opts_map(opts),
         {:ok, options_term} <- rinex_builder_options(opts, :dual) do
      case NifCallback.call(
             NIF.rtk_build_dual_frequency_rinex_rtk_arc(
               source,
               base_handle,
               rover_handle,
               options_term
             )
           ) do
        {:ok, handle} -> {:ok, DualFrequencyRinexArc.from_handle(handle)}
        {:error, reason} -> {:error, reason}
      end
    end
  rescue
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, :rtk_build_dual_frequency_rinex_rtk_arc)
  end

  def build_dual_frequency_rinex_rtk_arc(_source, _base_obs, _rover_obs, _opts), do: {:error, :invalid_input}

  @doc """
  Solve a static RTK baseline directly from parsed RINEX OBS handles.

  `source` is any ephemeris source, see `t:Sidereon.GNSS.EphemerisSource.t/0`.

  `base_m` is the base antenna reference point in ECEF metres. Options include
  `:model`, `:reference`, `:max_epochs`, `:arc_options`, `:preprocessing` (as
  `ArcPreprocessing`), `:min_ambiguity_epochs` (as in `ArcConfig`),
  `:float_options`, `:fixed_options`, `:residual_options`, `:float_only_systems`,
  `:initial_baseline_m`, and `:receiver_antenna_corrections`. The priors and the
  settings of the sequential update do not apply to a static solve and return
  `{:error, {:unsupported_option, key}}`.

  The result map carries `:skipped_epoch_count`, `:epoch_count` and
  `:unresolved_carriers`, the `Sidereon.GNSS.RTK.RinexUnresolvedCarrier`
  entries for satellite measurements the arc builder left out because no
  configured phase observable had a carrier frequency.
  """
  @spec solve_static_rinex_rtk_baseline(
          EphemerisSource.t(),
          RinexObservations.t(),
          RinexObservations.t(),
          ecef_input(),
          keyword() | map()
        ) :: {:ok, map()} | {:error, term()}
  @option_keys {[
                  :arc_options,
                  :reference,
                  :reference_satellite_id,
                  :model,
                  :max_epochs,
                  :preprocessing,
                  :min_ambiguity_epochs,
                  :float_options,
                  :fixed_options,
                  :residual_options,
                  :float_only_systems,
                  :initial_baseline_m,
                  :receiver_antenna_corrections,
                  :baseline_prior_sigma_m,
                  :ambiguity_prior_sigma_m,
                  :update_options,
                  :update_opts
                ], other: true}
  def solve_static_rinex_rtk_baseline(source, base_obs, rover_obs, base_m, opts \\ [])

  def solve_static_rinex_rtk_baseline(
        source,
        %RinexObservations{handle: base_handle},
        %RinexObservations{handle: rover_handle},
        base_m,
        opts
      ) do
    with {:ok, source} <- EphemerisSource.to_nif_term(source),
         {:ok, opts} <- rinex_opts_map(opts),
         {:ok, base} <- Types.normalize_ecef(base_m, :invalid_base_position),
         {:ok, config} <- rinex_static_config_term(base, opts) do
      case NifCallback.call(NIF.rtk_solve_static_rinex_baseline(source, base_handle, rover_handle, config.term)) do
        {:ok, {solution_term, skipped_epoch_count, epoch_count, unresolved_carriers}} ->
          counts = {skipped_epoch_count, epoch_count, unresolved_carriers}
          decode_rinex_static_solution(solution_term, base, config, counts)

        {:error, reason} ->
          {:error, reason}
      end
    end
  rescue
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, :rtk_solve_static_rinex_baseline)
  end

  def solve_static_rinex_rtk_baseline(_source, _base_obs, _rover_obs, _base_m, _opts), do: {:error, :invalid_input}

  @code_policy_keys [
    :max_pdop,
    :max_gdop,
    :min_plausible_radius_m,
    :max_plausible_radius_m,
    :max_converged_residual_rms_m,
    :coarse_search
  ]
  @carrier_option_keys [
    :arc_options,
    :reference,
    :reference_satellite_id,
    :model,
    :max_epochs,
    :preprocessing,
    :min_ambiguity_epochs,
    :float_options,
    :fixed_options,
    :residual_options,
    :float_only_systems,
    :initial_baseline_m,
    :receiver_antenna_corrections,
    :baseline_prior_sigma_m,
    :ambiguity_prior_sigma_m,
    :update_options,
    :update_opts
  ]

  @doc """
  Solve a static reference-station coordinate from paired RINEX OBS handles.

  `source` is any ephemeris source, see `t:Sidereon.GNSS.EphemerisSource.t/0`.

  `reference_position_m` is the known reference receiver ECEF position in
  metres. Options mirror `solve_static_rinex_rtk_baseline/5` for the carrier
  path and also accept `:enable_code_dgnss`, `:enable_carrier_rtk`, and
  `:with_geodetic`. With `enable_carrier_rtk: false` an option of the carrier
  path returns `{:error, {:invalid_option, key}}`.

  The code solution takes the limits `:max_pdop`, `:max_gdop`, `:min_plausible_radius_m`,
  `:max_plausible_radius_m` and `:max_converged_residual_rms_m` and the `:coarse_search` of
  `Sidereon.GNSS.Positioning.solve/4`. With `enable_code_dgnss: false` they return
  `{:error, {:invalid_option, key}}` too.
  """
  @spec solve_static_reference_station_rinex(
          EphemerisSource.t(),
          RinexObservations.t(),
          RinexObservations.t(),
          ecef_input(),
          keyword() | map()
        ) :: {:ok, StaticReferenceStationSolution.t()} | {:error, term()}
  @option_keys {[:enable_code_dgnss, :enable_carrier_rtk, :with_geodetic] ++
                  @carrier_option_keys ++ @code_policy_keys, other: true}
  def solve_static_reference_station_rinex(source, reference_obs, rover_obs, reference_position_m, opts \\ [])

  def solve_static_reference_station_rinex(
        source,
        %RinexObservations{handle: reference_handle},
        %RinexObservations{handle: rover_handle},
        reference_position_m,
        opts
      ) do
    with {:ok, term} <- EphemerisSource.to_nif_term(source),
         {:ok, opts} <- rinex_opts_map(opts),
         {:ok, reference_position} <- Types.normalize_ecef(reference_position_m, :invalid_reference_position),
         {:ok, config} <- static_reference_station_config_term(reference_position, opts),
         {:ok, limits, seeds} <- code_policy(opts, config.enable_code_dgnss) do
      case NifCallback.call(
             NIF.rtk_solve_static_reference_station_rinex(
               term,
               reference_handle,
               rover_handle,
               config,
               limits,
               seeds
             )
           ) do
        {:ok, solution_term} -> {:ok, decode_static_reference_station_solution(solution_term)}
        {:error, reason} -> {:error, decode_static_reference_station_error(reason)}
      end
    end
  rescue
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, :rtk_solve_static_reference_station_rinex)
  end

  def solve_static_reference_station_rinex(_source, _reference_obs, _rover_obs, _reference_position_m, _opts),
    do: {:error, :invalid_input}

  @doc """
  Solve a static dual-frequency wide-lane fixed RTK baseline from RINEX OBS.

  `source` is any ephemeris source, see `t:Sidereon.GNSS.EphemerisSource.t/0`.

  The result contains the decoded static float and fixed solutions plus
  `:wide_lane` metadata for the wide-lane integers used before the final
  narrow-lane solve, and `:unresolved_carriers` as for
  `solve_static_rinex_rtk_baseline/5`.

  The options are those of `solve_static_rinex_rtk_baseline/5` without
  `:preprocessing`, and:

    * `:wide_lane_options` - the settings of `WideLaneOptions`
    * `:cycle_slip` - the settings of `DualCycleSlipConfig`, or `false` to look for no
      slips on the two carriers. `[policy: :drop_satellite]` leaves out a satellite
      with a slip
    * `:apply_troposphere` - default `true`
  """
  @spec solve_wide_lane_fixed_rinex_rtk_baseline(
          EphemerisSource.t(),
          RinexObservations.t(),
          RinexObservations.t(),
          ecef_input(),
          keyword() | map()
        ) :: {:ok, map()} | {:error, term()}
  @option_keys {[
                  :arc_options,
                  :reference,
                  :reference_satellite_id,
                  :model,
                  :max_epochs,
                  :float_options,
                  :fixed_options,
                  :residual_options,
                  :float_only_systems,
                  :initial_baseline_m,
                  :receiver_antenna_corrections,
                  :baseline_prior_sigma_m,
                  :ambiguity_prior_sigma_m,
                  :update_options,
                  :update_opts,
                  :apply_troposphere,
                  :wide_lane_options,
                  :cycle_slip,
                  :min_ambiguity_epochs
                ], other: true}
  def solve_wide_lane_fixed_rinex_rtk_baseline(source, base_obs, rover_obs, base_m, opts \\ [])

  def solve_wide_lane_fixed_rinex_rtk_baseline(
        source,
        %RinexObservations{handle: base_handle},
        %RinexObservations{handle: rover_handle},
        base_m,
        opts
      ) do
    with {:ok, source} <- EphemerisSource.to_nif_term(source),
         {:ok, opts} <- rinex_opts_map(opts),
         {:ok, base} <- Types.normalize_ecef(base_m, :invalid_base_position),
         {:ok, config} <- rinex_wide_lane_fixed_config_term(base, opts) do
      case NifCallback.call(
             NIF.rtk_solve_wide_lane_fixed_rinex_baseline(source, base_handle, rover_handle, config.term)
           ) do
        {:ok, {solution_term, metadata_term, skipped_epoch_count, epoch_count, unresolved_carriers}} ->
          counts = {skipped_epoch_count, epoch_count, unresolved_carriers}

          with {:ok, solution} <- decode_rinex_static_solution(solution_term, base, config, counts) do
            {:ok, Map.put(solution, :wide_lane, decode_wide_lane_fixed_metadata(metadata_term))}
          end

        {:error, reason} ->
          {:error, reason}
      end
    end
  rescue
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, :rtk_solve_wide_lane_fixed_rinex_baseline)
  end

  def solve_wide_lane_fixed_rinex_rtk_baseline(_source, _base_obs, _rover_obs, _base_m, _opts),
    do: {:error, :invalid_input}

  defp wide_lane_static_arc_config_term(%StaticArcConfig{} = config) do
    arc =
      config.arc
      |> config_map()
      |> Map.put_new(:wavelengths_m, %{})
      |> Map.put_new(:offsets_m, %{})
      |> Map.put(:float_only_systems, config.float_only_systems)

    arc
    |> Map.put(:float_opts, config.float_options)
    |> Map.put(:fixed_opts, config.fixed_options)
    |> Map.put(:residual_opts, config.residual_options)
    |> static_arc_config_term()
  end

  defp wide_lane_static_arc_config_term(config) when is_map(config) do
    config
    |> config_map()
    |> Map.put_new(:wavelengths_m, %{})
    |> Map.put_new(:offsets_m, %{})
    |> Map.put_new(:float_only_systems, [])
    |> static_arc_config_term()
  end

  defp static_arc_config_term(%StaticArcConfig{} = config) do
    arc = config.arc |> config_map() |> Map.put(:float_only_systems, config.float_only_systems)

    arc
    |> Map.put(:float_opts, config.float_options)
    |> Map.put(:fixed_opts, config.fixed_options)
    |> Map.put(:residual_opts, config.residual_options)
    |> static_arc_config_term()
  end

  defp static_arc_config_term(config) do
    config = config_map(config)
    solve_opts = OptionKeys.required!(config, :float_opts)
    fixed_opts = OptionKeys.required!(config, :fixed_opts)
    residual_opts = OptionKeys.required!(config, :residual_opts)

    %{
      base_m: arc_vec3(OptionKeys.required!(config, :base_m)),
      reference: arc_reference_term(Map.get(config, :reference, :auto)),
      model: arc_model_term(OptionKeys.required!(config, :model)),
      initial_baseline_m: arc_vec3(Map.get(config, :initial_baseline_m, {0.0, 0.0, 0.0})),
      wavelengths_m: static_arc_scale_term(OptionKeys.required!(config, :wavelengths_m), :wavelengths_m),
      offsets_m: static_arc_scale_term(OptionKeys.required!(config, :offsets_m), :offsets_m),
      float_opts:
        {arc_vec3(Map.get(config, :initial_baseline_m, {0.0, 0.0, 0.0})), float_position_tolerance(solve_opts),
         float_ambiguity_tolerance(solve_opts),
         CoreDefaults.option(config_map(solve_opts), :max_iterations, :rtk_float, :max_iterations)},
      fixed_opts:
        {fixed_position_tolerance(fixed_opts, solve_opts), fixed_ambiguity_tolerance(fixed_opts, solve_opts),
         fixed_max_iterations(fixed_opts, solve_opts),
         CoreDefaults.option(config_map(fixed_opts), :ratio_threshold, :rtk_fixed, :ratio_threshold),
         fixed_partial_ambiguity_resolution?(fixed_opts),
         CoreDefaults.option(config_map(fixed_opts), :partial_min_ambiguities, :rtk_fixed, :partial_min_ambiguities),
         OptionKeys.required!(config, :float_only_systems)},
      residual_opts: {option_value(residual_opts, :threshold_sigma), option_value(residual_opts, :max_exclusions)},
      preprocessing: arc_preprocessing_term(Map.get(config, :preprocessing, %{}), config),
      receiver_antenna_corrections:
        rust_receiver_antenna_corrections_term(Map.get(config, :receiver_antenna_corrections))
    }
  end

  defp decode_static_arc_solution(
         {references, ambiguity_ids, ambiguity_satellite_terms, float_term, fixed_term, dropped_sats, split_terms,
          elevation_masked_sats, elevation_mask_converged, geometry_quality}
       ) do
    %StaticArcSolution{
      references: Map.new(references),
      ambiguity_ids: ambiguity_ids,
      ambiguity_satellites: Map.new(ambiguity_satellite_terms),
      float_term: float_term,
      fixed_term: fixed_term,
      dropped_sats: dropped_sats,
      split_cycle_slip_arcs: Enum.map(split_terms, &decode_arc_split_cycle_slip_arc/1),
      elevation_masked_sats: elevation_masked_sats,
      elevation_mask_converged: elevation_mask_converged,
      geometry_quality: GeometryQuality.from_nif(geometry_quality)
    }
  end

  defp static_arc_scale_term({mode, scalar, pairs}, _field) when is_binary(mode) and is_list(pairs) do
    {mode, scalar / 1.0, pairs}
  end

  defp static_arc_scale_term(values, _field) when is_map(values) do
    {"map", 0.0, arc_float_pairs(values)}
  end

  defp rinex_opts_map(opts) when is_map(opts), do: {:ok, opts}

  defp rinex_opts_map(opts) when is_list(opts) do
    if Keyword.keyword?(opts),
      do: {:ok, Map.new(opts)},
      else: {:error, {:invalid_option, :opts}}
  end

  defp rinex_opts_map(_opts), do: {:error, {:invalid_option, :opts}}

  defp rinex_builder_options(opts, kind) when kind in [:single, :dual] do
    with {:ok, arc_options} <- rinex_builder_arc_options(opts),
         :ok <- validate_rinex_builder_option_values(opts, arc_options),
         :ok <- validate_nonempty_rinex_signal_pairs(arc_options),
         {:ok, signal_pairs} <- rinex_signal_pair_terms(Map.get(arc_options, :signal_pairs, []), kind) do
      {:ok,
       %{
         signal_pairs: signal_pairs,
         max_epochs: Map.get(arc_options, :max_epochs),
         min_common_satellites:
           CoreDefaults.option(arc_options, :min_common_satellites, :rtk_rinex_arc, :min_common_satellites),
         include_prediction_time:
           CoreDefaults.option(arc_options, :include_prediction_time, :rtk_rinex_arc, :include_prediction_time)
       }}
    end
  end

  # The arc settings stated directly and those under `:arc_options` hold together.
  # A setting stated in both places with two values is refused.
  defp rinex_builder_arc_options(opts) do
    with {:ok, arc_options} <- rinex_nested_options(opts, :arc_options) do
      direct = Map.take(opts, @rinex_arc_keys)

      case Enum.find(direct, fn {key, value} -> Map.get(arc_options, key, value) != value end) do
        nil -> {:ok, Map.merge(direct, Map.take(arc_options, @rinex_arc_keys))}
        {key, _value} -> {:error, {:invalid_option, key}}
      end
    end
  end

  defp rinex_static_config_term(base, opts) do
    with {:ok, reference} <- rinex_reference(opts),
         {:ok, arc_options} <- rinex_single_arc_options_term(opts),
         {:ok, _model, model_term, weights} <- rinex_model(opts),
         {:ok, initial_baseline} <- rinex_initial_baseline(opts),
         {:ok, float_options} <- rinex_nested_options(opts, :float_options),
         {:ok, fixed_options} <- rinex_nested_options(opts, :fixed_options),
         {:ok, residual_options} <- rinex_nested_options(opts, :residual_options),
         {:ok, preprocessing} <- rinex_nested_options(opts, :preprocessing),
         {:ok, float_only_systems} <- direct_float_only_systems(Map.get(opts, :float_only_systems, [])),
         {:ok, float_opts} <- direct_float_opts(float_options, initial_baseline),
         {:ok, fixed_opts} <- direct_fixed_opts(fixed_options, float_only_systems),
         {:ok, residual_opts} <- direct_residual_opts(residual_options),
         {:ok, update_opts} <- rinex_update_opts_term(opts, float_options, fixed_options, float_only_systems),
         {:ok, receiver_antenna_corrections} <- direct_receiver_antenna_corrections(opts) do
      {:ok,
       %{
         term: %{
           base_m: arc_vec3(base),
           arc_options: arc_options,
           reference: arc_reference_term(reference),
           model: model_term,
           baseline_prior_sigma_m: Map.get(opts, :baseline_prior_sigma_m, @default_prior_sigma_m) / 1.0,
           ambiguity_prior_sigma_m: Map.get(opts, :ambiguity_prior_sigma_m, @default_prior_sigma_m) / 1.0,
           initial_baseline_m: arc_vec3(initial_baseline),
           update_opts: update_opts,
           preprocessing: arc_preprocessing_term(preprocessing, opts),
           float_opts: float_opts,
           fixed_opts: fixed_opts,
           residual_opts: residual_opts,
           receiver_antenna_corrections: rust_receiver_antenna_corrections_term(receiver_antenna_corrections)
         },
         weights: weights,
         preprocessing: preprocessing
       }}
    end
  end

  defp static_reference_station_config_term(reference_position, opts) do
    with {:ok, enable_code_dgnss} <- boolean_option(Map.get(opts, :enable_code_dgnss, true), :enable_code_dgnss),
         {:ok, enable_carrier_rtk} <- boolean_option(Map.get(opts, :enable_carrier_rtk, true), :enable_carrier_rtk),
         {:ok, with_geodetic} <-
           boolean_option(Map.get(opts, :with_geodetic, CoreDefaults.get(:positioning, :with_geodetic)), :with_geodetic),
         :ok <- if(enable_carrier_rtk, do: :ok, else: carrier_defaults(reference_position, opts)),
         {:ok, carrier_config} <- rinex_static_config_term(reference_position, opts) do
      {:ok,
       %{
         reference_position_m: arc_vec3(reference_position),
         enable_code_dgnss: enable_code_dgnss,
         enable_carrier_rtk: enable_carrier_rtk,
         with_geodetic: with_geodetic,
         carrier: carrier_config.term
       }}
    end
  end

  # The limits and the start search of the code solution, which are its options alone.
  defp code_policy(opts, code?) do
    policy = opts |> Map.take(@code_policy_keys) |> Map.to_list()

    with :ok <- if(code?, do: :ok, else: OptionKeys.idle(policy, Inputs.with_defaults(@code_policy_keys))),
         do: Inputs.solve_policy(policy)
  end

  # Without the carrier path its options state nothing but their defaults: each
  # of them alone gives the configuration that none of them gives.
  defp carrier_defaults(reference_position, opts) do
    with {:ok, defaults} <- rinex_static_config_term(reference_position, %{}) do
      Enum.find_value(@carrier_option_keys, :ok, fn key ->
        case rinex_static_config_term(reference_position, Map.take(opts, [key])) do
          {:ok, ^defaults} -> nil
          {:ok, _stated} -> {:error, {:invalid_option, key}}
          {:error, _reason} = error -> error
        end
      end)
    end
  end

  defp rinex_wide_lane_fixed_config_term(base, opts) do
    with {:ok, wide_lane} <- rinex_nested_options(opts, :wide_lane_options),
         {:ok, cycle_slip} <- rinex_cycle_slip(opts),
         {:ok, apply_troposphere} <-
           boolean_option(apply_troposphere(opts), :apply_troposphere),
         {:ok, reference} <- rinex_reference(opts),
         {:ok, arc_options} <- rinex_dual_arc_options_term(opts),
         {:ok, _model, model_term, weights} <- rinex_model(opts),
         {:ok, initial_baseline} <- rinex_initial_baseline(opts),
         {:ok, float_options} <- rinex_nested_options(opts, :float_options),
         {:ok, fixed_options} <- rinex_nested_options(opts, :fixed_options),
         {:ok, residual_options} <- rinex_nested_options(opts, :residual_options),
         {:ok, float_only_systems} <- direct_float_only_systems(Map.get(opts, :float_only_systems, [])),
         {:ok, float_opts} <- direct_float_opts(float_options, initial_baseline),
         {:ok, fixed_opts} <- direct_fixed_opts(fixed_options, float_only_systems),
         {:ok, residual_opts} <- direct_residual_opts(residual_options),
         {:ok, update_opts} <- rinex_update_opts_term(opts, float_options, fixed_options, float_only_systems),
         {:ok, receiver_antenna_corrections} <- direct_receiver_antenna_corrections(opts) do
      {:ok,
       %{
         term: %{
           base_m: arc_vec3(base),
           arc_options: arc_options,
           reference: arc_reference_term(reference),
           model: model_term,
           baseline_prior_sigma_m: Map.get(opts, :baseline_prior_sigma_m, @default_prior_sigma_m) / 1.0,
           ambiguity_prior_sigma_m: Map.get(opts, :ambiguity_prior_sigma_m, @default_prior_sigma_m) / 1.0,
           initial_baseline_m: arc_vec3(initial_baseline),
           update_opts: update_opts,
           float_opts: float_opts,
           fixed_opts: fixed_opts,
           residual_opts: residual_opts,
           receiver_antenna_corrections: rust_receiver_antenna_corrections_term(receiver_antenna_corrections),
           apply_troposphere: apply_troposphere,
           wide_lane: wide_lane_options_term(wide_lane),
           cycle_slip: dual_cycle_slip_config_term(cycle_slip),
           min_ambiguity_epochs: CoreDefaults.option(opts, :min_ambiguity_epochs, :rtk, :min_ambiguity_epochs)
         },
         weights: weights,
         preprocessing: %{}
       }}
    end
  end

  defp rinex_cycle_slip(opts) do
    case Map.get(opts, :cycle_slip) do
      off when off in [nil, false] -> {:ok, off}
      _stated -> rinex_nested_options(opts, :cycle_slip)
    end
  end

  defp rinex_model(opts) do
    model = Map.get(opts, :model, default_rinex_model())

    with {:ok, model} <- OptionKeys.nested(model, @model_keys),
         {:ok, model_term} <- direct_model(%{model: model}),
         {:ok, weights} <- direct_weights(%{model: model}) do
      {:ok, model, model_term, weights}
    end
  end

  defp default_rinex_model do
    %{
      code_sigma_m: CoreDefaults.get(:rtk, :code_sigma_m),
      phase_sigma_m: CoreDefaults.get(:rtk, :phase_sigma_m),
      stochastic_model: :simple,
      elevation_weighting?: false,
      sagnac?: CoreDefaults.get(:rtk, :sagnac)
    }
  end

  defp rinex_reference(opts) do
    with :ok <- one_of(opts, :reference, :reference_satellite_id), do: rinex_reference_term(opts)
  end

  # Two names of one setting may not state different values.
  defp one_of(opts, name, other), do: OptionKeys.idle(opts, if(opts[name] == nil, do: [], else: [{other, opts[name]}]))

  defp rinex_reference_term(opts) do
    case Map.get(opts, :reference, Map.get(opts, :reference_satellite_id, :auto)) do
      :auto -> {:ok, :auto}
      sat when is_binary(sat) -> {:ok, {:satellite, sat}}
      {:satellite, sat} when is_binary(sat) -> {:ok, {:satellite, sat}}
      {:per_system, refs} when is_map(refs) -> {:ok, {:per_system, refs}}
      refs when is_map(refs) -> {:ok, {:per_system, refs}}
      _other -> {:error, {:invalid_option, :reference}}
    end
  end

  defp rinex_initial_baseline(opts) do
    opts
    |> Map.get(:initial_baseline_m, {0.0, 0.0, 0.0})
    |> Types.normalize_ecef(:invalid_initial_baseline)
  end

  defp rinex_nested_options(opts, key), do: nested_options(Map.get(opts, key, %{}), key)

  defp nested_options(value, key) when is_map(value) or is_list(value) do
    case OptionKeys.nested(value, Map.fetch!(@rinex_nested_keys, key)) do
      {:ok, stated} -> {:ok, Map.new(config_map(stated))}
      {:error, {:invalid_option, :opts}} -> {:error, {:invalid_option, key}}
      {:error, _reason} = error -> error
    end
  end

  defp nested_options(_value, key), do: {:error, {:invalid_option, key}}

  defp rinex_single_arc_options_term(opts) do
    with {:ok, arc_options} <- rinex_builder_arc_options(opts),
         :ok <- validate_rinex_builder_option_values(opts, arc_options),
         :ok <- validate_nonempty_rinex_signal_pairs(arc_options),
         {:ok, signal_pairs} <- rinex_signal_pair_terms(Map.get(arc_options, :signal_pairs, []), :single) do
      {:ok,
       %{
         signal_pairs: signal_pairs,
         max_epochs: Map.get(arc_options, :max_epochs),
         min_common_satellites:
           CoreDefaults.option(arc_options, :min_common_satellites, :rtk_rinex_arc, :min_common_satellites),
         include_prediction_time:
           CoreDefaults.option(arc_options, :include_prediction_time, :rtk_rinex_arc, :include_prediction_time)
       }}
    end
  end

  defp rinex_dual_arc_options_term(opts) do
    with {:ok, arc_options} <- rinex_builder_arc_options(opts),
         :ok <- validate_rinex_builder_option_values(opts, arc_options),
         :ok <- validate_nonempty_rinex_signal_pairs(arc_options),
         {:ok, signal_pairs} <- rinex_signal_pair_terms(Map.get(arc_options, :signal_pairs, []), :dual) do
      {:ok,
       %{
         signal_pairs: signal_pairs,
         max_epochs: Map.get(arc_options, :max_epochs),
         min_common_satellites:
           CoreDefaults.option(arc_options, :min_common_satellites, :rtk_rinex_arc, :min_common_satellites),
         include_prediction_time:
           CoreDefaults.option(arc_options, :include_prediction_time, :rtk_rinex_arc, :include_prediction_time)
       }}
    end
  end

  defp validate_nonempty_rinex_signal_pairs(options) do
    case Map.fetch(options, :signal_pairs) do
      {:ok, []} -> {:error, :no_signal_pairs}
      _other -> :ok
    end
  end

  defp rinex_signal_pair_terms(pairs, kind) when is_list(pairs) do
    pairs
    |> Enum.reduce_while({:ok, []}, fn pair, {:ok, acc} ->
      case rinex_signal_pair_term(pair, kind) do
        {:ok, term} -> {:cont, {:ok, [term | acc]}}
        {:error, _reason} = error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, terms} -> {:ok, Enum.reverse(terms)}
      {:error, _reason} = error -> error
    end
  end

  defp rinex_signal_pair_terms(_pairs, _kind), do: {:error, {:invalid_option, :signal_pairs}}

  defp validate_rinex_builder_option_values(opts, arc_options) do
    with :ok <- validate_rinex_builder_option_values(opts) do
      validate_rinex_builder_option_values(arc_options)
    end
  end

  defp validate_rinex_builder_option_values(options) do
    Enum.reduce_while([:max_epochs, :min_common_satellites, :include_prediction_time], :ok, fn key, :ok ->
      case Map.fetch(options, key) do
        :error ->
          {:cont, :ok}

        {:ok, value} ->
          case validate_rinex_builder_option_value(key, value) do
            :ok -> {:cont, :ok}
            {:error, _reason} = error -> {:halt, error}
          end
      end
    end)
  end

  defp validate_rinex_builder_option_value(:max_epochs, nil), do: :ok

  defp validate_rinex_builder_option_value(:max_epochs, value)
       when is_integer(value) and value >= 0 and value <= @max_native_usize, do: :ok

  defp validate_rinex_builder_option_value(:min_common_satellites, value)
       when is_integer(value) and value > 0 and value <= @max_native_usize, do: :ok

  defp validate_rinex_builder_option_value(:include_prediction_time, value) when is_boolean(value), do: :ok

  defp validate_rinex_builder_option_value(key, _value), do: {:error, {:invalid_option, key}}

  defp rinex_signal_pair_term(%{system: system, code_observable: code, phase_observable: phase}, :single)
       when is_binary(code) and is_binary(phase) do
    with {:ok, system} <- rinex_system_term(system) do
      {:ok, %{system: system, code_observable: code, phase_observable: phase}}
    end
  end

  defp rinex_signal_pair_term({system, code, phase}, :single) when is_binary(code) and is_binary(phase) do
    with {:ok, system} <- rinex_system_term(system) do
      {:ok, %{system: system, code_observable: code, phase_observable: phase}}
    end
  end

  defp rinex_signal_pair_term(
         %{
           system: system,
           code1_observable: code1,
           phase1_observable: phase1,
           code2_observable: code2,
           phase2_observable: phase2
         },
         :dual
       )
       when is_binary(code1) and is_binary(phase1) and is_binary(code2) and is_binary(phase2) do
    with {:ok, system} <- rinex_system_term(system) do
      {:ok,
       %{
         system: system,
         code1_observable: code1,
         phase1_observable: phase1,
         code2_observable: code2,
         phase2_observable: phase2
       }}
    end
  end

  defp rinex_signal_pair_term({system, code1, phase1, code2, phase2}, :dual)
       when is_binary(code1) and is_binary(phase1) and is_binary(code2) and is_binary(phase2) do
    with {:ok, system} <- rinex_system_term(system) do
      {:ok,
       %{
         system: system,
         code1_observable: code1,
         phase1_observable: phase1,
         code2_observable: code2,
         phase2_observable: phase2
       }}
    end
  end

  defp rinex_signal_pair_term(_pair, _kind), do: {:error, {:invalid_option, :signal_pairs}}

  defp rinex_system_term(system) when is_binary(system), do: {:ok, system}
  defp rinex_system_term(system) when is_atom(system), do: {:ok, Atom.to_string(system)}
  defp rinex_system_term(_system), do: {:error, {:invalid_option, :signal_pairs}}

  defp rinex_update_opts_term(opts, float_options, fixed_options, float_only_systems) do
    with {:ok, update_options} <- rinex_update_options_map(opts),
         :ok <- sequential_settings(Map.put(opts, :update_opts, update_options), float_only_systems) do
      position_tol_m =
        CoreDefaults.option(float_options, [:position_tol_m, :position_tolerance_m], :rtk_float, :position_tolerance_m)

      ambiguity_tol_m =
        CoreDefaults.option(
          float_options,
          [:ambiguity_tol_m, :ambiguity_tolerance_m],
          :rtk_float,
          :ambiguity_tolerance_m
        )

      update_options =
        %{
          hold_sigma_m: CoreDefaults.get(:rtk_update, :hold_sigma_m),
          position_tol_m: position_tol_m,
          ambiguity_tol_m: ambiguity_tol_m,
          max_iterations: CoreDefaults.option(float_options, :max_iterations, :rtk_float, :max_iterations),
          process_noise_baseline_sigma_m: CoreDefaults.get(:rtk_update, :process_noise_baseline_sigma_m),
          ratio_threshold: CoreDefaults.option(fixed_options, :ratio_threshold, :rtk_fixed, :ratio_threshold),
          dynamics_model: :constant_position,
          float_only_systems: float_only_systems,
          report_residuals?: false
        }
        |> Map.merge(update_options)
        |> Map.put(:float_only_systems, float_only_systems)

      {:ok, arc_update_opts_term(update_options)}
    end
  end

  # A static solve has no state from epoch to epoch, so the priors and the settings
  # of the sequential update do not apply to it. Their defaults change nothing.
  defp sequential_settings(config, float_only_systems) do
    config = config_map(config)
    update = config |> Map.get(:update_opts, %{}) |> config_map()

    agreed = [
      dynamics_model: :constant_position,
      dynamics: :constant_position,
      report_residuals?: false,
      report_residuals: false
    ]

    priors = [baseline_prior_sigma_m: @default_prior_sigma_m, ambiguity_prior_sigma_m: @default_prior_sigma_m]
    settings = agreed ++ [:ar_arming_sigma_m | CoreDefaults.settings(:rtk_update)]

    with :ok <- OptionKeys.idle(config, priors, :unsupported_option),
         :ok <- OptionKeys.idle(update, settings, :unsupported_option) do
      if Map.get(update, :float_only_systems) in [nil, [], float_only_systems],
        do: :ok,
        else: {:error, {:unsupported_option, :float_only_systems}}
    end
  end

  defp static_settings(%StaticArcConfig{} = config), do: sequential_settings(config.arc, config.float_only_systems)
  defp static_settings(config), do: sequential_settings(config, Map.get(config, :float_only_systems, []))

  defp rinex_update_options_map(opts) do
    with :ok <- one_of(opts, :update_options, :update_opts),
         do: nested_options(Map.get(opts, :update_options, Map.get(opts, :update_opts, %{})), :update_options)
  end

  defp decode_static_reference_station_solution(
         {mode, fix_status, position, geodetic, covariance, baseline_vector, baseline_m, code_solution,
          carrier_solution, mode_reports, diagnostics, ut1_degraded}
       ) do
    %StaticReferenceStationSolution{
      mode: mode,
      fix_status: fix_status,
      position_m: ecef_map(position),
      geodetic: decode_static_reference_geodetic(geodetic),
      covariance: decode_static_reference_covariance(covariance),
      baseline_vector_m: ecef_map(baseline_vector),
      baseline_m: baseline_m,
      code_solution: decode_static_reference_code_solution(code_solution),
      carrier_solution: decode_static_reference_carrier_solution(carrier_solution),
      mode_reports: Enum.map(mode_reports, &decode_static_reference_mode_report/1),
      diagnostics: Enum.map(diagnostics, &decode_static_reference_diagnostic/1),
      ut1_degraded: ut1_degraded
    }
  end

  defp decode_static_reference_code_solution(nil), do: nil

  defp decode_static_reference_code_solution(
         {position, geodetic, covariance, baseline_vector, baseline_m, diagnostics, ut1_degraded}
       ) do
    %StaticReferenceCodeSolution{
      position_m: ecef_map(position),
      geodetic: decode_static_reference_geodetic(geodetic),
      covariance: decode_static_reference_covariance(covariance),
      baseline_vector_m: ecef_map(baseline_vector),
      baseline_m: baseline_m,
      diagnostics: Enum.map(diagnostics, &decode_static_reference_diagnostic/1),
      ut1_degraded: ut1_degraded
    }
  end

  defp decode_static_reference_carrier_solution(nil), do: nil

  defp decode_static_reference_carrier_solution(
         {position, geodetic, covariance, baseline_vector, baseline_m, integer_status, integer_ratio, diagnostics,
          ut1_degraded}
       ) do
    %StaticReferenceCarrierSolution{
      position_m: ecef_map(position),
      geodetic: decode_static_reference_geodetic(geodetic),
      covariance: decode_static_reference_covariance(covariance),
      baseline_vector_m: ecef_map(baseline_vector),
      baseline_m: baseline_m,
      integer_status: decode_fixed_integer_status(integer_status),
      integer_ratio: integer_ratio,
      diagnostics: Enum.map(diagnostics, &decode_static_reference_diagnostic/1),
      ut1_degraded: ut1_degraded
    }
  end

  defp decode_static_reference_covariance({position_ecef_m2, position_enu_m2}) do
    %StaticReferenceStationCovariance{
      position_ecef_m2: position_ecef_m2,
      position_enu_m2: position_enu_m2
    }
  end

  defp decode_static_reference_geodetic(nil), do: nil

  defp decode_static_reference_geodetic({lat_rad, lon_rad, height_m}) do
    %{lat_rad: lat_rad, lon_rad: lon_rad, height_m: height_m}
  end

  defp decode_static_reference_diagnostic(
         {mode, epoch_index, used_satellites, rejected_satellite_count, code_residual_rms_m, phase_residual_rms_m,
          residual_rms_m}
       ) do
    %StaticReferenceEpochDiagnostic{
      mode: mode,
      epoch_index: epoch_index,
      used_satellites: used_satellites,
      rejected_satellite_count: rejected_satellite_count,
      code_residual_rms_m: code_residual_rms_m,
      phase_residual_rms_m: phase_residual_rms_m,
      residual_rms_m: residual_rms_m
    }
  end

  defp decode_static_reference_mode_report({mode, status, used_epochs, skipped_epochs, used_measurements, error}) do
    %StaticReferenceModeReport{
      mode: mode,
      status: status,
      used_epochs: used_epochs,
      skipped_epochs: skipped_epochs,
      used_measurements: used_measurements,
      error: error
    }
  end

  defp decode_static_reference_station_error({:all_modes_failed, mode_reports}) do
    {:all_modes_failed, Enum.map(mode_reports, &decode_static_reference_mode_report/1)}
  end

  defp decode_static_reference_station_error(reason), do: reason

  defp decode_rinex_static_solution(solution_term, base, config, {skipped_epoch_count, epoch_count, unresolved}) do
    static = decode_static_arc_solution(solution_term)
    epochs = rinex_static_epochs(epoch_count)
    prep_meta = rinex_static_prep_meta(static, config)

    with {:ok, float_solution} <-
           decode_rtk_float_solution(
             static.float_term,
             base,
             epochs,
             static.references,
             rinex_physical_sats(static),
             static.ambiguity_ids,
             static.ambiguity_satellites,
             config.weights,
             prep_meta
           ) do
      {_float_term, fixed_term, validation_term, used_ids, used_satellite_terms} = static.fixed_term
      used_satellites = Map.new(used_satellite_terms)
      used_physical_sats = used_satellites |> Map.values() |> Enum.uniq() |> Enum.sort()

      with {:ok, fixed_solution} <-
             decode_rtk_fixed_solution(
               fixed_term,
               base,
               epochs,
               static.references,
               used_physical_sats,
               used_ids,
               used_satellites,
               config.weights,
               float_solution
             ) do
        {:ok,
         %{
           references: static.references,
           ambiguity_ids: static.ambiguity_ids,
           ambiguity_satellites: static.ambiguity_satellites,
           float_solution: float_solution,
           fixed_solution: %{
             fixed_solution
             | metadata: maybe_put_residual_validation(fixed_solution.metadata, validation_term, epochs)
           },
           dropped_sats: static.dropped_sats,
           split_cycle_slip_arcs: static.split_cycle_slip_arcs,
           elevation_masked_sats: static.elevation_masked_sats,
           geometry_quality: static.geometry_quality,
           skipped_epoch_count: skipped_epoch_count,
           epoch_count: epoch_count,
           unresolved_carriers: Enum.map(unresolved, &RTK.RinexUnresolvedCarrier.from_native/1)
         }}
      end
    end
  end

  defp rinex_static_epochs(epoch_count) when epoch_count <= 0, do: []

  defp rinex_static_epochs(epoch_count) do
    for idx <- 0..(epoch_count - 1), do: %{idx: idx, epoch: idx}
  end

  defp rinex_static_prep_meta(static, config) do
    %{
      dropped_sats: static.dropped_sats,
      split_arcs: static.split_cycle_slip_arcs,
      code_smoothing: Map.has_key?(config.preprocessing, :hatch_window_cap),
      code_smoothing_window_cap: Map.get(config.preprocessing, :hatch_window_cap),
      elevation_mask_deg: Map.get(config.preprocessing, :elevation_mask_deg),
      elevation_masked_sats: static.elevation_masked_sats
    }
  end

  defp rinex_physical_sats(static) do
    static.ambiguity_satellites
    |> Map.values()
    |> Kernel.++(Map.values(static.references))
    |> Enum.uniq()
    |> Enum.sort()
  end

  defp decode_wide_lane_fixed_metadata(
         {method, fixed?, wide_lane_cycles, dropped_cycle_slip_sats, split_cycle_slip_arcs}
       ) do
    cycles = Map.new(wide_lane_cycles)

    %WideLaneFixedMetadata{
      integer_method: decode_wide_lane_fixed_integer_method(method),
      fixed?: fixed?,
      cycles: cycles,
      ambiguity_count: map_size(cycles),
      dropped_cycle_slip_sats: dropped_cycle_slip_sats,
      split_cycle_slip_arcs: Enum.map(split_cycle_slip_arcs, &decode_arc_split_cycle_slip_arc/1)
    }
  end

  defp decode_wide_lane_fixed_integer_method("wide_lane_narrow_lane_lambda"), do: :wide_lane_narrow_lane_lambda

  defp decode_wide_lane_fixed_integer_method("wide_lane_narrow_lane_sequential"), do: :wide_lane_narrow_lane_sequential

  defp static_decode_epochs(input_epochs) do
    input_epochs
    |> Enum.with_index()
    |> Enum.map(fn {epoch, idx} -> %{idx: idx, epoch: Map.get(epoch, :epoch, idx)} end)
  end

  defp direct_epochs(%{epochs: epochs}) when is_list(epochs), do: {:ok, epochs}
  defp direct_epochs(_config), do: {:error, {:missing_field, :epochs}}

  defp wide_lane_nested(config), do: nested_config(config, %{@nested_config_keys | options: @wide_lane_options_keys})

  # A setting below an option holds the same rule as the option.
  defp nested_config(config, keys \\ @nested_config_keys)

  defp nested_config(%StaticArcConfig{arc: arc} = config, keys) when is_map(arc) do
    with {:ok, arc} <- OptionKeys.nested(arc, @arc_config_keys),
         {:ok, arc} <- nested_config(arc, keys),
         {:ok, config} <- nested_config(Map.from_struct(%{config | arc: nil}), keys),
         do: {:ok, struct!(StaticArcConfig, %{config | arc: arc})}
  end

  defp nested_config(config, keys) do
    Enum.reduce_while(keys, {:ok, config}, fn {name, known}, {:ok, config} ->
      case config do
        %{^name => value} when is_map(value) or is_list(value) ->
          case OptionKeys.nested(value, known) do
            {:ok, stated} -> {:cont, {:ok, Map.put(config, name, stated)}}
            error -> {:halt, error}
          end

        _ ->
          {:cont, {:ok, config}}
      end
    end)
  end

  defp boolean_option(value, _option) when is_boolean(value), do: {:ok, value}
  defp boolean_option(_value, option), do: {:error, {:invalid_option, option}}

  defp direct_base(config) do
    case Map.fetch(config, :base) do
      {:ok, base} -> Types.normalize_ecef(base, :invalid_base_position)
      :error -> Types.normalize_ecef(Map.get(config, :base_m), :invalid_base_position)
    end
  end

  defp direct_ambiguity_ids(%{ambiguity_ids: ids}) when is_list(ids), do: {:ok, ids}
  defp direct_ambiguity_ids(_config), do: {:error, {:missing_field, :ambiguity_ids}}

  defp direct_initial_baseline(config) do
    config
    |> Map.get(:initial_baseline_m, {0.0, 0.0, 0.0})
    |> Types.normalize_ecef(:invalid_initial_baseline)
  end

  defp direct_model(%{model: model}) when is_map(model) do
    with {:ok, stochastic} <- direct_stochastic(Map.get(model, :stochastic_model, Map.get(model, :stochastic, :simple))),
         {:ok, elevation_weighting?} <-
           direct_boolean(Map.get(model, :elevation_weighting?, Map.get(model, :elevation_weighting, false))),
         {:ok, sagnac?} <- direct_boolean(sagnac?(model)) do
      {:ok,
       {
         OptionKeys.required!(model, :code_sigma_m) / 1.0,
         OptionKeys.required!(model, :phase_sigma_m) / 1.0,
         stochastic,
         elevation_weighting?,
         sagnac?
       }}
    end
  end

  defp direct_model(_config), do: {:error, {:missing_field, :model}}

  defp direct_weights(%{model: model}) when is_map(model) do
    with {:ok, stochastic} <-
           direct_stochastic_atom(Map.get(model, :stochastic_model, Map.get(model, :stochastic, :simple))),
         {:ok, elevation_weighting?} <-
           direct_boolean(Map.get(model, :elevation_weighting?, Map.get(model, :elevation_weighting, false))),
         {:ok, sagnac?} <- direct_boolean(sagnac?(model)) do
      {:ok,
       %{
         code_sigma_m: OptionKeys.required!(model, :code_sigma_m) / 1.0,
         phase_sigma_m: OptionKeys.required!(model, :phase_sigma_m) / 1.0,
         stochastic_model: stochastic,
         elevation_weighting?: elevation_weighting?,
         sagnac?: sagnac?
       }}
    end
  end

  defp direct_stochastic(value) when value in [:simple, :rtklib], do: {:ok, Atom.to_string(value)}
  defp direct_stochastic(value) when value in ["simple", "rtklib"], do: {:ok, value}
  defp direct_stochastic(_value), do: {:error, {:invalid_option, :stochastic_model}}

  defp direct_stochastic_atom(value) when value in [:simple, :rtklib], do: {:ok, value}
  defp direct_stochastic_atom("simple"), do: {:ok, :simple}
  defp direct_stochastic_atom("rtklib"), do: {:ok, :rtklib}
  defp direct_stochastic_atom(_value), do: {:error, {:invalid_option, :stochastic_model}}

  defp direct_boolean(value) when is_boolean(value), do: {:ok, value}
  defp direct_boolean(_value), do: {:error, :invalid_boolean}

  defp direct_float_opts(opts, initial_baseline) when is_map(opts) do
    {:ok,
     {
       initial_baseline,
       CoreDefaults.option(opts, [:position_tol_m, :position_tolerance_m], :rtk_float, :position_tolerance_m) / 1.0,
       CoreDefaults.option(opts, [:ambiguity_tol_m, :ambiguity_tolerance_m], :rtk_float, :ambiguity_tolerance_m) / 1.0,
       CoreDefaults.option(opts, :max_iterations, :rtk_float, :max_iterations)
     }}
  end

  defp direct_float_opts(_opts, _initial_baseline), do: {:error, {:invalid_option, :options}}

  defp direct_fixed_opts(opts, float_only_systems) when is_map(opts) do
    {:ok,
     {
       CoreDefaults.option(opts, [:position_tol_m, :position_tolerance_m], :rtk_fixed, :position_tolerance_m) / 1.0,
       CoreDefaults.option(opts, [:ambiguity_tol_m, :ambiguity_tolerance_m], :rtk_fixed, :ambiguity_tolerance_m) / 1.0,
       CoreDefaults.option(opts, :max_iterations, :rtk_fixed, :max_iterations),
       CoreDefaults.option(opts, :ratio_threshold, :rtk_fixed, :ratio_threshold) / 1.0,
       CoreDefaults.option(
         opts,
         [:partial_ambiguity_resolution?, :partial_ambiguity_resolution],
         :rtk_fixed,
         :partial_ambiguity_resolution
       ),
       CoreDefaults.option(opts, :partial_min_ambiguities, :rtk_fixed, :partial_min_ambiguities),
       float_only_systems
     }}
  end

  defp direct_fixed_opts(_opts, _float_only_systems), do: {:error, {:invalid_option, :fixed_options}}

  defp direct_residual_opts(opts) when is_map(opts) do
    {:ok, {Map.get(opts, :threshold_sigma), Map.get(opts, :max_exclusions)}}
  end

  defp direct_residual_opts(_opts), do: {:error, {:invalid_option, :residual_options}}

  defp direct_float_only_systems(systems) when is_list(systems) do
    if Enum.all?(systems, &system_letter?/1), do: {:ok, systems}, else: {:error, {:invalid_option, :float_only_systems}}
  end

  defp direct_float_only_systems(_systems), do: {:error, {:invalid_option, :float_only_systems}}

  @doc false
  # The antenna corrections of a config as the native solves take them.
  def receiver_antenna_corrections(config) do
    with {:ok, corrections} <- direct_receiver_antenna_corrections(config),
         do: {:ok, rust_receiver_antenna_corrections_term(corrections)}
  end

  defp direct_receiver_antenna_corrections(config) do
    case Map.get(config, :receiver_antenna_corrections) do
      nil -> {:ok, nil}
      candidate -> parse_receiver_antenna_corrections(candidate)
    end
  end

  defp direct_string_map(config, key) do
    case Map.fetch(config, key) do
      {:ok, values} when is_map(values) ->
        if Enum.all?(values, fn {id, value} -> is_binary(id) and is_binary(value) end) do
          {:ok, values}
        else
          {:error, {:invalid_field, key}}
        end

      {:ok, _values} ->
        {:error, {:invalid_field, key}}

      :error ->
        {:error, {:missing_field, key}}
    end
  end

  defp direct_number_map(config, key) do
    case Map.fetch(config, key) do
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

  defp rtk_epoch_term(epoch) do
    {
      Enum.map(Map.fetch!(epoch, :references), &rtk_sat_term/1),
      Enum.map(Map.fetch!(epoch, :nonref), &rtk_sat_term/1),
      arc_vec3_or_nil(Map.get(epoch, :velocity_mps)),
      Map.get(epoch, :dt_s, 0.0) / 1.0
    }
  end

  defp rtk_sat_term(sat) do
    {
      {Map.get(sat, :sat, Map.get(sat, :satellite_id)), Map.get(sat, :sd_ambiguity_id, Map.get(sat, :ambiguity_id))},
      {sat.base_code_m / 1.0, sat.base_phase_m / 1.0, sat.rover_code_m / 1.0, sat.rover_phase_m / 1.0},
      {arc_vec3(sat.base_tx_pos), arc_vec3(sat.rover_tx_pos), arc_vec3(sat.pos)}
    }
  end

  defp direct_references(epochs) do
    epochs
    |> List.first(%{references: []})
    |> Map.get(:references, [])
    |> Map.new(fn sat ->
      {sat |> Map.get(:sat, Map.get(sat, :satellite_id)) |> satellite_system(),
       Map.get(sat, :sat, Map.get(sat, :satellite_id))}
    end)
  end

  defp direct_physical_sats(epochs) do
    epochs
    |> Enum.flat_map(&(Map.get(&1, :references, []) ++ Map.get(&1, :nonref, [])))
    |> Enum.map(&Map.get(&1, :sat, Map.get(&1, :satellite_id)))
    |> Enum.reject(&is_nil/1)
    |> Enum.uniq()
    |> Enum.sort()
  end

  defp direct_preprocess_meta do
    %{
      dropped_sats: [],
      split_arcs: [],
      code_smoothing: false,
      code_smoothing_window_cap: nil,
      elevation_mask_deg: nil,
      elevation_masked_sats: []
    }
  end

  defp arc_epoch_term(epoch) do
    %{
      base: Enum.map(Map.fetch!(epoch, :base), &arc_observation_term/1),
      rover: Enum.map(Map.fetch!(epoch, :rover), &arc_observation_term/1),
      satellite_positions_m: arc_position_pairs(Map.fetch!(epoch, :satellite_positions_m)),
      base_satellite_positions_m: arc_position_pairs(Map.get(epoch, :base_satellite_positions_m) || %{}),
      rover_satellite_positions_m: arc_position_pairs(Map.get(epoch, :rover_satellite_positions_m) || %{}),
      velocity_mps: arc_vec3_or_nil(Map.get(epoch, :velocity_mps)),
      prediction_time_s: arc_float_or_nil(Map.get(epoch, :prediction_time_s)),
      prediction_epoch: exact_epoch_resource(Map.get(epoch, :prediction_epoch))
    }
  end

  defp arc_observation_term(
         %{satellite_id: satellite_id, ambiguity_id: ambiguity_id, code_m: code_m, phase_m: phase_m} = obs
       ) do
    %{
      satellite_id: satellite_id,
      ambiguity_id: ambiguity_id,
      code_m: code_m / 1.0,
      phase_m: phase_m / 1.0,
      lli: Map.get(obs, :lli)
    }
  end

  defp arc_config_term(config) do
    config = config_map(config)

    %{
      base_m: arc_vec3(OptionKeys.required!(config, :base_m)),
      reference: arc_reference_term(Map.get(config, :reference, :auto)),
      model: arc_model_term(OptionKeys.required!(config, :model)),
      baseline_prior_sigma_m: OptionKeys.required!(config, :baseline_prior_sigma_m) / 1.0,
      ambiguity_prior_sigma_m: OptionKeys.required!(config, :ambiguity_prior_sigma_m) / 1.0,
      initial_baseline_m: arc_vec3(Map.get(config, :initial_baseline_m, {0.0, 0.0, 0.0})),
      wavelengths_m: arc_float_pairs(OptionKeys.required!(config, :wavelengths_m)),
      offsets_m: arc_float_pairs(OptionKeys.required!(config, :offsets_m)),
      update_opts: arc_update_opts_term(OptionKeys.required!(config, :update_opts)),
      preprocessing: arc_preprocessing_term(Map.get(config, :preprocessing, %{}), config),
      receiver_antenna_corrections:
        rust_receiver_antenna_corrections_term(Map.get(config, :receiver_antenna_corrections))
    }
  end

  defp arc_preprocessing_term(preprocessing, config) do
    preprocessing = config_map(preprocessing || %{})
    policy = CoreDefaults.option(preprocessing, :cycle_slip, :rtk_preprocessing, :cycle_slip)

    %{
      min_ambiguity_epochs: CoreDefaults.option(config, :min_ambiguity_epochs, :rtk, :min_ambiguity_epochs),
      cycle_slip: arc_cycle_slip_policy_term(policy),
      hatch_window_cap: Map.get(preprocessing, :hatch_window_cap),
      elevation_mask_deg: arc_float_or_nil(Map.get(preprocessing, :elevation_mask_deg))
    }
  end

  defp arc_cycle_slip_policy_term(off) when off in [false, :none], do: nil
  defp arc_cycle_slip_policy_term(:error), do: "error"
  defp arc_cycle_slip_policy_term(:drop_satellite), do: "drop_satellite"
  defp arc_cycle_slip_policy_term(:split_arc), do: "split_arc"
  defp arc_cycle_slip_policy_term("error"), do: "error"
  defp arc_cycle_slip_policy_term("drop_satellite"), do: "drop_satellite"
  defp arc_cycle_slip_policy_term("split_arc"), do: "split_arc"

  defp arc_reference_term(:auto), do: %{mode: "auto", satellite: nil, per_system: []}

  defp arc_reference_term({:satellite, satellite}), do: %{mode: "satellite", satellite: satellite, per_system: []}

  defp arc_reference_term({:per_system, per_system}),
    do: %{mode: "per_system", satellite: nil, per_system: Map.to_list(per_system)}

  defp arc_model_term(model) do
    model = config_map(model)

    {
      OptionKeys.required!(model, :code_sigma_m) / 1.0,
      OptionKeys.required!(model, :phase_sigma_m) / 1.0,
      model |> Map.get(:stochastic_model, Map.get(model, :stochastic, :simple)) |> option_label(),
      Map.get(model, :elevation_weighting?, Map.get(model, :elevation_weighting, false)),
      sagnac?(model)
    }
  end

  defp sagnac?(model), do: CoreDefaults.option(model, [:sagnac?, :sagnac], :rtk, :sagnac)

  defp arc_update_opts_term(opts) do
    opts = config_map(opts)

    {
      CoreDefaults.option(opts, :hold_sigma_m, :rtk_update, :hold_sigma_m) / 1.0,
      CoreDefaults.option(opts, :position_tol_m, :rtk_update, :position_tol_m) / 1.0,
      CoreDefaults.option(opts, :ambiguity_tol_m, :rtk_update, :ambiguity_tol_m) / 1.0,
      CoreDefaults.option(opts, :max_iterations, :rtk_update, :max_iterations),
      CoreDefaults.option(opts, :process_noise_baseline_sigma_m, :rtk_update, :process_noise_baseline_sigma_m) / 1.0,
      CoreDefaults.option(opts, :ratio_threshold, :rtk_update, :ratio_threshold) / 1.0,
      {
        opts |> Map.get(:dynamics_model, Map.get(opts, :dynamics, :constant_position)) |> option_label(),
        Map.get(opts, :float_only_systems, []),
        arc_float_or_nil(Map.get(opts, :ar_arming_sigma_m)),
        Map.get(opts, :report_residuals?, Map.get(opts, :report_residuals, false))
      }
    }
  end

  defp config_map(%{__struct__: _} = config), do: Map.from_struct(config)
  defp config_map(config), do: config

  defp option_value(options, key), do: Map.get(config_map(options), key)

  defp option_label(value) when is_atom(value), do: Atom.to_string(value)
  defp option_label(value) when is_binary(value), do: value

  # A tolerance the fixed solve does not state is that of the float solve.
  defp fixed_position_tolerance(fixed, float),
    do: stated(fixed, [:position_tolerance_m, :position_tol_m]) || float_position_tolerance(float)

  defp fixed_ambiguity_tolerance(fixed, float),
    do: stated(fixed, [:ambiguity_tolerance_m, :ambiguity_tol_m]) || float_ambiguity_tolerance(float)

  defp fixed_max_iterations(fixed, float),
    do:
      Map.get(config_map(fixed), :max_iterations) ||
        CoreDefaults.option(config_map(float), :max_iterations, :rtk_float, :max_iterations)

  defp stated(options, keys) do
    options = config_map(options)
    value = Enum.find_value(keys, &Map.get(options, &1))
    if value, do: value / 1.0
  end

  defp float_position_tolerance(options) do
    options = config_map(options)

    CoreDefaults.option(options, [:position_tolerance_m, :position_tol_m], :rtk_float, :position_tolerance_m) / 1.0
  end

  defp float_ambiguity_tolerance(options) do
    options = config_map(options)

    CoreDefaults.option(options, [:ambiguity_tolerance_m, :ambiguity_tol_m], :rtk_float, :ambiguity_tolerance_m) / 1.0
  end

  defp fixed_partial_ambiguity_resolution?(options) do
    options = config_map(options)

    CoreDefaults.option(
      options,
      [:partial_ambiguity_resolution?, :partial_ambiguity_resolution],
      :rtk_fixed,
      :partial_ambiguity_resolution
    )
  end

  defp arc_position_pairs(positions) do
    for {id, position} <- positions, do: {id, arc_vec3(position)}
  end

  defp arc_float_pairs(values) do
    for {id, value} <- values, do: {id, value / 1.0}
  end

  defp arc_vec3({x, y, z}), do: {x / 1.0, y / 1.0, z / 1.0}

  defp arc_vec3_or_nil(nil), do: nil
  defp arc_vec3_or_nil({_x, _y, _z} = vec), do: arc_vec3(vec)

  defp arc_float_or_nil(nil), do: nil
  defp arc_float_or_nil(value), do: value / 1.0

  defp decode_arc_solution(
         {references, epochs, final_state, dropped_sats, split_cycle_slip_arcs, elevation_masked_sats,
          measurement_covariance}
       ) do
    %ArcSolution{
      references: Map.new(references),
      epochs: Enum.map(epochs, &decode_arc_epoch_solution/1),
      final_state: decode_arc_state(final_state),
      dropped_sats: dropped_sats,
      split_cycle_slip_arcs: Enum.map(split_cycle_slip_arcs, &decode_arc_split_cycle_slip_arc/1),
      elevation_masked_sats: elevation_masked_sats,
      measurement_covariance: measurement_covariance
    }
  end

  defp decode_arc_split_cycle_slip_arc(
         {receiver, satellite_id, ambiguity_id, start_epoch_index, end_epoch_index, n_epochs}
       ) do
    %ArcCycleSlipSplit{
      receiver: decode_rtk_cycle_slip_receiver(receiver),
      satellite_id: satellite_id,
      ambiguity_id: ambiguity_id,
      start_epoch_index: start_epoch_index,
      end_epoch_index: end_epoch_index,
      n_epochs: n_epochs
    }
  end

  defp decode_arc_epoch_solution(
         {reported_baseline_m, float_baseline_m, integer_fixed, integer_ratio, newly_fixed, fixed_ids, sd_ambiguities_m,
          fixed_double_difference_ids, used_satellite_ids, reference_satellite_ids, elevation_masked_satellite_ids,
          elevation_mask_converged, released_holds, search, residuals, geometry_quality}
       ) do
    %ArcEpochSolution{
      reported_baseline_m: reported_baseline_m,
      float_baseline_m: float_baseline_m,
      integer_fixed: integer_fixed,
      integer_ratio: integer_ratio,
      newly_fixed: newly_fixed,
      fixed_ids: fixed_ids,
      sd_ambiguities_m: sd_ambiguities_m,
      fixed_double_difference_ids: fixed_double_difference_ids,
      used_satellite_ids: used_satellite_ids,
      reference_satellite_ids: reference_satellite_ids,
      elevation_masked_satellite_ids: elevation_masked_satellite_ids,
      elevation_mask_converged: elevation_mask_converged,
      released_holds:
        Enum.map(released_holds, fn {id, reason} -> %{ambiguity_id: id, reason: hold_release_reason(reason)} end),
      search: search,
      residuals: residuals,
      geometry_quality: GeometryQuality.from_nif(geometry_quality)
    }
  end

  defp hold_release_reason("unheld_reference"), do: :unheld_reference
  defp hold_release_reason("incompatible_wavelengths"), do: :incompatible_wavelengths

  defp decode_arc_state(
         {{version, references, sd_ambiguity_ids, ambiguity_prior_sigma_m, epoch_count}, baseline_m, sd_ambiguities_m,
          information, fixed_cycles, fixed_m}
       ) do
    %ArcState{
      version: version,
      references: Map.new(references),
      sd_ambiguity_ids: sd_ambiguity_ids,
      ambiguity_prior_sigma_m: ambiguity_prior_sigma_m,
      epoch_count: epoch_count,
      baseline_m: baseline_m,
      sd_ambiguities_m: sd_ambiguities_m,
      information: information,
      fixed_cycles: Map.new(fixed_cycles),
      fixed_m: Map.new(fixed_m)
    }
  end

  defp parse_receiver_antenna_corrections(%{base: base, rover: rover}) do
    with {:ok, parsed_base} <- parse_receiver_antenna_correction(base),
         {:ok, parsed_rover} <- parse_receiver_antenna_correction(rover) do
      {:ok, %{base: parsed_base, rover: parsed_rover}}
    else
      _ -> {:error, {:invalid_option, :receiver_antenna_corrections}}
    end
  end

  defp parse_receiver_antenna_corrections(_), do: {:error, {:invalid_option, :receiver_antenna_corrections}}

  defp parse_receiver_antenna_correction(%{antenna: antenna, frequency: frequency}) when is_binary(frequency) do
    with {:ok, resolved_antenna} <- resolve_receiver_antenna(antenna),
         :ok <- validate_receiver_frequency(resolved_antenna, frequency) do
      {:ok, %{antenna: resolved_antenna, frequency: frequency}}
    else
      _ -> {:error, {:invalid_option, :receiver_antenna_corrections}}
    end
  end

  defp parse_receiver_antenna_correction(_), do: {:error, {:invalid_option, :receiver_antenna_corrections}}

  defp resolve_receiver_antenna(%Antex.Antenna{} = antenna), do: {:ok, antenna}

  defp resolve_receiver_antenna({%Antex{antennas: _} = antex, antenna_type}) when is_binary(antenna_type) do
    case Antex.antenna(antex, antenna_type) do
      nil -> {:error, {:invalid_option, :receiver_antenna_corrections}}
      antenna -> {:ok, antenna}
    end
  end

  defp resolve_receiver_antenna(_), do: {:error, {:invalid_option, :receiver_antenna_corrections}}

  defp validate_receiver_frequency(antenna, frequency) do
    case Antex.pco(antenna, frequency) do
      {:ok, {north, east, up}}
      when is_number(north) and is_number(east) and is_number(up) ->
        :ok

      _ ->
        {:error, {:invalid_option, :receiver_antenna_corrections}}
    end
  end

  # The satellite system is the constellation letter, the first grapheme of the
  # RINEX satellite id ("G01" -> "G", "R12" -> "R").
  defp satellite_system(satellite_id), do: String.first(satellite_id)

  defp reference_satellite_report(refs) when map_size(refs) == 1, do: refs |> Map.values() |> hd()

  defp reference_satellite_report(refs), do: refs

  defp system_letter?(<<letter>>) when letter in ?A..?Z, do: true
  defp system_letter?(_other), do: false

  @doc """
  Build code and carrier-phase double differences from base and rover observations.

  Observations can be maps with `:satellite_id`, `:code_m`, and `:phase_m`, or
  `{satellite_id, code_m, phase_m}` tuples. Satellites are paired by id; any
  satellite not present at both receivers is reported in `:dropped_sats`.

  Options:

    * `:reference_satellite_id` - reference satellite for the second
      difference: a satellite id binary (single-system data only) or a
      per-system map covering every observed system. When omitted, each
      system's common satellite with the highest of the `:elevations` is
      selected, and without `:elevations` the lexicographically first one, which
      can be a low one. Non-reference satellites difference against their own
      system's reference.
    * `:elevations` - `%{satellite_id => elevation}` in any one unit, one for each
      common satellite. Of equal elevations the lower satellite id is taken

  Returns `{:ok, result}` or a tagged error. At least two common satellites are
  required so one non-reference double difference can be produced.
  """
  @spec double_differences([observation()], [observation()], keyword()) ::
          {:ok, result()} | {:error, term()}
  def double_differences(base_observations, rover_observations, opts \\ [])

  def double_differences(base_observations, rover_observations, opts)
      when is_list(base_observations) and is_list(rover_observations) do
    with {:ok, opts} <- stated_options(opts, @double_difference_options),
         {:ok, base} <-
           normalize_observation_terms(base_observations, :invalid_base_observations),
         {:ok, rover} <-
           normalize_observation_terms(rover_observations, :invalid_rover_observations),
         {:ok, reference} <- double_difference_reference_term(opts),
         {:ok, elevations} <- double_difference_elevations(opts),
         {:ok, {reference_report, dds, dropped}} <-
           NIF.rtk_double_differences(base, rover, reference, elevations) do
      {:ok,
       %{
         reference_satellite_id: decode_rtk_reference_report(reference_report),
         double_differences: Enum.map(dds, &decode_rtk_double_difference/1),
         dropped_sats: dropped
       }}
    end
  end

  def double_differences(_base_observations, _rover_observations, _opts), do: {:error, :invalid_observations}

  defp normalize_observation_terms(observations, error_tag) do
    observations
    |> Enum.reduce_while({:ok, []}, fn observation, {:ok, acc} ->
      case Observations.normalize_code_phase([observation],
             container: :list,
             sort?: false,
             include_raw?: false,
             lli: :single,
             validate_lli?: true
           ) do
        {:ok, [obs]} ->
          {:cont, {:ok, [{obs.satellite_id, obs.ambiguity_id, obs.code_m, obs.phase_m} | acc]}}

        {:error, _} ->
          {:halt, {:error, {error_tag, observation}}}
      end
    end)
    |> case do
      {:ok, terms} -> {:ok, Enum.reverse(terms)}
      {:error, _reason} = err -> err
    end
  end

  # A stated reference leaves no choice to the elevations.
  defp double_difference_elevations(opts) do
    case Keyword.get(opts, :elevations) do
      nil ->
        {:ok, nil}

      elevations when is_map(elevations) ->
        cond do
          Keyword.get(opts, :reference_satellite_id) != nil ->
            {:error, {:unsupported_option, :elevations}}

          Enum.all?(elevations, fn {satellite, value} -> is_binary(satellite) and is_number(value) end) ->
            {:ok, Enum.map(elevations, fn {satellite, value} -> {satellite, value / 1.0} end)}

          true ->
            {:error, {:invalid_option, :elevations}}
        end

      _other ->
        {:error, {:invalid_option, :elevations}}
    end
  end

  defp double_difference_reference_term(opts) do
    case Keyword.get(opts, :reference_satellite_id) do
      nil ->
        {:ok, {"auto", "", []}}

      sat when is_binary(sat) ->
        {:ok, {"satellite", sat, []}}

      refs when is_map(refs) ->
        ref_pairs = Map.to_list(refs)

        if Enum.all?(ref_pairs, fn {system, sat} -> is_binary(system) and is_binary(sat) end) do
          {:ok, {"per_system", "", Enum.sort(ref_pairs)}}
        else
          {:error, {:invalid_option, :reference_satellite_id}}
        end

      _other ->
        {:error, {:invalid_option, :reference_satellite_id}}
    end
  end

  defp decode_rtk_reference_report({"satellite", sat, []}), do: sat
  defp decode_rtk_reference_report({"per_system", "", refs}), do: Map.new(refs)

  defp decode_rtk_double_difference({sat, ref, ambiguity_id, code_m, phase_m}) do
    %{
      satellite_id: sat,
      reference_satellite_id: ref,
      ambiguity_id: ambiguity_id,
      code_m: code_m,
      phase_m: phase_m
    }
  end

  defp ensure_nonempty_epochs([]), do: {:error, :no_epochs}
  defp ensure_nonempty_epochs(_epochs), do: :ok

  defp stated_options(opts, keys), do: OptionKeys.nested(opts, keys, false)

  # The core takes the common positions where a map is empty, so it cannot tell a map
  # that was stated from one that was left out.
  defp stated_positions(epochs) do
    empty =
      for {epoch, idx} <- Enum.with_index(epochs),
          is_map(epoch),
          key <- [:base_satellite_positions_m, :rover_satellite_positions_m],
          positions = Map.get(epoch, key),
          Enum.empty?(positions),
          do: {:error, {:empty_satellite_positions, key, idx}}

    List.first(empty, :ok)
  end

  defp normalize_dual_baseline_epochs(epochs) do
    with :ok <- stated_positions(epochs), do: normalize_dual_epochs(epochs)
  end

  defp normalize_dual_epochs(epochs) do
    epochs
    |> Enum.with_index()
    |> Enum.reduce_while({:ok, []}, fn {epoch, idx}, {:ok, acc} ->
      case normalize_dual_baseline_epoch(epoch, idx) do
        {:ok, normalized} -> {:cont, {:ok, [normalized | acc]}}
        {:error, _reason} = err -> {:halt, err}
      end
    end)
    |> case do
      {:ok, normalized} -> {:ok, Enum.reverse(normalized)}
      {:error, _reason} = err -> err
    end
  end

  defp normalize_dual_baseline_epoch(
         %{
           base_observations: base_observations,
           rover_observations: rover_observations,
           satellite_positions_m: satellite_positions
         } = epoch,
         idx
       )
       when is_list(base_observations) and is_list(rover_observations) and is_map(satellite_positions) do
    base_satellite_positions = Map.get(epoch, :base_satellite_positions_m) || satellite_positions
    rover_satellite_positions = Map.get(epoch, :rover_satellite_positions_m) || satellite_positions

    with {:ok, base} <-
           normalize_dual_observations(base_observations, :invalid_base_observations),
         {:ok, rover} <-
           normalize_dual_observations(rover_observations, :invalid_rover_observations),
         {:ok, positions} <- normalize_satellite_positions(satellite_positions),
         {:ok, base_positions} <- normalize_satellite_positions(base_satellite_positions),
         {:ok, rover_positions} <- normalize_satellite_positions(rover_satellite_positions) do
      {:ok,
       %{
         idx: idx,
         epoch: Map.get(epoch, :epoch, idx),
         gap_epoch: Map.get(epoch, :gap_epoch),
         prediction_epoch: Map.get(epoch, :prediction_epoch),
         jd_whole: Map.get(epoch, :jd_whole),
         jd_fraction: Map.get(epoch, :jd_fraction),
         base: base,
         rover: rover,
         positions: positions,
         base_positions: base_positions,
         rover_positions: rover_positions
       }}
    end
  end

  defp normalize_dual_baseline_epoch(_epoch, idx), do: {:error, {:invalid_epoch_observations, idx}}

  defp normalize_dual_observations(observations, error_tag) do
    Observations.normalize_dual_frequency(observations,
      container: :map,
      sort?: false,
      include_raw?: false,
      lli: :dual,
      error_tag: error_tag,
      validate_lli?: true
    )
  end

  defp wide_lane_arc_config_term(config) do
    config = config_map(config)
    options = wide_lane_options(config)

    %{
      base_m: arc_vec3(OptionKeys.required!(config, :base_m)),
      reference: arc_reference_term(OptionKeys.required!(config, :reference)),
      options: wide_lane_options_term(options),
      cycle_slip: dual_cycle_slip_config_term(Map.get(config, :cycle_slip))
    }
  end

  defp wide_lane_options_term(options) do
    %{
      min_epochs: CoreDefaults.option(options, :min_epochs, :wide_lane, :min_epochs),
      tolerance_cycles: CoreDefaults.option(options, :tolerance_cycles, :wide_lane, :tolerance_cycles) / 1.0,
      skip_short_fragments: CoreDefaults.option(options, :skip_short_fragments, :wide_lane, :skip_short_fragments)
    }
  end

  defp ionosphere_free_arc_config_term(config) do
    config = config_map(config)

    %{
      base_m: arc_vec3(OptionKeys.required!(config, :base_m)),
      initial_baseline_m: arc_vec3(OptionKeys.required!(config, :initial_baseline_m)),
      reference: arc_reference_term(OptionKeys.required!(config, :reference)),
      apply_troposphere: apply_troposphere(config)
    }
  end

  defp apply_troposphere(config), do: CoreDefaults.option(config, :apply_troposphere, :rtk, :apply_troposphere)

  defp wide_lane_options(%{options: options}) when not is_nil(options), do: config_map(options)
  defp wide_lane_options(config), do: config

  defp dual_cycle_slip_config_term(nil), do: dual_cycle_slip_config_term(%{})
  defp dual_cycle_slip_config_term(false), do: nil

  defp dual_cycle_slip_config_term(config) when is_map(config) do
    config = config_map(config)

    %{
      policy: arc_cycle_slip_policy_term(CoreDefaults.option(config, :policy, :dual_cycle_slip, :policy)),
      gf_threshold_m: CoreDefaults.option(config, :gf_threshold_m, :cycle_slip, :gf_threshold_m) / 1.0,
      mw_threshold_cycles: CoreDefaults.option(config, :mw_threshold_cycles, :cycle_slip, :mw_threshold_cycles) / 1.0,
      min_arc_gap_s: CoreDefaults.option(config, :min_arc_gap_s, :cycle_slip, :min_arc_gap_s) / 1.0
    }
  end

  defp dual_cycle_slip_config_term(config), do: config

  defp dual_frequency_arc_epoch_terms(epochs, apply_troposphere?) do
    epochs
    |> Enum.with_index()
    |> Enum.map(fn {epoch, idx} -> dual_frequency_arc_epoch_term(epoch, idx, apply_troposphere?) end)
  end

  defp dual_frequency_arc_epoch_term(epoch, idx, apply_troposphere?) do
    {jd_whole, jd_fraction} =
      if apply_troposphere? do
        dual_frequency_epoch_split_jd(epoch)
      else
        {0.0, 0.0}
      end

    %{
      jd_whole: jd_whole,
      jd_fraction: jd_fraction,
      epoch_sort_key: inspect(epoch.epoch),
      gap_time_s: rtk_gap_time_s(epoch.epoch),
      gap_epoch: exact_epoch_resource(Map.get(epoch, :gap_epoch)),
      observations:
        epoch
        |> dual_epoch_common_sats()
        |> Enum.map(fn sat ->
          %{
            satellite_id: sat,
            base: dual_frequency_observation_term(Map.fetch!(epoch.base, sat)),
            rover: dual_frequency_observation_term(Map.fetch!(epoch.rover, sat))
          }
        end),
      satellite_positions_m: rtk_position_terms(epoch.positions),
      base_satellite_positions_m: rtk_position_terms(epoch.base_positions),
      rover_satellite_positions_m: rtk_position_terms(epoch.rover_positions),
      velocity_mps: nil,
      prediction_time_s: idx / 1.0,
      prediction_epoch: exact_epoch_resource(Map.get(epoch, :prediction_epoch))
    }
  end

  defp exact_epoch_resource(nil), do: nil
  defp exact_epoch_resource(%ExactEpoch{handle: handle}), do: handle

  defp exact_epoch_resource(value) do
    raise ArgumentError, "exact epoch input must be an ExactEpoch or nil, got: #{inspect(value)}"
  end

  defp exact_epoch_from_handle(nil), do: nil
  defp exact_epoch_from_handle(handle), do: ExactEpoch.from_handle(handle)

  defp dual_frequency_epoch_split_jd(%{jd_whole: jd_whole, jd_fraction: jd_fraction})
       when is_number(jd_whole) and is_number(jd_fraction), do: {jd_whole / 1.0, jd_fraction / 1.0}

  defp dual_frequency_epoch_split_jd(epoch) do
    case Sidereon.GNSS.Time.epoch_to_split_jd(epoch.epoch) do
      {:ok, split} -> split
      {:error, reason} -> raise ArgumentError, "invalid dual-frequency epoch: #{inspect(reason)}"
    end
  end

  defp dual_frequency_observation_term(obs) do
    %{
      ambiguity_id: obs.ambiguity_id,
      p1_m: obs.p1_m,
      p2_m: obs.p2_m,
      phi1_cycles: obs.phi1_cyc,
      phi2_cycles: obs.phi2_cyc,
      f1_hz: obs.f1_hz,
      f2_hz: obs.f2_hz,
      lli1: obs.lli1,
      lli2: obs.lli2
    }
  end

  defp decode_wide_lane_arc_solution(
         {references, wide_lane_cycles, epoch_terms, dropped_sats, split_arc_terms, geometry_quality},
         input_epochs
       ) do
    %WideLaneArcSolution{
      references: Map.new(references),
      wide_lane_cycles: Map.new(wide_lane_cycles),
      epochs: decode_dual_frequency_arc_epochs(input_epochs, epoch_terms),
      dropped_sats: dropped_sats,
      split_arcs: decode_rtk_cycle_slip_split_arcs(input_epochs, split_arc_terms),
      geometry_quality: GeometryQuality.from_nif(geometry_quality)
    }
  end

  defp decode_wide_lane_arc_error({:cycle_slip_detected, receiver, sat, epoch_idx, reasons}, epochs) do
    {:error,
     {:cycle_slip_detected, decode_rtk_cycle_slip_receiver(receiver), sat, epoch_value(epochs, epoch_idx),
      Enum.map(reasons, &decode_rtk_cycle_slip_reason/1)}}
  end

  defp decode_wide_lane_arc_error({"cycle_slip_detected", receiver, sat, epoch_idx, reasons}, epochs) do
    {:error,
     {:cycle_slip_detected, decode_rtk_cycle_slip_receiver(receiver), sat, epoch_value(epochs, epoch_idx),
      Enum.map(reasons, &decode_rtk_cycle_slip_reason/1)}}
  end

  defp decode_wide_lane_arc_error(reason, _epochs), do: {:error, reason}

  defp decode_dual_frequency_arc_epochs(input_epochs, epoch_terms) do
    Enum.map(epoch_terms, fn term ->
      idx = dual_frequency_epoch_index(term)
      source = Enum.at(input_epochs, idx)
      decode_dual_frequency_arc_epoch(source, term)
    end)
  end

  defp dual_frequency_epoch_index(
         {_jd_whole, _jd_fraction, _sort_key, _gap, _obs, _pos, _base_pos, _rover_pos, _vel, idx, _gap_epoch,
          _prediction_epoch}
       )
       when is_number(idx), do: trunc(idx)

  defp decode_dual_frequency_arc_epoch(
         source,
         {_jd_whole, _jd_fraction, _sort_key, _gap, observation_terms, positions, base_positions, rover_positions,
          _velocity, _prediction_time, gap_epoch, prediction_epoch}
       ) do
    observations = decode_dual_frequency_observations(observation_terms)

    Map.merge(source, %{
      base: Map.new(observations, fn {sat, base, _rover} -> {sat, base} end),
      rover: Map.new(observations, fn {sat, _base, rover} -> {sat, rover} end),
      positions: Map.new(positions),
      base_positions: Map.new(base_positions),
      rover_positions: Map.new(rover_positions),
      gap_epoch: exact_epoch_from_handle(gap_epoch),
      prediction_epoch: exact_epoch_from_handle(prediction_epoch)
    })
  end

  defp decode_dual_frequency_observations(terms) do
    Enum.map(terms, fn {sat, base, rover} ->
      {sat, decode_dual_frequency_observation(sat, base), decode_dual_frequency_observation(sat, rover)}
    end)
  end

  defp decode_dual_frequency_observation(sat, {ambiguity_id, p1_m, p2_m, phi1_cyc, phi2_cyc, f1_hz, f2_hz, lli1, lli2}) do
    %{
      satellite_id: sat,
      ambiguity_id: ambiguity_id,
      p1_m: p1_m,
      p2_m: p2_m,
      phi1_cyc: phi1_cyc,
      phi2_cyc: phi2_cyc,
      f1_hz: f1_hz,
      f2_hz: f2_hz,
      lli1: lli1,
      lli2: lli2
    }
  end

  defp decode_ionosphere_free_arc_solution({references, if_epoch_terms, wavelength_terms, offset_terms}, input_epochs) do
    {
      decode_ionosphere_free_arc_epochs(input_epochs, if_epoch_terms),
      Map.new(wavelength_terms),
      Map.new(offset_terms),
      Map.new(references)
    }
  end

  defp decode_ionosphere_free_arc_epochs(input_epochs, if_epoch_terms) do
    Enum.map(if_epoch_terms, fn
      {base_obs, rover_obs, positions, base_positions, rover_positions, _velocity, idx, prediction_epoch}
      when is_number(idx) ->
        source = Enum.at(input_epochs, trunc(idx))

        %{
          epoch: source.epoch,
          base_observations: Enum.map(base_obs, &decode_rtk_if_arc_observation/1),
          rover_observations: Enum.map(rover_obs, &decode_rtk_if_arc_observation/1),
          satellite_positions_m: Map.new(positions),
          base_satellite_positions_m: Map.new(base_positions),
          rover_satellite_positions_m: Map.new(rover_positions),
          prediction_epoch: exact_epoch_from_handle(prediction_epoch)
        }
    end)
  end

  defp decode_rtk_if_arc_observation({sat, ambiguity_id, code_m, phase_m, _lli}) do
    %{
      satellite_id: sat,
      ambiguity_id: ambiguity_id,
      code_m: code_m,
      phase_m: phase_m
    }
  end

  defp rtk_gap_time_s(%NaiveDateTime{} = epoch) do
    NaiveDateTime.diff(epoch, @gap_reference, :microsecond) / 1_000_000.0
  end

  defp rtk_gap_time_s(epoch) when is_number(epoch), do: epoch / 1.0
  defp rtk_gap_time_s(_epoch), do: nil

  defp dual_epoch_common_sats(epoch) do
    epoch_sats(epoch)
    |> MapSet.to_list()
    |> Enum.sort()
  end

  defp rtk_position_terms(positions) do
    positions
    |> Enum.sort_by(fn {sat, _pos} -> sat end)
    |> Enum.map(fn {sat, position} -> {sat, position} end)
  end

  defp normalize_satellite_positions(positions) do
    positions
    |> Enum.reduce_while({:ok, %{}}, fn
      {sat, position}, {:ok, acc} when is_binary(sat) ->
        case Types.normalize_ecef(position, :invalid_satellite_position) do
          {:ok, ecef} -> {:cont, {:ok, Map.put(acc, sat, ecef)}}
          {:error, _reason} -> {:halt, {:error, {:invalid_satellite_position, sat}}}
        end

      {sat, _position}, {:ok, _acc} ->
        {:halt, {:error, {:invalid_satellite_position, sat}}}
    end)
  end

  defp decode_rtk_cycle_slip_split_arcs(epochs, split_arc_terms) do
    Enum.map(split_arc_terms, fn {receiver, sat, ambiguity_id, start_idx, end_idx, n_epochs} ->
      %ArcCycleSlipSplit{
        receiver: decode_rtk_cycle_slip_receiver(receiver),
        satellite_id: sat,
        ambiguity_id: ambiguity_id,
        start_epoch: epoch_value(epochs, start_idx),
        end_epoch: epoch_value(epochs, end_idx),
        n_epochs: n_epochs
      }
    end)
  end

  defp epoch_value(epochs, idx), do: epochs |> Enum.at(idx) |> Map.fetch!(:epoch)

  defp decode_rtk_cycle_slip_receiver("base"), do: :base
  defp decode_rtk_cycle_slip_receiver("rover"), do: :rover

  defp decode_rtk_cycle_slip_reason("lli"), do: :lli
  defp decode_rtk_cycle_slip_reason("data_gap"), do: :data_gap
  defp decode_rtk_cycle_slip_reason("geometry_free"), do: :geometry_free
  defp decode_rtk_cycle_slip_reason("melbourne_wubbena"), do: :melbourne_wubbena

  defp epoch_sats(epoch) do
    epoch.base
    |> Map.keys()
    |> MapSet.new()
    |> MapSet.intersection(epoch.rover |> Map.keys() |> MapSet.new())
    |> MapSet.intersection(epoch.positions |> Map.keys() |> MapSet.new())
    |> MapSet.intersection(epoch.base_positions |> Map.keys() |> MapSet.new())
    |> MapSet.intersection(epoch.rover_positions |> Map.keys() |> MapSet.new())
  end

  defp decode_rtk_float_status("state_tolerance"), do: :state_tolerance
  defp decode_rtk_float_status("max_iterations"), do: :max_iterations

  defp decode_rtk_float_residual(
         {epoch_idx, sat, ref_sat, ambiguity_id, code_m, phase_m, code_sigma_m, phase_sigma_m, code_normalized,
          phase_normalized},
         epochs
       ) do
    epoch = epochs |> Enum.find(&(&1.idx == epoch_idx)) |> Map.fetch!(:epoch)

    %{
      epoch: epoch,
      satellite_id: sat,
      reference_satellite_id: ref_sat,
      ambiguity_id: ambiguity_id,
      code_m: code_m,
      phase_m: phase_m,
      code_sigma_m: code_sigma_m,
      phase_sigma_m: phase_sigma_m,
      code_normalized: code_normalized,
      phase_normalized: phase_normalized
    }
  end

  defp decode_rtk_float_solution(
         {baseline, ambiguities, covariance_m, covariance_inverse_m, residual_terms,
          {iterations, converged?, status, code_rms_m, phase_rms_m, weighted_rms_m, n_observations, geometry_quality},
          baseline_covariance_m2},
         base,
         epochs,
         refs,
         physical_sats,
         ambiguity_ids,
         ambiguity_satellites,
         weights,
         prep_meta
       ) do
    rover = add3(base, baseline)

    residuals =
      residual_terms
      |> Enum.map(&decode_rtk_float_residual(&1, epochs))
      |> Enum.sort_by(&{inspect(&1.epoch), &1.satellite_id, &1.ambiguity_id})

    {:ok,
     %FloatBaselineSolution{
       baseline_m: ecef_map(baseline),
       baseline_covariance_m2: baseline_covariance_m2,
       rover_position_m: ecef_map(rover),
       reference_satellite_id: reference_satellite_report(refs),
       used_sats: ambiguity_ids,
       ambiguities_m: Map.new(ambiguities),
       residuals_m: residuals,
       metadata: %{
         iterations: iterations,
         converged: converged?,
         status: decode_rtk_float_status(status),
         physical_sats: physical_sats,
         reference_satellites: refs,
         ambiguity_satellites: ambiguity_satellites,
         ambiguity_float: %{
           order: ambiguity_ids,
           covariance_m: covariance_m,
           covariance_inverse_m: covariance_inverse_m
         },
         measurement_covariance: %{
           model: :double_difference,
           code_sigma_m: weights.code_sigma_m,
           phase_sigma_m: weights.phase_sigma_m,
           stochastic_model: weights.stochastic_model,
           elevation_weighting: weights.elevation_weighting?,
           sagnac: weights.sagnac?,
           min_elevation_sin: @min_elevation_sin
         },
         code_rms_m: code_rms_m,
         phase_rms_m: phase_rms_m,
         weighted_rms_m: weighted_rms_m,
         geometry_quality: GeometryQuality.from_nif(geometry_quality),
         n_epochs: length(epochs),
         n_observations: n_observations,
         dropped_sats:
           Enum.uniq(
             prep_meta.dropped_sats ++
               Map.get(prep_meta, :elevation_masked_sats, [])
           )
           |> Enum.sort(),
         dropped_cycle_slip_sats: prep_meta.dropped_sats,
         elevation_mask_deg: Map.get(prep_meta, :elevation_mask_deg),
         elevation_masked_sats: Map.get(prep_meta, :elevation_masked_sats, []),
         split_cycle_slip_arcs: prep_meta.split_arcs,
         code_smoothing: Map.get(prep_meta, :code_smoothing, false),
         code_smoothing_window_cap: Map.get(prep_meta, :code_smoothing_window_cap)
       }
     }}
  end

  defp decode_rtk_fixed_solution(
         {baseline, _free_ambiguities, fixed_cycle_terms, fixed_m_terms, residual_terms,
          {iterations, converged?, status, code_rms_m, phase_rms_m, weighted_rms_m, n_observations}, search_meta_term,
          baseline_covariance_m2},
         base,
         epochs,
         refs,
         physical_sats,
         ambiguity_ids,
         ambiguity_satellites,
         weights,
         float_sol
       ) do
    rover = add3(base, baseline)
    fixed_cycles = Map.new(fixed_cycle_terms)
    fixed_m = Map.new(fixed_m_terms)
    fixed_meta = decode_fixed_search_meta(search_meta_term)

    residuals =
      residual_terms
      |> Enum.map(&decode_rtk_float_residual(&1, epochs))
      |> Enum.sort_by(&{inspect(&1.epoch), &1.satellite_id, &1.ambiguity_id})

    {:ok,
     %FixedBaselineSolution{
       baseline_m: ecef_map(baseline),
       baseline_covariance_m2: baseline_covariance_m2,
       rover_position_m: ecef_map(rover),
       reference_satellite_id: reference_satellite_report(refs),
       used_sats: ambiguity_ids,
       fixed_ambiguities_cycles: fixed_cycles,
       fixed_ambiguities_m: fixed_m,
       float_solution: float_sol,
       residuals_m: residuals,
       metadata:
         Map.merge(fixed_meta, %{
           iterations: iterations,
           converged: converged?,
           status: decode_rtk_float_status(status),
           code_rms_m: code_rms_m,
           phase_rms_m: phase_rms_m,
           weighted_rms_m: weighted_rms_m,
           n_epochs: length(epochs),
           n_observations: n_observations,
           physical_sats: physical_sats,
           reference_satellites: refs,
           ambiguity_satellites: ambiguity_satellites,
           dropped_cycle_slip_sats: Map.get(float_sol.metadata, :dropped_cycle_slip_sats, []),
           elevation_mask_deg: Map.get(float_sol.metadata, :elevation_mask_deg),
           elevation_masked_sats: Map.get(float_sol.metadata, :elevation_masked_sats, []),
           split_cycle_slip_arcs: Map.get(float_sol.metadata, :split_cycle_slip_arcs, []),
           measurement_covariance: %{
             model: :double_difference,
             code_sigma_m: weights.code_sigma_m,
             phase_sigma_m: weights.phase_sigma_m,
             stochastic_model: weights.stochastic_model,
             elevation_weighting: weights.elevation_weighting?,
             sagnac: weights.sagnac?,
             min_elevation_sin: @min_elevation_sin
           }
         })
     }}
  end

  defp maybe_put_residual_validation(metadata, nil, _epochs), do: metadata

  defp maybe_put_residual_validation(metadata, {threshold_sigma, max_exclusions, excluded_sats, exclusions}, epochs) do
    Map.put(metadata, :residual_validation, %{
      threshold_sigma: threshold_sigma,
      max_exclusions: max_exclusions,
      excluded_sats: excluded_sats,
      exclusions: Enum.map(exclusions, &decode_residual_validation_outlier(&1, epochs))
    })
  end

  defp decode_residual_validation_outlier(
         {epoch_idx, sat, ref_sat, ambiguity_id, kind, residual_m, sigma_m, normalized_residual, threshold_sigma},
         epochs
       ) do
    epoch = epochs |> Enum.find(&(&1.idx == epoch_idx)) |> Map.fetch!(:epoch)

    %{
      epoch: epoch,
      satellite_id: sat,
      reference_satellite_id: ref_sat,
      ambiguity_id: ambiguity_id,
      kind: decode_residual_validation_kind(kind),
      residual_m: residual_m,
      sigma_m: sigma_m,
      normalized_residual: normalized_residual,
      threshold_sigma: threshold_sigma
    }
  end

  defp decode_residual_validation_kind("code"), do: :code
  defp decode_residual_validation_kind("phase"), do: :phase

  defp decode_fixed_search_meta(
         {status, method, ratio, best_score, second_best_score, candidates,
          {order, float_cycles, covariance_cycles, covariance_inverse_cycles}, offsets,
          {partial_enabled?, partial_fixed?, partial_fixed_ids, partial_free_ids, full_set,
           exhaustive_subsets_evaluated}}
       ) do
    %{
      integer_status: decode_fixed_integer_status(status),
      integer_method: decode_fixed_integer_method(method),
      integer_ratio: decode_fixed_optional_number(ratio),
      integer_best_score: decode_fixed_optional_number(best_score),
      integer_second_best_score: decode_fixed_optional_number(second_best_score),
      integer_candidates: candidates,
      ambiguity_search: %{
        order: order,
        float_cycles: Map.new(float_cycles),
        covariance_cycles: covariance_cycles,
        covariance_inverse_cycles: covariance_inverse_cycles
      },
      ambiguity_offsets_m: Map.new(offsets),
      partial_ambiguity_resolution: partial_enabled?,
      partial_fixed: partial_fixed?,
      partial_fixed_ambiguities: partial_fixed_ids,
      partial_free_ambiguities: partial_free_ids
    }
    |> maybe_put_fixed_full_set(full_set)
    |> maybe_put_fixed_exhaustive_count(exhaustive_subsets_evaluated)
  end

  defp maybe_put_fixed_full_set(meta, nil), do: meta

  defp maybe_put_fixed_full_set(meta, {status, ratio, best_score, second_best_score, candidates, order}) do
    Map.put(meta, :partial_full_set, %{
      integer_status: decode_fixed_integer_status(status),
      integer_ratio: decode_fixed_optional_number(ratio),
      integer_best_score: decode_fixed_optional_number(best_score),
      integer_second_best_score: decode_fixed_optional_number(second_best_score),
      integer_candidates: candidates,
      order: order
    })
  end

  defp maybe_put_fixed_exhaustive_count(meta, nil), do: meta

  defp maybe_put_fixed_exhaustive_count(meta, count), do: Map.put(meta, :partial_exhaustive_subsets_evaluated, count)

  defp decode_fixed_integer_status("fixed"), do: :fixed
  defp decode_fixed_integer_status("not_fixed"), do: :not_fixed

  defp decode_fixed_integer_method("lambda"), do: :lambda

  defp decode_fixed_optional_number(nil), do: nil
  defp decode_fixed_optional_number(:infinity), do: :infinity
  defp decode_fixed_optional_number(value), do: value

  defp rust_receiver_antenna_corrections_term(nil), do: nil

  defp rust_receiver_antenna_corrections_term(%{base: base, rover: rover}) do
    {
      rust_receiver_antenna_correction_term(base),
      rust_receiver_antenna_correction_term(rover)
    }
  end

  defp rust_receiver_antenna_correction_term(%{antenna: antenna, frequency: frequency}) do
    AntennaTerms.receiver_correction_term(antenna, frequency)
  end

  defp add3({ax, ay, az}, {bx, by, bz}), do: {ax + bx, ay + by, az + bz}

  defp ecef_map({x, y, z}), do: %{x_m: x, y_m: y, z_m: z}
end

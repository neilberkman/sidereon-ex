defmodule Sidereon.GNSS.Fusion do
  @moduledoc """
  Stateful GNSS/INS fusion filters.

  The filter is an opaque native resource. Calls mutate the native filter and
  return snapshots, update reports, or versioned state bytes.

  The updates with raw observations take any ephemeris source,
  `t:Sidereon.GNSS.EphemerisSource.t/0`. A `Sidereon.GNSS.EphemerisSource.Function` runs in
  the calling process. While it runs, `state/1` and the other functions that read the filter
  give what was before the update, and one that changes the filter or the history returns
  `{:error, :resource_in_use}`. When it raises, the filter and the history stay as they were.

  `ekf_correct/5`, `linearize_error_state/6` and the other functions without a filter do
  single steps with matrices of the caller. A matrix is a list of rows, and an array that is
  malformed returns `{:error, {:invalid_input, field, reason}}`, and one whose size does not
  fit the others `{:error, {:dimension_mismatch, field, expected, actual}}`.
  """

  use Sidereon.Validation.OptionKeys

  alias Sidereon.CoreDefaults
  alias Sidereon.GNSS.EphemerisSource
  alias Sidereon.GNSS.Fusion
  alias Sidereon.NIF
  alias Sidereon.NifCall
  alias Sidereon.NifCallback
  alias Sidereon.Validation.Numbers
  alias Sidereon.Validation.OptionKeys

  require Sidereon.NifCallback

  @filter_config_keys [
    :filter_kind,
    :imu_model,
    :imu_to_body_dcm,
    :loose,
    :mechanization,
    :tight,
    :ukf_update_options
  ]
  @imu_model_keys [
    :accel_mps2,
    :accel_bias_mps2,
    :gyro_rps,
    :gyro_bias_rps,
    :accel_scale_misalignment,
    :gyro_scale_misalignment
  ]
  @imu_spec_keys [
    :accel_vrw_mps_sqrt_s,
    :gyro_arw_rad_sqrt_s,
    :accel_bias_instab_mps2,
    :gyro_bias_instab_rps,
    :accel_bias_tau_s,
    :gyro_bias_tau_s,
    :accel_scale_instab_ppm,
    :gyro_scale_instab_ppm
  ]
  @new_imu_simulator_keys [:calibration, :initial_bias, :output, :rate_random_walk, :seed]

  defmodule Filter do
    @moduledoc """
    Opaque native GNSS/INS fusion filter handle.
    """

    @enforce_keys [:handle]
    defstruct [:handle]

    @typedoc "Stateful fusion filter resource."
    @type t :: %__MODULE__{handle: reference()}
  end

  defmodule ImuSample do
    @moduledoc """
    IMU rate or increment sample accepted by the fusion propagator.
    """

    @enforce_keys [:t_j2000_s, :kind]
    defstruct [
      :t_j2000_s,
      :kind,
      :specific_force_mps2,
      :angular_rate_rps,
      :delta_velocity_mps,
      :delta_theta_rad,
      :dt_s
    ]

    @type t :: %__MODULE__{
            t_j2000_s: number(),
            kind: :rate | :increment,
            specific_force_mps2: Fusion.vec3() | nil,
            angular_rate_rps: Fusion.vec3() | nil,
            delta_velocity_mps: Fusion.vec3() | nil,
            delta_theta_rad: Fusion.vec3() | nil,
            dt_s: number() | nil
          }

    @doc """
    Build an IMU rate sample.
    """
    @spec rate(number(), Fusion.vec3(), Fusion.vec3()) :: t()
    def rate(t_j2000_s, specific_force_mps2, angular_rate_rps) do
      %__MODULE__{
        t_j2000_s: t_j2000_s,
        kind: :rate,
        specific_force_mps2: specific_force_mps2,
        angular_rate_rps: angular_rate_rps
      }
    end

    @doc """
    Build an IMU increment sample.
    """
    @spec increment(number(), Fusion.vec3(), Fusion.vec3(), number()) :: t()
    def increment(t_j2000_s, delta_velocity_mps, delta_theta_rad, dt_s) do
      %__MODULE__{
        t_j2000_s: t_j2000_s,
        kind: :increment,
        delta_velocity_mps: delta_velocity_mps,
        delta_theta_rad: delta_theta_rad,
        dt_s: dt_s
      }
    end
  end

  defmodule CorrectedImuIncrement do
    @moduledoc "Coning/sculling-corrected truth IMU increment."

    @enforce_keys [:t_j2000_s, :delta_velocity_mps, :delta_theta_rad, :dt_s]
    defstruct [:t_j2000_s, :delta_velocity_mps, :delta_theta_rad, :dt_s]

    @type t :: %__MODULE__{
            t_j2000_s: number(),
            delta_velocity_mps: Fusion.vec3(),
            delta_theta_rad: Fusion.vec3(),
            dt_s: number()
          }
  end

  defmodule ImuBias do
    @moduledoc "Accelerometer and gyroscope bias state."

    @enforce_keys [:accel_mps2, :gyro_rps]
    defstruct [:accel_mps2, :gyro_rps]
    @type t :: %__MODULE__{accel_mps2: Fusion.vec3(), gyro_rps: Fusion.vec3()}
  end

  defmodule SimulatedImuSequence do
    @moduledoc "Batch IMU samples and the stochastic states used to generate them."

    @enforce_keys [:samples, :bias_history, :rate_random_walk_history]
    defstruct [:samples, :bias_history, :rate_random_walk_history]

    @type t :: %__MODULE__{
            samples: [ImuSample.t()],
            bias_history: [ImuBias.t()],
            rate_random_walk_history: [ImuBias.t()]
          }
  end

  defmodule NavState do
    @moduledoc "ECEF navigation state consumed by the standalone mechanizer."

    @enforce_keys [:t_j2000_s, :position_ecef_m, :velocity_ecef_mps, :attitude_body_to_ecef]
    defstruct [
      :t_j2000_s,
      :position_ecef_m,
      :velocity_ecef_mps,
      :attitude_body_to_ecef,
      accel_bias_mps2: {0.0, 0.0, 0.0},
      gyro_bias_rps: {0.0, 0.0, 0.0}
    ]

    @type t :: %__MODULE__{
            t_j2000_s: number(),
            position_ecef_m: Fusion.vec3(),
            velocity_ecef_mps: Fusion.vec3(),
            attitude_body_to_ecef: Fusion.mat3(),
            accel_bias_mps2: Fusion.vec3(),
            gyro_bias_rps: Fusion.vec3()
          }
  end

  defmodule AttitudeQuaternion do
    @moduledoc "Scalar-first unit quaternion for body-to-ECEF attitude."

    @enforce_keys [:w, :x, :y, :z]
    defstruct [:w, :x, :y, :z]

    @type t :: %__MODULE__{w: float(), x: float(), y: float(), z: float()}
  end

  defmodule ImuSpec do
    @moduledoc "Datasheet-level inertial sensor stochastic parameters."

    @enforce_keys [
      :accel_vrw_mps_sqrt_s,
      :gyro_arw_rad_sqrt_s,
      :accel_bias_instab_mps2,
      :gyro_bias_instab_rps,
      :accel_bias_tau_s,
      :gyro_bias_tau_s
    ]
    defstruct [
      :accel_vrw_mps_sqrt_s,
      :gyro_arw_rad_sqrt_s,
      :accel_bias_instab_mps2,
      :gyro_bias_instab_rps,
      :accel_bias_tau_s,
      :gyro_bias_tau_s,
      :accel_scale_instab_ppm,
      :gyro_scale_instab_ppm
    ]

    @type t :: %__MODULE__{
            accel_vrw_mps_sqrt_s: number(),
            gyro_arw_rad_sqrt_s: number(),
            accel_bias_instab_mps2: number(),
            gyro_bias_instab_rps: number(),
            accel_bias_tau_s: number() | :infinity,
            gyro_bias_tau_s: number() | :infinity,
            accel_scale_instab_ppm: number() | nil,
            gyro_scale_instab_ppm: number() | nil
          }

    @spec datasheet(keyword() | map()) :: t()
    def datasheet(values), do: struct!(__MODULE__, Map.new(values))

    @spec preset(:mems | :tactical | :navigation) :: t()
    def preset(grade), do: struct!(__MODULE__, Fusion.imu_spec(grade))
  end

  defmodule MechanizationConfig do
    @moduledoc "Options for standalone ECEF strapdown propagation."

    use Sidereon.Validation.OptionKeys

    defstruct coning_correction: :off
    @type t :: %__MODULE__{coning_correction: :off}

    @spec new(keyword() | map()) :: t()
    @option_keys {[:coning_correction], other: :strings, raise: true}
    def new(options \\ []), do: struct!(__MODULE__, Map.new(options))
  end

  defmodule StrapdownMechanizer do
    @moduledoc "Stateful standalone ECEF strapdown mechanizer."

    @enforce_keys [:handle]
    defstruct [:handle]

    @type t :: %__MODULE__{handle: reference()}

    @spec new(NavState.t() | map(), keyword() | map()) :: {:ok, t()} | {:error, term()}
    def new(state, opts \\ []) do
      Fusion.new_strapdown_mechanizer(state, opts)
    end

    @spec state(t()) :: {:ok, NavState.t()} | {:error, term()}
    def state(%__MODULE__{handle: handle}), do: Fusion.strapdown_state(handle)

    @spec propagate(t(), ImuSample.t() | map()) :: {:ok, NavState.t()} | {:error, term()}
    def propagate(%__MODULE__{handle: handle}, sample), do: Fusion.strapdown_propagate(handle, sample)
  end

  defmodule ImuSimulator do
    @moduledoc "Stateful deterministic synthetic IMU generator."

    @enforce_keys [:handle]
    defstruct [:handle]

    @type t :: %__MODULE__{handle: reference()}

    @spec new(Fusion.imu_spec(), keyword() | map()) :: {:ok, t()} | {:error, term()}
    def new(spec, opts \\ []) do
      Fusion.new_imu_simulator(spec, opts)
    end

    @spec sample_increment(t(), map()) :: {:ok, ImuSample.t()} | {:error, term()}
    def sample_increment(%__MODULE__{handle: handle}, truth), do: Fusion.simulate_imu_increment(handle, truth)

    @spec bias(t()) :: {:ok, map()} | {:error, term()}
    def bias(%__MODULE__{handle: handle}), do: Fusion.imu_simulator_bias(handle)

    @spec rate_random_walk(t()) :: {:ok, map()} | {:error, term()}
    def rate_random_walk(%__MODULE__{handle: handle}), do: Fusion.imu_simulator_rate_random_walk(handle)
  end

  defmodule GnssFixMeasurement do
    @moduledoc """
    GNSS PVT measurement used by loose-coupled fusion updates.
    """

    use Sidereon.Validation.OptionKeys

    @enforce_keys [:t_j2000_s, :position_ecef_m, :covariance]
    defstruct [
      :t_j2000_s,
      :position_ecef_m,
      :velocity_ecef_mps,
      :covariance,
      satellites_used: 4,
      solution_valid: true,
      fix_status: :single
    ]

    @type t :: %__MODULE__{
            t_j2000_s: number(),
            position_ecef_m: Fusion.vec3(),
            velocity_ecef_mps: Fusion.vec3() | nil,
            covariance: [[number()]],
            satellites_used: non_neg_integer(),
            solution_valid: boolean(),
            fix_status: :single | :float | :fixed | String.t()
          }

    @doc """
    Build a position-only GNSS fix measurement.
    """
    @spec position(number(), Fusion.vec3(), [[number()]], non_neg_integer(), keyword()) :: t()
    @option_keys {[:fix_status, :solution_valid], raise: true}
    def position(t_j2000_s, position_ecef_m, position_covariance_m2, satellites_used, opts \\ []) do
      %__MODULE__{
        t_j2000_s: t_j2000_s,
        position_ecef_m: position_ecef_m,
        covariance: position_covariance_m2,
        satellites_used: satellites_used,
        solution_valid: Keyword.get(opts, :solution_valid, true),
        fix_status: Keyword.get(opts, :fix_status, :single)
      }
    end

    @doc """
    Build a position-velocity GNSS fix measurement.
    """
    @spec position_velocity(
            number(),
            Fusion.vec3(),
            Fusion.vec3(),
            [[number()]],
            non_neg_integer(),
            keyword()
          ) :: t()
    @option_keys {[:fix_status, :solution_valid], raise: true}
    def position_velocity(t_j2000_s, position_ecef_m, velocity_ecef_mps, covariance, satellites_used, opts \\ []) do
      %__MODULE__{
        t_j2000_s: t_j2000_s,
        position_ecef_m: position_ecef_m,
        velocity_ecef_mps: velocity_ecef_mps,
        covariance: covariance,
        satellites_used: satellites_used,
        solution_valid: Keyword.get(opts, :solution_valid, true),
        fix_status: Keyword.get(opts, :fix_status, :single)
      }
    end

    @doc """
    Return the measurement with a different GNSS fix status.
    """
    @spec with_fix_status(t(), :single | :float | :fixed | String.t()) :: t()
    def with_fix_status(%__MODULE__{} = measurement, fix_status), do: %{measurement | fix_status: fix_status}
  end

  defmodule TightRangeRateObservation do
    @moduledoc """
    Doppler-derived range-rate row for one satellite in a tight update.
    """

    @enforce_keys [:measured_range_rate_m_s, :sigma_m_s]
    defstruct [:measured_range_rate_m_s, :sigma_m_s, satellite_clock_drift_m_s: 0.0]

    @type t :: %__MODULE__{
            measured_range_rate_m_s: number(),
            sigma_m_s: number(),
            satellite_clock_drift_m_s: number()
          }

    @doc """
    Build a tight range-rate observation row.
    """
    @spec new(number(), number(), number()) :: t()
    def new(measured_range_rate_m_s, sigma_m_s, satellite_clock_drift_m_s \\ 0.0) do
      %__MODULE__{
        measured_range_rate_m_s: measured_range_rate_m_s,
        sigma_m_s: sigma_m_s,
        satellite_clock_drift_m_s: satellite_clock_drift_m_s
      }
    end
  end

  defmodule TightCarrierPhaseObservation do
    @moduledoc """
    Carrier-phase range row with a caller-supplied float ambiguity.
    """

    @enforce_keys [:phase_range_m, :sigma_m, :float_ambiguity_m]
    defstruct [:phase_range_m, :sigma_m, :float_ambiguity_m]

    @type t :: %__MODULE__{
            phase_range_m: number(),
            sigma_m: number(),
            float_ambiguity_m: number()
          }

    @doc """
    Build a tight carrier-phase observation row.
    """
    @spec new(number(), number(), number()) :: t()
    def new(phase_range_m, sigma_m, float_ambiguity_m) do
      %__MODULE__{phase_range_m: phase_range_m, sigma_m: sigma_m, float_ambiguity_m: float_ambiguity_m}
    end
  end

  defmodule TightGnssObservation do
    @moduledoc """
    Raw GNSS observation for one satellite in a tight update.
    """

    use Sidereon.Validation.OptionKeys

    @enforce_keys [:satellite_id, :pseudorange_m, :pseudorange_sigma_m]
    defstruct [
      :satellite_id,
      :pseudorange_m,
      :pseudorange_sigma_m,
      :range_rate,
      :carrier_phase,
      ionosphere_delay_m: 0.0,
      troposphere_delay_m: 0.0
    ]

    @type t :: %__MODULE__{
            satellite_id: String.t(),
            pseudorange_m: number(),
            pseudorange_sigma_m: number(),
            range_rate: TightRangeRateObservation.t() | map() | nil,
            carrier_phase: TightCarrierPhaseObservation.t() | map() | nil,
            ionosphere_delay_m: number(),
            troposphere_delay_m: number()
          }

    @doc """
    Build a tight GNSS observation.
    """
    @spec new(String.t(), number(), number(), keyword()) :: t()
    @option_keys {[:carrier_phase, :ionosphere_delay_m, :range_rate, :troposphere_delay_m], raise: true}
    def new(satellite_id, pseudorange_m, pseudorange_sigma_m, opts \\ []) do
      %__MODULE__{
        satellite_id: satellite_id,
        pseudorange_m: pseudorange_m,
        pseudorange_sigma_m: pseudorange_sigma_m,
        range_rate: Keyword.get(opts, :range_rate),
        carrier_phase: Keyword.get(opts, :carrier_phase),
        ionosphere_delay_m: Keyword.get(opts, :ionosphere_delay_m, 0.0),
        troposphere_delay_m: Keyword.get(opts, :troposphere_delay_m, 0.0)
      }
    end
  end

  defmodule TightGnssEpoch do
    @moduledoc """
    One receiver epoch of raw GNSS observations for a tight update.
    """

    @enforce_keys [:t_j2000_s, :observations]
    defstruct [:t_j2000_s, :observations]

    @type t :: %__MODULE__{
            t_j2000_s: number(),
            observations: [TightGnssObservation.t() | map()]
          }

    @doc """
    Build a tight GNSS observation epoch.
    """
    @spec new(number(), [TightGnssObservation.t() | map()]) :: t()
    def new(t_j2000_s, observations), do: %__MODULE__{t_j2000_s: t_j2000_s, observations: observations}

    @doc """
    Return the number of observations in the epoch.
    """
    @spec observation_count(t()) :: non_neg_integer()
    def observation_count(%__MODULE__{observations: observations}), do: length(observations)
  end

  defmodule TimeSyncHistoryConfig do
    @moduledoc """
    Retained-history limits for bounded-latency time synchronization.

    A field left at `nil` takes the default of `sidereon-core`:
    `imu_capacity` `256`, `checkpoint_capacity` `64`.
    """

    defstruct imu_capacity: nil, checkpoint_capacity: nil

    @type t :: %__MODULE__{
            imu_capacity: pos_integer() | nil,
            checkpoint_capacity: pos_integer() | nil
          }

    @doc """
    Build time-sync retained-history limits.
    """
    @spec new(pos_integer() | nil, pos_integer() | nil) :: t()
    def new(imu_capacity \\ nil, checkpoint_capacity \\ nil) do
      %__MODULE__{imu_capacity: imu_capacity, checkpoint_capacity: checkpoint_capacity}
    end
  end

  defmodule VelocityMatchState do
    @moduledoc """
    One position and velocity sample used by outage velocity matching.
    """

    @enforce_keys [:t_j2000_s, :position_ecef_m, :velocity_ecef_mps]
    defstruct [:t_j2000_s, :position_ecef_m, :velocity_ecef_mps]

    @type t :: %__MODULE__{
            t_j2000_s: number(),
            position_ecef_m: Fusion.vec3(),
            velocity_ecef_mps: Fusion.vec3()
          }

    @doc """
    Build a velocity-match outage state.
    """
    @spec new(number(), Fusion.vec3(), Fusion.vec3()) :: t()
    def new(t_j2000_s, position_ecef_m, velocity_ecef_mps) do
      %__MODULE__{t_j2000_s: t_j2000_s, position_ecef_m: position_ecef_m, velocity_ecef_mps: velocity_ecef_mps}
    end
  end

  defmodule VelocityMatchingConfig do
    @moduledoc """
    Endpoint velocity matching settings for one GNSS outage.
    """

    @enforce_keys [:max_outage_duration_s]
    defstruct [:max_outage_duration_s]

    @type t :: %__MODULE__{max_outage_duration_s: number()}

    @doc """
    Build velocity-matching settings.
    """
    @spec new(number()) :: t()
    def new(max_outage_duration_s), do: %__MODULE__{max_outage_duration_s: max_outage_duration_s}
  end

  defmodule FusionRtsEpoch do
    @moduledoc """
    One recorded GNSS/INS fusion epoch for RTS smoothing.
    """

    @enforce_keys [:t_j2000_s, :predicted, :updated, :transition_from_previous]
    defstruct [:t_j2000_s, :predicted, :updated, :transition_from_previous]

    @type t :: %__MODULE__{
            t_j2000_s: float(),
            predicted: map(),
            updated: map(),
            transition_from_previous: [[float()]] | nil
          }
  end

  defmodule FusionRtsHistory do
    @moduledoc """
    Recorded forward-pass history accepted by the fusion RTS smoother.
    """

    alias Sidereon.GNSS.Fusion.FusionRtsEpoch
    alias Sidereon.NIF

    @enforce_keys [:handle]
    defstruct [:handle]

    @type t :: %__MODULE__{handle: reference()}

    @doc """
    Return the number of recorded epochs.
    """
    @spec epoch_count(t()) :: non_neg_integer()
    def epoch_count(%__MODULE__{handle: handle}), do: NIF.fusion_rts_history_epoch_count(handle)

    @doc """
    Return recorded epochs as structs.
    """
    @spec epochs(t()) :: [FusionRtsEpoch.t()]
    def epochs(%__MODULE__{handle: handle}) do
      handle
      |> NIF.fusion_rts_history_epochs()
      |> Enum.map(&struct(FusionRtsEpoch, &1))
    end
  end

  defmodule FusionRtsHistoryBuilder do
    @moduledoc """
    Builder for a recorded GNSS/INS fusion forward pass.
    """

    alias Sidereon.GNSS.Fusion.Filter
    alias Sidereon.GNSS.Fusion.FusionRtsHistory
    alias Sidereon.NIF

    @enforce_keys [:handle]
    defstruct [:handle]

    @type t :: %__MODULE__{handle: reference()}

    @doc """
    Start an empty recorded history builder.
    """
    @spec new() :: t()
    def new, do: %__MODULE__{handle: NIF.fusion_rts_history_builder_new()}

    @doc """
    Start a recorded history from the filter's current checkpoint.
    """
    @spec from_filter(Filter.t()) :: {:ok, t()} | {:error, term()}
    def from_filter(%Filter{handle: handle}) do
      case NIF.fusion_rts_history_builder_from_filter(handle) do
        {:ok, history} when is_reference(history) -> {:ok, %__MODULE__{handle: history}}
        {:error, _reason} = err -> err
      end
    end

    @doc """
    Finish the builder and return a smoothing-ready history.
    """
    @spec finish(t()) :: {:ok, FusionRtsHistory.t()} | {:error, term()}
    def finish(%__MODULE__{handle: handle}) do
      case NIF.fusion_rts_history_builder_finish(handle) do
        {:ok, history} when is_reference(history) -> {:ok, %FusionRtsHistory{handle: history}}
        {:error, _reason} = err -> err
      end
    end
  end

  defmodule SmoothedFusionEpoch do
    @moduledoc """
    One fixed-interval smoothed GNSS/INS fusion epoch.
    """

    @enforce_keys [:t_j2000_s, :snapshot, :error_state_correction, :covariance, :rts_gain_to_next]
    defstruct [:t_j2000_s, :snapshot, :error_state_correction, :covariance, :rts_gain_to_next]

    @type t :: %__MODULE__{
            t_j2000_s: float(),
            snapshot: map(),
            error_state_correction: [float()],
            covariance: [[float()]],
            rts_gain_to_next: [[float()]] | nil
          }
  end

  defmodule SmoothedFusionTrajectory do
    @moduledoc """
    Fixed-interval RTS-smoothed GNSS/INS fusion trajectory.
    """

    alias Sidereon.GNSS.Fusion.SmoothedFusionEpoch
    alias Sidereon.NIF

    @enforce_keys [:handle]
    defstruct [:handle]

    @type t :: %__MODULE__{handle: reference()}

    @doc """
    Return the number of smoothed epochs.
    """
    @spec epoch_count(t()) :: non_neg_integer()
    def epoch_count(%__MODULE__{handle: handle}), do: NIF.fusion_smoothed_trajectory_epoch_count(handle)

    @doc """
    Return smoothed epochs as structs.
    """
    @spec epochs(t()) :: [SmoothedFusionEpoch.t()]
    def epochs(%__MODULE__{handle: handle}) do
      handle
      |> NIF.fusion_smoothed_trajectory_epochs()
      |> Enum.map(&struct(SmoothedFusionEpoch, &1))
    end
  end

  @typedoc "Three-vector in ECEF or body axes, depending on field name."
  @type vec3 :: {number(), number(), number()} | [number()]

  @typedoc "Three-by-three row-major matrix."
  @type mat3 :: [vec3()]

  @typedoc "Unit quaternion in scalar-first component order."
  @type attitude_quaternion :: AttitudeQuaternion.t() | {number(), number(), number(), number()}

  @typedoc "Initial closed-loop INS state and covariance."
  @type filter_state :: map()

  @typedoc "IMU specification map accepted by `filter_config/2`."
  @type imu_spec :: ImuSpec.t() | map() | :mems | :tactical | :navigation

  @typedoc "Fusion filter configuration map."
  @type filter_config :: map()

  @typedoc "IMU sample accepted by `propagate/2`."
  @type imu_sample :: ImuSample.t() | map()

  @typedoc "Loose GNSS position or position-velocity fix."
  @type loose_measurement :: GnssFixMeasurement.t() | map()

  @typedoc "Tight GNSS raw-observation epoch."
  @type tight_epoch :: TightGnssEpoch.t() | map()

  @typedoc "One position and velocity sample used by outage velocity matching."
  @type velocity_match_state :: VelocityMatchState.t() | map()
  @type inertial_error ::
          {:invalid_input, String.t(), String.t()}
          | :non_monotonic_sample
          | :singular_calibration
          | :degenerate_attitude

  @doc """
  Return a strapdown mechanization config.

  The current core surface exposes `:off` coning correction.
  """
  @spec strapdown_config(keyword() | map()) :: map()
  @option_keys {[:coning_correction], other: :strings, raise: true}
  def strapdown_config(opts \\ []) do
    %{coning_correction: field(opts, :coning_correction, :off)}
  end

  @doc "Return WGS84 normal-gravity magnitude at geodetic latitude and height."
  @spec normal_gravity_mps2(number(), number()) :: {:ok, float()} | {:error, inertial_error()}
  def normal_gravity_mps2(lat_rad, height_m) when is_number(lat_rad) and is_number(height_m) do
    inertial_result(NIF.inertial_normal_gravity_mps2(lat_rad / 1.0, height_m / 1.0))
  rescue
    error in ErlangError -> NifCall.error(error, __STACKTRACE__, :inertial_normal_gravity_mps2)
  end

  @doc "Return the WGS84 normal-gravity vector at an ECEF position."
  @spec gravity_ecef_mps2(vec3()) :: {:ok, vec3()} | {:error, inertial_error()}
  def gravity_ecef_mps2(position_ecef_m) do
    [x, y, z] = vec3(position_ecef_m)
    inertial_result(NIF.inertial_gravity_ecef_mps2({x, y, z}))
  rescue
    error in ErlangError -> NifCall.error(error, __STACKTRACE__, :inertial_gravity_ecef_mps2)
  end

  @doc "Return a first-order Gauss-Markov bias decay factor."
  @spec gauss_markov_bias_decay(number(), number() | :infinity | nil) ::
          {:ok, float()} | {:error, inertial_error()}
  def gauss_markov_bias_decay(dt_s, tau_s) when is_number(dt_s) do
    inertial_result(NIF.inertial_gauss_markov_bias_decay(dt_s / 1.0, tau_float(tau_s)))
  rescue
    error in ErlangError -> NifCall.error(error, __STACKTRACE__, :inertial_gauss_markov_bias_decay)
  end

  @doc "Return the Gauss-Markov bias variance increment over a time interval."
  @spec gauss_markov_bias_variance_increment(number(), number(), number() | :infinity | nil) ::
          {:ok, float()} | {:error, inertial_error()}
  def gauss_markov_bias_variance_increment(instability, dt_s, tau_s) when is_number(instability) and is_number(dt_s) do
    inertial_result(
      NIF.inertial_gauss_markov_bias_variance_increment(
        instability / 1.0,
        dt_s / 1.0,
        tau_float(tau_s)
      )
    )
  rescue
    error in ErlangError ->
      NifCall.error(error, __STACKTRACE__, :inertial_gauss_markov_bias_variance_increment)
  end

  @doc "Convert a body-to-ECEF direction cosine matrix to a normalized quaternion."
  @spec attitude_quaternion_from_dcm(mat3()) ::
          {:ok, AttitudeQuaternion.t()} | {:error, inertial_error()}
  def attitude_quaternion_from_dcm(dcm) do
    dcm
    |> matrix()
    |> NIF.inertial_quaternion_from_dcm()
    |> inertial_result(fn {w, x, y, z} -> %AttitudeQuaternion{w: w, x: x, y: y, z: z} end)
  rescue
    error in ErlangError -> NifCall.error(error, __STACKTRACE__, :inertial_quaternion_from_dcm)
  end

  @doc "Read a navigation state's body-to-ECEF attitude as a normalized quaternion."
  @spec nav_state_attitude_quaternion(NavState.t() | map()) ::
          {:ok, AttitudeQuaternion.t()} | {:error, inertial_error()}
  def nav_state_attitude_quaternion(state), do: attitude_quaternion_from_dcm(field!(state, :attitude_body_to_ecef))

  @doc "Read a navigation state's attitude as yaw, pitch, and roll in radians."
  @spec nav_state_attitude_yaw_pitch_roll_rad(NavState.t() | map()) ::
          {:ok, vec3()} | {:error, inertial_error()}
  def nav_state_attitude_yaw_pitch_roll_rad(state),
    do: attitude_yaw_pitch_roll_rad(field!(state, :attitude_body_to_ecef))

  @doc "Convert a scalar-first quaternion to its body-to-ECEF direction cosine matrix."
  @spec attitude_dcm_from_quaternion(attitude_quaternion()) ::
          {:ok, mat3()} | {:error, inertial_error()}
  def attitude_dcm_from_quaternion(quaternion) do
    quaternion
    |> quaternion_values()
    |> NIF.inertial_dcm_from_quaternion()
    |> inertial_result(fn matrix -> Enum.map(matrix, &List.to_tuple/1) end)
  rescue
    error in ErlangError -> NifCall.error(error, __STACKTRACE__, :inertial_dcm_from_quaternion)
  end

  @doc "Return yaw, pitch, and roll in radians for a body-to-ECEF matrix."
  @spec attitude_yaw_pitch_roll_rad(mat3()) :: {:ok, vec3()} | {:error, term()}
  def attitude_yaw_pitch_roll_rad(dcm) do
    dcm |> matrix() |> NIF.inertial_yaw_pitch_roll_rad() |> inertial_result()
  rescue
    error in ErlangError -> NifCall.error(error, __STACKTRACE__, :inertial_yaw_pitch_roll_rad)
  end

  @doc """
  Make a body-to-ECEF matrix orthonormal and right-handed again.

  The first column keeps its direction, and the second keeps the plane that it spans with
  the first.
  """
  @spec reorthonormalize_dcm(mat3()) :: {:ok, mat3()} | {:error, term()}
  def reorthonormalize_dcm(dcm) do
    with {:ok, dcm} <- matrix_of(dcm, "dcm"),
         do: dcm |> NIF.inertial_reorthonormalize_dcm() |> inertial_result(&dcm_rows/1)
  rescue
    error in ErlangError -> NifCall.error(error, __STACKTRACE__, :inertial_reorthonormalize_dcm)
  end

  @doc """
  The rotation matrix of a rotation vector: a right-handed turn about its direction by its
  length in radians, as the mechanization applies an increment of the angles.
  """
  @spec rodrigues_delta_dcm(vec3()) :: {:ok, mat3()} | {:error, term()}
  def rodrigues_delta_dcm(delta_theta_rad) do
    with {:ok, vector} <- vector3_of(delta_theta_rad, "delta_theta_rad"),
         do: vector |> List.to_tuple() |> NIF.inertial_rodrigues_delta_dcm() |> inertial_result(&dcm_rows/1)
  rescue
    error in ErlangError -> NifCall.error(error, __STACKTRACE__, :inertial_rodrigues_delta_dcm)
  end

  defp dcm_rows(rows), do: Enum.map(rows, &List.to_tuple/1)

  @doc "Create a standalone ECEF strapdown mechanizer from a navigation state."
  @spec new_strapdown_mechanizer(NavState.t() | map(), keyword() | map()) ::
          {:ok, StrapdownMechanizer.t()} | {:error, term()}
  @option_keys {[:imu_model, :mechanization], other: :strings}
  def new_strapdown_mechanizer(state, opts \\ []) do
    with {:ok, opts} <- nested_keys(opts, imu_model: @imu_model_keys, mechanization: [:coning_correction]),
         do: strapdown_mechanizer(state, opts)
  end

  defp strapdown_mechanizer(state, opts) do
    nominal = field(state, :nominal, state)

    state_term = %{
      t_j2000_s: field!(nominal, :t_j2000_s) / 1.0,
      position_ecef_m: vec3(field!(nominal, :position_ecef_m)),
      velocity_ecef_mps: vec3(field!(nominal, :velocity_ecef_mps)),
      attitude_body_to_ecef: mat3(field!(nominal, :attitude_body_to_ecef)),
      accel_bias_mps2: vec3(field(nominal, :accel_bias_mps2, {0.0, 0.0, 0.0})),
      gyro_bias_rps: vec3(field(nominal, :gyro_bias_rps, {0.0, 0.0, 0.0}))
    }

    model = opts |> field(:imu_model, %{}) |> normalize_imu_model() |> imu_model_term()
    config = opts |> field(:mechanization, %{}) |> strapdown_config() |> Map.update!(:coning_correction, &label/1)

    case NIF.fusion_strapdown_new(state_term, model, config) do
      {:ok, handle} -> {:ok, %StrapdownMechanizer{handle: handle}}
      error -> error
    end
  rescue
    error in ErlangError -> NifCall.error(error, __STACKTRACE__, :fusion_strapdown_new)
  end

  @doc "Return the current standalone mechanizer navigation state."
  @spec strapdown_state(reference()) :: {:ok, NavState.t()} | {:error, term()}
  def strapdown_state(handle) do
    case NIF.fusion_strapdown_state(handle) do
      {:ok, state} -> {:ok, struct(NavState, state)}
      error -> error
    end
  rescue
    error in ErlangError -> NifCall.error(error, __STACKTRACE__, :fusion_strapdown_state)
  end

  @doc "Propagate a standalone mechanizer by one IMU sample."
  @spec strapdown_propagate(reference(), ImuSample.t() | map()) ::
          {:ok, NavState.t()} | {:error, term()}
  def strapdown_propagate(handle, sample) do
    case NIF.fusion_strapdown_propagate(handle, imu_sample_term(sample)) do
      {:ok, state} -> {:ok, struct(NavState, state)}
      error -> error
    end
  rescue
    error in ErlangError -> NifCall.error(error, __STACKTRACE__, :fusion_strapdown_propagate)
  end

  @doc "Create a deterministic stateful IMU simulator."
  @spec new_imu_simulator(imu_spec(), keyword() | map()) ::
          {:ok, ImuSimulator.t()} | {:error, term()}
  @option_keys {@new_imu_simulator_keys, other: :strings}
  def new_imu_simulator(spec, opts \\ []) do
    with {:ok, opts} <- simulator_keys(opts), do: imu_simulator(spec, imu_simulation_options_term(opts))
  end

  defp imu_simulator(spec, options) do
    case NIF.fusion_imu_simulator_new(imu_spec_term(imu_spec(spec)), options) do
      {:ok, handle} -> {:ok, %ImuSimulator{handle: handle}}
      error -> error
    end
  rescue
    error in ErlangError -> NifCall.error(error, __STACKTRACE__, :fusion_imu_simulator_new)
  end

  @doc "Generate one simulated sample from a truth IMU increment."
  @spec simulate_imu_increment(reference(), map()) :: {:ok, ImuSample.t()} | {:error, term()}
  def simulate_imu_increment(handle, truth) do
    truth_term = %{
      t_j2000_s: field!(truth, :t_j2000_s) / 1.0,
      delta_velocity_mps: vec3(field!(truth, :delta_velocity_mps)),
      delta_theta_rad: vec3(field!(truth, :delta_theta_rad)),
      dt_s: field!(truth, :dt_s) / 1.0
    }

    case NIF.fusion_imu_simulator_sample_increment(handle, truth_term) do
      {:ok, sample} -> {:ok, sample_from_term(sample)}
      error -> error
    end
  rescue
    error in ErlangError -> NifCall.error(error, __STACKTRACE__, :fusion_imu_simulator_sample_increment)
  end

  @doc "Return the simulator's current Gauss-Markov bias state."
  @spec imu_simulator_bias(reference()) :: {:ok, map()} | {:error, term()}
  def imu_simulator_bias(handle), do: NIF.fusion_imu_simulator_bias(handle)

  @doc "Return the simulator's current rate-random-walk state."
  @spec imu_simulator_rate_random_walk(reference()) :: {:ok, map()} | {:error, term()}
  def imu_simulator_rate_random_walk(handle), do: NIF.fusion_imu_simulator_rate_random_walk(handle)

  @doc "Reconstruct the mechanization-consistent truth increment between two navigation states."
  @spec true_imu_increment_between(NavState.t() | map(), NavState.t() | map()) ::
          {:ok, CorrectedImuIncrement.t()} | {:error, term()}
  def true_imu_increment_between(start_state, end_state) do
    case NIF.fusion_true_imu_increment_between(nav_state_term(start_state), nav_state_term(end_state)) do
      {:ok, increment} -> {:ok, struct(CorrectedImuIncrement, increment)}
      error -> error
    end
  rescue
    error in ErlangError -> NifCall.error(error, __STACKTRACE__, :fusion_true_imu_increment_between)
  end

  @doc "Generate a batch of samples from a navigation-state truth trajectory."
  @spec simulate_imu_samples([NavState.t() | map()], imu_spec(), keyword() | map()) ::
          {:ok, SimulatedImuSequence.t()} | {:error, term()}
  @option_keys {@new_imu_simulator_keys, other: :strings}
  def simulate_imu_samples(trajectory, spec, opts \\ []) when is_list(trajectory) do
    with {:ok, opts} <- simulator_keys(opts),
         {:ok, sequence} <-
           NIF.fusion_simulate_imu_samples(
             Enum.map(trajectory, &nav_state_term/1),
             imu_spec_term(imu_spec(spec)),
             imu_simulation_options_term(opts)
           ) do
      {:ok, simulated_sequence_from_term(sequence)}
    end
  rescue
    error in ErlangError -> NifCall.error(error, __STACKTRACE__, :fusion_simulate_imu_samples)
  end

  @doc "Generate a batch of samples from explicit corrected truth increments."
  @spec simulate_imu_samples_from_increments([CorrectedImuIncrement.t() | map()], imu_spec(), keyword() | map()) ::
          {:ok, SimulatedImuSequence.t()} | {:error, term()}
  @option_keys {@new_imu_simulator_keys, other: :strings}
  def simulate_imu_samples_from_increments(increments, spec, opts \\ []) when is_list(increments) do
    terms = Enum.map(increments, &corrected_increment_term/1)

    with {:ok, opts} <- simulator_keys(opts),
         {:ok, sequence} <-
           NIF.fusion_simulate_imu_samples_from_increments(
             terms,
             imu_spec_term(imu_spec(spec)),
             imu_simulation_options_term(opts)
           ) do
      {:ok, simulated_sequence_from_term(sequence)}
    end
  rescue
    error in ErlangError -> NifCall.error(error, __STACKTRACE__, :fusion_simulate_imu_samples_from_increments)
  end

  @doc """
  Return an IMU stochastic specification.

  Presets are `:mems`, `:tactical`, and `:navigation`. A map is passed through
  after numeric normalization.
  """
  @spec imu_spec(imu_spec()) :: map()
  def imu_spec(%ImuSpec{} = spec), do: spec |> Map.from_struct() |> imu_spec()

  def imu_spec(grade) when grade in [:mems, :tactical, :navigation] do
    case NIF.fusion_imu_spec_preset(Atom.to_string(grade)) do
      {:ok, spec} -> spec
      {:error, reason} -> raise ArgumentError, "invalid IMU preset #{inspect(grade)}: #{inspect(reason)}"
    end
  end

  def imu_spec(spec) when is_map(spec) or is_list(spec) do
    keys!(spec, @imu_spec_keys)

    %{
      accel_vrw_mps_sqrt_s: field!(spec, :accel_vrw_mps_sqrt_s) / 1.0,
      gyro_arw_rad_sqrt_s: field!(spec, :gyro_arw_rad_sqrt_s) / 1.0,
      accel_bias_instab_mps2: field!(spec, :accel_bias_instab_mps2) / 1.0,
      gyro_bias_instab_rps: field!(spec, :gyro_bias_instab_rps) / 1.0,
      accel_bias_tau_s: tau_float(field!(spec, :accel_bias_tau_s)),
      gyro_bias_tau_s: tau_float(field!(spec, :gyro_bias_tau_s)),
      accel_scale_instab_ppm: optional_float(field(spec, :accel_scale_instab_ppm, nil)),
      gyro_scale_instab_ppm: optional_float(field(spec, :gyro_scale_instab_ppm, nil))
    }
  end

  @doc """
  Build a fusion filter config from an IMU spec and options.

  `spec` is `:mems`, `:tactical`, `:navigation` or the values of the sensor. Which
  sensor it is decides how far the filter trusts it, so there is no default.

  Options include `:filter_kind` (`:ekf` or `:ukf`), `:mechanization`,
  `:loose`, `:tight`, `:imu_model`, `:imu_to_body_dcm`, and
  `:ukf_update_options`. Loose config may include `:fix_status_weighting`,
  `:measurement_reweighting`, `:prediction_adaptation`, `:stationary_updates`,
  and `:non_holonomic`. EKF and UKF update options accept
  `:joint_innovation_gate_probability`, a false-alarm probability. When set,
  correction reports include `:joint_innovation_gate` with the statistic,
  degrees of freedom, threshold, probability and acceptance verdict.
  For EKF filters, set gate options in `:loose` or `:tight` under
  `:update_options`. For UKF filters, set them in `:ukf_update_options`.
  Per-row and joint gates are mutually exclusive, and the probability must
  be finite and strictly between zero and one. Non-default options for the
  other filter kind are refused.
  """
  @spec filter_config(imu_spec(), keyword() | map()) :: filter_config()
  @option_keys {@filter_config_keys, other: :strings, raise: true}
  def filter_config(spec, opts \\ []) do
    %{
      imu_spec: imu_spec(spec),
      filter_kind: field(opts, :filter_kind, :ekf),
      imu_model: normalize_imu_model(field(opts, :imu_model, %{})),
      imu_to_body_dcm: mat3(field(opts, :imu_to_body_dcm, identity3())),
      mechanization: strapdown_config(field(opts, :mechanization, %{})),
      loose: normalize_loose_config(field(opts, :loose, %{})),
      tight: normalize_tight_config(field(opts, :tight, %{})),
      ukf_update_options: normalize_ukf_options(field(opts, :ukf_update_options, %{}))
    }
  end

  @doc """
  Return per-fix-status sigma multipliers for loose GNSS updates.
  """
  @spec gnss_fix_status_weighting(keyword() | map()) :: map()
  @option_keys {[:fixed_sigma_multiplier, :float_sigma_multiplier, :single_sigma_multiplier],
                other: :strings, raise: true}
  def gnss_fix_status_weighting(opts \\ []) do
    %{
      single_sigma_multiplier: field(opts, :single_sigma_multiplier, 1.0) / 1.0,
      float_sigma_multiplier: field(opts, :float_sigma_multiplier, 1.0) / 1.0,
      fixed_sigma_multiplier: field(opts, :fixed_sigma_multiplier, 1.0) / 1.0
    }
  end

  @doc """
  Return windowed IMU thresholds for stationary update detection.
  """
  @spec stationary_detector_config(keyword() | map()) :: map()
  @option_keys {[:max_body_rate_wrt_ecef_norm_rps, :max_specific_force_norm_error_mps2, :window_len],
                other: :strings, raise: true}
  def stationary_detector_config(opts) do
    %{
      window_len: field!(opts, :window_len),
      max_specific_force_norm_error_mps2: field!(opts, :max_specific_force_norm_error_mps2) / 1.0,
      max_body_rate_wrt_ecef_norm_rps: field!(opts, :max_body_rate_wrt_ecef_norm_rps) / 1.0
    }
  end

  @doc """
  Return zero-velocity and zero-angular-rate stationary update settings.
  """
  @spec stationary_update_config(keyword() | map()) :: map()
  @option_keys {[:detector, :zero_angular_rate_sigma_rps, :zero_velocity_sigma_mps], other: :strings, raise: true}
  def stationary_update_config(opts) do
    %{
      detector: stationary_detector_config(field!(opts, :detector)),
      zero_velocity_sigma_mps: field!(opts, :zero_velocity_sigma_mps) / 1.0,
      zero_angular_rate_sigma_rps: field!(opts, :zero_angular_rate_sigma_rps) / 1.0
    }
  end

  @doc """
  Return wheeled-vehicle lateral and vertical velocity constraint settings.
  """
  @spec non_holonomic_constraint_config(keyword() | map()) :: map()
  @option_keys {[
                  :lateral_velocity_sigma_mps,
                  :max_body_rate_wrt_ecef_norm_rps,
                  :min_speed_mps,
                  :vertical_velocity_sigma_mps
                ], other: :strings, raise: true}
  def non_holonomic_constraint_config(opts) do
    %{
      lateral_velocity_sigma_mps: field!(opts, :lateral_velocity_sigma_mps) / 1.0,
      vertical_velocity_sigma_mps: field!(opts, :vertical_velocity_sigma_mps) / 1.0,
      min_speed_mps: field!(opts, :min_speed_mps) / 1.0,
      max_body_rate_wrt_ecef_norm_rps: field!(opts, :max_body_rate_wrt_ecef_norm_rps) / 1.0
    }
  end

  @doc """
  Return endpoint velocity matching settings for one GNSS outage.
  """
  @spec velocity_matching_config(keyword() | map()) :: map()
  @option_keys {[:max_outage_duration_s], other: :strings, raise: true}
  def velocity_matching_config(opts) do
    %{max_outage_duration_s: field!(opts, :max_outage_duration_s) / 1.0}
  end

  @doc """
  Return standard IGG-III measurement reweighting settings for loose updates.
  """
  @spec igg_iii_measurement_reweighting(keyword() | map()) :: map()
  @option_keys {[:k0_sigma, :k1_sigma], other: :strings, raise: true}
  def igg_iii_measurement_reweighting(opts \\ []) do
    %{k0_sigma: field(opts, :k0_sigma, 2.0) / 1.0, k1_sigma: field(opts, :k1_sigma, 5.0) / 1.0}
  end

  @doc """
  Return standard Yang predicted-covariance adaptation settings for loose updates.
  """
  @spec yang_prediction_adaptive_factor(keyword() | map()) :: map()
  @option_keys {[:outlier_gate_probability, :threshold], other: :strings, raise: true}
  def yang_prediction_adaptive_factor(opts \\ []) do
    %{
      threshold: field(opts, :threshold, 1.0) / 1.0,
      outlier_gate_probability: field(opts, :outlier_gate_probability, 0.99) / 1.0
    }
  end

  @doc """
  Build a new stateful filter.
  """
  @spec new(filter_state(), filter_config()) :: {:ok, Filter.t()} | {:error, term()}
  def new(state, config) do
    case NIF.fusion_new(state_term(state), config_term(config)) do
      {:ok, handle} when is_reference(handle) -> {:ok, %Filter{handle: handle}}
      {:error, _reason} = err -> err
    end
  end

  @doc """
  Alias for `new/2` matching the Python `InertialFilter.with_config` constructor.
  """
  @spec with_config(filter_state(), filter_config()) :: {:ok, Filter.t()} | {:error, term()}
  def with_config(state, config), do: new(state, config)

  @doc """
  Restore a new stateful filter from versioned fusion state bytes.
  """
  @spec from_state_bytes(binary(), filter_config()) :: {:ok, Filter.t()} | {:error, term()}
  def from_state_bytes(bytes, config) when is_binary(bytes) do
    case NIF.fusion_from_state_bytes(bytes, config_term(config)) do
      {:ok, handle} when is_reference(handle) -> {:ok, %Filter{handle: handle}}
      {:error, _reason} = err -> err
    end
  end

  @doc """
  Alias for `from_state_bytes/2` matching Python's encoded-state constructor.
  """
  @spec from_encoded_state(binary(), filter_config()) :: {:ok, Filter.t()} | {:error, term()}
  def from_encoded_state(bytes, config), do: from_state_bytes(bytes, config)

  @doc """
  Return the current closed-loop filter state.
  """
  @spec state(Filter.t()) :: {:ok, map()} | {:error, term()}
  def state(%Filter{handle: handle}), do: NIF.fusion_state(handle)

  @doc """
  Propagate the filter by one IMU sample.
  """
  @spec propagate(Filter.t(), imu_sample()) :: {:ok, map()} | {:error, term()}
  def propagate(%Filter{handle: handle}, sample), do: NIF.fusion_propagate(handle, imu_sample_term(sample))

  @doc """
  Propagate the filter by one IMU sample and record the transition for RTS smoothing.
  """
  @spec propagate_recorded(Filter.t(), imu_sample(), FusionRtsHistoryBuilder.t()) :: {:ok, map()} | {:error, term()}
  def propagate_recorded(%Filter{handle: handle}, sample, %FusionRtsHistoryBuilder{handle: history}) do
    NIF.fusion_propagate_recorded(handle, imu_sample_term(sample), history)
  end

  @doc """
  Apply a loose GNSS position or position-velocity fix at the current filter epoch.
  """
  @spec update_loose(Filter.t(), loose_measurement()) :: {:ok, map()} | {:error, term()}
  def update_loose(%Filter{handle: handle}, measurement) do
    NIF.fusion_update_loose(handle, loose_measurement_term(measurement))
  end

  @doc """
  Apply a loose GNSS fix and record before/after checkpoints for RTS smoothing.
  """
  @spec update_loose_recorded(Filter.t(), loose_measurement(), FusionRtsHistoryBuilder.t()) ::
          {:ok, map()} | {:error, term()}
  def update_loose_recorded(%Filter{handle: handle}, measurement, %FusionRtsHistoryBuilder{handle: history}) do
    NIF.fusion_update_loose_recorded(handle, loose_measurement_term(measurement), history)
  end

  @doc """
  Apply configured stationary zero-velocity and zero-angular-rate constraints.
  """
  @spec update_stationary(Filter.t()) :: {:ok, map() | nil} | {:error, term()}
  def update_stationary(%Filter{handle: handle}), do: NIF.fusion_update_stationary(handle)

  @doc """
  Apply configured stationary constraints and record checkpoints when applied.
  """
  @spec update_stationary_recorded(Filter.t(), FusionRtsHistoryBuilder.t()) ::
          {:ok, map() | nil} | {:error, term()}
  def update_stationary_recorded(%Filter{handle: handle}, %FusionRtsHistoryBuilder{handle: history}) do
    NIF.fusion_update_stationary_recorded(handle, history)
  end

  @doc """
  Apply configured non-holonomic vehicle constraints.
  """
  @spec update_non_holonomic(Filter.t()) :: {:ok, map() | nil} | {:error, term()}
  def update_non_holonomic(%Filter{handle: handle}), do: NIF.fusion_update_non_holonomic(handle)

  @doc """
  Apply configured non-holonomic constraints and record checkpoints when applied.
  """
  @spec update_non_holonomic_recorded(Filter.t(), FusionRtsHistoryBuilder.t()) ::
          {:ok, map() | nil} | {:error, term()}
  def update_non_holonomic_recorded(%Filter{handle: handle}, %FusionRtsHistoryBuilder{handle: history}) do
    NIF.fusion_update_non_holonomic_recorded(handle, history)
  end

  @doc """
  Apply a time-synchronized loose GNSS fix, replaying retained history if needed.
  """
  @spec update_loose_time_sync(Filter.t(), loose_measurement()) :: {:ok, map()} | {:error, term()}
  def update_loose_time_sync(%Filter{handle: handle}, measurement) do
    NIF.fusion_update_loose_time_sync(handle, loose_measurement_term(measurement))
  end

  @doc """
  Apply a tight raw GNSS epoch at the current filter epoch.

  `source` is any ephemeris source. The
  single-frequency code model subtracts the broadcast group delay of the record
  a broadcast clock came from, and takes the relativistic clock term RTKLIB
  `peph2pos` applies to a precise clock. A satellite state the source refuses
  because it reads UT1 outside the UT1 table fails the update with
  `{:error, {:ut1_outside_coverage, :before_coverage | :after_coverage}}` and
  leaves the filter unchanged; every update map carries `:ut1_degraded`, `nil`
  or the side of the table a state was read outside under a permissive UT1
  policy.
  """
  @spec update_tight(Filter.t(), EphemerisSource.t(), tight_epoch()) :: {:ok, map()} | {:error, term()}
  def update_tight(%Filter{handle: handle}, source, epoch) do
    with {:ok, source} <- EphemerisSource.to_nif_term(source),
         do: NifCallback.call(NIF.fusion_update_tight(handle, source, tight_epoch_term(epoch)))
  rescue
    error in ErlangError -> NifCall.error(error, __STACKTRACE__, :fusion_update_tight)
  end

  @doc """
  Apply a tight raw GNSS epoch and record before/after checkpoints for RTS smoothing.
  """
  @spec update_tight_recorded(Filter.t(), EphemerisSource.t(), tight_epoch(), FusionRtsHistoryBuilder.t()) ::
          {:ok, map()} | {:error, term()}
  def update_tight_recorded(%Filter{handle: handle}, source, epoch, %FusionRtsHistoryBuilder{handle: history}) do
    with {:ok, source} <- EphemerisSource.to_nif_term(source),
         do: NifCallback.call(NIF.fusion_update_tight_recorded(handle, source, tight_epoch_term(epoch), history))
  rescue
    error in ErlangError -> NifCall.error(error, __STACKTRACE__, :fusion_update_tight_recorded)
  end

  @doc """
  Apply a time-synchronized tight raw GNSS epoch.

  An update that was late is replayed with the measurements after it. Those with raw
  observations are computed again over `source`.
  """
  @spec update_tight_time_sync(Filter.t(), EphemerisSource.t(), tight_epoch()) :: {:ok, map()} | {:error, term()}
  def update_tight_time_sync(%Filter{handle: handle}, source, epoch) do
    with {:ok, source} <- EphemerisSource.to_nif_term(source),
         do: NifCallback.call(NIF.fusion_update_tight_time_sync(handle, source, tight_epoch_term(epoch)))
  rescue
    error in ErlangError -> NifCall.error(error, __STACKTRACE__, :fusion_update_tight_time_sync)
  end

  @doc """
  Configure retained IMU samples and GNSS checkpoints for time synchronization.
  """
  @spec configure_time_sync(Filter.t(), keyword() | map()) :: {:ok, map()} | {:error, term()}
  @option_keys {[:checkpoint_capacity, :imu_capacity], other: :strings}
  def configure_time_sync(%Filter{handle: handle}, opts) do
    config = %{
      imu_capacity: field(opts, :imu_capacity, nil) || CoreDefaults.get(:time_sync, :imu_capacity),
      checkpoint_capacity: field(opts, :checkpoint_capacity, nil) || CoreDefaults.get(:time_sync, :checkpoint_capacity)
    }

    NIF.fusion_configure_time_sync(handle, config)
  end

  @doc """
  Alias for `configure_time_sync/2` matching Python's retained-history name.
  """
  @spec configure_time_sync_history(Filter.t(), TimeSyncHistoryConfig.t() | keyword() | map()) ::
          {:ok, map()} | {:error, term()}
  def configure_time_sync_history(filter, config), do: configure_time_sync(filter, config)

  @doc """
  Return retained-history occupancy for time synchronization.
  """
  @spec time_sync_status(Filter.t()) :: {:ok, map()} | {:error, term()}
  def time_sync_status(%Filter{handle: handle}), do: NIF.fusion_time_sync_status(handle)

  @doc """
  Alias for `time_sync_status/1` matching Python's retained-history name.
  """
  @spec time_sync_history_status(Filter.t()) :: {:ok, map()} | {:error, term()}
  def time_sync_history_status(filter), do: time_sync_status(filter)

  @doc """
  Return the tight receiver-clock state.
  """
  @spec tight_clock_state(Filter.t()) :: {:ok, map()} | {:error, term()}
  def tight_clock_state(%Filter{handle: handle}), do: NIF.fusion_tight_clock_state(handle)

  @doc """
  Encode the current filter state and retained time-sync history as bytes.
  """
  @spec encode_state(Filter.t()) :: {:ok, binary()} | {:error, term()}
  def encode_state(%Filter{handle: handle}), do: NIF.fusion_encode_state(handle)

  @doc """
  Restore an existing filter from bytes produced by `encode_state/1`.
  """
  @spec restore_state(Filter.t(), binary()) :: {:ok, map()} | {:error, term()}
  def restore_state(%Filter{handle: handle}, bytes) when is_binary(bytes) do
    NIF.fusion_restore_state(handle, bytes)
  end

  @doc """
  Alias for `restore_state/2` matching Python's encoded-state restore method.
  """
  @spec restore_encoded_state(Filter.t(), binary()) :: {:ok, map()} | {:error, term()}
  def restore_encoded_state(filter, bytes), do: restore_state(filter, bytes)

  @doc """
  Apply fixed-interval RTS smoothing to recorded GNSS/INS fusion history.
  """
  @spec smooth_fusion_rts(FusionRtsHistory.t()) :: {:ok, SmoothedFusionTrajectory.t()} | {:error, term()}
  def smooth_fusion_rts(%FusionRtsHistory{handle: handle}) do
    case NIF.fusion_smooth_rts(handle) do
      {:ok, smoothed} when is_reference(smoothed) -> {:ok, %SmoothedFusionTrajectory{handle: smoothed}}
      {:error, _reason} = err -> err
    end
  end

  @doc """
  Tell whether a covariance is symmetric and positive semidefinite within the errors of
  rounding, the check that the filter makes of its own.
  """
  @spec covariance_positive_semidefinite([[number()]]) :: {:ok, boolean()} | {:error, term()}
  def covariance_positive_semidefinite(covariance) do
    with {:ok, covariance} <- matrix_of(covariance, "covariance"),
         do: NIF.fusion_covariance_positive_semidefinite(covariance)
  end

  @doc """
  Make a covariance exactly symmetric and take out negative eigenvalues of the size of a
  rounding error. A larger one returns `{:error, {:non_positive_semidefinite, "covariance"}}`.
  """
  @spec reproject_covariance_psd([[number()]]) :: {:ok, [[float()]]} | {:error, term()}
  def reproject_covariance_psd(covariance) do
    with {:ok, covariance} <- matrix_of(covariance, "covariance"),
         do: NIF.fusion_reproject_covariance_psd(covariance)
  end

  @doc """
  Correct a filter state by one extended Kalman update with rows of the caller.

  `state` is a state as `new/2` takes it and `state/1` returns it. `innovation` holds the
  measured minus the predicted values, `design` a row for each with as many columns as the
  layout has states, and `measurement_covariance` their covariance. The errors are those of
  the state, the estimate minus the truth, in the order of `linearize_error_state/6`, so the
  row of a measured position has -1 in the column of that position. The update takes the
  errors that it estimates out of the state.

  Returns `{:ok, {state, report}}`. The report has `:applied`, `false` where a gate refused
  the rows and the state is the stated one, the gain, the innovation covariance and the
  estimated errors `:dx`.

  ## Options

    * `:innovation_gate` - `%{threshold_sigma: t, min_rows: n}`, which leaves out rows whose
      innovation is larger than `t` standard deviations.
    * `:joint_innovation_gate_probability` - the false-alarm probability of a test of all rows
      together. Only one of the two gates can be stated.
  """
  @spec ekf_correct(filter_state(), [number()], [[number()]], [[number()]], keyword() | map()) ::
          {:ok, {filter_state(), map()}} | {:error, term()}
  @option_keys {[:innovation_gate, :joint_innovation_gate_probability], other: :strings}
  def ekf_correct(state, innovation, design, measurement_covariance, opts \\ []) do
    with {:ok, {innovation, design, covariance}} <- correction(innovation, design, measurement_covariance),
         {:ok, opts} <- gate_keys(opts) do
      options = opts |> normalize_ekf_options() |> ekf_options_term()
      NIF.fusion_ekf_correct(state_term(state), innovation, design, covariance, options)
    end
  rescue
    error in ErlangError -> NifCall.error(error, __STACKTRACE__, :fusion_ekf_correct)
  end

  @doc """
  Correct a filter state by one unscented Kalman update with rows of the caller.

  The arguments, the result and the gates are those of `ekf_correct/5`.

  ## Options

    * `:innovation_gate`, `:joint_innovation_gate_probability` - as for `ekf_correct/5`.
    * `:alpha`, `:beta`, `:kappa` - the parameters of the sigma points (`0.5`, `2.0` and
      `0.0`).
  """
  @spec ukf_correct(filter_state(), [number()], [[number()]], [[number()]], keyword() | map()) ::
          {:ok, {filter_state(), map()}} | {:error, term()}
  @option_keys {[:alpha, :beta, :innovation_gate, :joint_innovation_gate_probability, :kappa], other: :strings}
  def ukf_correct(state, innovation, design, measurement_covariance, opts \\ []) do
    with {:ok, {innovation, design, covariance}} <- correction(innovation, design, measurement_covariance),
         {:ok, opts} <- gate_keys(opts) do
      options = opts |> normalize_ukf_options() |> ukf_options_term()
      NIF.fusion_ukf_correct(state_term(state), innovation, design, covariance, options)
    end
  rescue
    error in ErlangError -> NifCall.error(error, __STACKTRACE__, :fusion_ukf_correct)
  end

  defp correction(innovation, design, measurement_covariance) do
    with {:ok, innovation} <- vector_of(innovation, "innovation"),
         {:ok, design} <- matrix_of(design, "design"),
         {:ok, covariance} <- matrix_of(measurement_covariance, "measurement_covariance"),
         do: {:ok, {innovation, design, covariance}}
  end

  defp gate_keys(opts) do
    with {:ok, opts} <- nested_keys(opts, innovation_gate: [:threshold_sigma, :min_rows]) do
      gate = field(opts, :innovation_gate, nil)

      if gate == nil or field(gate, :threshold_sigma, nil) != nil,
        do: {:ok, opts},
        else: {:error, {:missing_field, :threshold_sigma}}
    end
  end

  @doc """
  The covariance after an update with any gain, in the form of Joseph:
  `(I - K H) P (I - K H)^T + K R K^T`, which stays positive semidefinite.
  """
  @spec joseph_covariance_update([[number()]], [[number()]], [[number()]], [[number()]]) ::
          {:ok, [[float()]]} | {:error, term()}
  def joseph_covariance_update(covariance, design, kalman_gain, measurement_covariance) do
    with {:ok, covariance} <- matrix_of(covariance, "covariance"),
         {:ok, design} <- matrix_of(design, "design"),
         {:ok, gain} <- matrix_of(kalman_gain, "kalman_gain"),
         {:ok, measurement_covariance} <- matrix_of(measurement_covariance, "measurement_covariance"),
         do: NIF.fusion_joseph_covariance_update(covariance, design, gain, measurement_covariance)
  end

  @doc """
  The error-state model of the filter for one prediction.

  The errors are those of the position, the velocity, the attitude, the bias of the
  accelerometers and that of the gyroscopes, three each and in this order, resolved in ECEF
  axes but for the biases. The layout `:twenty_one` adds the scale factors of both sensors.

  `state` is a navigation state, `specific_force_body_mps2` and `angular_rate_body_rps` what
  the inertial unit senses in body axes, and `imu_spec` as for `imu_spec/1`. Returns
  `{:ok, %{system_matrix: f, transition_matrix: phi, process_noise: q, specific_force_ecef_mps2: force}}`,
  with `phi` and `q` for the step `dt_s`.

  ## Options

    * `:layout` - `:fifteen` (the default) or `:twenty_one`.
    * `:imu_to_body_dcm` - the rotation of the axes of the inertial unit into those of the
      body, the identity when it is not stated.
  """
  @spec linearize_error_state(NavState.t() | map(), vec3(), vec3(), imu_spec(), number(), keyword()) ::
          {:ok,
           %{
             system_matrix: [[float()]],
             transition_matrix: [[float()]],
             process_noise: [[float()]],
             specific_force_ecef_mps2: vec3()
           }}
          | {:error, term()}
  @option_keys [:imu_to_body_dcm, :layout]
  def linearize_error_state(state, specific_force_body_mps2, angular_rate_body_rps, imu_spec, dt_s, opts \\ []) do
    with {:ok, force} <- vector3_of(specific_force_body_mps2, "specific_force_body_mps2"),
         {:ok, rate} <- vector3_of(angular_rate_body_rps, "angular_rate_body_rps"),
         {:ok, dt_s} <- number_of(dt_s, "dt_s"),
         {:ok, layout} <- layout(Keyword.get(opts, :layout, :fifteen)),
         {:ok, dcm} <- matrix_of(Keyword.get(opts, :imu_to_body_dcm, identity3()), "imu_to_body_dcm"),
         spec = imu_spec_term(imu_spec(imu_spec)),
         {:ok, {f, phi, q, [x, y, z]}} <-
           NIF.fusion_linearize_error_state(nav_state_term(state), force, rate, spec, dt_s, layout, dcm) do
      {:ok, %{system_matrix: f, transition_matrix: phi, process_noise: q, specific_force_ecef_mps2: {x, y, z}}}
    end
  rescue
    error in ErlangError -> NifCall.error(error, __STACKTRACE__, :fusion_linearize_error_state)
  end

  @doc """
  The transition matrix of an error-state system matrix, of 15 or 21 rows, over `dt_s`
  seconds, to the second order: `I + F dt + (F dt)^2 / 2`.
  """
  @spec error_state_transition_matrix([[number()]], number()) :: {:ok, [[float()]]} | {:error, term()}
  def error_state_transition_matrix(system_matrix, dt_s) do
    with {:ok, system_matrix} <- matrix_of(system_matrix, "system_matrix"),
         {:ok, dt_s} <- number_of(dt_s, "dt_s"),
         do: NIF.fusion_error_state_transition_matrix(system_matrix, dt_s)
  end

  @doc """
  The covariance of the process noise of an inertial unit over `dt_s` seconds, for the layout
  `:fifteen` or `:twenty_one` of `linearize_error_state/6`.
  """
  @spec error_state_process_noise(imu_spec(), number(), :fifteen | :twenty_one) ::
          {:ok, [[float()]]} | {:error, term()}
  def error_state_process_noise(imu_spec, dt_s, layout \\ :fifteen) do
    with {:ok, dt_s} <- number_of(dt_s, "dt_s"),
         {:ok, layout} <- layout(layout),
         do: NIF.fusion_error_state_process_noise(imu_spec_term(imu_spec(imu_spec)), dt_s, layout)
  rescue
    error in ErlangError -> NifCall.error(error, __STACKTRACE__, :fusion_error_state_process_noise)
  end

  @doc """
  Predict the covariance of the errors over one step: `phi P phi^T + Q`.
  """
  @spec predict_error_state_covariance([[number()]], [[number()]], [[number()]]) ::
          {:ok, [[float()]]} | {:error, term()}
  def predict_error_state_covariance(covariance, transition_matrix, process_noise) do
    with {:ok, covariance} <- matrix_of(covariance, "covariance"),
         {:ok, transition_matrix} <- matrix_of(transition_matrix, "transition_matrix"),
         {:ok, process_noise} <- matrix_of(process_noise, "process_noise"),
         do: NIF.fusion_predict_error_state_covariance(covariance, transition_matrix, process_noise)
  end

  @doc """
  Take the estimated errors `dx` out of a navigation state.

  `dx` has the order of `linearize_error_state/6` for `layout`. A navigation state has no
  scale factors, so errors of them that are not zero are refused; `ekf_correct/5` takes them
  out of a filter state.
  """
  @spec apply_error_state(NavState.t() | map(), [number()], :fifteen | :twenty_one) ::
          {:ok, NavState.t()} | {:error, term()}
  def apply_error_state(state, dx, layout \\ :fifteen) do
    with {:ok, dx} <- vector_of(dx, "dx"),
         {:ok, layout} <- layout(layout),
         {:ok, state} <- NIF.fusion_apply_error_state(nav_state_term(state), dx, layout),
         do: {:ok, struct(NavState, state)}
  rescue
    error in ErlangError -> NifCall.error(error, __STACKTRACE__, :fusion_apply_error_state)
  end

  defp layout(layout) when layout in [:fifteen, :twenty_one], do: {:ok, Atom.to_string(layout)}
  defp layout(_layout), do: {:error, {:invalid_option, :layout}}

  # Arrays of the caller as lists of floats, or the refusal that names the field.
  defp matrix_of(rows, field) when is_list(rows) do
    rows
    |> Enum.reduce_while({:ok, []}, fn row, {:ok, acc} ->
      case vector_of(row, field) do
        {:ok, row} -> {:cont, {:ok, [row | acc]}}
        error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, rows} -> {:ok, Enum.reverse(rows)}
      error -> error
    end
  end

  defp matrix_of(rows, field) when is_tuple(rows), do: rows |> Tuple.to_list() |> matrix_of(field)
  defp matrix_of(_rows, field), do: malformed(field)

  defp vector_of(values, field) when is_tuple(values), do: values |> Tuple.to_list() |> vector_of(field)
  defp vector_of([], field), do: malformed(field)
  defp vector_of(values, field), do: Numbers.finite_float_list(values, on_error: fn _ -> not_finite(field) end)

  defp vector3_of(values, field) do
    case vector_of(values, field) do
      {:ok, [_, _, _] = vector} -> {:ok, vector}
      {:ok, _other} -> malformed(field)
      error -> error
    end
  end

  defp number_of(value, field), do: Numbers.finite_float(value, on_error: fn _ -> not_finite(field) end)

  defp malformed(field), do: {:error, not_finite(field)}
  defp not_finite(field), do: {:invalid_input, field, "not an array of finite numbers of its shape"}

  @doc """
  Blend a first good post-outage position/velocity fix back over an outage span.
  """
  @spec velocity_match_outage([velocity_match_state()], loose_measurement(), keyword() | map()) ::
          {:ok, map()} | {:error, term()}
  @option_keys {[:max_outage_duration_s], other: :strings}
  def velocity_match_outage(states, first_good_fix, config) when is_list(states) do
    NIF.fusion_velocity_match_outage(
      Enum.map(states, &velocity_match_state_term/1),
      loose_measurement_term(first_good_fix),
      velocity_matching_config(config)
    )
  end

  defp state_term(state) do
    nominal = field(state, :nominal, state)

    %{
      nominal: %{
        t_j2000_s: field!(nominal, :t_j2000_s) / 1.0,
        position_ecef_m: vec3(field!(nominal, :position_ecef_m)),
        velocity_ecef_mps: vec3(field!(nominal, :velocity_ecef_mps)),
        attitude_body_to_ecef: mat3(field(nominal, :attitude_body_to_ecef, identity3())),
        accel_bias_mps2: vec3(field(nominal, :accel_bias_mps2, {0.0, 0.0, 0.0})),
        gyro_bias_rps: vec3(field(nominal, :gyro_bias_rps, {0.0, 0.0, 0.0}))
      },
      layout: state |> field(:layout, :fifteen) |> label(),
      covariance: optional_matrix(field(state, :covariance, nil)),
      covariance_diagonal: optional_vector(field(state, :covariance_diagonal, nil)),
      accel_scale_factor: vec3(field(state, :accel_scale_factor, {0.0, 0.0, 0.0})),
      gyro_scale_factor: vec3(field(state, :gyro_scale_factor, {0.0, 0.0, 0.0}))
    }
  end

  defp config_term(config) do
    config = keys!(config, [:imu_spec | @filter_config_keys])

    # What `filter_config/2` returned comes out of it unchanged.
    config = filter_config(field(config, :imu_spec, :mems), without(config, :imu_spec))

    %{
      imu_spec: imu_spec_term(config.imu_spec),
      filter_kind: label(config.filter_kind),
      imu_model: imu_model_term(config.imu_model),
      imu_to_body_dcm: mat3(config.imu_to_body_dcm),
      mechanization: %{coning_correction: label(config.mechanization.coning_correction)},
      loose: loose_config_term(config.loose),
      tight: tight_config_term(config.tight),
      ukf_update_options: ukf_options_term(config.ukf_update_options)
    }
  end

  defp imu_spec_term(spec) do
    %{
      accel_vrw_mps_sqrt_s: spec.accel_vrw_mps_sqrt_s / 1.0,
      gyro_arw_rad_sqrt_s: spec.gyro_arw_rad_sqrt_s / 1.0,
      accel_bias_instab_mps2: spec.accel_bias_instab_mps2 / 1.0,
      gyro_bias_instab_rps: spec.gyro_bias_instab_rps / 1.0,
      accel_bias_tau_s: tau_float(spec.accel_bias_tau_s),
      gyro_bias_tau_s: tau_float(spec.gyro_bias_tau_s),
      accel_scale_instab_ppm: optional_float(spec.accel_scale_instab_ppm),
      gyro_scale_instab_ppm: optional_float(spec.gyro_scale_instab_ppm)
    }
  end

  defp nav_state_term(state) do
    nominal = field(state, :nominal, state)

    %{
      t_j2000_s: field!(nominal, :t_j2000_s) / 1.0,
      position_ecef_m: vec3(field!(nominal, :position_ecef_m)),
      velocity_ecef_mps: vec3(field!(nominal, :velocity_ecef_mps)),
      attitude_body_to_ecef: mat3(field!(nominal, :attitude_body_to_ecef)),
      accel_bias_mps2: vec3(field(nominal, :accel_bias_mps2, {0.0, 0.0, 0.0})),
      gyro_bias_rps: vec3(field(nominal, :gyro_bias_rps, {0.0, 0.0, 0.0}))
    }
  end

  defp corrected_increment_term(increment) do
    %{
      t_j2000_s: field!(increment, :t_j2000_s) / 1.0,
      delta_velocity_mps: vec3(field!(increment, :delta_velocity_mps)),
      delta_theta_rad: vec3(field!(increment, :delta_theta_rad)),
      dt_s: field!(increment, :dt_s) / 1.0
    }
  end

  defp simulator_keys(opts) do
    walk =
      if field(opts, :rate_random_walk, nil), do: [rate_random_walk: [:accel_mps2_sqrt_s, :gyro_rps_sqrt_s]], else: []

    nested_keys(
      opts,
      [
        initial_bias: [:accel_mps2, :gyro_rps],
        calibration: [:accel_scale_misalignment, :gyro_scale_misalignment]
      ] ++ walk
    )
  end

  defp imu_simulation_options_term(opts) do
    %{
      output: opts |> field(:output, :increment) |> label(),
      seed: field(opts, :seed, nil),
      initial_bias: %{
        accel_mps2: opts |> field(:initial_bias, %{}) |> field(:accel_mps2, {0.0, 0.0, 0.0}) |> vec3(),
        gyro_rps: opts |> field(:initial_bias, %{}) |> field(:gyro_rps, {0.0, 0.0, 0.0}) |> vec3()
      },
      calibration: %{
        accel_scale_misalignment:
          opts |> field(:calibration, %{}) |> field(:accel_scale_misalignment, zero3()) |> mat3(),
        gyro_scale_misalignment: opts |> field(:calibration, %{}) |> field(:gyro_scale_misalignment, zero3()) |> mat3()
      },
      rate_random_walk:
        case field(opts, :rate_random_walk, nil) do
          nil ->
            nil

          walk ->
            %{
              accel_mps2_sqrt_s: field!(walk, :accel_mps2_sqrt_s) / 1.0,
              gyro_rps_sqrt_s: field!(walk, :gyro_rps_sqrt_s) / 1.0
            }
        end
    }
  end

  defp simulated_sequence_from_term(sequence) do
    struct(SimulatedImuSequence, %{
      samples: Enum.map(sequence.samples, &sample_from_term/1),
      bias_history: Enum.map(sequence.bias_history, &struct(ImuBias, &1)),
      rate_random_walk_history: Enum.map(sequence.rate_random_walk_history, &struct(ImuBias, &1))
    })
  end

  # The form this function returns is taken as it is.
  defp normalize_imu_model(%{bias: _, calibration: _} = model) do
    keys!(model, [:bias, :calibration])
    keys!(model.bias, [:accel_mps2, :gyro_rps])
    keys!(model.calibration, [:accel_scale_misalignment, :gyro_scale_misalignment])
    imu_model_term(model)
  end

  defp normalize_imu_model(model) do
    model = keys!(model, @imu_model_keys)

    %{
      bias: %{
        accel_mps2: vec3(field(model, :accel_mps2, field(model, :accel_bias_mps2, {0.0, 0.0, 0.0}))),
        gyro_rps: vec3(field(model, :gyro_rps, field(model, :gyro_bias_rps, {0.0, 0.0, 0.0})))
      },
      calibration: %{
        accel_scale_misalignment: mat3(field(model, :accel_scale_misalignment, zero3())),
        gyro_scale_misalignment: mat3(field(model, :gyro_scale_misalignment, zero3()))
      }
    }
  end

  defp imu_model_term(model) do
    %{
      bias: %{accel_mps2: vec3(model.bias.accel_mps2), gyro_rps: vec3(model.bias.gyro_rps)},
      calibration: %{
        accel_scale_misalignment: mat3(model.calibration.accel_scale_misalignment),
        gyro_scale_misalignment: mat3(model.calibration.gyro_scale_misalignment)
      }
    }
  end

  defp normalize_loose_config(config) do
    config =
      keys!(config, [
        :lever_arm_body_m,
        :update_options,
        :fix_status_weighting,
        :measurement_reweighting,
        :prediction_adaptation,
        :stationary_updates,
        :non_holonomic
      ])

    %{
      lever_arm_body_m: vec3(field(config, :lever_arm_body_m, {0.0, 0.0, 0.0})),
      update_options: normalize_ekf_options(field(config, :update_options, %{})),
      fix_status_weighting: normalize_fix_status_weighting(field(config, :fix_status_weighting, %{})),
      measurement_reweighting: normalize_igg_iii(field(config, :measurement_reweighting, nil)),
      prediction_adaptation: normalize_yang(field(config, :prediction_adaptation, nil)),
      stationary_updates: normalize_stationary_update(field(config, :stationary_updates, nil)),
      non_holonomic: normalize_non_holonomic(field(config, :non_holonomic, nil))
    }
  end

  defp normalize_tight_config(config) do
    config =
      keys!(config, [
        :lever_arm_body_m,
        :light_time,
        :sagnac,
        :initial_clock_bias_variance_m2,
        :initial_clock_drift_variance_m2_s2,
        :clock_bias_random_walk_m2_s,
        :clock_drift_random_walk_m2_s3,
        :update_options
      ])

    %{
      lever_arm_body_m: vec3(field(config, :lever_arm_body_m, {0.0, 0.0, 0.0})),
      light_time: field(config, :light_time, true),
      sagnac: field(config, :sagnac, true),
      initial_clock_bias_variance_m2: field(config, :initial_clock_bias_variance_m2, 1.0e12) / 1.0,
      initial_clock_drift_variance_m2_s2: field(config, :initial_clock_drift_variance_m2_s2, 1.0e6) / 1.0,
      clock_bias_random_walk_m2_s: field(config, :clock_bias_random_walk_m2_s, 1.0) / 1.0,
      clock_drift_random_walk_m2_s3: field(config, :clock_drift_random_walk_m2_s3, 1.0e-2) / 1.0,
      update_options: normalize_ekf_options(field(config, :update_options, %{}))
    }
  end

  defp normalize_ekf_options(options) do
    options = keys!(options, [:joint_innovation_gate_probability, :innovation_gate])

    %{
      joint_innovation_gate_probability: field(options, :joint_innovation_gate_probability, nil),
      innovation_gate: normalize_innovation_gate(field(options, :innovation_gate, nil))
    }
  end

  defp normalize_ukf_options(options) do
    options = keys!(options, [:alpha, :beta, :kappa, :joint_innovation_gate_probability, :innovation_gate])

    %{
      alpha: field(options, :alpha, 0.5) / 1.0,
      beta: field(options, :beta, 2.0) / 1.0,
      kappa: field(options, :kappa, 0.0) / 1.0,
      joint_innovation_gate_probability: field(options, :joint_innovation_gate_probability, nil),
      innovation_gate: normalize_innovation_gate(field(options, :innovation_gate, nil))
    }
  end

  defp normalize_innovation_gate(nil), do: nil

  defp normalize_innovation_gate(gate) do
    gate = keys!(gate, [:threshold_sigma, :min_rows])
    %{threshold_sigma: field!(gate, :threshold_sigma) / 1.0, min_rows: field(gate, :min_rows, 1)}
  end

  defp loose_config_term(config) do
    %{
      lever_arm_body_m: vec3(config.lever_arm_body_m),
      update_options: ekf_options_term(config.update_options),
      fix_status_weighting: fix_status_weighting_term(config.fix_status_weighting),
      measurement_reweighting: optional_igg_iii(config.measurement_reweighting),
      prediction_adaptation: optional_yang(config.prediction_adaptation),
      stationary_updates: optional_stationary_update(config.stationary_updates),
      non_holonomic: optional_non_holonomic(config.non_holonomic)
    }
  end

  defp tight_config_term(config) do
    %{
      lever_arm_body_m: vec3(config.lever_arm_body_m),
      light_time: config.light_time,
      sagnac: config.sagnac,
      initial_clock_bias_variance_m2: config.initial_clock_bias_variance_m2 / 1.0,
      initial_clock_drift_variance_m2_s2: config.initial_clock_drift_variance_m2_s2 / 1.0,
      clock_bias_random_walk_m2_s: config.clock_bias_random_walk_m2_s / 1.0,
      clock_drift_random_walk_m2_s3: config.clock_drift_random_walk_m2_s3 / 1.0,
      update_options: ekf_options_term(config.update_options)
    }
  end

  defp ekf_options_term(options) do
    %{
      innovation_gate: options.innovation_gate,
      joint_innovation_gate_probability: options.joint_innovation_gate_probability
    }
  end

  defp ukf_options_term(options) do
    %{
      alpha: options.alpha / 1.0,
      beta: options.beta / 1.0,
      kappa: options.kappa / 1.0,
      innovation_gate: options.innovation_gate,
      joint_innovation_gate_probability: options.joint_innovation_gate_probability
    }
  end

  defp normalize_igg_iii(nil), do: nil
  defp normalize_igg_iii(:standard), do: igg_iii_measurement_reweighting()
  defp normalize_igg_iii(config), do: igg_iii_measurement_reweighting(config)

  defp normalize_yang(nil), do: nil
  defp normalize_yang(:standard), do: yang_prediction_adaptive_factor()
  defp normalize_yang(config), do: yang_prediction_adaptive_factor(config)

  defp normalize_fix_status_weighting(config), do: gnss_fix_status_weighting(config)

  defp normalize_stationary_update(nil), do: nil
  defp normalize_stationary_update(config), do: stationary_update_config(config)

  defp normalize_non_holonomic(nil), do: nil
  defp normalize_non_holonomic(config), do: non_holonomic_constraint_config(config)

  defp fix_status_weighting_term(config) do
    %{
      single_sigma_multiplier: config.single_sigma_multiplier / 1.0,
      float_sigma_multiplier: config.float_sigma_multiplier / 1.0,
      fixed_sigma_multiplier: config.fixed_sigma_multiplier / 1.0
    }
  end

  defp optional_igg_iii(nil), do: nil

  defp optional_igg_iii(config) do
    %{k0_sigma: config.k0_sigma / 1.0, k1_sigma: config.k1_sigma / 1.0}
  end

  defp optional_yang(nil), do: nil

  defp optional_yang(config) do
    %{
      threshold: config.threshold / 1.0,
      outlier_gate_probability: config.outlier_gate_probability / 1.0
    }
  end

  defp optional_stationary_update(nil), do: nil

  defp optional_stationary_update(config) do
    %{
      detector: %{
        window_len: config.detector.window_len,
        max_specific_force_norm_error_mps2: config.detector.max_specific_force_norm_error_mps2 / 1.0,
        max_body_rate_wrt_ecef_norm_rps: config.detector.max_body_rate_wrt_ecef_norm_rps / 1.0
      },
      zero_velocity_sigma_mps: config.zero_velocity_sigma_mps / 1.0,
      zero_angular_rate_sigma_rps: config.zero_angular_rate_sigma_rps / 1.0
    }
  end

  defp optional_non_holonomic(nil), do: nil

  defp optional_non_holonomic(config) do
    %{
      lateral_velocity_sigma_mps: config.lateral_velocity_sigma_mps / 1.0,
      vertical_velocity_sigma_mps: config.vertical_velocity_sigma_mps / 1.0,
      min_speed_mps: config.min_speed_mps / 1.0,
      max_body_rate_wrt_ecef_norm_rps: config.max_body_rate_wrt_ecef_norm_rps / 1.0
    }
  end

  defp imu_sample_term(sample) do
    kind = field!(sample, :kind)

    # An `%ImuSample{}` states the pair its kind does not carry as `nil`; the
    # boundary takes zeros for it, as it does for an absent key.
    %{
      t_j2000_s: field!(sample, :t_j2000_s) / 1.0,
      kind: label(kind),
      specific_force_mps2: vec3(present(sample, :specific_force_mps2, {0.0, 0.0, 0.0})),
      angular_rate_rps: vec3(present(sample, :angular_rate_rps, {0.0, 0.0, 0.0})),
      delta_velocity_mps: vec3(present(sample, :delta_velocity_mps, {0.0, 0.0, 0.0})),
      delta_theta_rad: vec3(present(sample, :delta_theta_rad, {0.0, 0.0, 0.0})),
      dt_s: present(sample, :dt_s, 0.0) / 1.0
    }
  end

  defp present(map, key, default) do
    case field(map, key, nil) do
      nil -> default
      value -> value
    end
  end

  defp sample_from_term(sample) do
    kind =
      case field!(sample, :kind) do
        "rate" -> :rate
        "increment" -> :increment
      end

    %ImuSample{
      t_j2000_s: sample.t_j2000_s,
      kind: kind,
      specific_force_mps2: if(kind == :rate, do: sample.specific_force_mps2),
      angular_rate_rps: if(kind == :rate, do: sample.angular_rate_rps),
      delta_velocity_mps: if(kind == :increment, do: sample.delta_velocity_mps),
      delta_theta_rad: if(kind == :increment, do: sample.delta_theta_rad),
      dt_s: if(kind == :increment, do: sample.dt_s)
    }
  end

  defp loose_measurement_term(measurement) do
    %{
      t_j2000_s: field!(measurement, :t_j2000_s) / 1.0,
      position_ecef_m: vec3(field!(measurement, :position_ecef_m)),
      velocity_ecef_mps: optional_vec3(field(measurement, :velocity_ecef_mps, nil)),
      covariance: matrix(field!(measurement, :covariance)),
      satellites_used: field(measurement, :satellites_used, 4),
      solution_valid: field(measurement, :solution_valid, true),
      fix_status: measurement |> field(:fix_status, :single) |> label()
    }
  end

  defp velocity_match_state_term(state) do
    %{
      t_j2000_s: field!(state, :t_j2000_s) / 1.0,
      position_ecef_m: vec3(field!(state, :position_ecef_m)),
      velocity_ecef_mps: vec3(field!(state, :velocity_ecef_mps))
    }
  end

  defp tight_epoch_term(epoch) do
    %{
      t_j2000_s: field!(epoch, :t_j2000_s) / 1.0,
      observations: Enum.map(field!(epoch, :observations), &tight_observation_term/1)
    }
  end

  defp tight_observation_term(observation) do
    %{
      satellite_id: field!(observation, :satellite_id),
      pseudorange_m: field!(observation, :pseudorange_m) / 1.0,
      pseudorange_sigma_m: field!(observation, :pseudorange_sigma_m) / 1.0,
      range_rate: optional_range_rate(field(observation, :range_rate, nil)),
      carrier_phase: optional_carrier_phase(field(observation, :carrier_phase, nil)),
      ionosphere_delay_m: field(observation, :ionosphere_delay_m, 0.0) / 1.0,
      troposphere_delay_m: field(observation, :troposphere_delay_m, 0.0) / 1.0
    }
  end

  defp optional_range_rate(nil), do: nil

  defp optional_range_rate(range_rate) do
    %{
      measured_range_rate_m_s: field!(range_rate, :measured_range_rate_m_s) / 1.0,
      sigma_m_s: field!(range_rate, :sigma_m_s) / 1.0,
      satellite_clock_drift_m_s: field(range_rate, :satellite_clock_drift_m_s, 0.0) / 1.0
    }
  end

  defp optional_carrier_phase(nil), do: nil

  defp optional_carrier_phase(carrier_phase) do
    %{
      phase_range_m: field!(carrier_phase, :phase_range_m) / 1.0,
      sigma_m: field!(carrier_phase, :sigma_m) / 1.0,
      float_ambiguity_m: field(carrier_phase, :float_ambiguity_m, 0.0) / 1.0
    }
  end

  defp optional_float(nil), do: nil
  defp optional_float(value), do: value / 1.0
  defp tau_float(nil), do: nil
  defp tau_float(:infinity), do: nil
  defp tau_float("infinity"), do: nil
  defp tau_float(value), do: value / 1.0
  defp optional_vec3(nil), do: nil
  defp optional_vec3(value), do: vec3(value)
  defp optional_vector(nil), do: nil
  defp optional_vector(value), do: Enum.map(value, &(&1 / 1.0))
  defp optional_matrix(nil), do: nil
  defp optional_matrix(value), do: matrix(value)

  defp vec3({x, y, z}), do: [x / 1.0, y / 1.0, z / 1.0]
  defp vec3([x, y, z]), do: [x / 1.0, y / 1.0, z / 1.0]

  defp mat3(value), do: matrix(value)
  defp matrix(value), do: Enum.map(value, &row/1)
  defp row(tuple) when is_tuple(tuple), do: tuple |> Tuple.to_list() |> row()
  defp row(list) when is_list(list), do: Enum.map(list, &(&1 / 1.0))

  defp quaternion_values(%AttitudeQuaternion{w: w, x: x, y: y, z: z}), do: {w / 1.0, x / 1.0, y / 1.0, z / 1.0}

  defp quaternion_values({w, x, y, z}), do: {w / 1.0, x / 1.0, y / 1.0, z / 1.0}

  defp identity3, do: [[1.0, 0.0, 0.0], [0.0, 1.0, 0.0], [0.0, 0.0, 1.0]]
  defp zero3, do: [[0.0, 0.0, 0.0], [0.0, 0.0, 0.0], [0.0, 0.0, 0.0]]
  defp label(value) when is_atom(value), do: Atom.to_string(value)
  defp label(value) when is_binary(value), do: value

  # The settings below an option hold the same rule as the options themselves.
  defp keys!(options, keys) do
    case OptionKeys.nested(options, keys, :strings) do
      {:ok, stated} -> stated
      {:error, reason} -> raise ArgumentError, OptionKeys.message(reason)
    end
  end

  defp nested_keys(opts, nested) do
    Enum.reduce_while(nested, {:ok, opts}, fn {key, keys}, {:ok, opts} ->
      case OptionKeys.nested(field(opts, key, []), keys, :strings) do
        {:ok, stated} -> {:cont, {:ok, replace(opts, key, stated)}}
        {:error, {:invalid_option, :opts}} -> {:halt, {:error, {:invalid_option, key}}}
        {:error, _reason} = error -> {:halt, error}
      end
    end)
  end

  defp replace(options, key, value) when is_list(options), do: Keyword.replace(options, key, value)

  defp replace(options, key, value), do: options |> Map.replace(key, value) |> Map.replace(Atom.to_string(key), value)

  defp without(options, key) when is_list(options), do: Keyword.delete(options, key)
  defp without(options, key), do: Map.drop(options, [key, Atom.to_string(key)])

  defp field!(map, key) do
    case fetch(map, key) do
      {:ok, value} -> value
      :error -> raise KeyError, key: key, term: map
    end
  end

  # The inertial NIFs return a refusal as `{:error, reason}` rather than
  # raising, so a value is wrapped only when it is not one.
  defp inertial_result(value, decode \\ & &1)
  defp inertial_result({:error, _reason} = error, _decode), do: error
  defp inertial_result(value, decode), do: {:ok, decode.(value)}

  defp field(map, key, default) do
    case fetch(map, key) do
      {:ok, value} -> value
      :error -> default
    end
  end

  defp fetch(map, key) when is_map(map) do
    Map.fetch(map, key)
    |> case do
      {:ok, value} -> {:ok, value}
      :error -> Map.fetch(map, Atom.to_string(key))
    end
  end

  defp fetch(keyword, key) when is_list(keyword), do: Keyword.fetch(keyword, key)
end

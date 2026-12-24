defmodule Sidereon.GNSS.RTK.RelposOptions do
  @moduledoc """
  RTKLIB relative positioning settings. Start from `default/0` and set
  `base_ecef_m` to the station position. The defaults are those of RTKLIB except
  for the two settings that the filter does not compute: receiver dynamics are off,
  and `glonass_ambiguity_mode` is `:off`, so GLONASS ambiguities stay float. `:on`
  resolves them; `dynamics: true` is refused.

  Frequencies count carrier slots (one to three). Receiver antenna tuples
  put rover before base, with three east/north/up offsets per receiver and
  a single east/north/up delta, all in metres.
  """
  alias Sidereon.NIF

  @type vec3 :: {float(), float(), float()}
  @type antenna :: {vec3(), vec3(), vec3()}
  @type t :: %__MODULE__{
          mode: :static | :kinematic,
          dynamics: boolean(),
          frequencies: pos_integer(),
          systems: [String.t()],
          elevation_mask_rad: float(),
          ambiguity_mode: :off | :continuous | :instantaneous | :fix_and_hold,
          glonass_ambiguity_mode: :off | :on | :autocal | :fix_and_hold,
          beidou_ambiguities: boolean(),
          ambiguity_filter: boolean(),
          max_outage: non_neg_integer(),
          min_lock: integer(),
          min_fix_satellites: integer(),
          min_hold_satellites: integer(),
          min_drop_satellites: integer(),
          min_fix: integer(),
          code_phase_ratio: vec3(),
          phase_error_m: float(),
          phase_error_elevation_m: float(),
          phase_error_baseline_m: float(),
          satellite_clock_stability: float(),
          initial_bias_std_cycles: float(),
          bias_process_noise: float(),
          ratio_threshold: float(),
          max_position_variance_m2: float(),
          min_ratio_threshold: float(),
          max_ratio_threshold: float(),
          ambiguity_elevation_mask_rad: float(),
          hold_elevation_mask_rad: float(),
          slip_threshold_m: float(),
          hold_variance_cycles2: float(),
          max_age_s: float(),
          max_innovation_m: {float(), float()},
          iterations: pos_integer(),
          base_ecef_m: vec3(),
          solid_earth_tide: boolean(),
          hydrostatic_troposphere: boolean(),
          antenna_offset_enu_m: {antenna(), antenna()},
          antenna_delta_enu_m: {vec3(), vec3()}
        }
  @enforce_keys [
    :mode,
    :dynamics,
    :frequencies,
    :systems,
    :elevation_mask_rad,
    :ambiguity_mode,
    :glonass_ambiguity_mode,
    :beidou_ambiguities,
    :ambiguity_filter,
    :max_outage,
    :min_lock,
    :min_fix_satellites,
    :min_hold_satellites,
    :min_drop_satellites,
    :min_fix,
    :code_phase_ratio,
    :phase_error_m,
    :phase_error_elevation_m,
    :phase_error_baseline_m,
    :satellite_clock_stability,
    :initial_bias_std_cycles,
    :bias_process_noise,
    :ratio_threshold,
    :max_position_variance_m2,
    :min_ratio_threshold,
    :max_ratio_threshold,
    :ambiguity_elevation_mask_rad,
    :hold_elevation_mask_rad,
    :slip_threshold_m,
    :hold_variance_cycles2,
    :max_age_s,
    :max_innovation_m,
    :iterations,
    :base_ecef_m,
    :solid_earth_tide,
    :antenna_offset_enu_m,
    :antenna_delta_enu_m
  ]
  defstruct @enforce_keys ++ [hydrostatic_troposphere: true]

  @doc "The default settings of `sidereon-core`: those of RTKLIB without receiver dynamics and GLONASS ambiguity resolution."
  @spec default() :: t()
  def default, do: struct!(__MODULE__, NIF.relpos_defaults())
end

defmodule Sidereon.GNSS.RTK.RelposStatus do
  @moduledoc "RTKLIB solution status codes."
  alias Sidereon.NIF

  @type t :: :none | :fixed | :float | :differential | :single

  @spec rtklib_code(t()) :: non_neg_integer()
  def rtklib_code(status), do: NIF.relpos_status_code(status)

  @spec from_rtklib_code(integer()) :: t() | nil
  def from_rtklib_code(code) when code in 0..255, do: NIF.relpos_status_from_code(code)
  def from_rtklib_code(_), do: nil
end

defmodule Sidereon.GNSS.RTK.RelposObservation do
  @moduledoc """
  One rover or base observation with the satellite state at transmission.
  Supply GPST time, a system letter and the RTKLIB PRN. Carrier tuples have
  three slots, with zeros for missing data. Set satellite health to zero for
  a healthy satellite. The default of −1 indicates missing ephemeris.
  """
  alias Sidereon.GNSS.Time.RtklibEpoch

  @enforce_keys [:system, :prn, :receiver, :time]
  defstruct [
    :system,
    :prn,
    :receiver,
    :time,
    codes: {0, 0, 0},
    lli: {0, 0, 0},
    frequency_hz: {0.0, 0.0, 0.0},
    carrier_phase_cycles: {0.0, 0.0, 0.0},
    pseudorange_m: {0.0, 0.0, 0.0},
    satellite_position_m: {0.0, 0.0, 0.0},
    satellite_clock_s: 0.0,
    ephemeris_variance_m2: 0.0,
    satellite_health: -1
  ]

  @type vec3 :: {float(), float(), float()}
  @type t :: %__MODULE__{
          system: String.t(),
          prn: pos_integer(),
          receiver: :rover | :base,
          time: RtklibEpoch.t(),
          codes: {byte(), byte(), byte()},
          lli: {byte(), byte(), byte()},
          frequency_hz: vec3(),
          carrier_phase_cycles: vec3(),
          pseudorange_m: vec3(),
          satellite_position_m: vec3(),
          satellite_clock_s: float(),
          ephemeris_variance_m2: float(),
          satellite_health: integer()
        }

  @spec new(String.t(), pos_integer(), :rover | :base, RtklibEpoch.t()) :: t()
  def new(system, prn, receiver, time), do: %__MODULE__{system: system, prn: prn, receiver: receiver, time: time}
end

defmodule Sidereon.GNSS.RTK.RelposRoverFix do
  @moduledoc """
  Rover single-point fix at the clock-corrected GPST epoch. Supply an
  azimuth/elevation pair in radians for each rover observation, in order.
  """
  alias Sidereon.GNSS.RTK.RelposStatus
  alias Sidereon.GNSS.Time.RtklibEpoch

  @enforce_keys [:solved, :time, :ecef_m, :status]
  defstruct [:solved, :time, :ecef_m, :status, satellites: 0, ratio: 0.0, azimuth_elevation_rad: []]

  @type t :: %__MODULE__{
          solved: boolean(),
          time: RtklibEpoch.t(),
          ecef_m: {float(), float(), float()},
          status: RelposStatus.t(),
          satellites: byte(),
          ratio: float(),
          azimuth_elevation_rad: [{float(), float()}]
        }

  @spec new(boolean(), RtklibEpoch.t(), {float(), float(), float()}) :: t()
  def new(solved, time, ecef_m) do
    %__MODULE__{solved: solved, time: time, ecef_m: ecef_m, status: if(solved, do: :single, else: :none)}
  end
end

defmodule Sidereon.GNSS.RTK.RelposEpoch do
  @moduledoc "Rover observations followed by base observations, each group ordered by RTKLIB satellite number."
  alias Sidereon.GNSS.RTK.{RelposObservation, RelposRoverFix}

  @enforce_keys [:observations, :rover_fix]
  defstruct @enforce_keys
  @type t :: %__MODULE__{observations: [RelposObservation.t()], rover_fix: RelposRoverFix.t()}

  @spec new([RelposObservation.t()], RelposRoverFix.t()) :: t()
  def new(observations, rover_fix), do: %__MODULE__{observations: observations, rover_fix: rover_fix}
end

defmodule Sidereon.GNSS.RTK.RtklibRelpos do
  @moduledoc """
  Static or kinematic RTKLIB relative positioning. Pass the returned filter
  to the next update. Previous values keep their state, including on error.

  The float bias index is `3 + rtklib_maxsat() * frequency + satellite - 1`
  for a zero-based carrier slot and one-based RTKLIB satellite number.
  """
  alias Sidereon.GNSS.RTK.{RelposEpoch, RelposOptions, RelposStatus}
  alias Sidereon.NIF

  @derive {Inspect, except: [:handle]}
  @enforce_keys [:handle]
  defstruct [:handle]
  @opaque t :: %__MODULE__{handle: reference()}
  @type vec3 :: {float(), float(), float()}
  @type reason ::
          {:invalid_options, String.t()}
          | {:unknown_satellite, String.t(), integer()}
          | :observation_order
          | {:rover_angles, non_neg_integer(), non_neg_integer()}
          | {:non_finite_observation, String.t(), integer(), :rover | :base}
          | :non_finite_rover_fix
          | :non_finite_state
          | :invalid_epoch
          | {:relpos_error, String.t()}

  @doc "Maximum RTKLIB satellite number."
  @spec rtklib_maxsat() :: pos_integer()
  defdelegate rtklib_maxsat(), to: NIF

  @doc "Map system letter and PRN to RTKLIB number. QZSS starts at 193 and SBAS at 120."
  @spec rtklib_satellite_number(String.t(), integer()) :: pos_integer() | nil
  def rtklib_satellite_number(system, prn) when prn in 1..65_535, do: NIF.rtklib_satellite_number(system, prn)
  def rtklib_satellite_number(_, _), do: nil

  @doc "Return the system letter and PRN, or nil for an unknown number."
  @spec rtklib_satellite_system(integer()) :: {String.t(), pos_integer()} | nil
  def rtklib_satellite_system(sat) when is_integer(sat) and sat > 0 do
    if sat <= rtklib_maxsat(), do: NIF.rtklib_satellite_system(sat)
  end

  def rtklib_satellite_system(_), do: nil

  @doc "Construct a filter from processing options."
  @spec new(RelposOptions.t()) :: {:ok, t()} | {:error, reason()}
  def new(%RelposOptions{} = options) do
    with {:ok, handle} <- NIF.relpos_new(options), do: {:ok, %__MODULE__{handle: handle}}
  rescue
    ArgumentError -> {:error, {:invalid_options, "options"}}
  end

  @doc """
  Process one epoch. The boolean reports whether the rover fix succeeded.
  Check `status/1` on the returned filter for the relative solution.

  Observation PRNs must fit an unsigned 16-bit integer. Signal codes,
  loss-of-lock indicators and the rover satellite count must fit a byte.
  A field outside its integer range returns `{:error, :invalid_epoch}`.
  """
  @spec update(t(), RelposEpoch.t()) :: {:ok, t(), boolean()} | {:error, reason()}
  def update(%__MODULE__{handle: handle}, %RelposEpoch{observations: rows, rover_fix: fix}) do
    with {:ok, next, solved} <- NIF.relpos_update(handle, Enum.map(rows, &epoch_handle/1), epoch_handle(fix)) do
      {:ok, %__MODULE__{handle: next}, solved}
    end
  rescue
    ArgumentError -> {:error, :invalid_epoch}
  end

  defp epoch_handle(row), do: %{row | time: row.time.handle}

  @doc "Was the satellite's phase valid on this zero-based carrier at the last epoch?"
  @spec valid_satellite(t(), integer(), integer()) :: boolean()
  def valid_satellite(%__MODULE__{handle: handle}, satellite, frequency) do
    satellite in 1..rtklib_maxsat() and frequency in 0..2 and NIF.relpos_valid_satellite(handle, satellite, frequency)
  end

  @doc "Float state, starting with ECEF metres and followed by phase biases in cycles."
  @spec state(t()) :: [float()]
  def state(%__MODULE__{handle: handle}), do: NIF.relpos_state(handle)

  @doc "Full float covariance, flattened in column-major order."
  @spec covariance(t()) :: [float()]
  def covariance(%__MODULE__{handle: handle}), do: NIF.relpos_covariance(handle)

  @doc "Fixed XYZ state in metres."
  @spec fixed_state(t()) :: [float()]
  def fixed_state(%__MODULE__{handle: handle}), do: NIF.relpos_fixed_state(handle)

  @doc "Fixed position covariance, flattened in column-major order."
  @spec fixed_covariance(t()) :: [float()]
  def fixed_covariance(%__MODULE__{handle: handle}), do: NIF.relpos_fixed_covariance(handle)

  @doc "Reported rover ECEF position in metres."
  @spec position_ecef_m(t()) :: vec3()
  def position_ecef_m(%__MODULE__{handle: handle}), do: NIF.relpos_position_ecef_m(handle)

  @doc "Base ECEF position used by the last update, in metres."
  @spec base_ecef_m(t()) :: vec3()
  def base_ecef_m(%__MODULE__{handle: handle}), do: NIF.relpos_base_ecef_m(handle)

  @doc "Solution status after the most recent epoch."
  @spec status(t()) :: RelposStatus.t()
  def status(%__MODULE__{handle: handle}), do: NIF.relpos_status(handle)

  @doc "Number of satellites with valid phase on the first carrier."
  @spec satellites(t()) :: non_neg_integer()
  def satellites(%__MODULE__{handle: handle}), do: NIF.relpos_satellites(handle)

  @doc "Ambiguity ratio-test value."
  @spec ratio(t()) :: float()
  def ratio(%__MODULE__{handle: handle}), do: NIF.relpos_ratio(handle)

  @doc "Consecutive fixed epochs."
  @spec fix_count(t()) :: integer()
  def fix_count(%__MODULE__{handle: handle}), do: NIF.relpos_fix_count(handle)

  @doc "Number of relative positioning runs."
  @spec relative_epochs(t()) :: non_neg_integer()
  def relative_epochs(%__MODULE__{handle: handle}), do: NIF.relpos_relative_epochs(handle)
end

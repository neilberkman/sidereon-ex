defmodule Sidereon.GNSS.PreciseEphemerisStateSample do
  @moduledoc """
  One precise-ephemeris state sample carrying an ITRF/IGS ECEF position in
  metres and ECEF velocity in metres per second, plus optional clock offset and
  clock rate.
  """

  alias Sidereon.GNSS.Core.Types
  alias Sidereon.GNSS.PreciseEphemerisSample
  alias Sidereon.Iers2010EarthOrientationProvider.EarthOrientationHandle
  alias Sidereon.Iers2010EarthOrientationProvider.FrameTransformError
  alias Sidereon.NIF
  alias Sidereon.NifCall

  @enforce_keys [:sat, :epoch, :position_ecef_m, :velocity_ecef_m_s]
  defstruct [:sat, :epoch, :position_ecef_m, :velocity_ecef_m_s, :clock_s, :clock_rate_s_s, clock_event: false]

  @type vec3 :: {float(), float(), float()}
  @type t :: %__MODULE__{
          sat: String.t(),
          epoch: PreciseEphemerisSample.epoch(),
          position_ecef_m: vec3(),
          velocity_ecef_m_s: vec3(),
          clock_s: float() | nil,
          clock_rate_s_s: float() | nil,
          clock_event: boolean()
        }

  @doc false
  @spec to_nif_tuple(t()) :: {:ok, map()} | {:error, term()}
  def to_nif_tuple(%__MODULE__{
        sat: sat,
        epoch: epoch,
        position_ecef_m: position,
        velocity_ecef_m_s: velocity,
        clock_s: clock_s,
        clock_rate_s_s: clock_rate_s_s,
        clock_event: clock_event
      })
      when is_map(epoch) and (is_number(clock_s) or is_nil(clock_s)) and
             (is_number(clock_rate_s_s) or is_nil(clock_rate_s_s)) and is_boolean(clock_event) do
    with {:ok, pos} <- Types.normalize_ecef(position, :bad_position),
         {:ok, vel} <- Types.normalize_ecef(velocity, :bad_velocity),
         {:ok, letter, prn} <- Types.parse_sat_id(sat),
         {:ok, nif_epoch} <- PreciseEphemerisSample.epoch_to_nif(epoch) do
      clock = if !is_nil(clock_s), do: clock_s / 1.0
      rate = if !is_nil(clock_rate_s_s), do: clock_rate_s_s / 1.0

      {:ok,
       %{
         letter: letter,
         prn: prn,
         epoch: nif_epoch,
         position_ecef_m: pos,
         velocity_ecef_m_s: vel,
         clock_s: clock,
         clock_rate_s_s: rate,
         clock_event: clock_event
       }}
    end
  end

  def to_nif_tuple(%__MODULE__{}), do: {:error, :bad_sample}

  @doc """
  The state in inertial axes (GCRF) with an evaluated orientation of the Earth.

  `orientation` is that of the epoch of the sample, from
  `Sidereon.Iers2010EarthOrientationProvider.orientation_handle_at_tdb_seconds/2`, or from
  `Sidereon.OrbitDetermination.tdb_orientation_handle/2` with the built-in tables. The velocity includes the rotation of the Earth. The epoch of the
  result is the TDB of the orientation, so an orientation of another epoch gives the state
  at that one.

  The result has the form of a state of `Sidereon.Propagator`: `:epoch_tdb_seconds` in
  seconds since J2000, `:position_km` and `:velocity_km_s`.
  """
  @spec to_inertial(t(), EarthOrientationHandle.t()) ::
          {:ok, %{epoch_tdb_seconds: float(), position_km: vec3(), velocity_km_s: vec3()}}
          | {:error, FrameTransformError.t() | term()}
  def to_inertial(%__MODULE__{} = sample, %EarthOrientationHandle{handle: orientation}) do
    with {:ok, term} <- to_nif_tuple(sample) do
      case NIF.sp3_state_sample_to_inertial(term, orientation) do
        {:ok, state} -> {:ok, state}
        {:error, details} -> {:error, struct!(FrameTransformError, details)}
      end
    end
  rescue
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, :sp3_state_sample_to_inertial)
  end

  def to_inertial(%__MODULE__{}, _orientation), do: {:error, :invalid_orientation}

  @doc false
  @spec from_nif_tuple(map()) :: t()
  def from_nif_tuple(%{
        letter: letter,
        prn: prn,
        epoch: epoch,
        position_ecef_m: position,
        velocity_ecef_m_s: velocity,
        clock_s: clock_s,
        clock_rate_s_s: clock_rate_s_s,
        clock_event: clock_event
      }) do
    %__MODULE__{
      sat: letter <> String.pad_leading(Integer.to_string(prn), 2, "0"),
      epoch: PreciseEphemerisSample.epoch_from_nif(epoch),
      position_ecef_m: position,
      velocity_ecef_m_s: velocity,
      clock_s: clock_s,
      clock_rate_s_s: clock_rate_s_s,
      clock_event: clock_event
    }
  end
end

defmodule Sidereon.PolarMotionSeriesEarthOrientationProvider do
  @moduledoc """
  Earth-orientation provider backed by a time-ordered polar-motion series and
  optional caller-loaded leap-second and UT1−UTC tables
  (`sidereon::PolarMotionSeriesEarthOrientationProvider`).
  """

  alias Sidereon.EOP
  alias Sidereon.EOP.{LeapSecondEntry, LeapSecondFile, PolarMotionSample, Ut1Entry}

  alias Sidereon.Iers2010EarthOrientationProvider.{
    EarthOrientation,
    EarthOrientationHandle,
    FrameTransformError
  }

  alias Sidereon.NIF

  @derive {Inspect, except: [:handle]}
  @enforce_keys [:handle]
  defstruct [:handle]

  @opaque t :: %__MODULE__{handle: reference()}

  @doc "Build a strict provider from at least two strictly increasing `PolarMotionSample` entries."
  @spec new([PolarMotionSample.t()]) :: {:ok, t()} | {:error, FrameTransformError.t()}
  def new(samples) when is_list(samples) do
    encoded =
      Enum.map(samples, fn
        %PolarMotionSample{epoch_tdb_seconds: t, xp_rad: x, yp_rad: y} ->
          %{epoch_tdb_seconds: t / 1.0, xp_rad: x / 1.0, yp_rad: y / 1.0}

        %{epoch_tdb_seconds: t, xp_rad: x, yp_rad: y} ->
          %{epoch_tdb_seconds: t / 1.0, xp_rad: x / 1.0, yp_rad: y / 1.0}
      end)

    case NIF.polar_motion_provider_new(encoded) do
      {:ok, handle} -> {:ok, %__MODULE__{handle: handle}}
      {:error, details} -> {:error, struct!(FrameTransformError, details)}
    end
  end

  @doc "Return a provider using the requested UT1 validity policy (`:strict` or `:permissive`)."
  @spec with_validity(t(), :strict | :permissive) :: {:ok, t()} | {:error, FrameTransformError.t()}
  def with_validity(%__MODULE__{handle: handle}, validity) when validity in [:strict, :permissive] do
    case NIF.polar_motion_provider_with_validity(handle, validity) do
      {:ok, next} -> {:ok, %__MODULE__{handle: next}}
      {:error, details} -> {:error, struct!(FrameTransformError, details)}
    end
  end

  @doc "Attach caller-supplied leap-second and UT1−UTC tables to drive Earth rotation."
  @spec with_time_tables(t(), [LeapSecondEntry.t()] | LeapSecondFile.t(), [Ut1Entry.t()]) ::
          {:ok, t()} | {:error, FrameTransformError.t() | EOP.EopFileError.t()}
  def with_time_tables(%__MODULE__{handle: handle}, leap_seconds, ut1_entries) do
    with {:ok, leap_terms} <- EOP.encode_leap_entries(leap_seconds),
         {:ok, ut1_terms} <- EOP.encode_ut1_entries(ut1_entries) do
      case NIF.polar_motion_provider_with_time_tables(handle, leap_terms, ut1_terms) do
        {:ok, next} -> {:ok, %__MODULE__{handle: next}}
        {:error, details} -> {:error, struct!(FrameTransformError, details)}
      end
    end
  end

  @doc "Compare two providers by value."
  @spec equal?(t(), t()) :: boolean()
  def equal?(%__MODULE__{handle: first}, %__MODULE__{handle: second}),
    do: NIF.polar_motion_provider_equal(first, second)

  @doc "Interpolate polar motion `{xp_rad, yp_rad}` at a TDB epoch in seconds past J2000."
  @spec polar_motion_at_tdb_seconds(t(), number()) ::
          {:ok, {float(), float()}} | {:error, FrameTransformError.t()}
  def polar_motion_at_tdb_seconds(%__MODULE__{handle: handle}, epoch_tdb_seconds) do
    case NIF.polar_motion_provider_polar_motion_at_tdb_seconds(handle, epoch_tdb_seconds / 1.0) do
      {:ok, pair} -> {:ok, pair}
      {:error, details} -> {:error, struct!(FrameTransformError, details)}
    end
  end

  @doc "Evaluate Earth orientation at TDB seconds past J2000."
  @spec orientation_at_tdb_seconds(t(), number()) ::
          {:ok, EarthOrientation.t()} | {:error, FrameTransformError.t()}
  def orientation_at_tdb_seconds(%__MODULE__{handle: handle}, epoch_tdb_seconds) do
    case NIF.polar_motion_provider_orientation_at_tdb_seconds(handle, epoch_tdb_seconds / 1.0) do
      {:ok, orientation} -> {:ok, struct!(EarthOrientation, orientation)}
      {:error, details} -> {:error, struct!(FrameTransformError, details)}
    end
  end

  @doc "Evaluate an `EarthOrientationHandle` at TDB seconds past J2000."
  @spec orientation_handle_at_tdb_seconds(t(), number()) ::
          {:ok, EarthOrientationHandle.t()} | {:error, FrameTransformError.t()}
  def orientation_handle_at_tdb_seconds(%__MODULE__{handle: handle}, epoch_tdb_seconds) do
    case NIF.polar_motion_provider_orientation_handle_at_tdb_seconds(handle, epoch_tdb_seconds / 1.0) do
      {:ok, orientation_handle} -> {:ok, %EarthOrientationHandle{handle: orientation_handle}}
      {:error, details} -> {:error, struct!(FrameTransformError, details)}
    end
  end
end

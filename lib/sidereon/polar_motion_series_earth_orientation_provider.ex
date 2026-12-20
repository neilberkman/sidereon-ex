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
  alias Sidereon.Validation.{Numbers, Terms}

  @derive {Inspect, except: [:handle]}
  @enforce_keys [:handle]
  defstruct [:handle]

  @opaque t :: %__MODULE__{handle: reference()}

  @doc "Build a strict provider from at least two strictly increasing `PolarMotionSample` entries."
  @spec new([PolarMotionSample.t()]) :: {:ok, t()} | {:error, FrameTransformError.t()}
  def new(samples) do
    with {:ok, list} <- Terms.list(samples, fn _ -> pm_invalid("samples", "expected list of PolarMotionSample") end),
         {:ok, encoded} <- encode_samples(list) do
      case NIF.polar_motion_provider_new(encoded) do
        {:ok, handle} -> {:ok, %__MODULE__{handle: handle}}
        {:error, details} -> {:error, struct!(FrameTransformError, details)}
      end
    end
  end

  @doc "Return a provider using the requested UT1 validity policy (`:strict` or `:permissive`)."
  @spec with_validity(t(), :strict | :permissive) :: {:ok, t()} | {:error, FrameTransformError.t()}
  def with_validity(provider, validity) do
    with {:ok, %__MODULE__{handle: handle}} <-
           Terms.struct_of(provider, __MODULE__, fn _ ->
             pm_invalid("provider", "expected PolarMotionSeriesEarthOrientationProvider")
           end),
         {:ok, validity} <- EOP.validate_validity(validity) do
      case NIF.polar_motion_provider_with_validity(handle, validity) do
        {:ok, next} -> {:ok, %__MODULE__{handle: next}}
        {:error, details} -> {:error, struct!(FrameTransformError, details)}
      end
    end
  end

  @doc "Attach caller-supplied leap-second and UT1−UTC tables to drive Earth rotation."
  @spec with_time_tables(t(), [LeapSecondEntry.t()] | LeapSecondFile.t(), [Ut1Entry.t()]) ::
          {:ok, t()} | {:error, FrameTransformError.t() | EOP.EopFileError.t()}
  def with_time_tables(provider, leap_seconds, ut1_entries) do
    with {:ok, %__MODULE__{handle: handle}} <-
           Terms.struct_of(provider, __MODULE__, fn _ ->
             pm_invalid("provider", "expected PolarMotionSeriesEarthOrientationProvider")
           end),
         {:ok, leap_terms} <- EOP.encode_leap_entries(leap_seconds),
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
  def polar_motion_at_tdb_seconds(provider, epoch_tdb_seconds) do
    with {:ok, %__MODULE__{handle: handle}} <-
           Terms.struct_of(provider, __MODULE__, fn _ ->
             pm_invalid("provider", "expected PolarMotionSeriesEarthOrientationProvider")
           end),
         {:ok, epoch} <-
           Numbers.finite_float(epoch_tdb_seconds,
             on_error: fn _ -> pm_invalid("epoch_tdb_seconds", "must be a finite number") end
           ) do
      case NIF.polar_motion_provider_polar_motion_at_tdb_seconds(handle, epoch) do
        {:ok, pair} -> {:ok, pair}
        {:error, details} -> {:error, struct!(FrameTransformError, details)}
      end
    end
  end

  @doc "Evaluate Earth orientation at TDB seconds past J2000."
  @spec orientation_at_tdb_seconds(t(), number()) ::
          {:ok, EarthOrientation.t()} | {:error, FrameTransformError.t()}
  def orientation_at_tdb_seconds(provider, epoch_tdb_seconds) do
    with {:ok, %__MODULE__{handle: handle}} <-
           Terms.struct_of(provider, __MODULE__, fn _ ->
             pm_invalid("provider", "expected PolarMotionSeriesEarthOrientationProvider")
           end),
         {:ok, epoch} <-
           Numbers.finite_float(epoch_tdb_seconds,
             on_error: fn _ -> pm_invalid("epoch_tdb_seconds", "must be a finite number") end
           ) do
      case NIF.polar_motion_provider_orientation_at_tdb_seconds(handle, epoch) do
        {:ok, orientation} -> {:ok, struct!(EarthOrientation, orientation)}
        {:error, details} -> {:error, struct!(FrameTransformError, details)}
      end
    end
  end

  @doc "Evaluate an `EarthOrientationHandle` at TDB seconds past J2000."
  @spec orientation_handle_at_tdb_seconds(t(), number()) ::
          {:ok, EarthOrientationHandle.t()} | {:error, FrameTransformError.t()}
  def orientation_handle_at_tdb_seconds(provider, epoch_tdb_seconds) do
    with {:ok, %__MODULE__{handle: handle}} <-
           Terms.struct_of(provider, __MODULE__, fn _ ->
             pm_invalid("provider", "expected PolarMotionSeriesEarthOrientationProvider")
           end),
         {:ok, epoch} <-
           Numbers.finite_float(epoch_tdb_seconds,
             on_error: fn _ -> pm_invalid("epoch_tdb_seconds", "must be a finite number") end
           ) do
      case NIF.polar_motion_provider_orientation_handle_at_tdb_seconds(handle, epoch) do
        {:ok, orientation_handle} -> {:ok, %EarthOrientationHandle{handle: orientation_handle}}
        {:error, details} -> {:error, struct!(FrameTransformError, details)}
      end
    end
  end

  defp encode_samples(samples) do
    samples
    |> Enum.reduce_while({:ok, []}, fn sample, {:ok, acc} ->
      case encode_sample(sample) do
        {:ok, encoded} -> {:cont, {:ok, [encoded | acc]}}
        {:error, _} = err -> {:halt, err}
      end
    end)
    |> case do
      {:ok, rev} -> {:ok, Enum.reverse(rev)}
      {:error, _} = err -> err
    end
  end

  defp encode_sample(%PolarMotionSample{epoch_tdb_seconds: t, xp_rad: x, yp_rad: y}), do: encode_sample_fields(t, x, y)

  defp encode_sample(%{epoch_tdb_seconds: t, xp_rad: x, yp_rad: y} = m) when not is_struct(m),
    do: encode_sample_fields(t, x, y)

  defp encode_sample(_other), do: {:error, pm_invalid("samples", "invalid PolarMotionSample entry")}

  defp encode_sample_fields(t, x, y) do
    with {:ok, tf} <- Numbers.finite_float(t, on_error: fn _ -> pm_invalid("epoch_tdb_seconds", "must be finite") end),
         {:ok, xf} <- Numbers.finite_float(x, on_error: fn _ -> pm_invalid("xp_rad", "must be finite") end),
         {:ok, yf} <- Numbers.finite_float(y, on_error: fn _ -> pm_invalid("yp_rad", "must be finite") end) do
      {:ok, %{epoch_tdb_seconds: tf, xp_rad: xf, yp_rad: yf}}
    end
  end

  defp pm_invalid(field, reason) do
    %FrameTransformError{
      kind: :invalid_input,
      detail: %{field: field, reason: reason},
      message: "invalid polar motion provider input #{field}: #{reason}"
    }
  end
end

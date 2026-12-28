defmodule Sidereon.Iers2010EarthOrientationProvider do
  @moduledoc "IERS 2010 Earth orientation from daily EOP samples and subdaily corrections."

  alias Sidereon.EOP
  alias Sidereon.EOP.TimeScales
  alias Sidereon.NIF
  alias Sidereon.Validation.Numbers
  alias Sidereon.Validation.Terms

  @enforce_keys [:handle]
  defstruct [:handle]
  @opaque t :: %__MODULE__{handle: reference()}

  defmodule Iers2010EopSample do
    @moduledoc """
    Daily Earth orientation at midnight UTC MJD. Polar motion and celestial pole
    offsets are in arcseconds, UT1−UTC and excess length of day are in seconds,
    and optional polar rates are in radians per second. A length of day or a
    celestial pole offset that the source does not state is `nil`. The provider takes
    a missing length of day from the neighbouring UT1−UTC values. It has no source
    for missing pole offsets and refuses an epoch on or next to such a sample, naming
    `dx_arcsec, dy_arcsec`. This struct compares by value.
    """
    @enforce_keys [:mjd_utc, :xp_arcsec, :yp_arcsec, :ut1_minus_utc_s, :lod_s, :dx_arcsec, :dy_arcsec]
    defstruct [:mjd_utc, :xp_arcsec, :yp_arcsec, :ut1_minus_utc_s, :lod_s, :dx_arcsec, :dy_arcsec, :pole_rates_rad_s]

    @type t :: %__MODULE__{
            mjd_utc: integer(),
            xp_arcsec: float(),
            yp_arcsec: float(),
            ut1_minus_utc_s: float(),
            lod_s: float() | nil,
            dx_arcsec: float() | nil,
            dy_arcsec: float() | nil,
            pole_rates_rad_s: {float(), float()} | nil
          }
  end

  defmodule EarthOrientation do
    @moduledoc """
    Earth orientation at a single epoch. Rotation matrices are row-major.
    The quaternion represents GCRF to ITRF with the scalar component first.
    This struct compares by value.
    """
    @enforce_keys [
      :iers2010_quaternion,
      :earth_rotation_vector_itrf_rad_s,
      :ut1_degraded,
      :gcrf_to_itrf_matrix,
      :itrf_to_gcrf_matrix,
      :gcrf_to_itrf_rotation_rate_matrix,
      :itrf_to_gcrf_rotation_rate_matrix
    ]
    defstruct @enforce_keys

    @type vector :: {float(), float(), float()}
    @type t :: %__MODULE__{
            iers2010_quaternion: {float(), float(), float(), float()} | nil,
            earth_rotation_vector_itrf_rad_s: vector(),
            ut1_degraded: :before_coverage | :after_coverage | nil,
            gcrf_to_itrf_matrix: [vector()],
            itrf_to_gcrf_matrix: [vector()],
            gcrf_to_itrf_rotation_rate_matrix: [vector()],
            itrf_to_gcrf_rotation_rate_matrix: [vector()]
          }
  end

  defmodule FrameTransformError do
    @moduledoc "An orientation evaluation refusal with its details."
    defstruct [:kind, :detail, :message]
    @type t :: %__MODULE__{kind: atom(), detail: map(), message: String.t()}

    defimpl String.Chars do
      def to_string(error), do: error.message
    end
  end

  defmodule EarthOrientationHandle do
    @moduledoc "An evaluated Earth orientation for position transforms. Use `equal?/2` to compare its value."

    use Sidereon.Validation.OptionKeys

    alias Sidereon.Coordinates
    alias Sidereon.Iers2010EarthOrientationProvider.EarthOrientation
    alias Sidereon.Iers2010EarthOrientationProvider.FrameTransformError
    alias Sidereon.NIF

    @derive {Inspect, except: [:handle]}
    @enforce_keys [:handle]
    defstruct [:handle]

    @opaque t :: %__MODULE__{handle: reference()}

    @doc "Compare two evaluated Earth orientations by value."
    @spec equal?(t(), t()) :: boolean()
    def equal?(%__MODULE__{handle: first}, %__MODULE__{handle: second}), do: NIF.earth_orientation_equal(first, second)

    @doc """
    Transform an ITRF position vector in metres to GCRF using the underlying
    orientation representation.
    """
    @spec itrf_to_gcrf_position_m(t(), {number(), number(), number()}) ::
            {:ok, EarthOrientation.vector()} | {:error, FrameTransformError.t()}
    def itrf_to_gcrf_position_m(%__MODULE__{handle: handle}, {x, y, z}) do
      case NIF.earth_orientation_itrf_to_gcrf_position_m(handle, {x / 1.0, y / 1.0, z / 1.0}) do
        {:ok, vec} -> {:ok, vec}
        {:error, details} -> {:error, struct!(FrameTransformError, details)}
      end
    end

    @doc """
    The orientation at an instant without a provider: from the UT1 of its time scales and a
    stated pole.

    `time` and the options `:polar_motion` and `:validity` are those of
    `Sidereon.Coordinates.rotation_matrix/4`. A departure from the UT1 table is in the
    `ut1_degraded` of `orientation/1`.
    """
    @spec at(Coordinates.frame_time(), keyword()) :: {:ok, t()} | {:error, Coordinates.frame_error()}
    @option_keys [:polar_motion, :validity]
    def at(time, opts \\ []) do
      with {:ok, scales, pole, validity} <- Coordinates.frame_inputs(time, opts),
           {:ok, handle} <- result(NIF.earth_orientation_at(scales, pole, validity)),
           do: {:ok, %__MODULE__{handle: handle}}
    end

    @doc "The matrices, their rates, the quaternion and the rotation vector."
    @spec orientation(t()) :: EarthOrientation.t()
    def orientation(%__MODULE__{handle: handle}),
      do: struct!(EarthOrientation, elem(NIF.earth_orientation_describe(handle), 0))

    @doc "The pole `{xp_rad, yp_rad}` of the orientation."
    @spec polar_motion(t()) :: {float(), float()}
    def polar_motion(%__MODULE__{handle: handle}), do: elem(NIF.earth_orientation_describe(handle), 1)

    @doc "The time scales of the orientation."
    @spec time_scales(t()) :: TimeScales.t()
    def time_scales(%__MODULE__{handle: handle}),
      do: struct!(TimeScales, elem(NIF.earth_orientation_describe(handle), 2))

    @doc "Transform a position in kilometres from GCRF to ITRF."
    @spec gcrf_to_itrf_position_km(t(), {number(), number(), number()}) ::
            {:ok, EarthOrientation.vector()} | {:error, FrameTransformError.t()}
    def gcrf_to_itrf_position_km(%__MODULE__{handle: handle}, position), do: position(handle, true, position)

    @doc "Transform a position in kilometres from ITRF to GCRF."
    @spec itrf_to_gcrf_position_km(t(), {number(), number(), number()}) ::
            {:ok, EarthOrientation.vector()} | {:error, FrameTransformError.t()}
    def itrf_to_gcrf_position_km(%__MODULE__{handle: handle}, position), do: position(handle, false, position)

    @doc """
    Transform a position in kilometres and a velocity in kilometres per second from GCRF to
    ITRF, with the rotation of the Earth in the velocity.
    """
    @spec gcrf_to_itrf_state_km(t(), {number(), number(), number()}, {number(), number(), number()}) ::
            {:ok, {EarthOrientation.vector(), EarthOrientation.vector()}} | {:error, FrameTransformError.t()}
    def gcrf_to_itrf_state_km(%__MODULE__{handle: handle}, position, velocity),
      do: state(handle, true, position, velocity)

    @doc "The inverse of `gcrf_to_itrf_state_km/3`."
    @spec itrf_to_gcrf_state_km(t(), {number(), number(), number()}, {number(), number(), number()}) ::
            {:ok, {EarthOrientation.vector(), EarthOrientation.vector()}} | {:error, FrameTransformError.t()}
    def itrf_to_gcrf_state_km(%__MODULE__{handle: handle}, position, velocity),
      do: state(handle, false, position, velocity)

    defp position(handle, to_itrf, position) do
      with {:ok, position} <- vector(position, "position_km"),
           do: NIF.earth_orientation_position_km(handle, to_itrf, position) |> result()
    end

    defp state(handle, to_itrf, position, velocity) do
      with {:ok, position} <- vector(position, "position_km"),
           {:ok, velocity} <- vector(velocity, "velocity_km_s"),
           do: NIF.earth_orientation_state_km(handle, to_itrf, position, velocity) |> result()
    end

    defp vector(value, field) do
      Numbers.finite_vec3(value,
        on_error: fn _ ->
          %FrameTransformError{
            kind: :invalid_input,
            detail: %{field: field, reason: "must be a finite 3-tuple"},
            message: "#{field} must be a finite 3-tuple"
          }
        end
      )
    end

    defp result({:ok, _} = result), do: result
    defp result({:error, details}), do: {:error, struct!(FrameTransformError, details)}
  end

  @doc "Build a strict provider from daily samples in increasing MJD order."
  @spec new([Iers2010EopSample.t()]) :: {:ok, t()} | {:error, FrameTransformError.t()}
  def new(samples) do
    case NIF.iers2010_new(samples) do
      {:ok, handle} -> {:ok, %__MODULE__{handle: handle}}
      {:error, details} -> {:error, struct!(FrameTransformError, details)}
    end
  end

  @doc """
  Build a strict provider from daily samples together with a caller-supplied
  leap-second table (`[Sidereon.EOP.LeapSecondEntry.t()]` or
  `Sidereon.EOP.LeapSecondFile.t()`).
  """
  @spec new_with_leap_seconds([Iers2010EopSample.t()], [EOP.LeapSecondEntry.t()] | EOP.LeapSecondFile.t()) ::
          {:ok, t()} | {:error, FrameTransformError.t() | EOP.EopFileError.t()}
  def new_with_leap_seconds(samples, leap_seconds) do
    with {:ok, validated_samples} <- validate_samples(samples),
         {:ok, leap_terms} <- EOP.encode_leap_entries(leap_seconds) do
      case NIF.iers2010_new_with_leap_seconds(validated_samples, leap_terms) do
        {:ok, handle} -> {:ok, %__MODULE__{handle: handle}}
        {:error, details} -> {:error, struct!(FrameTransformError, details)}
      end
    end
  end

  defp validate_samples(samples) do
    with {:ok, list} <-
           Terms.list(samples, fn _ ->
             %FrameTransformError{
               kind: :invalid_input,
               detail: %{field: "samples", reason: "expected list of Iers2010EopSample"},
               message: "expected list of Iers2010EopSample"
             }
           end) do
      list
      |> Enum.reduce_while({:ok, []}, fn s, {:ok, acc} ->
        case EOP.validate_iers2010_sample(s) do
          {:ok, valid} -> {:cont, {:ok, [valid | acc]}}
          {:error, _} = err -> {:halt, err}
        end
      end)
      |> case do
        {:ok, rev} -> {:ok, Enum.reverse(rev)}
        {:error, _} = err -> err
      end
    end
  end

  @doc "Return a provider using the requested validity policy outside its daily series."
  @spec with_validity(t(), :strict | :permissive) :: t()
  def with_validity(%__MODULE__{handle: handle}, validity) when validity in [:strict, :permissive] do
    %__MODULE__{handle: NIF.iers2010_with_validity(handle, validity)}
  end

  @doc "Compare daily inputs and validity policy by value."
  @spec equal?(t(), t()) :: boolean()
  def equal?(%__MODULE__{handle: first}, %__MODULE__{handle: second}), do: NIF.iers2010_equal(first, second)

  @doc "Evaluate orientation at seconds within the given UTC MJD, including leap seconds."
  @spec orientation_at_utc_mjd(t(), integer(), number()) ::
          {:ok, EarthOrientation.t()} | {:error, FrameTransformError.t()}
  def orientation_at_utc_mjd(%__MODULE__{handle: handle}, mjd, seconds) do
    decode(NIF.iers2010_orientation_at_utc_mjd(handle, mjd, seconds / 1.0))
  end

  @doc "Evaluate orientation at TDB seconds past J2000."
  @spec orientation_at_tdb_seconds(t(), number()) :: {:ok, EarthOrientation.t()} | {:error, FrameTransformError.t()}
  def orientation_at_tdb_seconds(%__MODULE__{handle: handle}, epoch) do
    decode(NIF.iers2010_orientation_at_tdb_seconds(handle, epoch / 1.0))
  end

  @doc "Evaluate an orientation handle at seconds within the given UTC MJD, including leap seconds."
  @spec orientation_handle_at_utc_mjd(t(), integer(), number()) ::
          {:ok, EarthOrientationHandle.t()} | {:error, FrameTransformError.t()}
  def orientation_handle_at_utc_mjd(%__MODULE__{handle: handle}, mjd, seconds) do
    decode_handle(NIF.iers2010_orientation_handle_at_utc_mjd(handle, mjd, seconds / 1.0))
  end

  @doc "Evaluate an orientation handle at TDB seconds past J2000."
  @spec orientation_handle_at_tdb_seconds(t(), number()) ::
          {:ok, EarthOrientationHandle.t()} | {:error, FrameTransformError.t()}
  def orientation_handle_at_tdb_seconds(%__MODULE__{handle: handle}, epoch) do
    decode_handle(NIF.iers2010_orientation_handle_at_tdb_seconds(handle, epoch / 1.0))
  end

  defp decode_handle({:ok, handle}), do: {:ok, %EarthOrientationHandle{handle: handle}}
  defp decode_handle({:error, details}), do: {:error, struct!(FrameTransformError, details)}

  defp decode({:ok, orientation}), do: {:ok, struct!(EarthOrientation, orientation)}
  defp decode({:error, details}), do: {:error, struct!(FrameTransformError, details)}
end

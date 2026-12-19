defmodule Sidereon.Frame do
  @moduledoc """
  Frame-tagged ITRF and WGS84 value types, WGS84/ITRF conversions, and the
  geocentric local North-East-Up basis.
  """

  alias Sidereon.Iers2010EarthOrientationProvider.FrameTransformError
  alias Sidereon.NIF

  @type vec3 :: {float(), float(), float()}
  @type maybe_non_finite :: number() | :infinity | :neg_infinity | :nan

  defmodule FrameValueError do
    @moduledoc "Error returned when constructing frame-tagged values from invalid inputs."
    alias Sidereon.Frame.FrameValueError

    @enforce_keys [:field, :reason, :message]
    defstruct [:field, :reason, :message]

    @type t :: %__MODULE__{field: String.t(), reason: String.t(), message: String.t()}

    defimpl String.Chars do
      def to_string(%FrameValueError{message: message}), do: message
    end
  end

  defmodule ItrfPositionM do
    @moduledoc "Position in the ITRF / IGS-realization ECEF frame in metres."

    alias Sidereon.Frame.FrameValueError
    alias Sidereon.Frame.ItrfPositionM
    alias Sidereon.NIF

    @enforce_keys [:x_m, :y_m, :z_m]
    defstruct [:x_m, :y_m, :z_m]

    @type t :: %__MODULE__{x_m: float(), y_m: float(), z_m: float()}

    @doc "Construct a validated ITRF ECEF position from metre components."
    @spec new(Sidereon.Frame.maybe_non_finite(), Sidereon.Frame.maybe_non_finite(), Sidereon.Frame.maybe_non_finite()) ::
            {:ok, t()} | {:error, FrameValueError.t()}
    def new(x_m, y_m, z_m) do
      case NIF.frame_itrf_position_new(x_m, y_m, z_m) do
        {:ok, map} -> {:ok, struct!(__MODULE__, map)}
        {:error, %{} = err} -> {:error, struct!(FrameValueError, err)}
      end
    end

    @doc "Return components as `{x_m, y_m, z_m}`."
    @spec as_array(t()) :: Sidereon.Frame.vec3()
    def as_array(%__MODULE__{x_m: x, y_m: y, z_m: z}), do: {x, y, z}

    defimpl String.Chars do
      def to_string(%ItrfPositionM{x_m: x, y_m: y, z_m: z}) do
        NIF.frame_itrf_position_to_string(x / 1.0, y / 1.0, z / 1.0)
      end
    end
  end

  defmodule ItrfVelocityMS do
    @moduledoc "Velocity in the ITRF / IGS-realization ECEF frame in metres per second."

    alias Sidereon.Frame.FrameValueError
    alias Sidereon.NIF

    @enforce_keys [:vx_m_s, :vy_m_s, :vz_m_s]
    defstruct [:vx_m_s, :vy_m_s, :vz_m_s]

    @type t :: %__MODULE__{vx_m_s: float(), vy_m_s: float(), vz_m_s: float()}

    @doc "Construct a validated ITRF ECEF velocity from metre-per-second components."
    @spec new(Sidereon.Frame.maybe_non_finite(), Sidereon.Frame.maybe_non_finite(), Sidereon.Frame.maybe_non_finite()) ::
            {:ok, t()} | {:error, FrameValueError.t()}
    def new(vx_m_s, vy_m_s, vz_m_s) do
      case NIF.frame_itrf_velocity_new(vx_m_s, vy_m_s, vz_m_s) do
        {:ok, map} -> {:ok, struct!(__MODULE__, map)}
        {:error, %{} = err} -> {:error, struct!(FrameValueError, err)}
      end
    end

    @doc "Return components as `{vx_m_s, vy_m_s, vz_m_s}`."
    @spec as_array(t()) :: Sidereon.Frame.vec3()
    def as_array(%__MODULE__{vx_m_s: vx, vy_m_s: vy, vz_m_s: vz}), do: {vx, vy, vz}
  end

  defmodule Wgs84Geodetic do
    @moduledoc "WGS84 geodetic position with latitude and longitude in radians and height in metres."

    alias Sidereon.Frame.FrameValueError
    alias Sidereon.Frame.Wgs84Geodetic
    alias Sidereon.NIF

    @enforce_keys [:lat_rad, :lon_rad, :height_m]
    defstruct [:lat_rad, :lon_rad, :height_m]

    @type t :: %__MODULE__{lat_rad: float(), lon_rad: float(), height_m: float()}

    @doc "Construct a validated WGS84 geodetic position from radians and metres."
    @spec new(Sidereon.Frame.maybe_non_finite(), Sidereon.Frame.maybe_non_finite(), Sidereon.Frame.maybe_non_finite()) ::
            {:ok, t()} | {:error, FrameValueError.t()}
    def new(lat_rad, lon_rad, height_m) do
      case NIF.frame_wgs84_geodetic_new(lat_rad, lon_rad, height_m) do
        {:ok, map} -> {:ok, struct!(__MODULE__, map)}
        {:error, %{} = err} -> {:error, struct!(FrameValueError, err)}
      end
    end

    defimpl String.Chars do
      def to_string(%Wgs84Geodetic{lat_rad: lat, lon_rad: lon, height_m: h}) do
        NIF.frame_wgs84_geodetic_to_string(lat / 1.0, lon / 1.0, h / 1.0)
      end
    end
  end

  @doc "Convert a WGS84 geodetic position (radians, metres) to an ITRF/ECEF position (metres)."
  @spec geodetic_to_itrf(Wgs84Geodetic.t()) :: {:ok, ItrfPositionM.t()} | {:error, FrameTransformError.t()}
  def geodetic_to_itrf(%Wgs84Geodetic{lat_rad: lat, lon_rad: lon, height_m: h}) do
    case NIF.frame_geodetic_to_itrf(lat / 1.0, lon / 1.0, h / 1.0) do
      {:ok, map} -> {:ok, struct!(ItrfPositionM, map)}
      {:error, %{} = details} -> {:error, struct!(FrameTransformError, details)}
    end
  end

  @doc "Convert an ITRF/ECEF position (metres) to a WGS84 geodetic position (radians, metres)."
  @spec itrf_to_geodetic(ItrfPositionM.t()) :: {:ok, Wgs84Geodetic.t()} | {:error, FrameTransformError.t()}
  def itrf_to_geodetic(%ItrfPositionM{x_m: x, y_m: y, z_m: z}) do
    case NIF.frame_itrf_to_geodetic(x / 1.0, y / 1.0, z / 1.0) do
      {:ok, map} -> {:ok, struct!(Wgs84Geodetic, map)}
      {:error, %{} = details} -> {:error, struct!(FrameTransformError, details)}
    end
  end

  @doc "Geocentric local vertical unit vector (`position / |position|`, degenerating to `+Z`)."
  @spec geocentric_up(vec3() | ItrfPositionM.t()) :: vec3()
  def geocentric_up(%ItrfPositionM{} = pos), do: geocentric_up(ItrfPositionM.as_array(pos))

  def geocentric_up({x, y, z}) when is_number(x) and is_number(y) and is_number(z) do
    NIF.frame_geocentric_up({x / 1.0, y / 1.0, z / 1.0})
  end

  @doc "East unit vector of the geocentric local frame (`normalize(Z x up)`, degenerating to `+X`)."
  @spec geocentric_east(vec3()) :: vec3()
  def geocentric_east({x, y, z}) when is_number(x) and is_number(y) and is_number(z) do
    NIF.frame_geocentric_east({x / 1.0, y / 1.0, z / 1.0})
  end

  @doc "Geocentric local North-East-Up basis `{north, east, up}` at an ECEF position in metres."
  @spec geocentric_neu_basis(vec3() | ItrfPositionM.t()) :: {vec3(), vec3(), vec3()}
  def geocentric_neu_basis(%ItrfPositionM{} = pos), do: geocentric_neu_basis(ItrfPositionM.as_array(pos))

  def geocentric_neu_basis({x, y, z}) when is_number(x) and is_number(y) and is_number(z) do
    NIF.frame_geocentric_neu_basis({x / 1.0, y / 1.0, z / 1.0})
  end
end

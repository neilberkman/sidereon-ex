defmodule Sidereon.Geodesic do
  @moduledoc """
  Geodesic direct, inverse, general-ellipsoid, polygon area/perimeter, and
  open-polyline length calculations.

  Angles are degrees, distances are metres, and areas are square metres at this
  boundary. The underlying solver is Karney's order-6 geodesic algorithm from
  `sidereon-core`.
  """

  alias Sidereon.GNSS.Ionosphere.Numeric
  alias Sidereon.NIF

  @type maybe_non_finite :: number() | :infinity | :neg_infinity | :nan
  @type vertex_deg :: {maybe_non_finite(), maybe_non_finite()}

  defmodule GeodesicError do
    @moduledoc """
    Invalid-input detail returned by geodesic solves.
    """

    @enforce_keys [:field, :reason]
    defstruct [:field, :reason]

    @type t :: %__MODULE__{field: String.t(), reason: String.t()}

    @doc false
    @spec from_nif(map()) :: t()
    def from_nif(%{field: field, reason: reason}), do: %__MODULE__{field: field, reason: reason}
  end

  defmodule GeodesicPolygonOptions do
    @moduledoc """
    Orientation and sign options for geodesic polygon area reduction.
    """

    defstruct reverse: false, signed: true

    @type t :: %__MODULE__{reverse: boolean(), signed: boolean()}

    @doc "Return default polygon reduction options (`reverse: false, signed: true`)."
    @spec default() :: t()
    def default, do: %__MODULE__{}

    @doc "Construct polygon reduction options with explicit `reverse` and `signed` flags."
    @spec new(boolean(), boolean()) :: t()
    def new(reverse, signed) when is_boolean(reverse) and is_boolean(signed) do
      %__MODULE__{reverse: reverse, signed: signed}
    end

    @doc "Set whether clockwise traversal counts as positive area."
    @spec with_reverse(t(), boolean()) :: t()
    def with_reverse(%__MODULE__{} = opts, reverse) when is_boolean(reverse), do: %{opts | reverse: reverse}

    @doc "Set whether area is reduced to signed `(-A0/2, A0/2]` (`true`) or unsigned `[0, A0)` (`false`)."
    @spec with_signed(t(), boolean()) :: t()
    def with_signed(%__MODULE__{} = opts, signed) when is_boolean(signed), do: %{opts | signed: signed}
  end

  defmodule GeodesicPolygonResult do
    @moduledoc """
    Vertex count, perimeter/length, and optional area of a geodesic polygon or
    polyline.
    """

    @enforce_keys [:vertices, :perimeter_m, :area_m2]
    defstruct [:vertices, :perimeter_m, :area_m2]

    @type t :: %__MODULE__{
            vertices: non_neg_integer(),
            perimeter_m: float(),
            area_m2: float() | nil
          }

    @doc false
    @spec from_nif(map()) :: t()
    def from_nif(map), do: struct!(__MODULE__, map)
  end

  defmodule GeodesicPolygonWithHolesResult do
    @moduledoc """
    Net area and combined perimeter of a geodesic polygon with separate hole rings.
    """

    @enforce_keys [:exterior_area_m2, :holes_area_m2, :area_m2, :perimeter_m, :hole_count]
    defstruct [:exterior_area_m2, :holes_area_m2, :area_m2, :perimeter_m, :hole_count]

    @type t :: %__MODULE__{
            exterior_area_m2: float(),
            holes_area_m2: float(),
            area_m2: float(),
            perimeter_m: float(),
            hole_count: non_neg_integer()
          }

    @doc false
    @spec from_nif(map()) :: t()
    def from_nif(map), do: struct!(__MODULE__, map)
  end

  defmodule GeodesicEllipsoid do
    @moduledoc """
    An ellipsoid of revolution configured for Karney's geodesic algorithms
    (oblate, spherical, or prolate).
    """

    alias Sidereon.Geodesic
    alias Sidereon.Geodesic.{
      GeodesicError,
      GeodesicPolygon,
      GeodesicPolygonOptions,
      GeodesicPolygonResult,
      GeodesicPolygonWithHolesResult
    }
    alias Sidereon.NIF

    @derive {Inspect, except: [:handle]}
    @enforce_keys [:handle]
    defstruct [:handle]

    @opaque t :: %__MODULE__{handle: reference()}

    @doc "Construct an ellipsoid from equatorial radius `a` (metres) and flattening `f` (`f < 1`)."
    @spec new(Geodesic.maybe_non_finite(), Geodesic.maybe_non_finite()) ::
            {:ok, t()} | {:error, GeodesicError.t()}
    def new(equatorial_radius_m, flattening) do
      case NIF.geodesic_ellipsoid_new(equatorial_radius_m, flattening) do
        {:ok, handle} -> {:ok, %__MODULE__{handle: handle}}
        {:error, err} -> {:error, GeodesicError.from_nif(err)}
      end
    end

    @doc "Return the WGS84 reference ellipsoid."
    @spec wgs84() :: t()
    def wgs84, do: %__MODULE__{handle: NIF.geodesic_ellipsoid_wgs84()}

    @doc "Return the GRS80 reference ellipsoid."
    @spec grs80() :: t()
    def grs80, do: %__MODULE__{handle: NIF.geodesic_ellipsoid_grs80()}

    @doc "Construct a sphere (`flattening = 0.0`) with the given radius in metres."
    @spec sphere(Geodesic.maybe_non_finite()) :: {:ok, t()} | {:error, GeodesicError.t()}
    def sphere(radius_m) do
      case NIF.geodesic_ellipsoid_sphere(radius_m) do
        {:ok, handle} -> {:ok, %__MODULE__{handle: handle}}
        {:error, err} -> {:error, GeodesicError.from_nif(err)}
      end
    end

    @doc "Equatorial radius `a` in metres."
    @spec equatorial_radius_m(t()) :: float()
    def equatorial_radius_m(%__MODULE__{} = ellipsoid), do: properties!(ellipsoid).equatorial_radius_m

    @doc "Flattening `f = (a - b) / a`."
    @spec flattening(t()) :: float()
    def flattening(%__MODULE__{} = ellipsoid), do: properties!(ellipsoid).flattening

    @doc "Polar semi-axis `b = a * (1 - f)` in metres."
    @spec polar_radius_m(t()) :: float()
    def polar_radius_m(%__MODULE__{} = ellipsoid), do: properties!(ellipsoid).polar_radius_m

    @doc "Total surface area of the ellipsoid in square metres."
    @spec total_area_m2(t()) :: float()
    def total_area_m2(%__MODULE__{} = ellipsoid), do: properties!(ellipsoid).total_area_m2

    @doc "Solve the direct geodesic problem on this ellipsoid."
    @spec direct(
            t(),
            Geodesic.maybe_non_finite(),
            Geodesic.maybe_non_finite(),
            Geodesic.maybe_non_finite(),
            Geodesic.maybe_non_finite()
          ) :: {:ok, Geodesic.direct_detailed_result()} | {:error, GeodesicError.t()}
    def direct(%__MODULE__{handle: handle}, lat1_deg, lon1_deg, azi1_deg, s12_m) do
      case NIF.geodesic_ellipsoid_direct(handle, lat1_deg, lon1_deg, azi1_deg, s12_m) do
        {:ok, result} -> {:ok, result}
        {:error, err} -> {:error, GeodesicError.from_nif(err)}
      end
    end

    @doc "Solve the inverse geodesic problem on this ellipsoid."
    @spec inverse(
            t(),
            Geodesic.maybe_non_finite(),
            Geodesic.maybe_non_finite(),
            Geodesic.maybe_non_finite(),
            Geodesic.maybe_non_finite()
          ) :: {:ok, Geodesic.inverse_detailed_result()} | {:error, GeodesicError.t()}
    def inverse(%__MODULE__{handle: handle}, lat1_deg, lon1_deg, lat2_deg, lon2_deg) do
      case NIF.geodesic_ellipsoid_inverse(handle, lat1_deg, lon1_deg, lat2_deg, lon2_deg) do
        {:ok, result} -> {:ok, result}
        {:error, err} -> {:error, GeodesicError.from_nif(err)}
      end
    end

    @doc "Create an empty incremental closed-polygon accumulator on this ellipsoid."
    @spec polygon(t()) :: GeodesicPolygon.t()
    def polygon(%__MODULE__{} = ellipsoid), do: GeodesicPolygon.new(ellipsoid)

    @doc "Create an empty incremental open-polyline accumulator on this ellipsoid."
    @spec polyline(t()) :: GeodesicPolygon.t()
    def polyline(%__MODULE__{} = ellipsoid), do: GeodesicPolygon.polyline(ellipsoid)

    @doc "Compute signed area and perimeter of a closed polygon on this ellipsoid."
    @spec polygon_area_perimeter(t(), [Geodesic.vertex_deg()]) ::
            {:ok, GeodesicPolygonResult.t()} | {:error, GeodesicError.t()}
    def polygon_area_perimeter(%__MODULE__{} = ellipsoid, vertices_deg) when is_list(vertices_deg) do
      polygon_area_perimeter_with(ellipsoid, vertices_deg, GeodesicPolygonOptions.default())
    end

    @doc "Compute area and perimeter of a closed polygon on this ellipsoid with `options`."
    @spec polygon_area_perimeter_with(t(), [Geodesic.vertex_deg()], GeodesicPolygonOptions.t() | keyword()) ::
            {:ok, GeodesicPolygonResult.t()} | {:error, GeodesicError.t()}
    def polygon_area_perimeter_with(%__MODULE__{handle: handle}, vertices_deg, options) when is_list(vertices_deg) do
      with {:ok, {reverse, signed}} <- Geodesic.polygon_options(options) do
        case NIF.geodesic_ellipsoid_polygon_area_perimeter(handle, vertices_deg, reverse, signed) do
          {:ok, res} -> {:ok, GeodesicPolygonResult.from_nif(res)}
          {:error, err} -> {:error, GeodesicError.from_nif(err)}
        end
      end
    end

    @doc "Compute the length of an open polyline on this ellipsoid."
    @spec polyline_length(t(), [Geodesic.vertex_deg()]) ::
            {:ok, GeodesicPolygonResult.t()} | {:error, GeodesicError.t()}
    def polyline_length(%__MODULE__{handle: handle}, vertices_deg) when is_list(vertices_deg) do
      case NIF.geodesic_ellipsoid_polyline_length(handle, vertices_deg) do
        {:ok, res} -> {:ok, GeodesicPolygonResult.from_nif(res)}
        {:error, err} -> {:error, GeodesicError.from_nif(err)}
      end
    end

    @doc "Compute net area and total perimeter of a closed polygon with hole rings on this ellipsoid."
    @spec polygon_with_holes_area_perimeter(t(), [Geodesic.vertex_deg()], [[Geodesic.vertex_deg()]]) ::
            {:ok, GeodesicPolygonWithHolesResult.t()} | {:error, GeodesicError.t()}
    def polygon_with_holes_area_perimeter(%__MODULE__{} = ellipsoid, exterior_deg, holes_deg)
        when is_list(exterior_deg) and is_list(holes_deg) do
      polygon_with_holes_area_perimeter_with(ellipsoid, exterior_deg, holes_deg, GeodesicPolygonOptions.default())
    end

    @doc "Compute net area and total perimeter of a closed polygon with hole rings and `options` on this ellipsoid."
    @spec polygon_with_holes_area_perimeter_with(
            t(),
            [Geodesic.vertex_deg()],
            [[Geodesic.vertex_deg()]],
            GeodesicPolygonOptions.t() | keyword()
          ) :: {:ok, GeodesicPolygonWithHolesResult.t()} | {:error, GeodesicError.t()}
    def polygon_with_holes_area_perimeter_with(%__MODULE__{handle: handle}, exterior_deg, holes_deg, options)
        when is_list(exterior_deg) and is_list(holes_deg) do
      with {:ok, {reverse, signed}} <- Geodesic.polygon_options(options) do
        case NIF.geodesic_ellipsoid_polygon_with_holes_area_perimeter(handle, exterior_deg, holes_deg, reverse, signed) do
          {:ok, res} -> {:ok, GeodesicPolygonWithHolesResult.from_nif(res)}
          {:error, err} -> {:error, GeodesicError.from_nif(err)}
        end
      end
    end

    defp properties!(%__MODULE__{handle: handle}) do
      case NIF.geodesic_ellipsoid_properties(handle) do
        {:ok, props} -> props
        {:error, err} -> raise ArgumentError, inspect(err)
      end
    end
  end

  defmodule GeodesicPolygon do
    @moduledoc """
    Immutable incremental geodesic polygon or open-polyline accumulator.

    Each `add_point/3`, `add_edge/3`, and `clear/1` returns a new accumulator
    handle without mutating the prior value.
    """

    alias Sidereon.Geodesic
    alias Sidereon.Geodesic.{GeodesicEllipsoid, GeodesicError, GeodesicPolygonOptions, GeodesicPolygonResult}
    alias Sidereon.NIF

    @derive {Inspect, except: [:handle]}
    @enforce_keys [:handle]
    defstruct [:handle]

    @opaque t :: %__MODULE__{handle: reference()}

    @doc "Create an empty closed-polygon accumulator on `ellipsoid`."
    @spec new(GeodesicEllipsoid.t()) :: t()
    def new(%GeodesicEllipsoid{handle: handle}) do
      {:ok, poly} = NIF.geodesic_polygon_new(handle, false)
      %__MODULE__{handle: poly}
    end

    @doc "Create an empty closed-polygon accumulator on WGS84."
    @spec wgs84() :: t()
    def wgs84, do: %__MODULE__{handle: NIF.geodesic_polygon_wgs84(false)}

    @doc "Create an empty open-polyline accumulator on `ellipsoid`."
    @spec polyline(GeodesicEllipsoid.t()) :: t()
    def polyline(%GeodesicEllipsoid{handle: handle}) do
      {:ok, poly} = NIF.geodesic_polygon_new(handle, true)
      %__MODULE__{handle: poly}
    end

    @doc "Create an empty open-polyline accumulator on WGS84."
    @spec wgs84_polyline() :: t()
    def wgs84_polyline, do: %__MODULE__{handle: NIF.geodesic_polygon_wgs84(true)}

    @doc "Return a reset empty accumulator preserving the ellipsoid and polygon/polyline mode."
    @spec clear(t()) :: t()
    def clear(%__MODULE__{handle: handle}) do
      {:ok, cleared} = NIF.geodesic_polygon_clear(handle)
      %__MODULE__{handle: cleared}
    end

    @doc "Number of vertices added so far."
    @spec count(t()) :: non_neg_integer()
    def count(%__MODULE__{} = poly), do: info!(poly).count

    @doc "Whether this accumulator measures an open polyline (`true`) or closed polygon (`false`)."
    @spec is_polyline?(t()) :: boolean()
    def is_polyline?(%__MODULE__{} = poly), do: info!(poly).is_polyline

    @doc "Ellipsoid used by this accumulator."
    @spec ellipsoid(t()) :: GeodesicEllipsoid.t()
    def ellipsoid(%__MODULE__{} = poly), do: %GeodesicEllipsoid{handle: info!(poly).ellipsoid}

    @doc "Current vertex `{lat_deg, lon_deg}`, or `nil` if empty."
    @spec current_point_deg(t()) :: {float(), float()} | nil
    def current_point_deg(%__MODULE__{} = poly), do: info!(poly).current_point_deg

    @doc "Add a vertex `(lat_deg, lon_deg)` in degrees, returning the updated accumulator."
    @spec add_point(t(), Geodesic.maybe_non_finite(), Geodesic.maybe_non_finite()) ::
            {:ok, t()} | {:error, GeodesicError.t()}
    def add_point(%__MODULE__{handle: handle}, lat_deg, lon_deg) do
      case NIF.geodesic_polygon_add_point(handle, lat_deg, lon_deg) do
        {:ok, next} -> {:ok, %__MODULE__{handle: next}}
        {:error, err} -> {:error, GeodesicError.from_nif(err)}
      end
    end

    @doc "Add an edge along forward azimuth `azi_deg` for signed distance `length_m`."
    @spec add_edge(t(), Geodesic.maybe_non_finite(), Geodesic.maybe_non_finite()) ::
            {:ok, t()} | {:error, GeodesicError.t()}
    def add_edge(%__MODULE__{handle: handle}, azi_deg, length_m) do
      case NIF.geodesic_polygon_add_edge(handle, azi_deg, length_m) do
        {:ok, next} -> {:ok, %__MODULE__{handle: next}}
        {:error, err} -> {:error, GeodesicError.from_nif(err)}
      end
    end

    @doc "Compute current perimeter and area using default options."
    @spec compute(t()) :: {:ok, GeodesicPolygonResult.t()} | {:error, GeodesicError.t()}
    def compute(%__MODULE__{} = poly), do: compute_with(poly, GeodesicPolygonOptions.default())

    @doc "Compute current perimeter and area using `options`."
    @spec compute_with(t(), GeodesicPolygonOptions.t() | keyword()) ::
            {:ok, GeodesicPolygonResult.t()} | {:error, GeodesicError.t()}
    def compute_with(%__MODULE__{handle: handle}, options) do
      with {:ok, {reverse, signed}} <- Geodesic.polygon_options(options) do
        case NIF.geodesic_polygon_compute(handle, reverse, signed) do
          {:ok, res} -> {:ok, GeodesicPolygonResult.from_nif(res)}
          {:error, err} -> {:error, GeodesicError.from_nif(err)}
        end
      end
    end

    @doc "Preview perimeter and area with a tentative final vertex `(lat_deg, lon_deg)`."
    @spec test_point(t(), Geodesic.maybe_non_finite(), Geodesic.maybe_non_finite()) ::
            {:ok, GeodesicPolygonResult.t()} | {:error, GeodesicError.t()}
    def test_point(%__MODULE__{} = poly, lat_deg, lon_deg) do
      test_point_with(poly, lat_deg, lon_deg, GeodesicPolygonOptions.default())
    end

    @doc "Preview perimeter and area with a tentative final vertex and `options`."
    @spec test_point_with(
            t(),
            Geodesic.maybe_non_finite(),
            Geodesic.maybe_non_finite(),
            GeodesicPolygonOptions.t() | keyword()
          ) :: {:ok, GeodesicPolygonResult.t()} | {:error, GeodesicError.t()}
    def test_point_with(%__MODULE__{handle: handle}, lat_deg, lon_deg, options) do
      with {:ok, {reverse, signed}} <- Geodesic.polygon_options(options) do
        case NIF.geodesic_polygon_test_point(handle, lat_deg, lon_deg, reverse, signed) do
          {:ok, res} -> {:ok, GeodesicPolygonResult.from_nif(res)}
          {:error, err} -> {:error, GeodesicError.from_nif(err)}
        end
      end
    end

    @doc "Preview perimeter and area with a tentative final edge `(azi_deg, length_m)`."
    @spec test_edge(t(), Geodesic.maybe_non_finite(), Geodesic.maybe_non_finite()) ::
            {:ok, GeodesicPolygonResult.t()} | {:error, GeodesicError.t()}
    def test_edge(%__MODULE__{} = poly, azi_deg, length_m) do
      test_edge_with(poly, azi_deg, length_m, GeodesicPolygonOptions.default())
    end

    @doc "Preview perimeter and area with a tentative final edge and `options`."
    @spec test_edge_with(
            t(),
            Geodesic.maybe_non_finite(),
            Geodesic.maybe_non_finite(),
            GeodesicPolygonOptions.t() | keyword()
          ) :: {:ok, GeodesicPolygonResult.t()} | {:error, GeodesicError.t()}
    def test_edge_with(%__MODULE__{handle: handle}, azi_deg, length_m, options) do
      with {:ok, {reverse, signed}} <- Geodesic.polygon_options(options) do
        case NIF.geodesic_polygon_test_edge(handle, azi_deg, length_m, reverse, signed) do
          {:ok, res} -> {:ok, GeodesicPolygonResult.from_nif(res)}
          {:error, err} -> {:error, GeodesicError.from_nif(err)}
        end
      end
    end

    defp info!(%__MODULE__{handle: handle}) do
      case NIF.geodesic_polygon_info(handle) do
        {:ok, info} -> info
        {:error, err} -> raise ArgumentError, inspect(err)
      end
    end
  end

  @typedoc "Inverse geodesic result."
  @type inverse_result :: %{s12_m: float(), azi1_deg: float(), azi2_deg: float()}

  @typedoc "Direct geodesic result."
  @type direct_result :: %{lat2_deg: float(), lon2_deg: float(), azi2_deg: float()}

  @doc """
  Solve the WGS84 inverse geodesic problem.

  Inputs are point 1 latitude and longitude followed by point 2 latitude and
  longitude, all in degrees. Returns geodesic distance and forward azimuths.
  """
  @spec inverse(number(), number(), number(), number()) ::
          {:ok, inverse_result()} | {:error, GeodesicError.t()}
  def inverse(lat1_deg, lon1_deg, lat2_deg, lon2_deg) do
    case inverse_result(&NIF.geodesic_inverse/4, lat1_deg, lon1_deg, lat2_deg, lon2_deg) do
      {:ok, {s12_m, azi1_deg, azi2_deg}} ->
        {:ok, %{s12_m: s12_m, azi1_deg: azi1_deg, azi2_deg: azi2_deg}}

      {:error, error} ->
        {:error, error(error)}
    end
  end

  @doc """
  Solve the WGS84 direct geodesic problem.

  Inputs are point 1 latitude, longitude, forward azimuth, and geodesic distance.
  Returns point 2 latitude, longitude, and forward azimuth.
  """
  @spec direct(number(), number(), number(), number()) ::
          {:ok, direct_result()} | {:error, GeodesicError.t()}
  def direct(lat1_deg, lon1_deg, azi1_deg, s12_m) do
    case direct_result(&NIF.geodesic_direct/4, lat1_deg, lon1_deg, azi1_deg, s12_m) do
      {:ok, {lat2_deg, lon2_deg, azi2_deg}} ->
        {:ok, %{lat2_deg: lat2_deg, lon2_deg: lon2_deg, azi2_deg: azi2_deg}}

      {:error, error} ->
        {:error, error(error)}
    end
  end

  @type inverse_detailed_result :: %{
          azi1_deg: float(),
          azi2_deg: float(),
          s12_m: float(),
          a12_deg: float(),
          m12_m: float(),
          scale12: float(),
          scale21: float()
        }

  @doc """
  Solve the inverse problem with auxiliary arc `a12_deg`, reduced length
  `m12_m` in metres and geodesic scales `scale12` and `scale21`.
  """
  @spec inverse_detailed(number(), number(), number(), number()) ::
          {:ok, inverse_detailed_result()} | {:error, GeodesicError.t()}
  def inverse_detailed(lat1_deg, lon1_deg, lat2_deg, lon2_deg) do
    case inverse_result(&NIF.geodesic_inverse_detailed/4, lat1_deg, lon1_deg, lat2_deg, lon2_deg) do
      {:ok, result} -> {:ok, result}
      {:error, fields} -> {:error, error(fields)}
    end
  end

  @type direct_detailed_result :: %{
          lat2_deg: float(),
          lon2_deg: float(),
          azi2_deg: float(),
          s12_m: float(),
          a12_deg: float(),
          m12_m: float(),
          scale12: float(),
          scale21: float()
        }

  @doc """
  Solve the direct problem with auxiliary arc `a12_deg`, reduced length
  `m12_m` in metres and geodesic scales `scale12` and `scale21`.
  """
  @spec direct_detailed(number(), number(), number(), number()) ::
          {:ok, direct_detailed_result()} | {:error, GeodesicError.t()}
  def direct_detailed(lat1_deg, lon1_deg, azi1_deg, s12_m) do
    case direct_result(&NIF.geodesic_direct_detailed/4, lat1_deg, lon1_deg, azi1_deg, s12_m) do
      {:ok, result} -> {:ok, result}
      {:error, fields} -> {:error, error(fields)}
    end
  end

  # --- Top-level WGS84 polygon & polyline helpers --------------------------

  @doc "Compute signed area and perimeter of a closed WGS84 geodesic polygon."
  @spec polygon_area_perimeter([vertex_deg()]) ::
          {:ok, GeodesicPolygonResult.t()} | {:error, GeodesicError.t()}
  def polygon_area_perimeter(vertices_deg) when is_list(vertices_deg) do
    polygon_area_perimeter_with(vertices_deg, GeodesicPolygonOptions.default())
  end

  @doc "Compute area and perimeter of a closed WGS84 geodesic polygon with `options`."
  @spec polygon_area_perimeter_with([vertex_deg()], GeodesicPolygonOptions.t() | keyword()) ::
          {:ok, GeodesicPolygonResult.t()} | {:error, GeodesicError.t()}
  def polygon_area_perimeter_with(vertices_deg, options) when is_list(vertices_deg) do
    with {:ok, {reverse, signed}} <- polygon_options(options) do
      case NIF.geodesic_polygon_area_perimeter_wgs84(vertices_deg, reverse, signed) do
        {:ok, res} -> {:ok, GeodesicPolygonResult.from_nif(res)}
        {:error, err} -> {:error, GeodesicError.from_nif(err)}
      end
    end
  end

  @doc "Compute the length of an open WGS84 geodesic polyline."
  @spec polyline_length([vertex_deg()]) ::
          {:ok, GeodesicPolygonResult.t()} | {:error, GeodesicError.t()}
  def polyline_length(vertices_deg) when is_list(vertices_deg) do
    case NIF.geodesic_polyline_length_wgs84(vertices_deg) do
      {:ok, res} -> {:ok, GeodesicPolygonResult.from_nif(res)}
      {:error, err} -> {:error, GeodesicError.from_nif(err)}
    end
  end

  @doc "Compute net area and total perimeter of a closed WGS84 polygon with hole rings."
  @spec polygon_with_holes_area_perimeter([vertex_deg()], [[vertex_deg()]]) ::
          {:ok, GeodesicPolygonWithHolesResult.t()} | {:error, GeodesicError.t()}
  def polygon_with_holes_area_perimeter(exterior_deg, holes_deg)
      when is_list(exterior_deg) and is_list(holes_deg) do
    polygon_with_holes_area_perimeter_with(exterior_deg, holes_deg, GeodesicPolygonOptions.default())
  end

  @doc "Compute net area and total perimeter of a closed WGS84 polygon with hole rings and `options`."
  @spec polygon_with_holes_area_perimeter_with(
          [vertex_deg()],
          [[vertex_deg()]],
          GeodesicPolygonOptions.t() | keyword()
        ) :: {:ok, GeodesicPolygonWithHolesResult.t()} | {:error, GeodesicError.t()}
  def polygon_with_holes_area_perimeter_with(exterior_deg, holes_deg, options)
      when is_list(exterior_deg) and is_list(holes_deg) do
    with {:ok, {reverse, signed}} <- polygon_options(options) do
      case NIF.geodesic_polygon_with_holes_area_perimeter_wgs84(exterior_deg, holes_deg, reverse, signed) do
        {:ok, res} -> {:ok, GeodesicPolygonWithHolesResult.from_nif(res)}
        {:error, err} -> {:error, GeodesicError.from_nif(err)}
      end
    end
  end

  @doc false
  @spec polygon_options(GeodesicPolygonOptions.t() | keyword()) ::
          {:ok, {boolean(), boolean()}} | {:error, GeodesicError.t()}
  def polygon_options(%GeodesicPolygonOptions{reverse: reverse, signed: signed})
      when is_boolean(reverse) and is_boolean(signed) do
    {:ok, {reverse, signed}}
  end

  def polygon_options(opts) when is_list(opts) do
    if Keyword.keyword?(opts) do
      case Enum.find(Keyword.keys(opts), &(&1 not in [:reverse, :signed])) do
        nil ->
          reverse = Keyword.get(opts, :reverse, false)
          signed = Keyword.get(opts, :signed, true)

          if is_boolean(reverse) and is_boolean(signed) do
            {:ok, {reverse, signed}}
          else
            {:error, %GeodesicError{field: "options", reason: "reverse and signed must be booleans"}}
          end

        unknown ->
          {:error, %GeodesicError{field: "options", reason: "unknown option #{inspect(unknown)}"}}
      end
    else
      {:error, %GeodesicError{field: "options", reason: "expected GeodesicPolygonOptions or keyword list"}}
    end
  end

  def polygon_options(_other) do
    {:error, %GeodesicError{field: "options", reason: "expected GeodesicPolygonOptions or keyword list"}}
  end

  defp inverse_result(solve, lat1, lon1, lat2, lon2) do
    with {:ok, lat1} <- number(lat1, "lat1_deg"),
         {:ok, lon1} <- number(lon1, "lon1_deg"),
         {:ok, lat2} <- number(lat2, "lat2_deg"),
         {:ok, lon2} <- number(lon2, "lon2_deg") do
      solve.(lat1, lon1, lat2, lon2)
    end
  end

  defp direct_result(solve, lat1, lon1, azi1, distance) do
    with {:ok, lat1} <- number(lat1, "lat1_deg"),
         {:ok, lon1} <- number(lon1, "lon1_deg"),
         {:ok, azi1} <- number(azi1, "azi1_deg"),
         {:ok, distance} <- number(distance, "s12_m") do
      solve.(lat1, lon1, azi1, distance)
    end
  end

  defp number(value, field) do
    case Numeric.float(value) do
      {:ok, _} = number -> number
      {:out_of_range, _} -> {:error, %{field: field, reason: "out_of_range"}}
      :not_a_number -> {:error, %{field: field, reason: "not_a_number"}}
    end
  end

  defp error(%{field: field, reason: reason}) do
    %GeodesicError{field: field, reason: reason}
  end
end

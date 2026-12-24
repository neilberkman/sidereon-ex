defmodule Sidereon.Geoid do
  @moduledoc """
  Geoid undulation lookup and orthometric/ellipsoidal height conversion.

  The geoid undulation `N` is the height of the geoid (mean sea level) above the
  reference ellipsoid in metres. GNSS yields the ellipsoidal height `h`; the
  orthometric height (height above mean sea level) is `H = h - N`.

  Entry points over the `sidereon-core` `geoid` module:

    * zero-setup lookups in the embedded 1-degree EGM96 grid (`undulation/2`,
      `orthometric_height_m/3`, `ellipsoidal_height_m/3`, `egm96_undulation/2`,
      `egm96_grid/0`),
    * readers for national-agency grids: PROJ/NOAA `.gtx` (`from_proj_gtx/1`,
      `from_proj_gtx_with_unit/2`), NOAA NGS `.bin` (`from_ngs_bin/1`,
      `from_ngs_bin_with_reference/2`), ISG 2.0 `.isg` (`from_isg/1`), NGA
      EGM96 `.dac` (`from_egm96_dac/1`), and NGA EGM2008 rasters,
    * constructors from samples (`grid/7`, `from_samples/3`,
      `new_cell_centered/7`) with explicit registration, row order, units,
      no-data sentinel, and datum/frame metadata (`GeoidReference`),
    * checked interpolation methods (`:bilinear`, `:bilinear_proj_fused`,
      `:ngs_biquadratic`, `:ngs_intg_spline`), explicit no-data handling
      (`*_checked_*` and `*_or_gap_*`), and frame-checked height conversions.

  Latitude is positive north, longitude positive east.
  """

  alias Sidereon.NIF
  alias Sidereon.NifCall
  alias Sidereon.Validation.{Numbers, Terms}

  @type maybe_non_finite :: number() | :infinity | :neg_infinity | :nan

  defmodule GeoidReferenceFrame do
    @moduledoc """
    Ellipsoidal / horizontal reference frame to which a geoid grid's undulation
    values refer.
    """

    alias Sidereon.NIF

    @type t ::
            :unspecified
            | :wgs84
            | :itrf2008
            | :itrf2014
            | :itrf2020
            | :nad83_2011
            | :nad83_pa11
            | :nad83_ma11
            | :nad83_csrs
            | :etrs89
            | :etrf2020
            | :gda2020
            | {:named, String.t()}

    @doc "Parse a reference-frame label from a grid header using the core parser."
    @spec parse_label(String.t()) :: t()
    def parse_label(label) when is_binary(label), do: NIF.geoid_reference_frame_parse_label(label)

    @doc "Whether two frame designations refer to the same frame."
    @spec matches?(t(), t()) :: boolean()
    def matches?(left, right) do
      case NIF.geoid_reference_frame_matches(left, right) do
        {:ok, value} -> value
        {:error, reason} -> raise ArgumentError, reason
      end
    end

    @doc "Format a reference frame using the core display representation."
    @spec to_string(t()) :: String.t()
    def to_string(frame) do
      case NIF.geoid_reference_frame_display(frame) do
        {:ok, text} -> text
        {:error, reason} -> raise ArgumentError, reason
      end
    end
  end

  defmodule VerticalDatum do
    @moduledoc """
    Vertical (orthometric or normal-height) datum realized by a geoid or
    quasi-geoid grid.
    """

    alias Sidereon.NIF

    @type t ::
            :unspecified
            | :egm96
            | :egm2008
            | :navd88
            | :prvd02
            | :vivd09
            | :asvd02
            | :guvd04
            | :nmvd03
            | :cgvd2013
            | :cgvd28
            | {:named, String.t()}

    @doc "Parse a vertical-datum label from a grid header using the core parser."
    @spec parse_label(String.t()) :: t()
    def parse_label(label) when is_binary(label), do: NIF.geoid_vertical_datum_parse_label(label)

    @doc "Format a vertical datum using the core display representation."
    @spec to_string(t()) :: String.t()
    def to_string(datum) do
      case NIF.geoid_vertical_datum_display(datum) do
        {:ok, text} -> text
        {:error, reason} -> raise ArgumentError, reason
      end
    end
  end

  defmodule GeoidInterpolation do
    @moduledoc """
    Interpolation kernel for evaluating a `GeoidGrid`.
    """

    alias Sidereon.NIF

    @type t :: :bilinear | :bilinear_proj_fused | :ngs_biquadratic | :ngs_intg_spline

    @doc "Format an interpolation method using the core display representation."
    @spec to_string(t()) :: String.t()
    def to_string(method) do
      if is_atom(method) do
        case NIF.geoid_interpolation_display(method) do
          {:ok, text} -> text
          {:error, reason} -> raise ArgumentError, reason
        end
      else
        raise ArgumentError, "unsupported GeoidInterpolation method"
      end
    end
  end

  defmodule GridRegistration do
    @moduledoc """
    Grid sample registration convention (`:node_centered` or `:cell_centered`).
    """

    @type t :: :node_centered | :cell_centered
  end

  defmodule GridRowOrder do
    @moduledoc """
    Row ordering of input samples (`:south_to_north` or `:north_to_south`).
    """

    @type t :: :south_to_north | :north_to_south
  end

  defmodule GeoidLengthUnit do
    @moduledoc """
    Length unit of undulation samples stored in a source grid file.
    """

    alias Sidereon.NIF

    @type t :: :meters | :millimeters | :centimeters | :feet | :us_survey_feet

    @doc "Exact multiplicative factor converting one unit into SI metres."
    @spec to_meters_factor(t()) :: float()
    def to_meters_factor(unit) do
      if is_atom(unit) do
        case NIF.geoid_length_unit_to_meters_factor(unit) do
          {:ok, factor} -> factor
          {:error, reason} -> raise ArgumentError, reason
        end
      else
        raise ArgumentError, "unsupported GeoidLengthUnit"
      end
    end
  end

  defmodule GeoidReference do
    @moduledoc """
    Datum, reference frame, and agency metadata carried by a geoid grid.
    """

    alias Sidereon.Geoid.{GeoidInterpolation, GeoidReferenceFrame, VerticalDatum}
    alias Sidereon.NIF

    defstruct reference_frame: :unspecified,
              vertical_datum: :unspecified,
              model_name: nil,
              model_year: nil,
              reference_ellipsoid: nil,
              tide_system: nil,
              epsg_code: nil,
              prescribed_interpolation: nil

    @type t :: %__MODULE__{
            reference_frame: GeoidReferenceFrame.t(),
            vertical_datum: VerticalDatum.t(),
            model_name: String.t() | nil,
            model_year: String.t() | nil,
            reference_ellipsoid: String.t() | nil,
            tide_system: String.t() | nil,
            epsg_code: String.t() | nil,
            prescribed_interpolation: GeoidInterpolation.t() | nil
          }

    @doc "Build a reference record with unspecified frame and datum."
    @spec unspecified() :: t()
    def unspecified, do: preset(:unspecified)

    @doc "Build a reference record from a reference frame and vertical datum."
    @spec new(GeoidReferenceFrame.t(), VerticalDatum.t()) :: t()
    def new(reference_frame, vertical_datum) do
      %__MODULE__{reference_frame: reference_frame, vertical_datum: vertical_datum}
    end

    @doc "Metadata for NGA EGM96 (`WGS 84` / `EGM96`)."
    @spec egm96() :: t()
    def egm96, do: preset(:egm96)

    @doc "Metadata for NGA EGM2008 (`WGS 84` / `EGM2008`)."
    @spec egm2008() :: t()
    def egm2008, do: preset(:egm2008)

    @doc "Metadata for NOAA NGS GEOID18 CONUS (`NAD 83(2011)` / `NAVD 88`)."
    @spec geoid18_conus() :: t()
    def geoid18_conus, do: preset(:geoid18_conus)

    @doc "Metadata for NOAA NGS GEOID18 Puerto Rico / U.S. Virgin Islands (`NAD 83(2011)` / `PRVD02`)."
    @spec geoid18_prvi() :: t()
    def geoid18_prvi, do: preset(:geoid18_prvi)

    @doc "Metadata for NOAA NGS GEOID12B CONUS (`NAD 83(2011)` / `NAVD 88`)."
    @spec geoid12b_conus() :: t()
    def geoid12b_conus, do: preset(:geoid12b_conus)

    @doc "Metadata for NOAA NGS GEOID12B Alaska (`NAD 83(2011)` / `NAVD 88`)."
    @spec geoid12b_alaska() :: t()
    def geoid12b_alaska, do: preset(:geoid12b_alaska)

    @doc "Metadata for NOAA NGS GEOID12B Hawaii (`NAD 83(PA11)` / local tidal)."
    @spec geoid12b_hawaii() :: t()
    def geoid12b_hawaii, do: preset(:geoid12b_hawaii)

    @doc "Metadata for NOAA NGS GEOID12B American Samoa (`NAD 83(PA11)` / `ASVD02`)."
    @spec geoid12b_samoa() :: t()
    def geoid12b_samoa, do: preset(:geoid12b_samoa)

    @doc "Metadata for NOAA NGS GEOID12B Guam and Northern Mariana Islands (`NAD 83(MA11)` / `GUVD04`)."
    @spec geoid12b_guam() :: t()
    def geoid12b_guam, do: preset(:geoid12b_guam)

    @doc false
    @spec from_nif(map()) :: t()
    def from_nif(map), do: struct!(__MODULE__, map)

    @doc false
    @spec to_nif(t()) :: map()
    def to_nif(%__MODULE__{} = reference), do: Map.from_struct(reference)

    defp preset(name) do
      {:ok, map} = NIF.geoid_reference_preset(name)
      from_nif(map)
    end
  end

  defmodule GeoidGridSpec do
    @moduledoc """
    Descriptor for building a geoid grid from caller-supplied samples with
    explicit registration, row order, units, and datum metadata.
    """

    alias Sidereon.Geoid.{GeoidLengthUnit, GeoidReference, GridRegistration, GridRowOrder}

    @enforce_keys [:lat_min_deg, :lon_min_deg, :dlat_deg, :dlon_deg, :n_lat, :n_lon]
    defstruct [
      :lat_min_deg,
      :lon_min_deg,
      :dlat_deg,
      :dlon_deg,
      :n_lat,
      :n_lon,
      registration: :node_centered,
      row_order: :south_to_north,
      unit: :meters,
      reference: %GeoidReference{}
    ]

    @type t :: %__MODULE__{
            lat_min_deg: Sidereon.Geoid.maybe_non_finite(),
            lon_min_deg: Sidereon.Geoid.maybe_non_finite(),
            dlat_deg: Sidereon.Geoid.maybe_non_finite(),
            dlon_deg: Sidereon.Geoid.maybe_non_finite(),
            n_lat: non_neg_integer(),
            n_lon: non_neg_integer(),
            registration: GridRegistration.t(),
            row_order: GridRowOrder.t(),
            unit: GeoidLengthUnit.t(),
            reference: GeoidReference.t()
          }

    @doc "Build a default node-centred, south-to-north, metre-unit grid specification."
    @spec new(
            Sidereon.Geoid.maybe_non_finite(),
            Sidereon.Geoid.maybe_non_finite(),
            Sidereon.Geoid.maybe_non_finite(),
            Sidereon.Geoid.maybe_non_finite(),
            non_neg_integer(),
            non_neg_integer()
          ) :: t()
    def new(lat_min_deg, lon_min_deg, dlat_deg, dlon_deg, n_lat, n_lon) do
      %__MODULE__{
        lat_min_deg: lat_min_deg,
        lon_min_deg: lon_min_deg,
        dlat_deg: dlat_deg,
        dlon_deg: dlon_deg,
        n_lat: n_lat,
        n_lon: n_lon
      }
    end
  end

  defmodule GeoidLookupError do
    @moduledoc """
    Typed error returned by checked geoid lookups and frame-checked height
    conversions.
    """

    alias Sidereon.Geoid.GeoidReferenceFrame

    defexception [
      :kind,
      :field,
      :min_rows,
      :min_cols,
      :rows,
      :cols,
      :grid_frame,
      :coordinate_frame,
      :message
    ]

    @type kind ::
            :non_finite_coordinate
            | :coordinate_outside_grid
            | :no_data
            | :insufficient_grid_size
            | :reference_frame_mismatch
            | :unspecified_grid_frame
            | :other

    @type t :: %__MODULE__{
            kind: kind(),
            field: :latitude | :longitude | :height | String.t() | nil,
            min_rows: non_neg_integer() | nil,
            min_cols: non_neg_integer() | nil,
            rows: non_neg_integer() | nil,
            cols: non_neg_integer() | nil,
            grid_frame: GeoidReferenceFrame.t() | nil,
            coordinate_frame: GeoidReferenceFrame.t() | nil,
            message: String.t() | nil
          }

    @doc false
    @spec from_nif(map()) :: t()
    def from_nif(map) when is_map(map), do: struct(__MODULE__, map)
  end

  defmodule Egm2008GridSpacing do
    @moduledoc """
    Supported NGA EGM2008 interpolation-raster spacings.
    """

    @typedoc """
    EGM2008 raster spacing token.
    """
    @type t :: :one_minute | :one_minute_grid | :two_point_five_minute | :two_point_five_minute_grid | String.t()

    @doc """
    Return the spacing in arcminutes.
    """
    @spec arc_minutes(t()) :: float()
    def arc_minutes(spacing) when spacing in [:one_minute, :one_minute_grid, "one-minute", "1-minute", "1m", "1"],
      do: 1.0

    def arc_minutes(spacing)
        when spacing in [
               :two_point_five_minute,
               :two_point_five_minute_grid,
               "two-point-five-minute",
               "2.5-minute",
               "2.5m",
               "2.5"
             ], do: 2.5

    @doc """
    Return the spacing in degrees.
    """
    @spec degrees(t()) :: float()
    def degrees(spacing), do: arc_minutes(spacing) / 60.0

    @doc """
    Return official `{n_lat, n_lon}` global raster dimensions.
    """
    @spec global_dimensions(t()) :: {pos_integer(), pos_integer()}
    def global_dimensions(spacing) when spacing in [:one_minute, :one_minute_grid, "one-minute", "1-minute", "1m", "1"],
      do: {10_801, 21_600}

    def global_dimensions(spacing)
        when spacing in [
               :two_point_five_minute,
               :two_point_five_minute_grid,
               "two-point-five-minute",
               "2.5-minute",
               "2.5m",
               "2.5"
             ], do: {4_321, 8_640}
  end

  defmodule Egm2008RasterWindow do
    @moduledoc """
    Descriptor for a full or cropped EGM2008 raster window.
    """

    alias Sidereon.Geoid.Egm2008GridSpacing

    @enforce_keys [:spacing, :lat_min_deg, :lon_min_deg, :n_lat, :n_lon]
    defstruct [:spacing, :lat_min_deg, :lon_min_deg, :n_lat, :n_lon]

    @typedoc """
    EGM2008 raster window descriptor.
    """
    @type t :: %__MODULE__{
            spacing: Egm2008GridSpacing.t(),
            lat_min_deg: float(),
            lon_min_deg: float(),
            n_lat: pos_integer(),
            n_lon: pos_integer()
          }

    @doc """
    Build an EGM2008 raster-window descriptor.
    """
    @spec new(Egm2008GridSpacing.t(), number(), number(), pos_integer(), pos_integer()) :: t()
    def new(spacing, lat_min_deg, lon_min_deg, n_lat, n_lon) do
      %__MODULE__{
        spacing: spacing,
        lat_min_deg: lat_min_deg / 1.0,
        lon_min_deg: lon_min_deg / 1.0,
        n_lat: n_lat,
        n_lon: n_lon
      }
    end

    @doc """
    Build the official full-global EGM2008 window for a spacing.
    """
    @spec global_window(Egm2008GridSpacing.t()) :: t()
    def global_window(spacing) do
      {n_lat, n_lon} = Egm2008GridSpacing.global_dimensions(spacing)
      new(spacing, -90.0, 0.0, n_lat, n_lon)
    end
  end

  defmodule ProjVgridshiftError do
    @moduledoc """
    Invalid coordinate reported by PROJ-compatible vertical-grid interpolation.
    """

    @enforce_keys [:kind, :field]
    defstruct [:kind, :field]

    @typedoc """
    Typed PROJ vertical-grid coordinate error.
    """
    @type t :: %__MODULE__{
            kind: :non_finite_coordinate | :coordinate_outside_grid,
            field: :latitude | :longitude
          }

    @doc false
    @spec from_nif({atom(), atom()}) :: t()
    def from_nif({kind, field})
        when kind in [:non_finite_coordinate, :coordinate_outside_grid] and field in [:latitude, :longitude] do
      %__MODULE__{kind: kind, field: field}
    end
  end

  defmodule GridError do
    @moduledoc """
    Typed geoid-grid construction or parsing error returned by the core.
    """

    @enforce_keys [:kind]
    defstruct [:kind, :expected, :found, :field, :index, :reason]

    @typedoc "Typed geoid grid error with the core variant's complete payload."
    @type t :: %__MODULE__{
            kind: :invalid_dimensions | :invalid_spacing | :non_finite_value | :parse,
            expected: non_neg_integer() | nil,
            found: non_neg_integer() | nil,
            field: String.t() | nil,
            index: non_neg_integer() | nil,
            reason: String.t() | nil
          }

    @doc false
    @spec from_nif(term()) :: t() | term()
    def from_nif({:geoid_invalid_dimensions, expected, found}) do
      %__MODULE__{kind: :invalid_dimensions, expected: expected, found: found}
    end

    def from_nif({:geoid_invalid_spacing, field}), do: %__MODULE__{kind: :invalid_spacing, field: field}

    def from_nif({:geoid_non_finite_value, index}), do: %__MODULE__{kind: :non_finite_value, index: index}

    def from_nif({:geoid_parse, reason}), do: %__MODULE__{kind: :parse, reason: reason}

    def from_nif(other), do: other
  end

  defp grid_result({:ok, _handle} = result), do: result

  defp grid_result({:error, {:geoid_invalid_dimensions, _, _} = error}), do: {:error, GridError.from_nif(error)}

  defp grid_result({:error, {:geoid_invalid_spacing, _} = error}), do: {:error, GridError.from_nif(error)}

  defp grid_result({:error, {:geoid_non_finite_value, _} = error}), do: {:error, GridError.from_nif(error)}

  defp grid_result({:error, {:geoid_parse, _} = error}), do: {:error, GridError.from_nif(error)}

  defp grid_result(other), do: other

  defp lookup_result({:ok, value}), do: {:ok, value}
  defp lookup_result({:error, %{} = map}), do: {:error, GeoidLookupError.from_nif(map)}
  defp lookup_result({:error, reason}), do: {:error, reason}

  @type grid :: reference()
  @type egm2008_spacing :: :one_minute | :two_point_five_minute | String.t()
  @type proj_vgridshift_arithmetic :: :separate_multiply_add | :fused_multiply_add

  # --- No-data sentinel constants ------------------------------------------

  @doc "Official PROJ / NOAA `.gtx` binary32 no-data sentinel (`-88.8888`)."
  @spec proj_gtx_nodata() :: float()
  def proj_gtx_nodata, do: elem(NIF.geoid_nodata_constants(), 0)

  @doc "Positive NOAA NGS `.bin` binary32 no-data sentinel (`999.0`)."
  @spec ngs_bin_nodata() :: float()
  def ngs_bin_nodata, do: elem(NIF.geoid_nodata_constants(), 1)

  @doc "Negative NOAA NGS `.bin` binary32 no-data sentinel (`-999.0`)."
  @spec ngs_bin_nodata_neg() :: float()
  def ngs_bin_nodata_neg, do: elem(NIF.geoid_nodata_constants(), 2)

  # --- Built-in grids ------------------------------------------------------

  @doc """
  EGM96 1-degree geoid undulation `N` (metres) at a geodetic position in
  radians.
  """
  @spec undulation(number(), number()) :: float() | {:error, {:invalid_input, :position}}
  def undulation(lat_rad, lon_rad) do
    with {:ok, {lat_rad, lon_rad}} <-
           Numbers.finite_pair({lat_rad, lon_rad}, on_error: fn _ -> {:invalid_input, :position} end),
         do: NIF.geoid_undulation_rad(lat_rad, lon_rad)
  end

  @doc """
  EGM96 1-degree geoid undulations `N` (metres) for positions in radians.
  """
  @spec undulations([{number(), number()}]) :: [float()]
  def undulations(points_rad) when is_list(points_rad) do
    NIF.geoid_undulations_rad(points(points_rad))
  end

  @doc """
  EGM96 1-degree geoid undulations `N` (metres) for positions in degrees.
  """
  @spec undulations_deg([{number(), number()}]) :: [float()]
  def undulations_deg(points_deg) when is_list(points_deg) do
    NIF.geoid_undulations_deg(points(points_deg))
  end

  @doc """
  Orthometric height `H = h - N` (metres) from an ellipsoidal height, using the
  EGM96 1-degree grid. Position in radians.
  """
  @spec orthometric_height_m(number(), number(), number()) :: float()
  def orthometric_height_m(ellipsoidal_height_m, lat_rad, lon_rad) do
    NIF.geoid_orthometric_height_m(ellipsoidal_height_m / 1.0, lat_rad / 1.0, lon_rad / 1.0)
  end

  @doc """
  Ellipsoidal height `h = H + N` (metres) from an orthometric height, using the
  EGM96 1-degree grid. Position in radians.
  """
  @spec ellipsoidal_height_m(number(), number(), number()) :: float()
  def ellipsoidal_height_m(orthometric_height_m, lat_rad, lon_rad) do
    NIF.geoid_ellipsoidal_height_m(orthometric_height_m / 1.0, lat_rad / 1.0, lon_rad / 1.0)
  end

  @doc """
  Geoid undulation `N` (metres) from the coarse built-in 30-degree grid, whose errors
  reach tens of metres. Use it to test code that takes a geoid, and `undulation/2`
  for heights. Position in radians.
  """
  @spec coarse_undulation(number(), number()) :: float() | {:error, {:invalid_input, :position}}
  def coarse_undulation(lat_rad, lon_rad) do
    with {:ok, {lat_rad, lon_rad}} <-
           Numbers.finite_pair({lat_rad, lon_rad}, on_error: fn _ -> {:invalid_input, :position} end),
         do: NIF.geoid_coarse_undulation_rad(lat_rad, lon_rad)
  end

  @doc "Undulations of the coarse grid of `coarse_undulation/2` for positions in radians."
  @spec coarse_undulations([{number(), number()}]) :: [float()]
  def coarse_undulations(points_rad) when is_list(points_rad), do: NIF.geoid_coarse_undulations_rad(points(points_rad))

  @doc "Undulations of the coarse grid of `coarse_undulation/2` for positions in degrees."
  @spec coarse_undulations_deg([{number(), number()}]) :: [float()]
  def coarse_undulations_deg(points_deg) when is_list(points_deg),
    do: NIF.geoid_coarse_undulations_deg(points(points_deg))

  @doc "Orthometric height `H = h - N` (metres) with the undulation of `coarse_undulation/2`."
  @spec coarse_orthometric_height_m(number(), number(), number()) :: float()
  def coarse_orthometric_height_m(ellipsoidal_height_m, lat_rad, lon_rad),
    do: NIF.geoid_coarse_orthometric_height_m(ellipsoidal_height_m / 1.0, lat_rad / 1.0, lon_rad / 1.0)

  @doc "Ellipsoidal height `h = H + N` (metres) with the undulation of `coarse_undulation/2`."
  @spec coarse_ellipsoidal_height_m(number(), number(), number()) :: float()
  def coarse_ellipsoidal_height_m(orthometric_height_m, lat_rad, lon_rad),
    do: NIF.geoid_coarse_ellipsoidal_height_m(orthometric_height_m / 1.0, lat_rad / 1.0, lon_rad / 1.0)

  @doc """
  Return a handle to the embedded genuine EGM96 1-degree global grid with its
  `GeoidReference.egm96/0` metadata attached.
  """
  @spec egm96_grid() :: grid()
  def egm96_grid, do: NIF.geoid_egm96_grid()

  @doc """
  Geoid undulation `N` (metres) at a geodetic position in radians, from the
  embedded genuine EGM96 1-degree global grid.
  """
  @spec egm96_undulation(number(), number()) :: float()
  def egm96_undulation(lat_rad, lon_rad) do
    NIF.egm96_undulation_rad(lat_rad / 1.0, lon_rad / 1.0)
  end

  @doc """
  Embedded EGM96 1-degree undulations `N` (metres) for positions in radians.
  """
  @spec egm96_undulations([{number(), number()}]) :: [float()]
  def egm96_undulations(points_rad) when is_list(points_rad) do
    NIF.egm96_undulations_rad(points(points_rad))
  end

  @doc """
  Embedded EGM96 1-degree undulations `N` (metres) for positions in degrees.
  """
  @spec egm96_undulations_deg([{number(), number()}]) :: [float()]
  def egm96_undulations_deg(points_deg) when is_list(points_deg) do
    NIF.egm96_undulations_deg(points(points_deg))
  end

  @doc """
  Orthometric height `H = h - N` (metres) from an ellipsoidal height, using the
  embedded genuine EGM96 1-degree model. Position in radians.
  """
  @spec egm96_orthometric_height_m(number(), number(), number()) :: float()
  def egm96_orthometric_height_m(ellipsoidal_height_m, lat_rad, lon_rad) do
    NIF.egm96_orthometric_height(ellipsoidal_height_m / 1.0, lat_rad / 1.0, lon_rad / 1.0)
  end

  @doc """
  Ellipsoidal height `h = H + N` (metres) from an orthometric height, using the
  embedded genuine EGM96 1-degree model. Position in radians.
  """
  @spec egm96_ellipsoidal_height_m(number(), number(), number()) :: float()
  def egm96_ellipsoidal_height_m(orthometric_height_m, lat_rad, lon_rad) do
    NIF.egm96_ellipsoidal_height(orthometric_height_m / 1.0, lat_rad / 1.0, lon_rad / 1.0)
  end

  # --- Readers and constructors --------------------------------------------

  @doc """
  Parse a geoid grid in the crate's documented text format into a handle.
  """
  @spec load_grid(binary()) :: {:ok, grid()} | {:error, term()}
  def load_grid(text) when is_binary(text) do
    NIF.geoid_grid_from_text(text) |> grid_result()
  rescue
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, :geoid_grid_from_text)
  end

  @doc "Alias for `load_grid/1`."
  @spec from_text(binary()) :: {:ok, grid()} | {:error, term()}
  def from_text(text), do: load_grid(text)

  @doc "Parse a full EGM96 WW15MGH.DAC byte buffer into a grid handle."
  @spec load_egm96_dac(binary()) :: {:ok, grid()} | {:error, term()}
  def load_egm96_dac(bytes) when is_binary(bytes) do
    NIF.geoid_grid_from_egm96_dac(bytes) |> grid_result()
  rescue
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, :geoid_grid_from_egm96_dac)
  end

  @doc "Alias for `load_egm96_dac/1`."
  @spec from_egm96_dac(binary()) :: {:ok, grid()} | {:error, term()}
  def from_egm96_dac(bytes), do: load_egm96_dac(bytes)

  @doc "Parse PROJ's public EGM96 15-arcminute `egm96_15.gtx` into a grid handle."
  @spec load_proj_egm96_gtx(binary()) :: {:ok, grid()} | {:error, term()}
  def load_proj_egm96_gtx(bytes) when is_binary(bytes) do
    NIF.geoid_grid_from_proj_egm96_gtx(bytes) |> grid_result()
  rescue
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, :geoid_grid_from_proj_egm96_gtx)
  end

  @doc "Alias for `load_proj_egm96_gtx/1`."
  @spec from_proj_egm96_gtx(binary()) :: {:ok, grid()} | {:error, term()}
  def from_proj_egm96_gtx(bytes), do: load_proj_egm96_gtx(bytes)

  @reference_frames [
    :unspecified,
    :wgs84,
    :itrf2008,
    :itrf2014,
    :itrf2020,
    :nad83_2011,
    :nad83_pa11,
    :nad83_ma11,
    :nad83_csrs,
    :etrs89,
    :etrf2020,
    :gda2020
  ]
  @vertical_datums [
    :unspecified,
    :egm96,
    :egm2008,
    :navd88,
    :prvd02,
    :vivd09,
    :asvd02,
    :guvd04,
    :nmvd03,
    :cgvd2013,
    :cgvd28
  ]
  @interpolation_methods [:bilinear, :bilinear_proj_fused, :ngs_biquadratic, :ngs_intg_spline]
  @registrations [:node_centered, :cell_centered]
  @row_orders [:south_to_north, :north_to_south]
  @length_units [:meters, :millimeters, :centimeters, :feet, :us_survey_feet]

  @doc "Parse any global or regional PROJ / NOAA `.gtx` grid (metres) into a grid handle."
  @spec from_proj_gtx(binary()) :: {:ok, grid()} | {:error, term()}
  def from_proj_gtx(bytes) do
    with {:ok, bin} <- Terms.binary(bytes, fn _ -> grid_parse_error("expected binary") end) do
      NIF.geoid_grid_from_proj_gtx(bin) |> grid_result()
    end
  rescue
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, :geoid_grid_from_proj_gtx)
  end

  @doc "Alias for `from_proj_gtx/1`."
  @spec load_proj_gtx(binary()) :: {:ok, grid()} | {:error, term()}
  def load_proj_gtx(bytes), do: from_proj_gtx(bytes)

  @doc "Parse a PROJ / NOAA `.gtx` grid whose samples are stored in `unit`."
  @spec from_proj_gtx_with_unit(binary(), GeoidLengthUnit.t()) :: {:ok, grid()} | {:error, term()}
  def from_proj_gtx_with_unit(bytes, unit) do
    with {:ok, bin} <- Terms.binary(bytes, fn _ -> grid_parse_error("expected binary") end),
         {:ok, valid_unit} <-
           Terms.member(unit, @length_units, fn _ -> grid_parse_error("unsupported GeoidLengthUnit") end) do
      NIF.geoid_grid_from_proj_gtx_with_unit(bin, valid_unit) |> grid_result()
    end
  rescue
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, :geoid_grid_from_proj_gtx_with_unit)
  end

  @doc "Alias for `from_proj_gtx_with_unit/2`."
  @spec load_proj_gtx_with_unit(binary(), GeoidLengthUnit.t()) :: {:ok, grid()} | {:error, term()}
  def load_proj_gtx_with_unit(bytes, unit), do: from_proj_gtx_with_unit(bytes, unit)

  @doc "Parse a NOAA NGS GEOID18 or GEOID12B binary `.bin` grid (little- or big-endian)."
  @spec from_ngs_bin(binary()) :: {:ok, grid()} | {:error, term()}
  def from_ngs_bin(bytes) do
    with {:ok, bin} <- Terms.binary(bytes, fn _ -> grid_parse_error("expected binary") end) do
      NIF.geoid_grid_from_ngs_bin(bin) |> grid_result()
    end
  rescue
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, :geoid_grid_from_ngs_bin)
  end

  @doc "Alias for `from_ngs_bin/1`."
  @spec load_ngs_bin(binary()) :: {:ok, grid()} | {:error, term()}
  def load_ngs_bin(bytes), do: from_ngs_bin(bytes)

  @doc "Parse a NOAA NGS binary `.bin` grid and attach explicit `GeoidReference` metadata."
  @spec from_ngs_bin_with_reference(binary(), GeoidReference.t()) :: {:ok, grid()} | {:error, term()}
  def from_ngs_bin_with_reference(bytes, reference) do
    with {:ok, bin} <- Terms.binary(bytes, fn _ -> grid_parse_error("expected binary") end),
         {:ok, ref_map} <- validate_reference(reference, &grid_parse_error/1) do
      NIF.geoid_grid_from_ngs_bin_with_reference(bin, ref_map) |> grid_result()
    end
  rescue
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, :geoid_grid_from_ngs_bin_with_reference)
  end

  @doc "Alias for `from_ngs_bin_with_reference/2`."
  @spec load_ngs_bin_with_reference(binary(), GeoidReference.t()) :: {:ok, grid()} | {:error, term()}
  def load_ngs_bin_with_reference(bytes, reference), do: from_ngs_bin_with_reference(bytes, reference)

  @doc "Parse an ISG 2.0 text grid (`.isg`) into a grid handle with parsed header metadata."
  @spec from_isg(binary()) :: {:ok, grid()} | {:error, term()}
  def from_isg(bytes) do
    with {:ok, bin} <- Terms.binary(bytes, fn _ -> grid_parse_error("expected binary") end) do
      NIF.geoid_grid_from_isg(bin) |> grid_result()
    end
  rescue
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, :geoid_grid_from_isg)
  end

  @doc "Alias for `from_isg/1`."
  @spec load_isg(binary()) :: {:ok, grid()} | {:error, term()}
  def load_isg(bytes), do: from_isg(bytes)

  @doc "Parse a full NGA EGM2008 interpolation raster into a grid handle."
  @spec load_egm2008_raster(binary(), egm2008_spacing()) :: {:ok, grid()} | {:error, term()}
  def load_egm2008_raster(bytes, spacing) when is_binary(bytes) do
    NIF.geoid_grid_from_egm2008_raster(bytes, egm2008_spacing(spacing)) |> grid_result()
  rescue
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, :geoid_grid_from_egm2008_raster)
  end

  @doc "Alias for `load_egm2008_raster/2`."
  @spec from_egm2008_raster(binary(), egm2008_spacing()) :: {:ok, grid()} | {:error, term()}
  def from_egm2008_raster(bytes, spacing), do: load_egm2008_raster(bytes, spacing)

  @doc "Parse a cropped NGA EGM2008 interpolation-raster window into a grid handle."
  @spec load_egm2008_raster_window(
          binary(),
          egm2008_spacing(),
          number(),
          number(),
          pos_integer(),
          pos_integer()
        ) :: {:ok, grid()} | {:error, term()}
  def load_egm2008_raster_window(bytes, spacing, lat_min_deg, lon_min_deg, n_lat, n_lon) when is_binary(bytes) do
    NIF.geoid_grid_from_egm2008_raster_window(
      bytes,
      egm2008_spacing(spacing),
      lat_min_deg / 1.0,
      lon_min_deg / 1.0,
      n_lat,
      n_lon
    )
    |> grid_result()
  rescue
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, :geoid_grid_from_egm2008_raster_window)
  end

  @doc "Parse a cropped EGM2008 interpolation-raster window descriptor into a grid handle."
  @spec load_egm2008_raster_window(binary(), Egm2008RasterWindow.t()) :: {:ok, grid()} | {:error, term()}
  def load_egm2008_raster_window(bytes, %Egm2008RasterWindow{} = window) when is_binary(bytes) do
    load_egm2008_raster_window(
      bytes,
      window.spacing,
      window.lat_min_deg,
      window.lon_min_deg,
      window.n_lat,
      window.n_lon
    )
  end

  @doc "Alias for `load_egm2008_raster_window/2`."
  @spec from_egm2008_raster_window(binary(), Egm2008RasterWindow.t()) :: {:ok, grid()} | {:error, term()}
  def from_egm2008_raster_window(bytes, %Egm2008RasterWindow{} = window), do: load_egm2008_raster_window(bytes, window)

  @doc """
  Build a geoid grid handle from its origin, spacing, dimensions, and row-major
  samples (metres).
  """
  @spec grid(number(), number(), number(), number(), non_neg_integer(), non_neg_integer(), [number()]) ::
          {:ok, grid()} | {:error, term()}
  def grid(lat_min_deg, lon_min_deg, dlat_deg, dlon_deg, n_lat, n_lon, values_m) when is_list(values_m) do
    NIF.geoid_grid_new(
      lat_min_deg / 1.0,
      lon_min_deg / 1.0,
      dlat_deg / 1.0,
      dlon_deg / 1.0,
      n_lat,
      n_lon,
      Enum.map(values_m, &(&1 / 1.0))
    )
    |> grid_result()
  rescue
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, :geoid_grid_new)
  end

  @doc """
  Build a geoid grid from a `GeoidGridSpec`, flat sample list, and optional
  no-data sentinel.
  """
  @spec from_samples(GeoidGridSpec.t(), [maybe_non_finite()], maybe_non_finite() | nil) ::
          {:ok, grid()} | {:error, term()}
  def from_samples(spec, values, nodata_sentinel \\ nil) do
    with {:ok, %GeoidGridSpec{} = s} <-
           Terms.struct_of(spec, GeoidGridSpec, fn _ -> grid_parse_error("expected GeoidGridSpec") end),
         {:ok, lat_min} <- encode_grid_spacing(s.lat_min_deg, "lat_min_deg"),
         {:ok, lon_min} <- encode_grid_spacing(s.lon_min_deg, "lon_min_deg"),
         {:ok, dlat} <- encode_grid_spacing(s.dlat_deg, "dlat_deg"),
         {:ok, dlon} <- encode_grid_spacing(s.dlon_deg, "dlon_deg"),
         {:ok, n_lat} <- encode_grid_dim(s.n_lat, "n_lat"),
         {:ok, n_lon} <- encode_grid_dim(s.n_lon, "n_lon"),
         {:ok, reg} <-
           Terms.member(s.registration, @registrations, fn _ -> grid_parse_error("unsupported GridRegistration") end),
         {:ok, row_order} <-
           Terms.member(s.row_order, @row_orders, fn _ -> grid_parse_error("unsupported GridRowOrder") end),
         {:ok, unit} <- Terms.member(s.unit, @length_units, fn _ -> grid_parse_error("unsupported GeoidLengthUnit") end),
         {:ok, ref_map} <- validate_reference(s.reference, &grid_parse_error/1),
         {:ok, sample_list} <- encode_grid_samples(values),
         {:ok, sentinel} <- encode_optional_sentinel(nodata_sentinel) do
      spec_map = %{
        lat_min_deg: lat_min,
        lon_min_deg: lon_min,
        dlat_deg: dlat,
        dlon_deg: dlon,
        n_lat: n_lat,
        n_lon: n_lon,
        registration: reg,
        row_order: row_order,
        unit: unit,
        reference: ref_map
      }

      NIF.geoid_grid_from_samples(spec_map, sample_list, sentinel) |> grid_result()
    end
  rescue
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, :geoid_grid_from_samples)
  end

  @doc """
  Build a cell-centred (`PixelIsArea`) geoid grid in SI metres from
  south-to-north row-major samples.
  """
  @spec new_cell_centered(
          maybe_non_finite(),
          maybe_non_finite(),
          maybe_non_finite(),
          maybe_non_finite(),
          non_neg_integer(),
          non_neg_integer(),
          [maybe_non_finite()]
        ) :: {:ok, grid()} | {:error, term()}
  def new_cell_centered(south_edge_deg, west_edge_deg, dlat_deg, dlon_deg, n_lat, n_lon, values_m) do
    with {:ok, south} <- encode_grid_spacing(south_edge_deg, "south_edge_deg"),
         {:ok, west} <- encode_grid_spacing(west_edge_deg, "west_edge_deg"),
         {:ok, dlat} <- encode_grid_spacing(dlat_deg, "dlat_deg"),
         {:ok, dlon} <- encode_grid_spacing(dlon_deg, "dlon_deg"),
         {:ok, nl} <- encode_grid_dim(n_lat, "n_lat"),
         {:ok, no} <- encode_grid_dim(n_lon, "n_lon"),
         {:ok, samples} <- encode_grid_samples(values_m) do
      NIF.geoid_grid_new_cell_centered(south, west, dlat, dlon, nl, no, samples)
      |> grid_result()
    end
  rescue
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, :geoid_grid_new_cell_centered)
  end

  # --- Grid metadata, no-data inspection, and reference attachment ---------

  @doc "Return grid geometry, registration, no-data summary, and `GeoidReference`."
  @spec grid_metadata(grid()) :: {:ok, map()} | {:error, String.t()}
  def grid_metadata(handle) do
    case NIF.geoid_grid_metadata(handle) do
      {:ok, meta} -> {:ok, %{meta | reference: GeoidReference.from_nif(meta.reference)}}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc "Number of latitude rows in a loaded grid."
  @spec grid_n_lat(grid()) :: non_neg_integer()
  def grid_n_lat(handle), do: metadata!(handle).n_lat

  @doc "Number of longitude columns in a loaded grid."
  @spec grid_n_lon(grid()) :: non_neg_integer()
  def grid_n_lon(handle), do: metadata!(handle).n_lon

  @doc "Latitude spacing between adjacent samples in degrees."
  @spec grid_dlat_deg(grid()) :: float()
  def grid_dlat_deg(handle), do: metadata!(handle).dlat_deg

  @doc "Longitude spacing between adjacent samples in degrees."
  @spec grid_dlon_deg(grid()) :: float()
  def grid_dlon_deg(handle), do: metadata!(handle).dlon_deg

  @doc "Declared southern origin in degrees."
  @spec grid_lat_min_deg(grid()) :: float()
  def grid_lat_min_deg(handle), do: metadata!(handle).lat_min_deg

  @doc "Declared western origin in degrees."
  @spec grid_lon_min_deg(grid()) :: float()
  def grid_lon_min_deg(handle), do: metadata!(handle).lon_min_deg

  @doc "Effective latitude of row 0 (southmost sample centre) in degrees."
  @spec grid_node_lat_min_deg(grid()) :: float()
  def grid_node_lat_min_deg(handle), do: metadata!(handle).node_lat_min_deg

  @doc "Effective longitude of column 0 (westmost sample centre) in degrees."
  @spec grid_node_lon_min_deg(grid()) :: float()
  def grid_node_lon_min_deg(handle), do: metadata!(handle).node_lon_min_deg

  @doc "Effective latitude of the northmost sample centre in degrees."
  @spec grid_node_lat_max_deg(grid()) :: float()
  def grid_node_lat_max_deg(handle), do: metadata!(handle).node_lat_max_deg

  @doc "Effective longitude of the eastmost sample centre in degrees."
  @spec grid_node_lon_max_deg(grid()) :: float()
  def grid_node_lon_max_deg(handle), do: metadata!(handle).node_lon_max_deg

  @doc "Sample registration convention (`:node_centered` or `:cell_centered`)."
  @spec grid_registration(grid()) :: GridRegistration.t()
  def grid_registration(handle), do: metadata!(handle).registration

  @doc "Datum, reference frame, and agency metadata attached to a grid."
  @spec grid_reference(grid()) :: GeoidReference.t()
  def grid_reference(handle), do: metadata!(handle).reference

  @doc "Return a copy of the grid with updated `GeoidReference` metadata."
  @spec grid_with_reference(grid(), GeoidReference.t()) :: {:ok, grid()} | {:error, String.t()}
  def grid_with_reference(handle, reference) do
    with {:ok, ref_map} <- validate_reference(reference, & &1) do
      NIF.geoid_grid_with_reference(handle, ref_map)
    end
  end

  @doc "Whether the grid contains any no-data nodes."
  @spec grid_has_nodata?(grid()) :: boolean()
  def grid_has_nodata?(handle), do: metadata!(handle).has_nodata

  @doc "Number of no-data nodes recorded in the grid."
  @spec grid_nodata_count(grid()) :: non_neg_integer()
  def grid_nodata_count(handle), do: metadata!(handle).nodata_count

  @doc "Whether sample `(row, col)` (0-based, south-to-north, west-to-east) is marked no-data."
  @spec grid_is_nodata?(grid(), integer(), integer()) :: boolean()
  def grid_is_nodata?(handle, row, col) when is_reference(handle) do
    if Numbers.fits_usize?(row) and Numbers.fits_usize?(col) do
      NIF.geoid_grid_is_nodata(handle, row, col)
    else
      false
    end
  end

  @doc "Undulation sample (metres) at `(row, col)`, or `nil` if out of bounds or no-data."
  @spec grid_sample_m(grid(), integer(), integer()) :: float() | nil
  def grid_sample_m(handle, row, col) when is_reference(handle) do
    if Numbers.fits_usize?(row) and Numbers.fits_usize?(col) do
      NIF.geoid_grid_sample_m(handle, row, col)
    end
  end

  @doc "Verify that `coordinate_frame` matches the grid's recorded `GeoidReferenceFrame`."
  @spec grid_check_frame_compatibility(grid(), GeoidReferenceFrame.t()) ::
          :ok | {:error, GeoidLookupError.t() | String.t()}
  def grid_check_frame_compatibility(handle, coordinate_frame) do
    with {:ok, frame} <- validate_reference_frame(coordinate_frame, &lookup_other_error/1) do
      case NIF.geoid_grid_check_frame_compatibility(handle, frame) do
        :ok -> :ok
        {:error, %{} = map} -> {:error, GeoidLookupError.from_nif(map)}
        {:error, reason} -> {:error, lookup_other_error(reason)}
      end
    end
  end

  # --- Unchecked bilinear & PROJ lookups (existing contract) ---------------

  @doc "Bilinearly interpolated undulation `N` (metres) from a loaded grid handle, degrees."
  @spec grid_undulation_deg(grid(), number(), number()) :: float()
  def grid_undulation_deg(handle, lat_deg, lon_deg) when is_reference(handle) do
    NIF.geoid_grid_undulation_deg(handle, lat_deg / 1.0, lon_deg / 1.0)
  end

  @doc "Bilinearly interpolated undulation `N` (metres) from a loaded grid handle, radians."
  @spec grid_undulation_rad(grid(), number(), number()) :: float()
  def grid_undulation_rad(handle, lat_rad, lon_rad) when is_reference(handle) do
    NIF.geoid_grid_undulation_rad(handle, lat_rad / 1.0, lon_rad / 1.0)
  end

  @doc "Interpolate a loaded EGM96 GTX grid using PROJ 9.3.0's radian indexing and blend order."
  @spec grid_undulation_proj_rad(grid(), number(), number(), proj_vgridshift_arithmetic()) ::
          {:ok, float()} | {:error, ProjVgridshiftError.t() | Sidereon.argument_error()}
  def grid_undulation_proj_rad(handle, lat_rad, lon_rad, arithmetic)
      when is_reference(handle) and arithmetic in [:separate_multiply_add, :fused_multiply_add] do
    case NIF.geoid_grid_undulation_proj_rad(
           handle,
           lat_rad / 1.0,
           lon_rad / 1.0,
           proj_vgridshift_arithmetic(arithmetic)
         ) do
      {:ok, value} -> {:ok, value}
      {:error, {kind, field}} -> {:error, ProjVgridshiftError.from_nif({kind, field})}
      {:error, reason} -> {:error, reason}
    end
  rescue
    e in ErlangError -> NifCall.error(e, __STACKTRACE__, :geoid_grid_undulation_proj_rad)
  end

  @doc "Bilinearly interpolated undulations `N` (metres) from a loaded grid, degrees."
  @spec grid_undulations_deg(grid(), [{number(), number()}]) :: [float()]
  def grid_undulations_deg(handle, points_deg) when is_reference(handle) and is_list(points_deg) do
    NIF.geoid_grid_undulations_deg(handle, points(points_deg))
  end

  @doc "Bilinearly interpolated undulations `N` (metres) from a loaded grid, radians."
  @spec grid_undulations_rad(grid(), [{number(), number()}]) :: [float()]
  def grid_undulations_rad(handle, points_rad) when is_reference(handle) and is_list(points_rad) do
    NIF.geoid_grid_undulations_rad(handle, points(points_rad))
  end

  @doc "Loaded-grid orthometric height `H = h - N` (metres), position in degrees."
  @spec grid_orthometric_height_deg(grid(), number(), number(), number()) :: float()
  def grid_orthometric_height_deg(handle, ellipsoidal_height_m, lat_deg, lon_deg) when is_reference(handle) do
    NIF.geoid_grid_orthometric_height_deg(
      handle,
      ellipsoidal_height_m / 1.0,
      lat_deg / 1.0,
      lon_deg / 1.0
    )
  end

  @doc "Loaded-grid ellipsoidal height `h = H + N` (metres), position in degrees."
  @spec grid_ellipsoidal_height_deg(grid(), number(), number(), number()) :: float()
  def grid_ellipsoidal_height_deg(handle, orthometric_height_m, lat_deg, lon_deg) when is_reference(handle) do
    NIF.geoid_grid_ellipsoidal_height_deg(
      handle,
      orthometric_height_m / 1.0,
      lat_deg / 1.0,
      lon_deg / 1.0
    )
  end

  @doc "Loaded-grid orthometric height `H = h - N` (metres), position in radians."
  @spec grid_orthometric_height_rad(grid(), number(), number(), number()) :: float()
  def grid_orthometric_height_rad(handle, ellipsoidal_height_m, lat_rad, lon_rad) when is_reference(handle) do
    NIF.geoid_grid_orthometric_height_rad(
      handle,
      ellipsoidal_height_m / 1.0,
      lat_rad / 1.0,
      lon_rad / 1.0
    )
  end

  @doc "Loaded-grid ellipsoidal height `h = H + N` (metres), position in radians."
  @spec grid_ellipsoidal_height_rad(grid(), number(), number(), number()) :: float()
  def grid_ellipsoidal_height_rad(handle, orthometric_height_m, lat_rad, lon_rad) when is_reference(handle) do
    NIF.geoid_grid_ellipsoidal_height_rad(
      handle,
      orthometric_height_m / 1.0,
      lat_rad / 1.0,
      lon_rad / 1.0
    )
  end

  # --- New 4.7 checked, biquadratic, INTG, gap, and frame-checked calls ----

  @doc "NOAA NOS NGS 84 nine-point (3x3) biquadratic undulation interpolation (metres), degrees."
  @spec grid_undulation_biquadratic_deg(grid(), maybe_non_finite(), maybe_non_finite()) ::
          {:ok, float()} | {:error, GeoidLookupError.t() | String.t()}
  def grid_undulation_biquadratic_deg(handle, lat_deg, lon_deg) do
    with {:ok, lat} <- encode_lookup_coord(lat_deg, :latitude),
         {:ok, lon} <- encode_lookup_coord(lon_deg, :longitude) do
      NIF.geoid_grid_undulation_biquadratic_deg(handle, lat, lon) |> lookup_result()
    end
  end

  @doc "NOAA NOS NGS 84 nine-point (3x3) biquadratic undulation interpolation (metres), radians."
  @spec grid_undulation_biquadratic_rad(grid(), maybe_non_finite(), maybe_non_finite()) ::
          {:ok, float()} | {:error, GeoidLookupError.t() | String.t()}
  def grid_undulation_biquadratic_rad(handle, lat_rad, lon_rad) do
    with {:ok, lat} <- encode_lookup_coord(lat_rad, :latitude),
         {:ok, lon} <- encode_lookup_coord(lon_rad, :longitude) do
      NIF.geoid_grid_undulation_biquadratic_rad(handle, lat, lon) |> lookup_result()
    end
  end

  @doc "NOAA NGS INTG v3.4 natural bicubic spline undulation interpolation (metres), degrees."
  @spec grid_undulation_ngs_intg_deg(grid(), maybe_non_finite(), maybe_non_finite()) ::
          {:ok, float()} | {:error, GeoidLookupError.t() | String.t()}
  def grid_undulation_ngs_intg_deg(handle, lat_deg, lon_deg) do
    with {:ok, lat} <- encode_lookup_coord(lat_deg, :latitude),
         {:ok, lon} <- encode_lookup_coord(lon_deg, :longitude) do
      NIF.geoid_grid_undulation_ngs_intg_deg(handle, lat, lon) |> lookup_result()
    end
  end

  @doc "NOAA NGS INTG v3.4 natural bicubic spline undulation interpolation (metres), radians."
  @spec grid_undulation_ngs_intg_rad(grid(), maybe_non_finite(), maybe_non_finite()) ::
          {:ok, float()} | {:error, GeoidLookupError.t() | String.t()}
  def grid_undulation_ngs_intg_rad(handle, lat_rad, lon_rad) do
    with {:ok, lat} <- encode_lookup_coord(lat_rad, :latitude),
         {:ok, lon} <- encode_lookup_coord(lon_rad, :longitude) do
      NIF.geoid_grid_undulation_ngs_intg_rad(handle, lat, lon) |> lookup_result()
    end
  end

  @doc "Checked undulation interpolation (metres) in radians using `method`, returning `:no_data` error on gaps."
  @spec grid_undulation_checked_rad(grid(), maybe_non_finite(), maybe_non_finite(), GeoidInterpolation.t()) ::
          {:ok, float()} | {:error, GeoidLookupError.t() | String.t()}
  def grid_undulation_checked_rad(handle, lat_rad, lon_rad, method) do
    with {:ok, lat} <- encode_lookup_coord(lat_rad, :latitude),
         {:ok, lon} <- encode_lookup_coord(lon_rad, :longitude),
         {:ok, m} <- validate_interpolation(method) do
      NIF.geoid_grid_undulation_checked_rad(handle, lat, lon, m) |> lookup_result()
    end
  end

  @doc "Checked undulation interpolation (metres) in degrees using `method`, returning `:no_data` error on gaps."
  @spec grid_undulation_checked_deg(grid(), maybe_non_finite(), maybe_non_finite(), GeoidInterpolation.t()) ::
          {:ok, float()} | {:error, GeoidLookupError.t() | String.t()}
  def grid_undulation_checked_deg(handle, lat_deg, lon_deg, method) do
    with {:ok, lat} <- encode_lookup_coord(lat_deg, :latitude),
         {:ok, lon} <- encode_lookup_coord(lon_deg, :longitude),
         {:ok, m} <- validate_interpolation(method) do
      NIF.geoid_grid_undulation_checked_deg(handle, lat, lon, m) |> lookup_result()
    end
  end

  @doc "Undulation interpolation (metres) in radians returning `{:ok, nil}` when the stencil touches no-data."
  @spec grid_undulation_or_gap_rad(grid(), maybe_non_finite(), maybe_non_finite(), GeoidInterpolation.t()) ::
          {:ok, float() | nil} | {:error, GeoidLookupError.t() | String.t()}
  def grid_undulation_or_gap_rad(handle, lat_rad, lon_rad, method) do
    with {:ok, lat} <- encode_lookup_coord(lat_rad, :latitude),
         {:ok, lon} <- encode_lookup_coord(lon_rad, :longitude),
         {:ok, m} <- validate_interpolation(method) do
      NIF.geoid_grid_undulation_or_gap_rad(handle, lat, lon, m) |> lookup_result()
    end
  end

  @doc "Undulation interpolation (metres) in degrees returning `{:ok, nil}` when the stencil touches no-data."
  @spec grid_undulation_or_gap_deg(grid(), maybe_non_finite(), maybe_non_finite(), GeoidInterpolation.t()) ::
          {:ok, float() | nil} | {:error, GeoidLookupError.t() | String.t()}
  def grid_undulation_or_gap_deg(handle, lat_deg, lon_deg, method) do
    with {:ok, lat} <- encode_lookup_coord(lat_deg, :latitude),
         {:ok, lon} <- encode_lookup_coord(lon_deg, :longitude),
         {:ok, m} <- validate_interpolation(method) do
      NIF.geoid_grid_undulation_or_gap_deg(handle, lat, lon, m) |> lookup_result()
    end
  end

  @doc "Frame-checked orthometric height `H = h - N` (metres) in radians."
  @spec grid_orthometric_height_checked_rad(
          grid(),
          maybe_non_finite(),
          maybe_non_finite(),
          maybe_non_finite(),
          GeoidReferenceFrame.t(),
          GeoidInterpolation.t()
        ) :: {:ok, float()} | {:error, GeoidLookupError.t() | String.t()}
  def grid_orthometric_height_checked_rad(handle, ellipsoidal_height_m, lat_rad, lon_rad, coordinate_frame, method) do
    with {:ok, h} <- encode_lookup_coord(ellipsoidal_height_m, :height),
         {:ok, lat} <- encode_lookup_coord(lat_rad, :latitude),
         {:ok, lon} <- encode_lookup_coord(lon_rad, :longitude),
         {:ok, frame} <- validate_reference_frame(coordinate_frame, &lookup_other_error/1),
         {:ok, m} <- validate_interpolation(method) do
      NIF.geoid_grid_orthometric_height_checked_rad(handle, h, lat, lon, frame, m) |> lookup_result()
    end
  end

  @doc "Frame-checked orthometric height `H = h - N` (metres) in degrees."
  @spec grid_orthometric_height_checked_deg(
          grid(),
          maybe_non_finite(),
          maybe_non_finite(),
          maybe_non_finite(),
          GeoidReferenceFrame.t(),
          GeoidInterpolation.t()
        ) :: {:ok, float()} | {:error, GeoidLookupError.t() | String.t()}
  def grid_orthometric_height_checked_deg(handle, ellipsoidal_height_m, lat_deg, lon_deg, coordinate_frame, method) do
    with {:ok, h} <- encode_lookup_coord(ellipsoidal_height_m, :height),
         {:ok, lat} <- encode_lookup_coord(lat_deg, :latitude),
         {:ok, lon} <- encode_lookup_coord(lon_deg, :longitude),
         {:ok, frame} <- validate_reference_frame(coordinate_frame, &lookup_other_error/1),
         {:ok, m} <- validate_interpolation(method) do
      NIF.geoid_grid_orthometric_height_checked_deg(handle, h, lat, lon, frame, m) |> lookup_result()
    end
  end

  @doc "Frame-checked ellipsoidal height `h = H + N` (metres) in radians."
  @spec grid_ellipsoidal_height_checked_rad(
          grid(),
          maybe_non_finite(),
          maybe_non_finite(),
          maybe_non_finite(),
          GeoidReferenceFrame.t(),
          GeoidInterpolation.t()
        ) :: {:ok, float()} | {:error, GeoidLookupError.t() | String.t()}
  def grid_ellipsoidal_height_checked_rad(handle, orthometric_height_m, lat_rad, lon_rad, coordinate_frame, method) do
    with {:ok, h} <- encode_lookup_coord(orthometric_height_m, :height),
         {:ok, lat} <- encode_lookup_coord(lat_rad, :latitude),
         {:ok, lon} <- encode_lookup_coord(lon_rad, :longitude),
         {:ok, frame} <- validate_reference_frame(coordinate_frame, &lookup_other_error/1),
         {:ok, m} <- validate_interpolation(method) do
      NIF.geoid_grid_ellipsoidal_height_checked_rad(handle, h, lat, lon, frame, m) |> lookup_result()
    end
  end

  @doc "Frame-checked ellipsoidal height `h = H + N` (metres) in degrees."
  @spec grid_ellipsoidal_height_checked_deg(
          grid(),
          maybe_non_finite(),
          maybe_non_finite(),
          maybe_non_finite(),
          GeoidReferenceFrame.t(),
          GeoidInterpolation.t()
        ) :: {:ok, float()} | {:error, GeoidLookupError.t() | String.t()}
  def grid_ellipsoidal_height_checked_deg(handle, orthometric_height_m, lat_deg, lon_deg, coordinate_frame, method) do
    with {:ok, h} <- encode_lookup_coord(orthometric_height_m, :height),
         {:ok, lat} <- encode_lookup_coord(lat_deg, :latitude),
         {:ok, lon} <- encode_lookup_coord(lon_deg, :longitude),
         {:ok, frame} <- validate_reference_frame(coordinate_frame, &lookup_other_error/1),
         {:ok, m} <- validate_interpolation(method) do
      NIF.geoid_grid_ellipsoidal_height_checked_deg(handle, h, lat, lon, frame, m) |> lookup_result()
    end
  end

  @doc "Frame-checked orthometric height `H = h - N` (metres) in radians, returning `{:ok, nil}` on no-data."
  @spec grid_orthometric_height_or_gap_rad(
          grid(),
          maybe_non_finite(),
          maybe_non_finite(),
          maybe_non_finite(),
          GeoidReferenceFrame.t(),
          GeoidInterpolation.t()
        ) :: {:ok, float() | nil} | {:error, GeoidLookupError.t() | String.t()}
  def grid_orthometric_height_or_gap_rad(handle, ellipsoidal_height_m, lat_rad, lon_rad, coordinate_frame, method) do
    with {:ok, h} <- encode_lookup_coord(ellipsoidal_height_m, :height),
         {:ok, lat} <- encode_lookup_coord(lat_rad, :latitude),
         {:ok, lon} <- encode_lookup_coord(lon_rad, :longitude),
         {:ok, frame} <- validate_reference_frame(coordinate_frame, &lookup_other_error/1),
         {:ok, m} <- validate_interpolation(method) do
      NIF.geoid_grid_orthometric_height_or_gap_rad(handle, h, lat, lon, frame, m) |> lookup_result()
    end
  end

  @doc "Frame-checked orthometric height `H = h - N` (metres) in degrees, returning `{:ok, nil}` on no-data."
  @spec grid_orthometric_height_or_gap_deg(
          grid(),
          maybe_non_finite(),
          maybe_non_finite(),
          maybe_non_finite(),
          GeoidReferenceFrame.t(),
          GeoidInterpolation.t()
        ) :: {:ok, float() | nil} | {:error, GeoidLookupError.t() | String.t()}
  def grid_orthometric_height_or_gap_deg(handle, ellipsoidal_height_m, lat_deg, lon_deg, coordinate_frame, method) do
    with {:ok, h} <- encode_lookup_coord(ellipsoidal_height_m, :height),
         {:ok, lat} <- encode_lookup_coord(lat_deg, :latitude),
         {:ok, lon} <- encode_lookup_coord(lon_deg, :longitude),
         {:ok, frame} <- validate_reference_frame(coordinate_frame, &lookup_other_error/1),
         {:ok, m} <- validate_interpolation(method) do
      NIF.geoid_grid_orthometric_height_or_gap_deg(handle, h, lat, lon, frame, m) |> lookup_result()
    end
  end

  @doc "Frame-checked ellipsoidal height `h = H + N` (metres) in radians, returning `{:ok, nil}` on no-data."
  @spec grid_ellipsoidal_height_or_gap_rad(
          grid(),
          maybe_non_finite(),
          maybe_non_finite(),
          maybe_non_finite(),
          GeoidReferenceFrame.t(),
          GeoidInterpolation.t()
        ) :: {:ok, float() | nil} | {:error, GeoidLookupError.t() | String.t()}
  def grid_ellipsoidal_height_or_gap_rad(handle, orthometric_height_m, lat_rad, lon_rad, coordinate_frame, method) do
    with {:ok, h} <- encode_lookup_coord(orthometric_height_m, :height),
         {:ok, lat} <- encode_lookup_coord(lat_rad, :latitude),
         {:ok, lon} <- encode_lookup_coord(lon_rad, :longitude),
         {:ok, frame} <- validate_reference_frame(coordinate_frame, &lookup_other_error/1),
         {:ok, m} <- validate_interpolation(method) do
      NIF.geoid_grid_ellipsoidal_height_or_gap_rad(handle, h, lat, lon, frame, m) |> lookup_result()
    end
  end

  @doc "Frame-checked ellipsoidal height `h = H + N` (metres) in degrees, returning `{:ok, nil}` on no-data."
  @spec grid_ellipsoidal_height_or_gap_deg(
          grid(),
          maybe_non_finite(),
          maybe_non_finite(),
          maybe_non_finite(),
          GeoidReferenceFrame.t(),
          GeoidInterpolation.t()
        ) :: {:ok, float() | nil} | {:error, GeoidLookupError.t() | String.t()}
  def grid_ellipsoidal_height_or_gap_deg(handle, orthometric_height_m, lat_deg, lon_deg, coordinate_frame, method) do
    with {:ok, h} <- encode_lookup_coord(orthometric_height_m, :height),
         {:ok, lat} <- encode_lookup_coord(lat_deg, :latitude),
         {:ok, lon} <- encode_lookup_coord(lon_deg, :longitude),
         {:ok, frame} <- validate_reference_frame(coordinate_frame, &lookup_other_error/1),
         {:ok, m} <- validate_interpolation(method) do
      NIF.geoid_grid_ellipsoidal_height_or_gap_deg(handle, h, lat, lon, frame, m) |> lookup_result()
    end
  end

  defp grid_parse_error(reason), do: %GridError{kind: :parse, reason: reason}

  defp lookup_other_error(message), do: %GeoidLookupError{kind: :other, message: message}

  defp encode_lookup_coord(value, field) do
    Numbers.float_or_non_finite_atom(value,
      on_error: fn _ ->
        %GeoidLookupError{
          kind: :non_finite_coordinate,
          field: field,
          message: "coordinate #{field} must be a finite number"
        }
      end
    )
  end

  defp validate_interpolation(method) do
    Terms.member(method, @interpolation_methods, fn _ ->
      lookup_other_error("unsupported GeoidInterpolation method")
    end)
  end

  defp validate_reference_frame({:named, name}, _on_error) when is_binary(name), do: {:ok, {:named, name}}

  defp validate_reference_frame(frame, on_error) do
    Terms.member(frame, @reference_frames, fn _ ->
      on_error.("expected GeoidReferenceFrame atom or {:named, String.t()}")
    end)
  end

  defp validate_vertical_datum({:named, name}, _on_error) when is_binary(name), do: {:ok, {:named, name}}

  defp validate_vertical_datum(datum, on_error) do
    Terms.member(datum, @vertical_datums, fn _ ->
      on_error.("expected VerticalDatum atom or {:named, String.t()}")
    end)
  end

  defp validate_optional_string(nil, _field, _on_error), do: {:ok, nil}

  defp validate_optional_string(val, field, on_error),
    do: Terms.binary(val, fn _ -> on_error.("#{field} must be a binary or nil") end)

  defp validate_optional_interpolation(nil, _on_error), do: {:ok, nil}

  defp validate_optional_interpolation(method, on_error),
    do: Terms.member(method, @interpolation_methods, fn _ -> on_error.("unsupported GeoidInterpolation method") end)

  defp validate_reference(ref, on_error) do
    with {:ok, %GeoidReference{} = r} <-
           Terms.struct_of(ref, GeoidReference, fn _ -> on_error.("expected GeoidReference") end),
         {:ok, frame} <- validate_reference_frame(r.reference_frame, on_error),
         {:ok, datum} <- validate_vertical_datum(r.vertical_datum, on_error),
         {:ok, mn} <- validate_optional_string(r.model_name, "model_name", on_error),
         {:ok, my} <- validate_optional_string(r.model_year, "model_year", on_error),
         {:ok, re} <- validate_optional_string(r.reference_ellipsoid, "reference_ellipsoid", on_error),
         {:ok, ts} <- validate_optional_string(r.tide_system, "tide_system", on_error),
         {:ok, ec} <- validate_optional_string(r.epsg_code, "epsg_code", on_error),
         {:ok, pi} <- validate_optional_interpolation(r.prescribed_interpolation, on_error) do
      {:ok,
       %{
         reference_frame: frame,
         vertical_datum: datum,
         model_name: mn,
         model_year: my,
         reference_ellipsoid: re,
         tide_system: ts,
         epsg_code: ec,
         prescribed_interpolation: pi
       }}
    end
  end

  defp encode_grid_spacing(value, field) do
    Numbers.float_or_non_finite_atom(value, on_error: fn _ -> %GridError{kind: :invalid_spacing, field: field} end)
  end

  defp encode_grid_dim(value, field) do
    Numbers.integer(value, :usize, on_error: fn _ -> %GridError{kind: :invalid_spacing, field: field} end)
  end

  defp encode_grid_samples(values) do
    with {:ok, list} <- Terms.list(values, fn _ -> grid_parse_error("expected sample list") end) do
      list
      |> Enum.with_index()
      |> Enum.reduce_while({:ok, []}, fn {v, idx}, {:ok, acc} ->
        case Numbers.float_or_non_finite_atom(v) do
          {:ok, encoded} -> {:cont, {:ok, [encoded | acc]}}
          {:error, _} -> {:halt, {:error, %GridError{kind: :non_finite_value, index: idx}}}
        end
      end)
      |> case do
        {:ok, rev} -> {:ok, Enum.reverse(rev)}
        err -> err
      end
    end
  end

  defp encode_optional_sentinel(nil), do: {:ok, nil}

  defp encode_optional_sentinel(val) do
    Numbers.float_or_non_finite_atom(val,
      on_error: fn _ -> grid_parse_error("nodata_sentinel must be a number or nil") end
    )
  end

  defp metadata!(handle) do
    case grid_metadata(handle) do
      {:ok, meta} -> meta
      {:error, reason} -> raise ArgumentError, reason
    end
  end

  defp points(points), do: Enum.map(points, fn {lat, lon} -> {lat / 1.0, lon / 1.0} end)

  defp egm2008_spacing(:one_minute), do: "one-minute"
  defp egm2008_spacing(:one_minute_grid), do: "one-minute"
  defp egm2008_spacing(:two_point_five_minute), do: "two-point-five-minute"
  defp egm2008_spacing(:two_point_five_minute_grid), do: "two-point-five-minute"
  defp egm2008_spacing(value) when is_binary(value), do: value

  defp proj_vgridshift_arithmetic(:separate_multiply_add), do: "separate-multiply-add"
  defp proj_vgridshift_arithmetic(:fused_multiply_add), do: "fused-multiply-add"
end

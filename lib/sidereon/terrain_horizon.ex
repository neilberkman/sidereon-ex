defmodule Sidereon.TerrainHorizon do
  @moduledoc """
  Terrain horizon masks computed over DTED directories (`Sidereon.Terrain.Dted`)
  and memory-mappable terrain stores (`Sidereon.Terrain.MmapTerrain`).

  Exposes `sidereon::terrain_horizon`: station forms (`:itrf`, `:geodetic`,
  `:terrain_surface`, `:terrain_surface_deg`), earth and geoid models,
  completeness policies (`:require_complete` or `:allow_partial`), per-sector
  limiting points and explicit unknown reasons (`:all_samples_void`,
  `:missing_tile`, `:geoid_no_data`), O(1) azimuth lookup, and three-valued
  blockage verdicts (`:blocked`, `:clear`, `:unknown`).
  """

  alias Sidereon.CoreDefaults
  alias Sidereon.Frame.{ItrfPositionM, Wgs84Geodetic}
  alias Sidereon.NIF
  alias Sidereon.Terrain
  alias Sidereon.Terrain.MmapTerrain
  alias Sidereon.Terrain.MmapTerrain.Egm96FifteenMinuteGeoid
  alias Sidereon.Validation.{Numbers, Options, Terms}

  @type maybe_non_finite :: number() | :infinity | :neg_infinity | :nan
  @type interpolation :: :bilinear | :nearest_posting
  @type coverage_policy :: :require_complete | :allow_partial
  @type verdict :: :blocked | :clear | :unknown
  @type earth_model ::
          :wgs84_egm96_one_degree
          | {:wgs84_egm96_fifteen_minute, Egm96FifteenMinuteGeoid.t()}
          | {:wgs84_geoid_grid, reference()}
  @type terrain_source :: MmapTerrain.t() | Terrain.Dted.t()

  defmodule HorizonMaskError do
    @moduledoc """
    Typed error returned by `Sidereon.TerrainHorizon` construction and lookup
    functions.
    """

    defexception [:kind, :detail, :message]

    @type kind ::
            :invalid_input
            | :undefined_local_frame
            | :missing_tile
            | :terrain
            | :station_elevation_unavailable
            | :geoid_no_data
            | :station_geoid_no_data
            | :sample_count_overflow
            | :coincident_sample
            | :non_finite_sample
            | :other

    @type t :: %__MODULE__{kind: kind(), detail: map(), message: String.t()}
  end

  defmodule HorizonStation do
    @moduledoc """
    Station position forms accepted by `Sidereon.TerrainHorizon.compute/3`.
    """

    alias Sidereon.Frame.{ItrfPositionM, Wgs84Geodetic}

    @type t ::
            {:itrf,
             ItrfPositionM.t()
             | {Sidereon.TerrainHorizon.maybe_non_finite(), Sidereon.TerrainHorizon.maybe_non_finite(),
                Sidereon.TerrainHorizon.maybe_non_finite()}}
            | {:geodetic,
               Wgs84Geodetic.t()
               | {Sidereon.TerrainHorizon.maybe_non_finite(), Sidereon.TerrainHorizon.maybe_non_finite(),
                  Sidereon.TerrainHorizon.maybe_non_finite()}}
            | {:terrain_surface, Sidereon.TerrainHorizon.maybe_non_finite(), Sidereon.TerrainHorizon.maybe_non_finite()}
            | {:terrain_surface_deg, Sidereon.TerrainHorizon.maybe_non_finite(),
               Sidereon.TerrainHorizon.maybe_non_finite()}
            | ItrfPositionM.t()
            | Wgs84Geodetic.t()

    @doc "Place the station at an ITRF/WGS84 Cartesian position in metres."
    @spec itrf(ItrfPositionM.t() | {number(), number(), number()}) :: t()
    def itrf(%ItrfPositionM{} = pos), do: {:itrf, pos}
    def itrf({x_m, y_m, z_m}), do: {:itrf, {x_m, y_m, z_m}}

    @doc "Place the station at WGS84 geodetic coordinates `(lat_rad, lon_rad, height_m)`."
    @spec geodetic(Wgs84Geodetic.t() | {number(), number(), number()}) :: t()
    def geodetic(%Wgs84Geodetic{} = geo), do: {:geodetic, geo}
    def geodetic({lat_rad, lon_rad, height_m}), do: {:geodetic, {lat_rad, lon_rad, height_m}}

    @doc "Place the station on the terrain surface at `(lat_rad, lon_rad)`."
    @spec terrain_surface_rad(Sidereon.TerrainHorizon.maybe_non_finite(), Sidereon.TerrainHorizon.maybe_non_finite()) ::
            t()
    def terrain_surface_rad(lat_rad, lon_rad), do: {:terrain_surface, lat_rad, lon_rad}

    @doc "Place the station on the terrain surface at exact degree coordinates `(lat_deg, lon_deg)`."
    @spec terrain_surface_deg(Sidereon.TerrainHorizon.maybe_non_finite(), Sidereon.TerrainHorizon.maybe_non_finite()) ::
            t()
    def terrain_surface_deg(lat_deg, lon_deg), do: {:terrain_surface_deg, lat_deg, lon_deg}
  end

  defmodule HorizonMaskOptions do
    @moduledoc """
    Configuration for `Sidereon.TerrainHorizon.compute/3`.

    A field left at `nil` takes the default of `sidereon-core`:
    `azimuth_step_deg` `1.0`, `min_range_m` `300.0`, `max_range_m` `30_000.0`,
    `range_step_m` `30.0`, `antenna_height_m` `0.0`,
    `earth_model` `:wgs84_egm96_one_degree`, `interpolation` `:bilinear`,
    `coverage` `:require_complete`.
    """

    alias Sidereon.NIF

    defstruct azimuth_step_deg: nil,
              min_range_m: nil,
              max_range_m: nil,
              range_step_m: nil,
              antenna_height_m: nil,
              earth_model: nil,
              interpolation: nil,
              coverage: nil

    @type t :: %__MODULE__{
            azimuth_step_deg: Sidereon.TerrainHorizon.maybe_non_finite() | nil,
            min_range_m: Sidereon.TerrainHorizon.maybe_non_finite() | nil,
            max_range_m: Sidereon.TerrainHorizon.maybe_non_finite() | nil,
            range_step_m: Sidereon.TerrainHorizon.maybe_non_finite() | nil,
            antenna_height_m: Sidereon.TerrainHorizon.maybe_non_finite() | nil,
            earth_model: Sidereon.TerrainHorizon.earth_model() | nil,
            interpolation: Sidereon.TerrainHorizon.interpolation() | nil,
            coverage: Sidereon.TerrainHorizon.coverage_policy() | nil
          }

    @doc "Return the core default `HorizonMaskOptions`."
    @spec default() :: t()
    def default do
      struct!(__MODULE__, NIF.terrain_horizon_default_options())
    end
  end

  defmodule HorizonLimitingPoint do
    @moduledoc """
    Terrain point that sets the maximum elevation angle of a known azimuth sector.
    """

    @enforce_keys [:elevation_rad, :elevation_deg, :range_m, :horizontal_range_m]
    defstruct [:elevation_rad, :elevation_deg, :range_m, :horizontal_range_m]

    @type t :: %__MODULE__{
            elevation_rad: float(),
            elevation_deg: float(),
            range_m: float(),
            horizontal_range_m: float()
          }

    @doc "Return the limiting elevation angle in degrees."
    @spec elevation_deg(t()) :: float()
    def elevation_deg(%__MODULE__{elevation_deg: deg}), do: deg
  end

  defmodule HorizonSector do
    @moduledoc """
    Horizon result for one sampled azimuth sector.
    """

    alias Sidereon.TerrainHorizon.HorizonLimitingPoint

    @type unknown_reason ::
            :all_samples_void
            | {:missing_tile, %{lat_index: integer(), lon_index: integer()}}
            | :geoid_no_data
            | {:other, String.t()}

    @type status ::
            {:known, HorizonLimitingPoint.t()}
            | {:unknown, unknown_reason()}

    @enforce_keys [:azimuth_rad, :azimuth_deg, :status]
    defstruct [:azimuth_rad, :azimuth_deg, :status]

    @type t :: %__MODULE__{
            azimuth_rad: float(),
            azimuth_deg: float(),
            status: status()
          }

    @doc "Return whether this sector has a known horizon elevation."
    @spec known?(t()) :: boolean()
    def known?(%__MODULE__{status: {:known, _}}), do: true
    def known?(%__MODULE__{status: {:unknown, _}}), do: false

    @doc "Return the limiting point when known, or `nil` when unknown."
    @spec limiting_point(t()) :: HorizonLimitingPoint.t() | nil
    def limiting_point(%__MODULE__{status: {:known, point}}), do: point
    def limiting_point(%__MODULE__{status: {:unknown, _}}), do: nil

    @doc "Return the horizon elevation in radians when known, or `nil`."
    @spec elevation_rad(t()) :: float() | nil
    def elevation_rad(%__MODULE__{status: {:known, %HorizonLimitingPoint{elevation_rad: rad}}}), do: rad
    def elevation_rad(%__MODULE__{status: {:unknown, _}}), do: nil

    @doc "Return the horizon elevation in degrees when known, or `nil`."
    @spec elevation_deg(t()) :: float() | nil
    def elevation_deg(%__MODULE__{status: {:known, %HorizonLimitingPoint{elevation_deg: deg}}}), do: deg
    def elevation_deg(%__MODULE__{status: {:unknown, _}}), do: nil

    @doc "Return the 3D geometric range in metres when known, or `nil`."
    @spec range_m(t()) :: float() | nil
    def range_m(%__MODULE__{status: {:known, %HorizonLimitingPoint{range_m: range}}}), do: range
    def range_m(%__MODULE__{status: {:unknown, _}}), do: nil

    @doc "Return why the horizon is unknown, or `nil` when known."
    @spec unknown_reason(t()) :: unknown_reason() | nil
    def unknown_reason(%__MODULE__{status: {:known, _}}), do: nil
    def unknown_reason(%__MODULE__{status: {:unknown, reason}}), do: reason
  end

  defmodule HorizonMask do
    @moduledoc """
    Opaque handle to a computed terrain horizon mask around a ground station.
    """

    @derive {Inspect, except: [:handle]}
    @enforce_keys [:handle]
    defstruct [:handle]

    @opaque t :: %__MODULE__{handle: reference()}
  end

  @allowed_option_keys [
    :azimuth_step_deg,
    :min_range_m,
    :max_range_m,
    :range_step_m,
    :antenna_height_m,
    :earth_model,
    :interpolation,
    :coverage
  ]
  @unsupported_option_keys [:reverse, :signed, :max_grid_memory_bytes, :prefer_bulletin_b]

  @doc """
  Compute a terrain horizon mask around `station` from an `MmapTerrain` or
  `Terrain.Dted` terrain source.
  """
  @spec compute(terrain_source(), HorizonStation.t(), HorizonMaskOptions.t() | keyword()) ::
          {:ok, HorizonMask.t()} | {:error, HorizonMaskError.t()}
  def compute(terrain, station, opts \\ %HorizonMaskOptions{}) do
    with {:ok, station_term} <- encode_station(station),
         {:ok, options_term} <- encode_options(opts) do
      case terrain do
        %MmapTerrain{handle: handle} when is_reference(handle) ->
          NIF.terrain_horizon_compute_mmap(handle, station_term, options_term)
          |> decode_mask_result()

        %Terrain.Dted{handle: handle} when is_reference(handle) ->
          NIF.terrain_horizon_compute_dted(handle, station_term, options_term)
          |> decode_mask_result()

        _ ->
          {:error, invalid_input("terrain", "expected Sidereon.Terrain.MmapTerrain or Sidereon.Terrain.Dted")}
      end
    end
  end

  @doc "Alias for `compute/3`, matching `sidereon::terrain_horizon::horizon_mask`."
  @spec horizon_mask(terrain_source(), HorizonStation.t(), HorizonMaskOptions.t() | keyword()) ::
          {:ok, HorizonMask.t()} | {:error, HorizonMaskError.t()}
  def horizon_mask(terrain, station, opts \\ %HorizonMaskOptions{}), do: compute(terrain, station, opts)

  @doc "Return all azimuth sectors in ascending azimuth order starting at `0°`."
  @spec sectors(HorizonMask.t()) :: [HorizonSector.t()]
  def sectors(%HorizonMask{handle: handle}) do
    handle
    |> NIF.terrain_horizon_sectors()
    |> Enum.map(&decode_sector/1)
  end

  @doc "Number of azimuth sectors in the mask."
  @spec len(HorizonMask.t()) :: non_neg_integer()
  def len(%HorizonMask{handle: handle}), do: NIF.terrain_horizon_len(handle)

  @doc "Return whether the mask has no sectors."
  @spec empty?(HorizonMask.t()) :: boolean()
  def empty?(%HorizonMask{handle: handle}), do: NIF.terrain_horizon_is_empty(handle)

  @doc "Observer antenna position in ITRF/WGS84 ECEF metres (including `antenna_height_m`)."
  @spec observer_ecef_m(HorizonMask.t()) :: ItrfPositionM.t()
  def observer_ecef_m(%HorizonMask{handle: handle}) do
    {x, y, z} = NIF.terrain_horizon_observer_ecef_m(handle)
    %ItrfPositionM{x_m: x, y_m: y, z_m: z}
  end

  @doc "Observer antenna geodetic coordinates from RTKLIB `ecef2pos`."
  @spec observer_geodetic(HorizonMask.t()) :: Wgs84Geodetic.t()
  def observer_geodetic(%HorizonMask{handle: handle}) do
    {lat, lon, h} = NIF.terrain_horizon_observer_geodetic(handle)
    %Wgs84Geodetic{lat_rad: lat, lon_rad: lon, height_m: h}
  end

  @doc "Return the configured mask geometry parameters (`azimuth_step_deg`, `min_range_m`, `max_range_m`, `range_step_m`, `antenna_height_m`)."
  @spec metadata(HorizonMask.t()) :: %{
          azimuth_step_deg: float(),
          min_range_m: float(),
          max_range_m: float(),
          range_step_m: float(),
          antenna_height_m: float()
        }
  def metadata(%HorizonMask{handle: handle}), do: NIF.terrain_horizon_metadata(handle)

  @doc "Configured azimuth step in degrees."
  @spec azimuth_step_deg(HorizonMask.t()) :: float()
  def azimuth_step_deg(%HorizonMask{} = mask), do: metadata(mask).azimuth_step_deg

  @doc "Configured minimum horizontal sampling range in metres."
  @spec min_range_m(HorizonMask.t()) :: float()
  def min_range_m(%HorizonMask{} = mask), do: metadata(mask).min_range_m

  @doc "Configured maximum horizontal sampling range in metres."
  @spec max_range_m(HorizonMask.t()) :: float()
  def max_range_m(%HorizonMask{} = mask), do: metadata(mask).max_range_m

  @doc "Configured horizontal range step in metres."
  @spec range_step_m(HorizonMask.t()) :: float()
  def range_step_m(%HorizonMask{} = mask), do: metadata(mask).range_step_m

  @doc "Configured antenna height in metres."
  @spec antenna_height_m(HorizonMask.t()) :: float()
  def antenna_height_m(%HorizonMask{} = mask), do: metadata(mask).antenna_height_m

  @doc "Look up the nearest azimuth sector to `azimuth_deg` (wrapped modulo `360°`)."
  @spec sector_at_azimuth_deg(HorizonMask.t(), maybe_non_finite()) ::
          {:ok, HorizonSector.t()} | {:error, HorizonMaskError.t()}
  def sector_at_azimuth_deg(mask, azimuth_deg) do
    with {:ok, %HorizonMask{handle: handle}} <- require_mask(mask),
         {:ok, az} <- encode_num(azimuth_deg, "azimuth_deg") do
      case NIF.terrain_horizon_sector_at_azimuth_deg(handle, az) do
        {:ok, raw} -> {:ok, decode_sector(raw)}
        {:error, details} -> {:error, decode_error(details)}
      end
    end
  end

  @doc "Look up the nearest azimuth sector to `azimuth_rad` (wrapped modulo `2*pi`)."
  @spec sector_at_azimuth_rad(HorizonMask.t(), maybe_non_finite()) ::
          {:ok, HorizonSector.t()} | {:error, HorizonMaskError.t()}
  def sector_at_azimuth_rad(mask, azimuth_rad) do
    with {:ok, %HorizonMask{handle: handle}} <- require_mask(mask),
         {:ok, az} <- encode_num(azimuth_rad, "azimuth_rad") do
      case NIF.terrain_horizon_sector_at_azimuth_rad(handle, az) do
        {:ok, raw} -> {:ok, decode_sector(raw)}
        {:error, details} -> {:error, decode_error(details)}
      end
    end
  end

  @doc "Classify a topocentric direction `(azimuth_rad, elevation_rad)` as `:blocked`, `:clear`, or `:unknown`."
  @spec verdict_rad(HorizonMask.t(), maybe_non_finite(), maybe_non_finite()) ::
          {:ok, verdict()} | {:error, HorizonMaskError.t()}
  def verdict_rad(mask, azimuth_rad, elevation_rad) do
    with {:ok, %HorizonMask{handle: handle}} <- require_mask(mask),
         {:ok, az} <- encode_num(azimuth_rad, "azimuth_rad"),
         {:ok, el} <- encode_num(elevation_rad, "elevation_rad") do
      case NIF.terrain_horizon_verdict_rad(handle, az, el) do
        {:ok, verdict} -> {:ok, verdict}
        {:error, details} -> {:error, decode_error(details)}
      end
    end
  end

  @doc "Classify a topocentric direction `(azimuth_deg, elevation_deg)` as `:blocked`, `:clear`, or `:unknown`."
  @spec verdict_deg(HorizonMask.t(), maybe_non_finite(), maybe_non_finite()) ::
          {:ok, verdict()} | {:error, HorizonMaskError.t()}
  def verdict_deg(mask, azimuth_deg, elevation_deg) do
    with {:ok, %HorizonMask{handle: handle}} <- require_mask(mask),
         {:ok, az} <- encode_num(azimuth_deg, "azimuth_deg"),
         {:ok, el} <- encode_num(elevation_deg, "elevation_deg") do
      case NIF.terrain_horizon_verdict_deg(handle, az, el) do
        {:ok, verdict} -> {:ok, verdict}
        {:error, details} -> {:error, decode_error(details)}
      end
    end
  end

  @doc "Compute RTKLIB look angles from the antenna to an ITRF target position and classify it."
  @spec verdict_for_target(
          HorizonMask.t(),
          ItrfPositionM.t() | {maybe_non_finite(), maybe_non_finite(), maybe_non_finite()}
        ) :: {:ok, verdict()} | {:error, HorizonMaskError.t()}
  def verdict_for_target(mask, target) do
    with {:ok, %HorizonMask{handle: handle}} <- require_mask(mask),
         {:ok, {x, y, z}} <- encode_target(target) do
      case NIF.terrain_horizon_verdict_for_target(handle, x, y, z) do
        {:ok, verdict} -> {:ok, verdict}
        {:error, details} -> {:error, decode_error(details)}
      end
    end
  end

  # --- encoding & decoding helpers ----------------------------------------

  defp require_mask(mask) do
    Terms.struct_of(mask, HorizonMask, fn _ -> invalid_input("mask", "expected Sidereon.TerrainHorizon.HorizonMask") end)
  end

  defp encode_target(%ItrfPositionM{x_m: x, y_m: y, z_m: z}), do: encode_target({x, y, z})

  defp encode_target({x, y, z}) do
    with {:ok, xf} <- encode_num(x, "target"),
         {:ok, yf} <- encode_num(y, "target"),
         {:ok, zf} <- encode_num(z, "target") do
      {:ok, {xf, yf, zf}}
    end
  end

  defp encode_target(_other), do: {:error, invalid_input("target", "expected ItrfPositionM or {x_m, y_m, z_m}")}

  defp encode_station(%ItrfPositionM{x_m: x, y_m: y, z_m: z}), do: encode_station({:itrf, {x, y, z}})
  defp encode_station({:itrf, %ItrfPositionM{x_m: x, y_m: y, z_m: z}}), do: encode_station({:itrf, {x, y, z}})

  defp encode_station({:itrf, {x, y, z}}) do
    with {:ok, xf} <- encode_num(x, "x_m"),
         {:ok, yf} <- encode_num(y, "y_m"),
         {:ok, zf} <- encode_num(z, "z_m") do
      {:ok, {:itrf, {xf, yf, zf}}}
    end
  end

  defp encode_station(%Wgs84Geodetic{lat_rad: lat, lon_rad: lon, height_m: h}),
    do: encode_station({:geodetic, {lat, lon, h}})

  defp encode_station({:geodetic, %Wgs84Geodetic{lat_rad: lat, lon_rad: lon, height_m: h}}),
    do: encode_station({:geodetic, {lat, lon, h}})

  defp encode_station({:geodetic, {lat, lon, h}}) do
    with {:ok, latf} <- encode_num(lat, "lat_rad"),
         {:ok, lonf} <- encode_num(lon, "lon_rad"),
         {:ok, hf} <- encode_num(h, "height_m") do
      {:ok, {:geodetic, {latf, lonf, hf}}}
    end
  end

  defp encode_station({:terrain_surface, lat_rad, lon_rad}) do
    with {:ok, latf} <- encode_num(lat_rad, "lat_rad"),
         {:ok, lonf} <- encode_num(lon_rad, "lon_rad") do
      {:ok, {:terrain_surface, latf, lonf}}
    end
  end

  defp encode_station({:terrain_surface_deg, lat_deg, lon_deg}) do
    with {:ok, latf} <- encode_num(lat_deg, "lat_deg"),
         {:ok, lonf} <- encode_num(lon_deg, "lon_deg") do
      {:ok, {:terrain_surface_deg, latf, lonf}}
    end
  end

  defp encode_station(_other), do: {:error, invalid_input("station", "unsupported station representation")}

  defp encode_options(opts) do
    with {:ok, validated} <-
           Options.validate(opts,
             struct: HorizonMaskOptions,
             allowed: @allowed_option_keys,
             unsupported: @unsupported_option_keys,
             on_error: &option_error/1
           ) do
      s =
        case validated do
          %HorizonMaskOptions{} = struct_val -> struct_val
          kw -> struct(HorizonMaskOptions, kw)
        end
        |> CoreDefaults.fill(:terrain_horizon)

      with {:ok, az_step} <- encode_num(s.azimuth_step_deg, "azimuth_step_deg"),
           {:ok, min_r} <- encode_num(s.min_range_m, "min_range_m"),
           {:ok, max_r} <- encode_num(s.max_range_m, "max_range_m"),
           {:ok, r_step} <- encode_num(s.range_step_m, "range_step_m"),
           {:ok, ant_h} <- encode_num(s.antenna_height_m, "antenna_height_m"),
           {:ok, earth_model} <- encode_earth_model(s.earth_model),
           {:ok, interpolation} <- encode_interpolation(s.interpolation),
           {:ok, coverage} <- encode_coverage(s.coverage) do
        {:ok,
         %{
           azimuth_step_deg: az_step,
           min_range_m: min_r,
           max_range_m: max_r,
           range_step_m: r_step,
           antenna_height_m: ant_h,
           earth_model: earth_model,
           interpolation: interpolation,
           coverage: coverage
         }}
      end
    end
  end

  defp option_error({:unsupported, key}),
    do: invalid_input("options", "unsupported HorizonMaskOptions option #{inspect(key)}")

  defp option_error({:unknown, key}), do: invalid_input("options", "unknown option #{inspect(key)}")

  defp option_error({:wrong_struct, mod}),
    do: invalid_input("options", "expected HorizonMaskOptions or keyword list, got #{inspect(mod)}")

  defp option_error(_other), do: invalid_input("options", "expected HorizonMaskOptions or keyword list")

  defp encode_earth_model(:wgs84_egm96_one_degree), do: {:ok, :wgs84_egm96_one_degree}

  defp encode_earth_model({:wgs84_egm96_fifteen_minute, %Egm96FifteenMinuteGeoid{handle: handle}})
       when is_reference(handle), do: {:ok, {:wgs84_egm96_fifteen_minute, handle}}

  defp encode_earth_model({:wgs84_egm96_fifteen_minute, handle}) when is_reference(handle),
    do: {:ok, {:wgs84_egm96_fifteen_minute, handle}}

  defp encode_earth_model({:wgs84_geoid_grid, handle}) when is_reference(handle), do: {:ok, {:wgs84_geoid_grid, handle}}

  defp encode_earth_model(_other), do: {:error, invalid_input("earth_model", "unsupported earth model")}

  defp encode_interpolation(mode) do
    Terms.member(mode, [:bilinear, :nearest_posting], fn _ ->
      invalid_input("interpolation", "must be :bilinear or :nearest_posting")
    end)
  end

  defp encode_coverage(policy) do
    Terms.member(policy, [:require_complete, :allow_partial], fn _ ->
      invalid_input("coverage", "must be :require_complete or :allow_partial")
    end)
  end

  defp encode_num(value, field) do
    Numbers.float_or_non_finite_atom(value, on_error: fn _ -> invalid_input(field, "must be a number") end)
  end

  defp decode_mask_result({:ok, handle}), do: {:ok, %HorizonMask{handle: handle}}
  defp decode_mask_result({:error, details}), do: {:error, decode_error(details)}

  defp decode_sector(%{azimuth_rad: rad, azimuth_deg: deg, status: status}) do
    %HorizonSector{
      azimuth_rad: rad,
      azimuth_deg: deg,
      status: decode_status(status)
    }
  end

  defp decode_status({:known, point}), do: {:known, struct!(HorizonLimitingPoint, point)}
  defp decode_status({:unknown, reason}), do: {:unknown, reason}
  defp decode_status(other), do: other

  defp decode_error(%{kind: kind, detail: detail, message: message}) do
    %HorizonMaskError{kind: kind, detail: decode_error_detail(kind, detail), message: message}
  end

  defp decode_error_detail(kind, %{error: inner} = detail) when kind in [:terrain, :station_elevation_unavailable] do
    %{detail | error: decode_terrain_error(inner)}
  end

  defp decode_error_detail(_kind, detail), do: detail

  defp decode_terrain_error({:unknown_terrain_elevation, lat_i, lon_i, lat_p, lon_p}) do
    {:unknown_terrain_elevation,
     %{lat_index: lat_i, lon_index: lon_i, latitude_posting: lat_p, longitude_posting: lon_p}}
  end

  defp decode_terrain_error({:non_wgs84_terrain_tile, lat_i, lon_i, datum}) do
    {:non_wgs84_terrain_tile, %{lat_index: lat_i, lon_index: lon_i, datum: datum}}
  end

  defp decode_terrain_error({:missing_terrain_tile, lat_i, lon_i}) do
    {:missing_terrain_tile, %{lat_index: lat_i, lon_index: lon_i}}
  end

  defp decode_terrain_error({:terrain_tile, lat_i, lon_i, err}) do
    {:terrain_tile, %{lat_index: lat_i, lon_index: lon_i, error: err}}
  end

  defp decode_terrain_error({:terrain_tile_origin, path, lat_i, lon_i, orig_lat, orig_lon}) do
    {:terrain_tile_origin,
     %{
       path: path,
       lat_index: lat_i,
       lon_index: lon_i,
       origin_latitude: orig_lat,
       origin_longitude: orig_lon
     }}
  end

  defp decode_terrain_error({:invalid_input, message}), do: {:invalid_input, %{message: message}}
  defp decode_terrain_error(other), do: other

  defp invalid_input(field, reason) do
    %HorizonMaskError{
      kind: :invalid_input,
      detail: %{field: field, reason: reason},
      message: "invalid horizon mask input #{field}: #{reason}"
    }
  end
end

defmodule Sidereon.Coordinates do
  @moduledoc """
  Coordinate frame transformations for satellite state vectors.

  Supports:
  - TEME → GCRS coordinate conversion with committed oracle fixtures
  - GCRS → ITRS (Earth-fixed / ECEF)
  - ITRS → GCRS
  - ITRS → Geodetic (WGS84 lat/lon/alt)
  - Geodetic → ITRS
  - Topocentric (azimuth/elevation/range) from a ground station

  UTC datetime inputs resolve time scales internally. The mean-of-date
  rotations use the mean equator and equinox at the supplied instant.
  """

  alias Sidereon.EOP.TimeTables
  alias Sidereon.Iers2010EarthOrientationProvider.FrameTransformError
  alias Sidereon.NIF

  @type vec3 :: {number(), number(), number()}
  @type state :: %{position: vec3(), velocity: vec3()}
  @type datetime ::
          DateTime.t() | {{integer(), integer(), integer()}, {integer(), integer(), integer()}}
  @type ground_station :: %{
          latitude: number(),
          longitude: number(),
          altitude_m: number()
        }
  @type geodetic_input ::
          Sidereon.Geodetic.t()
          | %{latitude: number(), longitude: number(), altitude_km: number()}
          | vec3()

  @doc """
  Convert a TEME state vector to GCRS.

  Accepts a map with `:position` and `:velocity` tuples (km and km/s),
  and a datetime (either `DateTime` or `{{y,m,d},{h,m,s}}` tuple).

  ## Options

    * `:skyfield_compat` - when `true`, reproduces the committed Skyfield
      oracle vectors used by the validation suite. Default `false` uses
      sidereon's native path.

  Returns a map with GCRS `:position` and `:velocity`.
  """
  @spec teme_to_gcrs(state(), datetime(), keyword()) :: state()
  def teme_to_gcrs(%{position: {x, y, z}, velocity: {vx, vy, vz}}, datetime, opts \\ []) do
    datetime_tuple = to_nif_datetime(datetime)
    skyfield_compat = Keyword.get(opts, :skyfield_compat, false)

    {{x_gcrs, y_gcrs, z_gcrs}, {vx_gcrs, vy_gcrs, vz_gcrs}} =
      Sidereon.NIF.teme_to_gcrs(x, y, z, vx, vy, vz, datetime_tuple, skyfield_compat)

    %{
      position: {x_gcrs, y_gcrs, z_gcrs},
      velocity: {vx_gcrs, vy_gcrs, vz_gcrs}
    }
  end

  @doc """
  Convert a GCRS position to ITRS (Earth-fixed / ECEF).

  Accepts a map with a `:position` tuple (km) and a datetime.
  Set `skyfield_compat: true` to reproduce the committed Skyfield oracle
  vectors used by the validation suite. The default is sidereon's native path.

  Returns `{x, y, z}` in km.
  """
  @spec gcrs_to_itrs(%{position: vec3()}, datetime(), keyword()) ::
          {float(), float(), float()}
  def gcrs_to_itrs(%{position: {x, y, z}}, datetime, opts \\ []) do
    datetime_tuple = to_nif_datetime(datetime)
    skyfield_compat = Keyword.get(opts, :skyfield_compat, false)
    Sidereon.NIF.gcrs_to_itrs(x, y, z, datetime_tuple, skyfield_compat)
  end

  @doc """
  Convert an ITRS/ECEF position to GCRS.

  Accepts a position tuple `{x, y, z}` in km and a datetime.

  Returns `{x, y, z}` in km.
  """
  @spec itrs_to_gcrs(vec3(), datetime()) :: {float(), float(), float()}
  def itrs_to_gcrs({x, y, z}, datetime) do
    datetime_tuple = to_nif_datetime(datetime)
    Sidereon.NIF.itrs_to_gcrs(x, y, z, datetime_tuple)
  end

  @doc """
  Convert an ITRS/ECEF position to WGS84 geodetic coordinates.

  Accepts a position tuple `{x, y, z}` in km.

  Returns `%{latitude: degrees, longitude: degrees, altitude_km: km}`.
  """
  @spec to_geodetic(vec3()) :: Sidereon.Geodetic.t()
  def to_geodetic({x, y, z}) do
    {lat, lon, alt} = Sidereon.NIF.itrs_to_geodetic(x, y, z)
    %Sidereon.Geodetic{latitude: lat, longitude: lon, altitude_km: alt}
  end

  @doc """
  Convert WGS84 geodetic coordinates to an ITRS/ECEF position.

  Accepts `%Sidereon.Geodetic{}`, a map with `:latitude`, `:longitude`, and
  `:altitude_km`, or a `{latitude, longitude, altitude_km}` tuple. Latitude and
  longitude are degrees; altitude is kilometres.

  Returns `{x, y, z}` in km.
  """
  @spec geodetic_to_itrs(geodetic_input()) :: {float(), float(), float()}
  def geodetic_to_itrs(%Sidereon.Geodetic{latitude: latitude, longitude: longitude, altitude_km: altitude_km}) do
    geodetic_to_itrs({latitude, longitude, altitude_km})
  end

  def geodetic_to_itrs(%{latitude: latitude, longitude: longitude, altitude_km: altitude_km}) do
    geodetic_to_itrs({latitude, longitude, altitude_km})
  end

  def geodetic_to_itrs({latitude, longitude, altitude_km}) do
    Sidereon.NIF.geodetic_to_itrs(latitude, longitude, altitude_km)
  end

  @doc """
  Compute topocentric azimuth, elevation, and range from a ground station
  to a satellite given in GCRS.

  ## Parameters

    - `gcrs_state` - map with `:position` tuple (km) in GCRS
    - `datetime` - observation time
    - `station` - `%{latitude: deg, longitude: deg, altitude_m: meters}`

  Returns `%{azimuth: degrees, elevation: degrees, range_km: km}`.
  """
  @spec to_topocentric(%{position: vec3()}, datetime(), ground_station(), keyword()) ::
          Sidereon.LookAngle.t()
  def to_topocentric(%{position: {x, y, z}}, datetime, station, opts \\ []) do
    datetime_tuple = to_nif_datetime(datetime)
    alt_km = station.altitude_m / 1000.0
    skyfield_compat = Keyword.get(opts, :skyfield_compat, false)

    {az, el, range} =
      Sidereon.NIF.gcrs_to_topocentric(
        x,
        y,
        z,
        station.latitude,
        station.longitude,
        alt_km,
        datetime_tuple,
        skyfield_compat
      )

    %Sidereon.LookAngle{azimuth: az, elevation: el, range_km: range}
  end

  defp to_nif_datetime({{y, m, d}, {h, min, s}}) do
    {{y, m, d}, {h, min, s, 0}}
  end

  defp to_nif_datetime(%DateTime{} = dt) do
    {{dt.year, dt.month, dt.day}, {dt.hour, dt.minute, dt.second, elem(dt.microsecond, 0)}}
  end

  @doc "Return the rotation from GCRS to the mean equator and equinox of date."
  @spec gcrs_to_mean_of_date_matrix(datetime()) :: {:ok, [Sidereon.Bodies.vector()]} | {:error, FrameTransformError.t()}
  def gcrs_to_mean_of_date_matrix(datetime),
    do: NIF.gcrs_to_mean_of_date_matrix(to_nif_datetime(datetime)) |> decode_celestial()

  @doc "Return the rotation from the mean equator and equinox of date to GCRS."
  @spec mean_of_date_to_gcrs_matrix(datetime()) :: {:ok, [Sidereon.Bodies.vector()]} | {:error, FrameTransformError.t()}
  def mean_of_date_to_gcrs_matrix(datetime),
    do: NIF.mean_of_date_to_gcrs_matrix(to_nif_datetime(datetime)) |> decode_celestial()

  @doc "Rotate a 3-vector from GCRS to the mean equator and equinox of date."
  @spec gcrs_to_mean_of_date_vector(vec3(), datetime()) ::
          {:ok, Sidereon.Bodies.vector()} | {:error, FrameTransformError.t()}
  def gcrs_to_mean_of_date_vector({x, y, z}, datetime),
    do: NIF.gcrs_to_mean_of_date_vector({x / 1.0, y / 1.0, z / 1.0}, to_nif_datetime(datetime)) |> decode_celestial()

  @doc "Rotate a 3-vector from the mean equator and equinox of date to GCRS."
  @spec mean_of_date_to_gcrs_vector(vec3(), datetime()) ::
          {:ok, Sidereon.Bodies.vector()} | {:error, FrameTransformError.t()}
  def mean_of_date_to_gcrs_vector({x, y, z}, datetime),
    do: NIF.mean_of_date_to_gcrs_vector({x / 1.0, y / 1.0, z / 1.0}, to_nif_datetime(datetime)) |> decode_celestial()

  @doc """
  Compute topocentric azimuth, elevation, and range from a WGS84 ground station
  to an ITRS position in kilometres using the Skyfield topocentric convention.
  """
  @spec itrs_to_topocentric_skyfield(vec3(), geodetic_input()) ::
          {:ok, Sidereon.LookAngle.t()} | {:error, FrameTransformError.t()}
  def itrs_to_topocentric_skyfield({x, y, z}, station) do
    {lat, lon, alt_km} = geodetic_parts(station)

    case NIF.itrs_to_topocentric_skyfield(
           {x / 1.0, y / 1.0, z / 1.0},
           lat / 1.0,
           lon / 1.0,
           alt_km / 1.0
         ) do
      {:ok, {az, el, range_km}} -> {:ok, %Sidereon.LookAngle{azimuth: az, elevation: el, range_km: range_km}}
      {:error, fields} -> {:error, struct!(FrameTransformError, fields)}
    end
  end

  @doc """
  Convert a TEME state vector to GCRS using caller-loaded `Sidereon.EOP.TimeTables`.
  """
  @spec teme_to_gcrs_with_tables(state(), datetime(), TimeTables.t(), :strict | :permissive) ::
          {:ok, state()} | {:error, FrameTransformError.t()}
  def teme_to_gcrs_with_tables(
        %{position: {x, y, z}, velocity: {vx, vy, vz}},
        datetime,
        %TimeTables{handle: tables},
        validity \\ :strict
      )
      when validity in [:strict, :permissive] do
    case NIF.eop_teme_to_gcrs_with_tables(
           tables,
           x / 1.0,
           y / 1.0,
           z / 1.0,
           vx / 1.0,
           vy / 1.0,
           vz / 1.0,
           to_nif_datetime(datetime),
           validity
         ) do
      {:ok, {pos, vel}} -> {:ok, %{position: pos, velocity: vel}}
      {:error, details} -> {:error, struct!(FrameTransformError, details)}
    end
  end

  @doc """
  Convert a GCRS position to ITRS using caller-loaded `Sidereon.EOP.TimeTables`.
  """
  @spec gcrs_to_itrs_with_tables(%{position: vec3()}, datetime(), TimeTables.t(), :strict | :permissive) ::
          {:ok, {float(), float(), float()}} | {:error, FrameTransformError.t()}
  def gcrs_to_itrs_with_tables(
        %{position: {x, y, z}},
        datetime,
        %TimeTables{handle: tables},
        validity \\ :strict
      )
      when validity in [:strict, :permissive] do
    case NIF.eop_gcrs_to_itrs_with_tables(
           tables,
           x / 1.0,
           y / 1.0,
           z / 1.0,
           to_nif_datetime(datetime),
           validity
         ) do
      {:ok, pos} -> {:ok, pos}
      {:error, details} -> {:error, struct!(FrameTransformError, details)}
    end
  end

  @doc """
  Convert an ITRS position to GCRS using caller-loaded `Sidereon.EOP.TimeTables`.
  """
  @spec itrs_to_gcrs_with_tables(vec3(), datetime(), TimeTables.t(), :strict | :permissive) ::
          {:ok, {float(), float(), float()}} | {:error, FrameTransformError.t()}
  def itrs_to_gcrs_with_tables(
        {x, y, z},
        datetime,
        %TimeTables{handle: tables},
        validity \\ :strict
      )
      when validity in [:strict, :permissive] do
    case NIF.eop_itrs_to_gcrs_with_tables(
           tables,
           x / 1.0,
           y / 1.0,
           z / 1.0,
           to_nif_datetime(datetime),
           validity
         ) do
      {:ok, pos} -> {:ok, pos}
      {:error, details} -> {:error, struct!(FrameTransformError, details)}
    end
  end

  @doc """
  Compute topocentric look angles from a ground station to a GCRS position using
  caller-loaded `Sidereon.EOP.TimeTables`.
  """
  @spec to_topocentric_with_tables(
          %{position: vec3()},
          datetime(),
          ground_station(),
          TimeTables.t(),
          :strict | :permissive
        ) :: {:ok, Sidereon.LookAngle.t()} | {:error, FrameTransformError.t()}
  def to_topocentric_with_tables(
        %{position: {x, y, z}},
        datetime,
        station,
        %TimeTables{handle: tables},
        validity \\ :strict
      )
      when validity in [:strict, :permissive] do
    case NIF.eop_gcrs_to_topocentric_with_tables(
           tables,
           x / 1.0,
           y / 1.0,
           z / 1.0,
           station.latitude / 1.0,
           station.longitude / 1.0,
           station.altitude_m / 1000.0,
           to_nif_datetime(datetime),
           validity
         ) do
      {:ok, {az, el, range_km}} ->
        {:ok, %Sidereon.LookAngle{azimuth: az, elevation: el, range_km: range_km}}

      {:error, details} ->
        {:error, struct!(FrameTransformError, details)}
    end
  end

  defp geodetic_parts(%Sidereon.Geodetic{latitude: lat, longitude: lon, altitude_km: alt_km}), do: {lat, lon, alt_km}
  defp geodetic_parts(%{latitude: lat, longitude: lon, altitude_km: alt_km}), do: {lat, lon, alt_km}
  defp geodetic_parts({lat, lon, alt_km}), do: {lat, lon, alt_km}

  defp decode_celestial({:ok, _} = result), do: result
  defp decode_celestial({:error, fields}), do: {:error, struct!(FrameTransformError, fields)}
end
